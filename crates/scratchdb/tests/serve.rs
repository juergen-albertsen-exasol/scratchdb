//! pg-wire spec "Serve command", "Listen on localhost only", "Password
//! authentication" (generated and environment passwords), and sql-admin
//! "Bootstrap settings" (port of the running server), against the binary.

#![cfg(unix)]

use std::io::{BufRead, BufReader};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::mpsc;
use std::time::Duration;

use assert_cmd::cargo::cargo_bin;
use tokio_postgres::{Client, NoTls};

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

    /// Wait for a stderr line containing `needle`.
    fn wait_for(&mut self, needle: &str) -> String {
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

    /// Port and password (if printed) from the startup lines.
    fn started(&mut self) -> (u16, Option<String>) {
        let listening = self.wait_for("listening on 127.0.0.1:");
        let port = listening
            .split("127.0.0.1:")
            .nth(1)
            .and_then(|rest| rest.split(|c: char| !c.is_ascii_digit()).next())
            .and_then(|p| p.parse().ok())
            .unwrap_or_else(|| panic!("no port in {listening:?}"));
        let connect = self.wait_for("psql \"postgresql://scratchdb");
        let password = connect
            .split("postgresql://scratchdb:")
            .nth(1)
            .and_then(|rest| rest.split('@').next())
            .map(str::to_string);
        (port, password)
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

fn runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Runtime::new().unwrap_or_else(|e| panic!("{e}"))
}

async fn connect(port: u16, password: &str) -> Result<Client, tokio_postgres::Error> {
    let conn =
        format!("host=127.0.0.1 port={port} user=scratchdb password={password} dbname=scratchdb");
    let (client, connection) = tokio_postgres::connect(&conn, NoTls).await?;
    tokio::spawn(async move {
        let _ = connection.await;
    });
    Ok(client)
}

async fn select_one(client: &Client) -> i64 {
    let row = client
        .query_one("SELECT 1 AS a", &[])
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    row.get(0)
}

// Scenario: Start on a free port; Generated password; Port of the running server
#[test]
fn start_on_a_free_port_with_generated_password() {
    let mut serve = Serve::spawn(&["--pg-port", "0"], None);
    let (port, password) = serve.started();
    assert_ne!(port, 0);
    let password = password.unwrap_or_else(|| panic!("no password printed"));
    assert_eq!(password.len(), 24, "{password}");
    assert!(password.chars().all(|c| c.is_ascii_alphanumeric()));
    runtime().block_on(async {
        let client = connect(port, &password)
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(select_one(&client).await, 1);
        let shown = client
            .query_one("SHOW pg_port", &[])
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(shown.get::<_, String>(1), port.to_string());
    });
}

// Scenario: Start on the default port
#[test]
fn start_on_the_default_port() {
    // The scenario needs port 5433; fail clearly if this machine uses it.
    match std::net::TcpListener::bind(("127.0.0.1", 5433)) {
        Ok(probe) => drop(probe),
        Err(e) => panic!("port 5433 is taken on this machine ({e}); free it to run this test"),
    }
    let mut serve = Serve::spawn(&[], Some("default-port-pw"));
    let (port, _) = serve.started();
    assert_eq!(port, 5433);
    runtime().block_on(async {
        let client = connect(5433, "default-port-pw")
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(select_one(&client).await, 1);
    });
}

// Scenario: Stop with a signal
#[test]
fn stop_with_a_signal() {
    let mut serve = Serve::spawn(&["--pg-port", "0"], Some("signal-pw"));
    let (port, _) = serve.started();
    let rt = runtime();
    let client = rt.block_on(async {
        connect(port, "signal-pw")
            .await
            .unwrap_or_else(|e| panic!("{e}"))
    });
    serve.signal("TERM");
    let status = serve.wait();
    assert_eq!(status.code(), Some(0), "{}", serve.all_stderr());
    rt.block_on(async {
        assert!(client.simple_query("SELECT 1").await.is_err());
        assert!(client.is_closed());
    });
}

// Scenario: Stop with a signal (Ctrl-C)
#[test]
fn stop_with_sigint() {
    let mut serve = Serve::spawn(&["--pg-port", "0"], Some("signal-pw"));
    serve.started();
    serve.signal("INT");
    assert_eq!(serve.wait().code(), Some(0));
}

// Scenario: Port option without serve
#[test]
fn port_option_without_serve() {
    let out = Command::new(cargo_bin("scratchdb"))
        .args(["--pg-port", "6000", "-c", "SELECT 1"])
        .output()
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("Usage"));
}

