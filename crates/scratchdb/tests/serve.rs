//! server spec ("Serve command", "Listener selection", "Listen on localhost
//! only", "Server password") and sql-admin "Bootstrap settings" (ports of the
//! running server), against the binary.

#![cfg(unix)]

use std::io::{BufRead, BufReader};
use std::process::{Child, Command, ExitStatus, Output, Stdio};
use std::sync::mpsc;
use std::time::Duration;

use arrow_flight::flight_service_client::FlightServiceClient;
use arrow_flight::sql::client::FlightSqlServiceClient;
use arrow_flight::sql::{CommandStatementQuery, ProstMessageExt};
use arrow_flight::{FlightDescriptor, HandshakeRequest};
use assert_cmd::cargo::cargo_bin;
use datafusion::arrow::array::{Array, AsArray};
use datafusion::arrow::compute::cast;
use datafusion::arrow::datatypes::DataType;
use futures::TryStreamExt;
use prost::Message;
use tokio_postgres::{Client, NoTls};
use tonic::transport::Channel;

fn encode(cmd: impl ProstMessageExt) -> Vec<u8> {
    cmd.as_any().encode_to_vec()
}

const PG: &str = "(Postgres wire protocol)";
const FLIGHT: &str = "(Arrow Flight SQL)";

/// A spawned `scratchdb serve`, with its stderr lines.
struct Serve {
    child: Child,
    lines: mpsc::Receiver<String>,
    stderr: Vec<String>,
}

impl Serve {
    fn spawn(args: &[&str], password: Option<&str>) -> Self {
        let mut cmd = Command::new(cargo_bin("scratchdb"));
        cmd.arg("serve")
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .env_remove("SCRATCHDB_PASSWORD");
        if let Some(p) = password {
            cmd.env("SCRATCHDB_PASSWORD", p);
        }
        let mut child = cmd.spawn().unwrap_or_else(|e| panic!("{e}"));
        let stderr = child.stderr.take().unwrap_or_else(|| panic!("no stderr"));
        let (tx, lines) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stderr).lines().map_while(Result::ok) {
                if tx.send(line).is_err() {
                    break;
                }
            }
        });
        Self {
            child,
            lines,
            stderr: Vec::new(),
        }
    }

    /// Wait for a stderr line containing `needle` (also among lines seen).
    fn wait_for(&mut self, needle: &str) -> String {
        if let Some(line) = self.stderr.iter().find(|l| l.contains(needle)) {
            return line.clone();
        }
        loop {
            match self.lines.recv_timeout(Duration::from_secs(20)) {
                Ok(line) => {
                    self.stderr.push(line.clone());
                    if line.contains(needle) {
                        return line;
                    }
                }
                Err(_) => panic!("no stderr line with {needle:?}; got {:?}", self.stderr),
            }
        }
    }

    /// The port of the `listening on` line for `protocol` (PG or FLIGHT).
    fn port(&mut self, protocol: &str) -> u16 {
        let line = self.wait_for(protocol);
        port_after(&line, "listening on 127.0.0.1:")
    }

    /// Wait until the server printed its last startup line (the hints come
    /// after all `listening on` lines).
    fn ready(&mut self) {
        self.wait_for("connect with:");
        // Collect the remaining startup lines.
        while let Ok(line) = self.lines.recv_timeout(Duration::from_millis(300)) {
            self.stderr.push(line);
        }
    }

    /// The password in the psql hint, if printed.
    fn psql_password(&mut self) -> Option<String> {
        let hint = self.wait_for("psql \"postgresql://scratchdb");
        hint.split("postgresql://scratchdb:")
            .nth(1)
            .and_then(|rest| rest.split('@').next())
            .map(str::to_string)
    }

    fn signal(&self, name: &str) {
        let status = Command::new("kill")
            .args([format!("-{name}"), self.child.id().to_string()])
            .status()
            .unwrap_or_else(|e| panic!("{e}"));
        assert!(status.success());
    }

    fn wait(&mut self) -> ExitStatus {
        for _ in 0..200 {
            if let Some(status) = self.child.try_wait().unwrap_or_else(|e| panic!("{e}")) {
                return status;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        panic!("scratchdb serve did not exit");
    }

    /// All stderr written so far (after the process exited).
    fn all_stderr(&mut self) -> String {
        while let Ok(line) = self.lines.recv_timeout(Duration::from_millis(500)) {
            self.stderr.push(line);
        }
        self.stderr.join("\n")
    }
}

impl Drop for Serve {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn port_after(line: &str, prefix: &str) -> u16 {
    line.split(prefix)
        .nth(1)
        .and_then(|rest| rest.split(|c: char| !c.is_ascii_digit()).next())
        .and_then(|p| p.parse().ok())
        .unwrap_or_else(|| panic!("no port in {line:?}"))
}

fn runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Runtime::new().unwrap_or_else(|e| panic!("{e}"))
}

/// Run `scratchdb <args>` to completion.
fn run(args: &[&str]) -> Output {
    Command::new(cargo_bin("scratchdb"))
        .args(args)
        .stdin(Stdio::null())
        .env_remove("SCRATCHDB_PASSWORD")
        .output()
        .unwrap_or_else(|e| panic!("{e}"))
}

/// Assert exit code 2 and that stderr contains each fragment.
#[track_caller]
fn usage_error(args: &[&str], fragments: &[&str]) {
    let out = run(args);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(2), "{args:?}: {stderr}");
    for fragment in fragments {
        assert!(stderr.contains(fragment), "{args:?}: {stderr}");
    }
}

