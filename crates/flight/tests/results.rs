//! flight-sql spec — Streamed results, Arrow result types.

mod common;

use arrow_flight::sql::CommandStatementQuery;
use common::{Must, Server, column, first_ticket, rows};
use datafusion::arrow::array::{Array, AsArray};
use datafusion::arrow::datatypes::{DataType, Field, Int64Type};
use tonic::Code;

// Scenario: Large result
#[tokio::test]
async fn large_result() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let batches = client
        .query("SELECT value FROM generate_series(1, 1000000)")
        .await
        .must();
    assert_eq!(rows(&batches), 1_000_000);
    let sum: i64 = batches
        .iter()
        .map(|b| {
            b.column(0)
                .as_primitive::<Int64Type>()
                .iter()
                .flatten()
                .sum::<i64>()
        })
        .sum();
    assert_eq!(sum, 500_000_500_000);
    assert!(batches.len() > 1, "the result arrived in one batch");
}

// Scenario: Error after the first rows
#[tokio::test]
async fn error_after_the_first_rows() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let info = client
        .flight_info(CommandStatementQuery {
            query: "SELECT 1 / (value - 100000) AS x FROM generate_series(1, 200000)".into(),
            transaction_id: None,
        })
        .await
        .must();
    let (batches, error) = client.do_get(first_ticket(&info).must()).await.must();
    assert!(!batches.is_empty(), "no batch before the error");
    let error = error.must();
    assert_eq!(error.code(), Code::InvalidArgument);
    assert!(
        error.message().starts_with("Error [execution]:"),
        "{}",
        error.message()
    );
}

// Scenario: Scalar types
#[tokio::test]
async fn scalar_types() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let batches = client
        .query(
            "SELECT 1 AS i, CAST(2 AS INTEGER) AS n, 1.5 AS f, CAST(1.25 AS DECIMAL(5,2)) AS d, \
             'x' AS s, true AS t, DATE '2024-01-02' AS dt, CAST(NULL AS VARCHAR) AS z",
        )
        .await
        .must();
    let schema = batches[0].schema();
    let types: Vec<_> = schema
        .fields()
        .iter()
        .map(|f| f.data_type().clone())
        .collect();
    assert_eq!(
        types,
        [
            DataType::Int64,
            DataType::Int32,
            DataType::Float64,
            DataType::Decimal128(5, 2),
            DataType::Utf8,
            DataType::Boolean,
            DataType::Date32,
            DataType::Utf8,
        ]
    );
    let values: Vec<_> = (0..8).map(|c| column(&batches, c).remove(0)).collect();
    assert_eq!(
        values,
        ["1", "2", "1.5", "1.25", "x", "true", "2024-01-02", "NULL"]
    );
    assert!(batches[0].column(7).is_null(0));
}

// Scenario: Table column of type VARCHAR
#[tokio::test]
async fn table_column_of_type_varchar() {
    let server = Server::start().await;
    let mut client = server.login().await;
    client
        .update("CREATE TABLE p (id INTEGER, name VARCHAR)")
        .await
        .must();
    client
        .update("INSERT INTO p VALUES (1, 'alice'), (2, 'bob')")
        .await
        .must();
    let batches = client.query("SELECT name FROM p ORDER BY id").await.must();
    assert_eq!(batches[0].schema().field(0).data_type(), &DataType::Utf8);
    assert_eq!(column(&batches, 0), ["alice", "bob"]);
}

// Scenario: Lists
#[tokio::test]
async fn lists() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let batches = client
        .query("SELECT make_array('a', NULL) AS l")
        .await
        .must();
    let DataType::List(item) = batches[0].schema().field(0).data_type().clone() else {
        panic!("not a list");
    };
    assert_eq!(
        item.data_type(),
        Field::new("item", DataType::Utf8, true).data_type()
    );
    let list = batches[0].column(0).as_list::<i32>();
    let values = list.value(0);
    let strings = values.as_string::<i32>();
    assert_eq!(strings.len(), 2);
    assert_eq!(strings.value(0), "a");
    assert!(strings.is_null(1));
}
