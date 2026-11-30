//! pg-wire spec: "Password authentication" and "Server parameters"; server
//! spec "Server password" (password not in settings, over the Postgres wire).
//! Generated and environment passwords are tested with the binary in
//! crates/scratchdb/tests/serve.rs.

mod common;

use common::{Must, PASSWORD, Raw, Server, connect_with, sqlstate};

// Scenario: Wrong password
#[tokio::test]
async fn wrong_password() {
    let server = Server::start().await;
    let mut config = server.config();
    config.password("wrong");
    let err = connect_with(config).await.err().must();
    let (code, message) = sqlstate(&err);
    assert_eq!(code, "28P01", "{err:?}");
    assert!(
        message.contains("password authentication failed"),
        "{message}"
    );
    assert!(message.contains("scratchdb"), "{message}");
}

// Scenario: Unknown user
#[tokio::test]
async fn unknown_user() {
    let server = Server::start().await;
    let mut config = server.config();
    config.user("postgres");
    let err = connect_with(config).await.err().must();
    let (code, message) = sqlstate(&err);
    assert_eq!(code, "28000", "{err}");
    assert!(message.contains("scratchdb"), "{message}");
}

// Scenario: Any database name
#[tokio::test]
async fn any_database_name() {
    let server = Server::start().await;
    let mut config = server.config();
    config.dbname("analytics");
    let client = connect_with(config).await.must();
    let row = client.query_one("SELECT 1 AS a", &[]).await.must();
    assert_eq!(row.get::<_, i64>(0), 1);
}

// server spec — Scenario: Password not in settings
#[tokio::test]
async fn password_not_in_settings() {
    let server = Server::start().await;
    let client = server.connect().await;
    for message in client.simple_query("SHOW ALL").await.must() {
        if let tokio_postgres::SimpleQueryMessage::Row(row) = message {
            for i in 0..row.len() {
                let value = row.get(i).unwrap_or_default();
                assert!(!value.contains("password"), "{value}");
                assert!(!value.contains(PASSWORD), "{value}");
            }
        }
    }
}

// Scenario: No TLS
#[tokio::test]
async fn no_tls() {
    let server = Server::start().await;
    // An SSLRequest is answered with 'N': the server offers no TLS, so
    // sslmode=require cannot be satisfied.
    let mut raw = Raw::open(server.port).await;
    raw.send(postgres_protocol::message::frontend::ssl_request)
        .await;
    assert_eq!(raw.read_byte().await, b'N');
    // After the refusal the same connection continues without TLS (prefer).
    let startup = raw
        .startup(
            &[("user", "scratchdb"), ("database", "scratchdb")],
            PASSWORD,
        )
        .await;
    assert!(startup.error.is_none(), "{startup:?}");

    let mut config = server.config();
    config.ssl_mode(tokio_postgres::config::SslMode::Prefer);
    assert!(connect_with(config).await.is_ok());
}

// Scenario: Reported parameters
#[tokio::test]
async fn reported_parameters() {
    let server = Server::start().await;
    let mut raw = Raw::open(server.port).await;
    let startup = raw
        .startup(
            &[("user", "scratchdb"), ("database", "scratchdb")],
            PASSWORD,
        )
        .await;
    assert!(startup.error.is_none(), "{startup:?}");
    let p = |name: &str| startup.parameters.get(name).cloned().unwrap_or_default();
    assert!(
        p("server_version").starts_with(&format!("16.0 (scratchdb {}", scratchdb_core::VERSION)),
        "{}",
        p("server_version")
    );
    assert_eq!(p("server_encoding"), "UTF8");
    assert_eq!(p("client_encoding"), "UTF8");
    assert_eq!(p("DateStyle"), "ISO, MDY");
    assert_eq!(p("integer_datetimes"), "on");
    assert_eq!(p("standard_conforming_strings"), "on");
    assert_eq!(p("TimeZone"), "UTC");
}

// Scenario: Unsupported client encoding
#[tokio::test]
async fn unsupported_client_encoding() {
    let server = Server::start().await;
    let mut raw = Raw::open(server.port).await;
    let startup = raw
        .startup(
            &[("user", "scratchdb"), ("client_encoding", "LATIN1")],
            PASSWORD,
        )
        .await;
    let (code, message) = startup.error.unwrap_or_default();
    assert_eq!(code, "22023");
    assert!(message.contains("UTF8"), "{message}");
    // The server closes the connection without authenticating.
    while let Some(message) = raw.next().await {
        assert!(
            !matches!(
                message,
                postgres_protocol::message::backend::Message::AuthenticationOk
            ),
            "authenticated despite the error"
        );
    }
}

// Scenario: Application name from startup
#[tokio::test]
async fn application_name_from_startup() {
    let server = Server::start().await;
    let mut config = server.config();
    config.application_name("report");
    let client = connect_with(config).await.must();
    let row = client.query_one("SHOW application_name", &[]).await.must();
    assert_eq!(row.get::<_, String>(1), "report");
}

// Scenario: Other startup parameters are ignored
#[tokio::test]
async fn other_startup_parameters_are_ignored() {
    let server = Server::start().await;
    let mut config = server.config();
    config.options("-c search_path=analytics");
    let client = connect_with(config).await.must();
    let row = client.query_one("SELECT 1 AS a", &[]).await.must();
    assert_eq!(row.get::<_, i64>(0), 1);

    let mut raw = Raw::open(server.port).await;
    let startup = raw
        .startup(
            &[("user", "scratchdb"), ("search_path", "analytics")],
            PASSWORD,
        )
        .await;
    assert!(startup.error.is_none(), "{startup:?}");
}

// Server parameters: startup extra_float_digits initializes the setting;
// an invalid value fails the connection with 22P02.
#[tokio::test]
async fn startup_extra_float_digits() {
    let server = Server::start().await;
    let mut raw = Raw::open(server.port).await;
    let startup = raw
        .startup(
            &[("user", "scratchdb"), ("extra_float_digits", "3")],
            PASSWORD,
        )
        .await;
    assert!(startup.error.is_none(), "{startup:?}");
    let items = raw.simple_query("SHOW extra_float_digits").await;
    assert!(
        items.contains(&common::Item::Row(vec![
            Some("extra_float_digits".into()),
            Some("3".into())
        ])),
        "{items:?}"
    );

    let mut raw = Raw::open(server.port).await;
    let startup = raw
        .startup(
            &[("user", "scratchdb"), ("extra_float_digits", "9")],
            PASSWORD,
        )
        .await;
    let (code, message) = startup.error.unwrap_or_default();
    assert_eq!(code, "22P02", "{message}");
    assert!(message.contains("extra_float_digits"), "{message}");
}