/// Held by tests that use the default ports, so they do not run at once.
static DEFAULT_PORTS: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn default_ports() -> std::sync::MutexGuard<'static, ()> {
    DEFAULT_PORTS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Fail clearly when a scenario's default port is in use on this machine.
fn require_free(port: u16) {
    match std::net::TcpListener::bind(("127.0.0.1", port)) {
        Ok(probe) => drop(probe),
        Err(e) => panic!("port {port} is taken on this machine ({e}); free it to run this test"),
    }
}

async fn pg(port: u16, password: &str) -> Result<Client, tokio_postgres::Error> {
    let conn =
        format!("host=127.0.0.1 port={port} user=scratchdb password={password} dbname=scratchdb");
    let (client, connection) = tokio_postgres::connect(&conn, NoTls).await?;
    tokio::spawn(async move {
        let _ = connection.await;
    });
    Ok(client)
}

async fn pg_text(client: &Client, sql: &str) -> Vec<Vec<Option<String>>> {
    let messages = client
        .simple_query(sql)
        .await
        .unwrap_or_else(|e| panic!("{sql}: {e}"));
    messages
        .into_iter()
        .filter_map(|m| match m {
            tokio_postgres::SimpleQueryMessage::Row(row) => Some(
                (0..row.len())
                    .map(|i| row.get(i).map(str::to_string))
                    .collect(),
            ),
            _ => None,
        })
        .collect()
}

async fn flight(port: u16, password: &str) -> Result<FlightSqlServiceClient<Channel>, String> {
    let channel = Channel::from_shared(format!("http://127.0.0.1:{port}"))
        .map_err(|e| e.to_string())?
        .connect()
        .await
        .map_err(|e| e.to_string())?;
    let mut client = FlightSqlServiceClient::new(channel);
    client
        .handshake("scratchdb", password)
        .await
        .map_err(|e| e.to_string())?;
    Ok(client)
}

