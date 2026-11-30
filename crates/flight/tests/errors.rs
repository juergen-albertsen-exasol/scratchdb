//! flight-sql spec — Errors as gRPC status, Server information, Unsupported
//! commands.

mod common;

use arrow_flight::sql::{
    ActionBeginTransactionRequest, CommandGetSqlInfo, CommandStatementSubstraitPlan,
    ProstMessageExt, SqlInfo, SqlSupportedTransaction, SubstraitPlan,
};
use common::{Client, Must, Server, assert_status, column};
use datafusion::arrow::array::{Array, AsArray, UnionArray};
use datafusion::arrow::datatypes::UInt32Type;
use prost::Message;
use tonic::{Code, Status};

#[track_caller]
fn assert_prefix<T: std::fmt::Debug>(result: Result<T, Status>, code: Code, prefix: &str) {
    match result {
        Ok(v) => panic!("expected an error, got {v:?}"),
        Err(s) => {
            assert_eq!(s.code(), code, "{}", s.message());
            assert!(s.message().starts_with(prefix), "{}", s.message());
        }
    }
}

// Scenario: Error categories as status codes
#[tokio::test]
async fn error_categories_as_status_codes() {
    std::env::set_current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."))
        .unwrap_or_else(|e| panic!("{e}"));
    let server = Server::start().await;
    let mut client = server.login().await;
    assert_prefix(
        client.query("SELEC 1").await,
        Code::InvalidArgument,
        "Error [syntax]:",
    );
    let foo = client.query("SELECT foo").await;
    assert_status(foo, Code::InvalidArgument, "foo");
    assert_prefix(
        client.query("SELECT foo").await,
        Code::InvalidArgument,
        "Error [binding]:",
    );
    assert_prefix(
        client.query("SELECT CAST('abc' AS INTEGER)").await,
        Code::InvalidArgument,
        "Error [type]:",
    );
    assert_prefix(
        client
            .query("SELECT * FROM 'testdata/does_not_exist.parquet'")
            .await,
        Code::InvalidArgument,
        "Error [io]:",
    );
    let batches = client.query("SELECT 1 AS a").await.must();
    assert_eq!(column(&batches, 0), ["1"]);
}

// Scenario: Constraint and resources errors
#[tokio::test]
async fn constraint_and_resources_errors() {
    let server = Server::start().await;
    let mut client = server.login().await;
    client
        .update("CREATE TABLE nn (id INTEGER NOT NULL)")
        .await
        .must();
    let insert = client.update("INSERT INTO nn VALUES (NULL)").await;
    assert_status(insert, Code::FailedPrecondition, "id");
    client
        .update("SET GLOBAL memory_limit = '8MiB'")
        .await
        .must();
    let query = client
        .query("SELECT array_length(array_agg(value)) FROM generate_series(1, 5000000)")
        .await;
    assert_status(query, Code::ResourceExhausted, "memory limit");
}

/// `GetSqlInfo` as (info id, value as text) pairs.
async fn sql_info(client: &mut Client, ids: Vec<u32>) -> Vec<(u32, String)> {
    let info = client
        .flight_info(CommandGetSqlInfo { info: ids })
        .await
        .must();
    let batches = client.fetch(&info).await.must();
    let mut out = Vec::new();
    for batch in batches {
        let names = batch.column(0).as_primitive::<UInt32Type>();
        let values = batch.column(1).as_any().downcast_ref::<UnionArray>().must();
        for i in 0..batch.num_rows() {
            let value = values.value(i);
            let text = datafusion::arrow::util::display::array_value_to_string(&value, 0).must();
            out.push((names.value(i), text));
        }
    }
    out.sort();
    out
}

// Scenario: Server name and transactions
#[tokio::test]
async fn server_name_and_transactions() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let name = SqlInfo::FlightSqlServerName as u32;
    let transaction = SqlInfo::FlightSqlServerTransaction as u32;
    let info = sql_info(&mut client, vec![name, transaction]).await;
    assert_eq!(
        info,
        [
            (name, "scratchdb".to_string()),
            (
                transaction,
                (SqlSupportedTransaction::None as i32).to_string()
            ),
        ]
    );
}

// Scenario: All information
#[tokio::test]
async fn all_information() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let info = sql_info(&mut client, vec![]).await;
    assert_eq!(info.len(), 7, "{info:?}");
    let version = info
        .iter()
        .find(|(id, _)| *id == SqlInfo::FlightSqlServerVersion as u32)
        .must();
    assert_eq!(version.1, scratchdb_core::VERSION);
}

// Scenario: Substrait plan
#[tokio::test]
async fn substrait_plan() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let plan = CommandStatementSubstraitPlan {
        plan: Some(SubstraitPlan {
            plan: vec![0u8].into(),
            version: "0.1".into(),
        }),
        transaction_id: None,
    };
    assert_status(
        client.flight_info(plan).await,
        Code::Unimplemented,
        "Substrait",
    );
    let batches = client.query("SELECT 1 AS a").await.must();
    assert_eq!(column(&batches, 0), ["1"]);
}

// Scenario: Transactions
#[tokio::test]
async fn transactions() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let body = ActionBeginTransactionRequest {}.as_any().encode_to_vec();
    assert_status(
        client.action("BeginTransaction", body).await,
        Code::Unimplemented,
        "BeginTransaction",
    );
    // A plain Flight action this server does not know is unsupported, too.
    assert_status(
        client.action("CancelFlightInfo", vec![]).await,
        Code::Unimplemented,
        "CancelFlightInfo",
    );
}
