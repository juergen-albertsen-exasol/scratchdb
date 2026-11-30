//! Test server and clients: an in-process server on a free port, connected
//! with tokio-postgres, and a raw protocol client for what tokio-postgres
//! does not expose (server parameters, transaction status, startup options).

#![allow(dead_code)]

use std::collections::HashMap;

use bytes::BytesMut;
use fallible_iterator::FallibleIterator;
use postgres_protocol::authentication::sasl::{ChannelBinding, ScramSha256};
use postgres_protocol::message::backend::Message;
use postgres_protocol::message::frontend;
use scratchdb_core::{Bootstrap, Database};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::oneshot;
use tokio_postgres::{Client, Config, NoTls};

pub const PASSWORD: &str = "test-pw";

/// `unwrap` for tests, reporting the caller's line (clippy forbids `unwrap`).
pub trait Must<T> {
    fn must(self) -> T;
}

impl<T, E: std::fmt::Display> Must<T> for Result<T, E> {
    #[track_caller]
    fn must(self) -> T {
        match self {
            Ok(v) => v,
            Err(e) => panic!("{e}"),
        }
    }
}

impl<T> Must<T> for Option<T> {
    #[track_caller]
    fn must(self) -> T {
        match self {
            Some(v) => v,
            None => panic!("expected a value"),
        }
    }
}

/// A running in-process server; stops when dropped.
pub struct Server {
    pub port: u16,
    stop: Option<oneshot::Sender<()>>,
    task: Option<tokio::task::JoinHandle<()>>,
}

impl Server {
    pub async fn start() -> Self {
        let listener = scratchdb_pgwire::bind(0).await.must();
        let port = listener.local_addr().must().port();
        let db = Database::with_bootstrap(Bootstrap {
            pg_port: Some(port),
            flight_port: None,
        });
        let (stop, stopped) = oneshot::channel::<()>();
        let task = tokio::spawn(async move {
            let shutdown = async {
                let _ = stopped.await;
            };
            scratchdb_pgwire::serve(listener, db, PASSWORD, shutdown)
                .await
                .must();
        });
        Self {
            port,
            stop: Some(stop),
            task: Some(task),
        }
    }

    pub fn config(&self) -> Config {
        let mut config = Config::new();
        config
            .host("127.0.0.1")
            .port(self.port)
            .user("scratchdb")
            .password(PASSWORD)
            .dbname("scratchdb");
        config
    }

    pub async fn connect(&self) -> Client {
        connect_with(self.config()).await.must()
    }

    /// Stop accepting and close all connections.
    pub async fn stop(mut self) {
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(());
        }
        if let Some(task) = self.task.take() {
            task.await.must();
        }
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(());
        }
    }
}

pub async fn connect_with(config: Config) -> Result<Client, tokio_postgres::Error> {
    let (client, connection) = config.connect(NoTls).await?;
    tokio::spawn(async move {
        let _ = connection.await;
    });
    Ok(client)
}

/// SQLSTATE and message of a failed statement or connection.
pub fn sqlstate(err: &tokio_postgres::Error) -> (String, String) {
    match err.as_db_error() {
        Some(db) => (db.code().code().to_string(), db.message().to_string()),
        None => (String::new(), err.to_string()),
    }
}

/// What a raw startup produced.
#[derive(Debug, Default)]
pub struct Startup {
    pub parameters: HashMap<String, String>,
    /// SQLSTATE and message if the server refused the connection.
    pub error: Option<(String, String)>,
}

/// A raw protocol connection, for checks tokio-postgres cannot make.
pub struct Raw {
    stream: TcpStream,
    buf: BytesMut,
}

impl Raw {
    pub async fn open(port: u16) -> Self {
        Self {
            stream: TcpStream::connect(("127.0.0.1", port)).await.must(),
            buf: BytesMut::new(),
        }
    }

    pub async fn send(&mut self, write: impl FnOnce(&mut BytesMut)) {
        let mut out = BytesMut::new();
        write(&mut out);
        self.stream.write_all(&out).await.must();
    }

    pub async fn read_byte(&mut self) -> u8 {
        self.stream.read_u8().await.must()
    }

    /// The next backend message; `None` when the server closed the socket.
    pub async fn next(&mut self) -> Option<Message> {
        loop {
            if let Some(message) = Message::parse(&mut self.buf).must() {
                return Some(message);
            }
            let n = self.stream.read_buf(&mut self.buf).await.must();
            if n == 0 {
                return None;
            }
        }
    }