/// Rows of a Flight SQL query, as text (`None` for NULL).
async fn flight_text(
    client: &mut FlightSqlServiceClient<Channel>,
    sql: &str,
) -> Vec<Vec<Option<String>>> {
    let info = client
        .execute(sql.to_string(), None)
        .await
        .unwrap_or_else(|e| panic!("{sql}: {e}"));
    let ticket = info.endpoint[0]
        .ticket
        .clone()
        .unwrap_or_else(|| panic!("no ticket"));
    let batches: Vec<_> = client
        .do_get(ticket)
        .await
        .unwrap_or_else(|e| panic!("{sql}: {e}"))
        .try_collect()
        .await
        .unwrap_or_else(|e| panic!("{sql}: {e}"));
    let mut rows = Vec::new();
    for batch in batches {
        let columns: Vec<_> = batch
            .columns()
            .iter()
            .map(|c| cast(c, &DataType::Utf8).unwrap_or_else(|e| panic!("{e}")))
            .collect();
        for i in 0..batch.num_rows() {
            rows.push(
                columns
                    .iter()
                    .map(|c| {
                        let s = c.as_string::<i32>();
                        (!s.is_null(i)).then(|| s.value(i).to_string())
                    })
                    .collect(),
            );
        }
    }
    rows
}

fn row(values: &[&str]) -> Vec<Vec<Option<String>>> {
    vec![values.iter().map(|v| Some(v.to_string())).collect()]
}

fn setting(name: &str, value: Option<String>) -> Vec<Vec<Option<String>>> {
    vec![vec![Some(name.to_string()), value]]
}

// Scenario: Start with the default listeners
#[test]
fn start_with_the_default_listeners() {
    let _ports = default_ports();
    require_free(5433);
    require_free(50051);
    let mut serve = Serve::spawn(&[], Some("default-pw"));
    assert_eq!(serve.port(PG), 5433);
    assert_eq!(serve.port(FLIGHT), 50051);
    serve.ready();
    runtime().block_on(async {
        let client = pg(5433, "default-pw")
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(pg_text(&client, "SELECT 1 AS a").await, row(&["1"]));
        let mut client = flight(50051, "default-pw")
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(flight_text(&mut client, "SELECT 1 AS a").await, row(&["1"]));
    });
}

// Scenario: Both protocols serve one database; sql-admin Bootstrap settings:
// Ports of the running server
#[test]
fn both_protocols_serve_one_database() {
    let mut serve = Serve::spawn(&["--listen", "pg=0,flight=0"], Some("shared-pw"));
    let (p, f) = (serve.port(PG), serve.port(FLIGHT));
    assert_ne!(p, 0);
    assert_ne!(f, 0);
    serve.ready();
    runtime().block_on(async {
        let client = pg(p, "shared-pw").await.unwrap_or_else(|e| panic!("{e}"));
        pg_text(&client, "CREATE TABLE shared (id INTEGER)").await;
        pg_text(&client, "INSERT INTO shared VALUES (1), (2)").await;
        let mut fl = flight(f, "shared-pw")
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(
            flight_text(&mut fl, "SELECT count(*) AS n FROM shared").await,
            row(&["2"])
        );
        for (name, port) in [("pg_port", p), ("flight_port", f)] {
            let expected = setting(name, Some(port.to_string()));
            assert_eq!(pg_text(&client, &format!("SHOW {name}")).await, expected);
            assert_eq!(
                flight_text(&mut fl, &format!("SHOW {name}")).await,
                expected
            );
        }
    });
}

