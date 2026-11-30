//! flight-sql spec — Handshake and bearer tokens.

mod common;

use common::{Must, PASSWORD, Server, assert_status, column};
use tonic::Code;

// Scenario: Successful handshake
#[tokio::test]
async fn successful_handshake() {
    let server = Server::start().await;
    let mut client = server.client().await;
    let header = client.handshake("scratchdb", PASSWORD).await.must();
    assert!(header.starts_with("Bearer "), "{header}");
    let rows = client.query("SELECT 1 AS a").await.must();
    assert_eq!(column(&rows, 0), ["1"]);
}

// Scenario: Wrong password
#[tokio::test]
async fn wrong_password() {
    let server = Server::start().await;
    let mut client = server.client().await;
    assert_status(
        client.handshake("scratchdb", "wrong").await,
        Code::Unauthenticated,
        "password authentication failed",
    );
}

// Scenario: Unknown user
#[tokio::test]
async fn unknown_user() {
    let server = Server::start().await;
    let mut client = server.client().await;
    assert_status(
        client.handshake("postgres", PASSWORD).await,
        Code::Unauthenticated,
        "scratchdb",
    );
}

// Scenario: Call without a token
#[tokio::test]
async fn call_without_a_token() {
    let server = Server::start().await;
    let mut client = server.client().await;
    assert_status(client.query("SELECT 1").await, Code::Unauthenticated, "");
}

// Scenario: Unknown token
#[tokio::test]
async fn unknown_token() {
    let server = Server::start().await;
    let mut client = server.client().await;
    client.authorization = Some("Bearer not-a-token".into());
    assert_status(client.query("SELECT 1").await, Code::Unauthenticated, "");
}

// Scenario: Basic credentials on a statement call
#[tokio::test]
async fn basic_credentials_on_a_statement_call() {
    use base64::Engine;
    let server = Server::start().await;
    let mut client = server.client().await;
    let basic = base64::engine::general_purpose::STANDARD.encode(format!("scratchdb:{PASSWORD}"));
    client.authorization = Some(format!("Basic {basic}"));
    assert_status(client.query("SELECT 1").await, Code::Unauthenticated, "");
}