    /// Start up with `params` (user etc.) and authenticate with SCRAM.
    pub async fn startup(&mut self, params: &[(&str, &str)], password: &str) -> Startup {
        let params = params.to_vec();
        self.send(|b| frontend::startup_message(params.iter().copied(), b).must())
            .await;
        let mut result = Startup::default();
        let mut scram = None;
        while let Some(message) = self.next().await {
            match message {
                Message::AuthenticationSasl(_) => {
                    let s = ScramSha256::new(password.as_bytes(), ChannelBinding::unsupported());
                    let first = s.message().to_vec();
                    scram = Some(s);
                    self.send(|b| {
                        frontend::sasl_initial_response("SCRAM-SHA-256", &first, b).must()
                    })
                    .await;
                }
                Message::AuthenticationSaslContinue(body) => {
                    let s = scram.as_mut().must();
                    s.update(body.data()).must();
                    let next = s.message().to_vec();
                    self.send(|b| frontend::sasl_response(&next, b).must())
                        .await;
                }
                Message::AuthenticationSaslFinal(body) => {
                    scram.as_mut().must().finish(body.data()).must();
                }
                Message::ParameterStatus(body) => {
                    result.parameters.insert(
                        body.name().must().to_string(),
                        body.value().must().to_string(),
                    );
                }
                Message::ErrorResponse(body) => {
                    result.error = Some(error_fields(&body));
                    return result;
                }
                Message::ReadyForQuery(_) => return result,
                _ => {}
            }
        }
        result
    }

    /// Run a simple query; returns the transaction status of ReadyForQuery.
    pub async fn simple_query_status(&mut self, sql: &str) -> u8 {
        self.send(|b| frontend::query(sql, b).must()).await;
        while let Some(message) = self.next().await {
            if let Message::ReadyForQuery(body) = message {
                return body.status();
            }
        }
        panic!("connection closed during {sql}");
    }
}

/// One item of a raw simple-query exchange.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Item {
    /// Column names and type OIDs.
    Columns(Vec<(String, u32)>),
    /// One data row in text format.
    Row(Vec<Option<String>>),
    /// Command tag text, e.g. `INSERT 0 2`.
    Tag(String),
    /// SQLSTATE and message.
    Error(String, String),
    Empty,
}

impl Raw {
    /// Open, authenticate as `scratchdb`.
    pub async fn connect(port: u16) -> Self {
        let mut raw = Self::open(port).await;
        let startup = raw
            .startup(
                &[("user", "scratchdb"), ("database", "scratchdb")],
                PASSWORD,
            )
            .await;
        assert!(startup.error.is_none(), "{startup:?}");
        raw
    }

    /// Run a simple query and collect everything up to ReadyForQuery.
    pub async fn simple_query(&mut self, sql: &str) -> Vec<Item> {
        self.send(|b| frontend::query(sql, b).must()).await;
        let mut items = Vec::new();
        while let Some(message) = self.next().await {
            match message {
                Message::RowDescription(body) => {
                    let mut columns = Vec::new();
                    let mut fields = body.fields();
                    while let Some(f) = fields.next().must() {
                        columns.push((f.name().to_string(), f.type_oid()));
                    }
                    items.push(Item::Columns(columns));
                }
                Message::DataRow(body) => {
                    let buf = body.buffer();
                    let mut values = Vec::new();
                    let mut ranges = body.ranges();
                    while let Some(range) = ranges.next().must() {
                        values.push(range.map(|r| String::from_utf8(buf[r].to_vec()).must()));
                    }
                    items.push(Item::Row(values));
                }
                Message::CommandComplete(body) => {
                    items.push(Item::Tag(body.tag().must().to_string()));
                }
                Message::ErrorResponse(body) => {
                    let (code, message) = error_fields(&body);
                    items.push(Item::Error(code, message));
                }
                Message::EmptyQueryResponse => items.push(Item::Empty),
                Message::ReadyForQuery(_) => return items,
                _ => {}
            }
        }
        panic!("connection closed during {sql}");
    }
}

fn error_fields(body: &postgres_protocol::message::backend::ErrorResponseBody) -> (String, String) {
    let mut code = String::new();
    let mut message = String::new();
    let mut fields = body.fields();
    while let Some(field) = fields.next().must() {
        match field.type_() {
            b'C' => code = String::from_utf8_lossy(field.value_bytes()).into_owned(),
            b'M' => message = String::from_utf8_lossy(field.value_bytes()).into_owned(),
            _ => {}
        }
    }
    (code, message)
}