// Scenario: Command option with serve
#[test]
fn command_option_with_serve() {
    for args in [
        vec!["serve", "-c", "SELECT 1"],
        vec!["-c", "SELECT 1", "serve"],
        vec!["serve", "--format", "csv"],
    ] {
        let out = Command::new(cargo_bin("scratchdb"))
            .args(&args)
            .output()
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(out.status.code(), Some(2), "{args:?}");
        assert!(
            String::from_utf8_lossy(&out.stderr).contains("Usage"),
            "{args:?}"
        );
    }
}

// Scenario: Port already taken
#[test]
fn port_already_taken() {
    let taken = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap_or_else(|e| panic!("{e}"));
    let port = taken
        .local_addr()
        .unwrap_or_else(|e| panic!("{e}"))
        .port()
        .to_string();
    let out = Command::new(cargo_bin("scratchdb"))
        .args(["serve", "--pg-port", &port])
        .stdin(Stdio::null())
        .output()
        .unwrap_or_else(|e| panic!("{e}"));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "{stderr}");
    assert!(stderr.contains("Error [io]:"), "{stderr}");
    assert!(stderr.contains(&port), "{stderr}");
    assert!(stderr.contains("--pg-port"), "{stderr}");
}

// Scenario: Not reachable on other addresses
#[test]
fn not_reachable_on_other_addresses() {
    let mut serve = Serve::spawn(&["--pg-port", "0"], Some("addr-pw"));
    let (port, _) = serve.started();
    let reachable = |ip: std::net::IpAddr| {
        // Refused or timed out: either way nothing listens there.
        std::net::TcpStream::connect_timeout(&(ip, port).into(), Duration::from_secs(2)).is_ok()
    };
    assert!(reachable(std::net::Ipv4Addr::LOCALHOST.into()));
    // Not bound on IPv6 loopback, nor on other local addresses.
    assert!(!reachable(std::net::Ipv6Addr::LOCALHOST.into()));
    if let Some(ip) = non_loopback_ipv4() {
        assert!(!reachable(ip.into()), "{ip}");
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

// Scenario: Password from the environment
#[test]
fn password_from_the_environment() {
    let mut serve = Serve::spawn(&["--pg-port", "0"], Some("s3cret-pw"));
    let (port, printed) = serve.started();
    assert_eq!(printed, None);
    assert!(
        serve.stderr.iter().any(|l| l.contains(&format!(
            "psql \"postgresql://scratchdb@127.0.0.1:{port}/scratchdb\""
        ))),
        "{:?}",
        serve.stderr
    );
    runtime().block_on(async {
        let client = connect(port, "s3cret-pw")
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(select_one(&client).await, 1);
    });
    serve.signal("TERM");
    serve.wait();
    assert!(!serve.all_stderr().contains("s3cret-pw"));
}

// Scenario: Empty password variable
#[test]
fn empty_password_variable() {
    let mut serve = Serve::spawn(&["--pg-port", "0"], Some(""));
    let (port, password) = serve.started();
    let password = password.unwrap_or_else(|| panic!("no generated password"));
    assert_eq!(password.len(), 24);
    runtime().block_on(async {
        assert!(connect(port, &password).await.is_ok());
    });
}