// Scenario: Stop with a signal
#[test]
fn stop_with_a_signal() {
    let mut serve = Serve::spawn(&["--listen", "pg=0,flight=0"], Some("signal-pw"));
    let (p, f) = (serve.port(PG), serve.port(FLIGHT));
    serve.ready();
    let rt = runtime();
    let (client, mut raw, authorization) = rt.block_on(async {
        let client = pg(p, "signal-pw").await.unwrap_or_else(|e| panic!("{e}"));
        let channel = Channel::from_shared(format!("http://127.0.0.1:{f}"))
            .unwrap_or_else(|e| panic!("{e}"))
            .connect()
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        let mut raw = FlightServiceClient::new(channel);
        let mut request = tonic::Request::new(futures::stream::iter([HandshakeRequest::default()]));
        let basic = base64_basic("scratchdb", "signal-pw");
        request.metadata_mut().insert(
            "authorization",
            basic.parse().unwrap_or_else(|e| panic!("{e}")),
        );
        let response = raw
            .handshake(request)
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        let authorization = response
            .metadata()
            .get("authorization")
            .cloned()
            .unwrap_or_else(|| panic!("no token"));
        (client, raw, authorization)
    });
    serve.signal("TERM");
    let status = serve.wait();
    assert_eq!(status.code(), Some(0), "{}", serve.all_stderr());
    rt.block_on(async {
        assert!(client.simple_query("SELECT 1").await.is_err());
        assert!(client.is_closed());
        let cmd = CommandStatementQuery {
            query: "SELECT 1".into(),
            transaction_id: None,
        };
        let mut request = tonic::Request::new(FlightDescriptor::new_cmd(encode(cmd)));
        request
            .metadata_mut()
            .insert("authorization", authorization);
        match raw.get_flight_info(request).await {
            Ok(_) => panic!("the server still answers"),
            Err(s) => assert_eq!(s.code(), tonic::Code::Unavailable, "{s}"),
        }
    });
}

fn base64_basic(user: &str, password: &str) -> String {
    use base64::Engine;
    format!(
        "Basic {}",
        base64::engine::general_purpose::STANDARD.encode(format!("{user}:{password}"))
    )
}

// Scenario: Stop with a signal (Ctrl-C)
#[test]
fn stop_with_sigint() {
    let mut serve = Serve::spawn(&["--listen", "pg=0,flight=0"], Some("signal-pw"));
    serve.ready();
    serve.signal("INT");
    assert_eq!(serve.wait().code(), Some(0));
}

// Scenario: Listen option without serve
#[test]
fn listen_option_without_serve() {
    usage_error(&["--listen", "pg=6000", "-c", "SELECT 1"], &["Usage"]);
}

// Scenario: Command option with serve
#[test]
fn command_option_with_serve() {
    for args in [
        vec!["serve", "-c", "SELECT 1"],
        vec!["-c", "SELECT 1", "serve"],
        vec!["serve", "--format", "csv"],
    ] {
        usage_error(&args, &["Usage"]);
    }
}

// Scenario: Turn one protocol off
#[test]
fn turn_one_protocol_off() {
    let _ports = default_ports();
    require_free(50051);
    let mut serve = Serve::spawn(&["--listen", "pg=off"], Some("only-pw"));
    assert_eq!(serve.port(FLIGHT), 50051);
    serve.ready();
    assert!(
        !serve.stderr.iter().any(|l| l.contains(PG)),
        "{:?}",
        serve.stderr
    );
    runtime().block_on(async {
        let mut client = flight(50051, "only-pw")
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(
            flight_text(&mut client, "SHOW pg_port").await,
            setting("pg_port", None)
        );
    });
}

// Scenario: Only Postgres wire on a chosen port
#[test]
fn only_postgres_wire() {
    let mut serve = Serve::spawn(&["--listen", "pg=0,flight=off"], Some("only-pw"));
    let p = serve.port(PG);
    assert_ne!(p, 0);
    serve.ready();
    assert!(
        !serve.stderr.iter().any(|l| l.contains(FLIGHT)),
        "{:?}",
        serve.stderr
    );
    runtime().block_on(async {
        let client = pg(p, "only-pw").await.unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(
            pg_text(&client, "SHOW flight_port").await,
            setting("flight_port", None)
        );
    });
}

// Scenario: Unlisted protocols keep their defaults
#[test]
fn unlisted_protocols_keep_their_defaults() {
    let _ports = default_ports();
    require_free(5433);
    let mut serve = Serve::spawn(&["--listen", "flight=0"], Some("default-pw"));
    assert_ne!(serve.port(FLIGHT), 0);
    assert_eq!(serve.port(PG), 5433);
}

