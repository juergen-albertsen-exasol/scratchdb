//! pg-wire spec: "Extended query protocol" (tokio-postgres prepares every
//! statement with parse/describe/bind/execute and binary results).

mod common;

use common::{Must, Server, sqlstate};
use tokio_postgres::Client;
use tokio_postgres::types::Type;

async fn people(server: &Server) -> Client {
    let client = server.connect().await;
    client
        .batch_execute(
            "CREATE TABLE p (id INTEGER, name VARCHAR); \
             INSERT INTO p VALUES (1, 'alice'), (2, 'bob')",
        )
        .await
        .must();
    client
}

// Scenario: Query with a parameter
#[tokio::test]
async fn query_with_a_parameter() {
    let server = Server::start().await;
    let client = people(&server).await;
    let rows = client
        .query("SELECT name FROM p WHERE id = $1", &[&2i32])
        .await
        .must();
    let names: Vec<String> = rows.iter().map(|r| r.get(0)).collect();
    assert_eq!(names, vec!["bob"]);
}

// Scenario: Parameter types are reported
#[tokio::test]
async fn parameter_types_are_reported() {
    let server = Server::start().await;
    let client = people(&server).await;
    let stmt = client
        .prepare("SELECT name FROM p WHERE id = $1")
        .await
        .must();
    assert_eq!(stmt.params(), &[Type::INT4]);
    let columns: Vec<(&str, &Type)> = stmt
        .columns()
        .iter()
        .map(|c| (c.name(), c.type_()))
        .collect();
    assert_eq!(columns, vec![("name", &Type::VARCHAR)]);
}

// Scenario: Prepared statement reused
#[tokio::test]
async fn prepared_statement_reused() {
    let server = Server::start().await;
    let client = people(&server).await;
    let stmt = client
        .prepare("SELECT name FROM p WHERE id = $1")
        .await
        .must();
    for (id, name) in [(1i32, "alice"), (2, "bob")] {
        let row = client.query_one(&stmt, &[&id]).await.must();
        assert_eq!(row.get::<_, String>(0), name);
    }
}

// Scenario: NULL parameter
#[tokio::test]
async fn null_parameter() {
    let server = Server::start().await;
    let client = people(&server).await;
    let rows = client
        .query("SELECT name FROM p WHERE id = $1", &[&None::<i32>])
        .await
        .must();
    assert!(rows.is_empty());
}

// Scenario: Insert with parameters
#[tokio::test]
async fn insert_with_parameters() {
    let server = Server::start().await;
    let client = people(&server).await;
    let inserted = client
        .execute("INSERT INTO p VALUES ($1, $2)", &[&3i32, &"carol"])
        .await
        .must();
    assert_eq!(inserted, 1);
    // The count travels in the command tag; the statement describes no rows.
    let stmt = client.prepare("INSERT INTO p VALUES ($1, $2)").await.must();
    assert!(stmt.columns().is_empty());
    let row = client
        .query_one("SELECT name FROM p WHERE id = 3", &[])
        .await
        .must();
    assert_eq!(row.get::<_, String>(0), "carol");
}

// Scenario: Unconvertible parameter
#[tokio::test]
async fn unconvertible_parameter() {
    let server = Server::start().await;
    let client = people(&server).await;
    let stmt = client
        .prepare_typed("SELECT name FROM p WHERE id = $1", &[Type::TEXT])
        .await
        .must();
    let err = client.query(&stmt, &[&"abc"]).await.err().must();
    assert_eq!(sqlstate(&err).0, "22P02", "{err}");
    // A convertible text value works.
    let rows = client.query(&stmt, &[&"2"]).await.must();
    assert_eq!(rows.len(), 1);
}

// Scenario: Describe a SHOW statement
#[tokio::test]
async fn describe_a_show_statement() {
    let server = Server::start().await;
    let client = server.connect().await;
    let stmt = client.prepare("SHOW memory_limit").await.must();
    let columns: Vec<(&str, &Type)> = stmt
        .columns()
        .iter()
        .map(|c| (c.name(), c.type_()))
        .collect();
    assert_eq!(
        columns,
        vec![("name", &Type::VARCHAR), ("value", &Type::VARCHAR)]
    );
    let row = client.query_one(&stmt, &[]).await.must();
    assert_eq!(row.get::<_, String>(0), "memory_limit");
}

// Scenario: Several statements in one prepare
#[tokio::test]
async fn several_statements_in_one_prepare() {
    let server = Server::start().await;
    let client = server.connect().await;
    let err = client.prepare("SELECT 1; SELECT 2").await.err().must();
    assert_eq!(sqlstate(&err).0, "42601", "{err}");
    // Parameters in SET fail the same way.
    let err = client
        .prepare("SET datafusion.execution.batch_size = $1")
        .await
        .err()
        .must();
    assert_eq!(sqlstate(&err).0, "42601", "{err}");
}

// Statements without rows through the extended protocol.
#[tokio::test]
async fn statements_without_rows() {
    let server = Server::start().await;
    let client = server.connect().await;
    for sql in [
        "CREATE TABLE e (id INTEGER)",
        "BEGIN",
        "SET datafusion.execution.batch_size = 1024",
        "COMMIT",
        "DROP TABLE e",
    ] {
        assert_eq!(client.execute(sql, &[]).await.must(), 0, "{sql}");
    }
}
