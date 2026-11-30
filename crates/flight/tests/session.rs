//! flight-sql spec — Token is a session.

mod common;

use common::{Must, Server, assert_status, column};
use prost::Message;
use tonic::Code;

// Scenario: Settings persist across calls of one token
#[tokio::test]
async fn settings_persist_across_calls_of_one_token() {
    let server = Server::start().await;
    let mut client = server.login().await;
    client
        .update("SET datafusion.execution.batch_size = 1024")
        .await
        .must();
    let rows = client
        .query("SHOW datafusion.execution.batch_size")
        .await
        .must();
    assert_eq!(column(&rows, 0), ["datafusion.execution.batch_size"]);
    assert_eq!(column(&rows, 1), ["1024"]);
}

// Scenario: Settings are per token
#[tokio::test]
async fn settings_are_per_token() {
    let server = Server::start().await;
    let mut a = server.login().await;
    let mut b = server.login().await;
    assert_ne!(a.authorization, b.authorization);
    a.update("SET datafusion.execution.batch_size = 1024")
        .await
        .must();
    let rows = b.query("SHOW datafusion.execution.batch_size").await.must();
    assert_eq!(column(&rows, 1), ["8192"]);
}

// Scenario: Tables are shared
#[tokio::test]
async fn tables_are_shared() {
    let server = Server::start().await;
    let mut a = server.login().await;
    let mut b = server.login().await;
    a.update("CREATE TABLE t (id INTEGER)").await.must();
    a.update("INSERT INTO t VALUES (1), (2)").await.must();
    let rows = b.query("SELECT count(*) AS n FROM t").await.must();
    assert_eq!(column(&rows, 0), ["2"]);
}

// Scenario: Global settings reach open sessions
#[tokio::test]
async fn global_settings_reach_open_sessions() {
    let server = Server::start().await;
    let mut a = server.login().await;
    let mut b = server.login().await;
    a.update("SET GLOBAL memory_limit = '2GiB'").await.must();
    let rows = b.query("SHOW memory_limit").await.must();
    assert_eq!(column(&rows, 0), ["memory_limit"]);
    assert_eq!(column(&rows, 1), ["2.0 GiB"]);
}

/// `CloseSessionResult` as declared in Flight.proto.
#[derive(Clone, PartialEq, Message)]
struct CloseSessionResult {
    #[prost(int32, tag = "1")]
    status: i32,
}

// Scenario: Close the session
#[tokio::test]
async fn close_the_session() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let bodies = client.action("CloseSession", vec![]).await.must();
    let result = CloseSessionResult::decode(&*bodies[0]).must();
    assert_eq!(result.status, 1, "CLOSED");
    assert_status(client.query("SELECT 1").await, Code::Unauthenticated, "");
}