// Scenario: Default port for an entry without a port
#[test]
fn default_port_for_an_entry_without_a_port() {
    let _ports = default_ports();
    require_free(50051);
    let mut serve = Serve::spawn(&["--listen", "pg=off,flight"], Some("default-pw"));
    assert_eq!(serve.port(FLIGHT), 50051);
    serve.ready();
    assert!(
        !serve.stderr.iter().any(|l| l.contains(PG)),
        "{:?}",
        serve.stderr
    );
}

// Scenario: Every protocol off
#[test]
fn every_protocol_off() {
    usage_error(
        &["serve", "--listen", "pg=off,flight=off"],
        &["at least one"],
    );
}

// Scenario: Unknown protocol name
#[test]
fn unknown_protocol_name() {
    usage_error(
        &["serve", "--listen", "http=8080"],
        &["http", "pg", "flight"],
    );
}

// Scenario: Duplicate protocol
#[test]
fn duplicate_protocol() {
    usage_error(&["serve", "--listen", "pg=0,pg=off"], &["pg"]);
}

// Scenario: Bad port
#[test]
fn bad_port() {
    usage_error(&["serve", "--listen", "pg=70000"], &["pg=70000"]);
    usage_error(&["serve", "--listen", "flight=abc"], &["flight=abc"]);
}

// Scenario: Empty entry
#[test]
fn empty_entry() {
    usage_error(&["serve", "--listen", "pg=0,"], &[]);
    usage_error(&["serve", "--listen", ""], &[]);
}

// Scenario: Removed pg-port option
#[test]
fn removed_pg_port_option() {
    usage_error(&["serve", "--pg-port", "6000"], &["--listen pg=6000"]);
}

// Scenario: Explicit localhost host
#[test]
fn explicit_localhost_host() {
    let mut serve = Serve::spawn(&["--listen", "pg=off,flight=127.0.0.1:0"], Some("host-pw"));
    assert_ne!(serve.port(FLIGHT), 0);
}

// Scenario: Other host rejected
#[test]
fn other_host_rejected() {
    usage_error(&["serve", "--listen", "pg=0.0.0.0:5433"], &["127.0.0.1"]);
    usage_error(&["serve", "--listen", "flight=localhost:0"], &["127.0.0.1"]);
}

/// Assert that `scratchdb serve --listen <listen>` fails to bind `port`.
#[track_caller]
fn bind_fails(listen: &str, port: u16) {
    let out = run(&["serve", "--listen", listen]);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "{stderr}");
    assert!(stderr.contains("Error [io]:"), "{stderr}");
    assert!(stderr.contains(&port.to_string()), "{stderr}");
    assert!(stderr.contains("--listen"), "{stderr}");
    assert!(!stderr.contains("listening on"), "{stderr}");
}

// Scenario: Port already taken
#[test]
fn port_already_taken() {
    let taken = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap_or_else(|e| panic!("{e}"));
    let port = taken.local_addr().unwrap_or_else(|e| panic!("{e}")).port();
    bind_fails(&format!("pg=0,flight={port}"), port);
}

// Scenario: Same port for both protocols
#[test]
fn same_port_for_both_protocols() {
    let probe = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap_or_else(|e| panic!("{e}"));
    let port = probe.local_addr().unwrap_or_else(|e| panic!("{e}")).port();
    drop(probe);
    bind_fails(&format!("pg={port},flight={port}"), port);
}

// Scenario: Not reachable on other addresses
#[test]
fn not_reachable_on_other_addresses() {
    let mut serve = Serve::spawn(&["--listen", "pg=0,flight=0"], Some("addr-pw"));
    let ports = [serve.port(PG), serve.port(FLIGHT)];
    let reachable = |ip: std::net::IpAddr, port: u16| {
        // Refused or timed out: either way nothing listens there.
        std::net::TcpStream::connect_timeout(&(ip, port).into(), Duration::from_secs(2)).is_ok()
    };
    for port in ports {
        assert!(reachable(std::net::Ipv4Addr::LOCALHOST.into(), port));
        assert!(!reachable(std::net::Ipv6Addr::LOCALHOST.into(), port));
        if let Some(ip) = non_loopback_ipv4() {
            assert!(!reachable(ip.into(), port), "{ip}");
        }
    }
}

