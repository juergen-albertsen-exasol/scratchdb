//! flight-sql spec — Prepared statements.

mod common;

use common::{Client, Must, Server, arc, assert_status, column, params, rows};
use datafusion::arrow::array::{Int64Array, StringArray};
use datafusion::arrow::datatypes::DataType;
use tonic::Code;

/// A session with `p (id INTEGER, name VARCHAR)` holding alice and bob.
async fn with_table(server: &Server) -> Client {
    let mut client = server.login().await;
    client
        .update("CREATE TABLE p (id INTEGER, name VARCHAR)")
        .await
        .must();
    client
        .update("INSERT INTO p VALUES (1, 'alice'), (2, 'bob')")
        .await
        .must();
    client
}

fn id(value: Option<i64>) -> datafusion::arrow::record_batch::RecordBatch {
    params(vec![("$1", arc(Int64Array::from(vec![value])))])
}

const BY_ID: &str = "SELECT name FROM p WHERE id = $1";

// Scenario: Query with a parameter
#[tokio::test]
async fn query_with_a_parameter() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare(BY_ID).await.must();
    client.bind(&prepared.handle, id(Some(2))).await.must();
    let batches = client.execute_prepared(&prepared.handle).await.must();
    assert_eq!(column(&batches, 0), ["bob"]);
}

// Scenario: Schemas are reported
#[tokio::test]
async fn schemas_are_reported() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare(BY_ID).await.must();
    let param = prepared.parameter_schema.fields();
    assert_eq!(param.len(), 1);
    assert_eq!(param[0].name(), "$1");
    assert_eq!(param[0].data_type(), &DataType::Int32);
    let result = prepared.dataset_schema.fields();
    assert_eq!(result.len(), 1);
    assert_eq!(result[0].name(), "name");
    assert_eq!(result[0].data_type(), &DataType::Utf8);
}

// Scenario: Prepared statement reused
#[tokio::test]
async fn prepared_statement_reused() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare(BY_ID).await.must();
    client.bind(&prepared.handle, id(Some(1))).await.must();
    let first = client.execute_prepared(&prepared.handle).await.must();
    client.bind(&prepared.handle, id(Some(2))).await.must();
    let second = client.execute_prepared(&prepared.handle).await.must();
    assert_eq!(column(&first, 0), ["alice"]);
    assert_eq!(column(&second, 0), ["bob"]);
}

// Scenario: NULL parameter
#[tokio::test]
async fn null_parameter() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare(BY_ID).await.must();
    client.bind(&prepared.handle, id(None)).await.must();
    let batches = client.execute_prepared(&prepared.handle).await.must();
    assert_eq!(rows(&batches), 0);
}

// Scenario: Update with several parameter rows
#[tokio::test]
async fn update_with_several_parameter_rows() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare("INSERT INTO p VALUES ($1, $2)").await.must();
    let batch = params(vec![
        ("$1", arc(Int64Array::from(vec![3, 4]))),
        ("$2", arc(StringArray::from(vec!["carol", "dave"]))),
    ]);
    let count = client
        .execute_prepared_update(&prepared.handle, Some(batch))
        .await
        .must();
    assert_eq!(count, 2);
    let batches = client.query("SELECT count(*) AS n FROM p").await.must();
    assert_eq!(column(&batches, 0), ["4"]);
}

// Scenario: Question-mark parameters
#[tokio::test]
async fn question_mark_parameters() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client
        .prepare("SELECT name FROM p WHERE id = ? AND name <> '?'")
        .await
        .must();
    let names: Vec<_> = prepared
        .parameter_schema
        .fields()
        .iter()
        .map(|f| f.name().clone())
        .collect();
    assert_eq!(names, ["$1"]);
    client.bind(&prepared.handle, id(Some(2))).await.must();
    let batches = client.execute_prepared(&prepared.handle).await.must();
    assert_eq!(column(&batches, 0), ["bob"]);
    assert_status(
        client.prepare("SELECT ? + $1").await,
        Code::InvalidArgument,
        "Error [syntax]:",
    );
}

// Scenario: Prepared statement without parameters
#[tokio::test]
async fn prepared_statement_without_parameters() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare("SELECT count(*) AS n FROM p").await.must();
    assert!(prepared.parameter_schema.fields().is_empty());
    let batches = client.execute_prepared(&prepared.handle).await.must();
    assert_eq!(column(&batches, 0), ["2"]);
    // An update without parameters runs once with an empty stream.
    let insert = client
        .prepare("INSERT INTO p VALUES (9, 'zed')")
        .await
        .must();
    let count = client
        .execute_prepared_update(&insert.handle, None)
        .await
        .must();
    assert_eq!(count, 1);
}

// Scenario: Unconvertible parameter
#[tokio::test]
async fn unconvertible_parameter() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare(BY_ID).await.must();
    let batch = params(vec![("$1", arc(StringArray::from(vec!["abc"])))]);
    client.bind(&prepared.handle, batch).await.must();
    let result = client.execute_prepared(&prepared.handle).await;
    assert_status(result, Code::InvalidArgument, "Error [type]:");
}

// Scenario: Wrong number of parameter columns
#[tokio::test]
async fn wrong_number_of_parameter_columns() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare(BY_ID).await.must();
    let batch = params(vec![
        ("$1", arc(Int64Array::from(vec![1]))),
        ("$2", arc(Int64Array::from(vec![2]))),
    ]);
    assert_status(
        client.bind(&prepared.handle, batch).await,
        Code::InvalidArgument,
        "parameter",
    );
}

// Scenario: Several parameter rows for a query
#[tokio::test]
async fn several_parameter_rows_for_a_query() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare(BY_ID).await.must();
    let batch = params(vec![("$1", arc(Int64Array::from(vec![1, 2])))]);
    assert_status(
        client.bind(&prepared.handle, batch).await,
        Code::InvalidArgument,
        "parameter",
    );
}

// Scenario: Missing parameter values
#[tokio::test]
async fn missing_parameter_values() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare(BY_ID).await.must();
    assert_status(
        client.execute_prepared(&prepared.handle).await,
        Code::InvalidArgument,
        "parameter",
    );
}

// Scenario: Parameter in SET
#[tokio::test]
async fn parameter_in_set() {
    let server = Server::start().await;
    let mut client = server.login().await;
    assert_status(
        client
            .prepare("SET datafusion.execution.batch_size = $1")
            .await,
        Code::InvalidArgument,
        "Error [syntax]:",
    );
}

// Scenario: Closed handle
#[tokio::test]
async fn closed_handle() {
    let server = Server::start().await;
    let mut client = with_table(&server).await;
    let prepared = client.prepare("SELECT 1 AS a").await.must();
    client.close_prepared(&prepared.handle).await.must();
    assert_status(
        client.execute_prepared(&prepared.handle).await,
        Code::NotFound,
        "",
    );
}

// Scenario: Handle of another session
#[tokio::test]
async fn handle_of_another_session() {
    let server = Server::start().await;
    let mut a = server.login().await;
    let mut b = server.login().await;
    let prepared = a.prepare("SELECT 1 AS a").await.must();
    assert_status(
        b.execute_prepared(&prepared.handle).await,
        Code::NotFound,
        "",
    );
}