/// An IPv4 address of this machine other than loopback, if it has one.
fn non_loopback_ipv4() -> Option<std::net::Ipv4Addr> {
    // Connecting a UDP socket sends nothing but picks the outgoing address.
    let socket = std::net::UdpSocket::bind(("0.0.0.0", 0)).ok()?;
    socket.connect(("192.0.2.1", 9)).ok()?;
    match socket.local_addr().ok()?.ip() {
        std::net::IpAddr::V4(ip) if !ip.is_loopback() && !ip.is_unspecified() => Some(ip),
        _ => None,
    }
}

// Scenario: Generated password
#[test]
fn generated_password() {
    let mut serve = Serve::spawn(&["--listen", "pg=0,flight=0"], None);
    let (p, f) = (serve.port(PG), serve.port(FLIGHT));
    let password = serve
        .psql_password()
        .unwrap_or_else(|| panic!("no password printed"));
    assert_eq!(password.len(), 24, "{password}");
    assert!(password.chars().all(|c| c.is_ascii_alphanumeric()));
    let hint = serve.wait_for("grpc://");
    assert!(
        hint.contains(&format!(
            "grpc://127.0.0.1:{f} (user scratchdb, password {password})"
        )),
        "{hint}"
    );
    runtime().block_on(async {
        let client = pg(p, &password).await.unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(pg_text(&client, "SELECT 1 AS a").await, row(&["1"]));
        let mut fl = flight(f, &password).await.unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(flight_text(&mut fl, "SELECT 1 AS a").await, row(&["1"]));
    });
}

// Scenario: Password from the environment; Password not in settings
#[test]
fn password_from_the_environment() {
    let mut serve = Serve::spawn(&["--listen", "pg=0,flight=0"], Some("s3cret-pw"));
    let (p, f) = (serve.port(PG), serve.port(FLIGHT));
    assert_eq!(serve.psql_password(), None);
    serve.ready();
    for hint in [
        format!("psql \"postgresql://scratchdb@127.0.0.1:{p}/scratchdb\""),
        format!("grpc://127.0.0.1:{f} (user scratchdb, password from SCRATCHDB_PASSWORD)"),
    ] {
        assert!(
            serve.stderr.iter().any(|l| l.contains(&hint)),
            "{hint} not in {:?}",
            serve.stderr
        );
    }
    runtime().block_on(async {
        let client = pg(p, "s3cret-pw").await.unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(pg_text(&client, "SELECT 1 AS a").await, row(&["1"]));
        let mut fl = flight(f, "s3cret-pw")
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        let all = flight_text(&mut fl, "SHOW ALL").await;
        assert!(!all.is_empty());
        for r in all {
            for value in r.into_iter().flatten() {
                assert!(!value.contains("password"), "{value}");
                assert!(!value.contains("s3cret-pw"), "{value}");
            }
        }
    });
    serve.signal("TERM");
    serve.wait();
    assert!(!serve.all_stderr().contains("s3cret-pw"));
}

// Scenario: Empty password variable
#[test]
fn empty_password_variable() {
    let mut serve = Serve::spawn(&["--listen", "pg=off,flight=0"], Some(""));
    let f = serve.port(FLIGHT);
    let hint = serve.wait_for("grpc://");
    let password = hint
        .split("password ")
        .nth(1)
        .and_then(|rest| rest.strip_suffix(')'))
        .unwrap_or_else(|| panic!("no password in {hint}"))
        .to_string();
    assert_eq!(password.len(), 24, "{password}");
    assert!(password.chars().all(|c| c.is_ascii_alphanumeric()));
    runtime().block_on(async {
        assert!(flight(f, &password).await.is_ok());
    });
}
