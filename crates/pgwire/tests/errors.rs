//! pg-wire spec: "Errors with SQLSTATE".

mod common;

use common::{Must, Server, sqlstate};

// Scenario: Error categories as SQLSTATE
#[tokio::test]
async fn error_categories_as_sqlstate() {
    let server = Server::start().await;
    let client = server.connect().await;
    let cases = [
        ("SELEC 1", "42601", ""),
        ("SELECT foo", "42704", "foo"),
        ("SELECT CAST('abc' AS INTEGER)", "22P02", "abc"),
        ("SELECT x / 0 FROM (VALUES (1)) AS t(x)", "22000", ""),
        (
            "SELECT * FROM 'testdata/does_not_exist.parquet'",
            "58030",
            "does_not_exist.parquet",
        ),
    ];
    for (sql, code, fragment) in cases {
        // Both protocols report the same SQLSTATE.
        let simple = client.simple_query(sql).await.err().must();
        let extended = client.query(sql, &[]).await.err().must();
        for err in [simple, extended] {
            let (got, message) = sqlstate(&err);
            assert_eq!(got, code, "{sql}: {message}");
            assert!(message.contains(fragment), "{sql}: {message}");
            assert!(!message.starts_with("Error ["), "{message}");
        }
    }
    let row = client.query_one("SELECT 1 AS a", &[]).await.must();
    assert_eq!(row.get::<_, i64>(0), 1);
}

// Scenario: Constraint and resources errors
#[tokio::test]
async fn constraint_and_resources_errors() {
    let server = Server::start().await;
    let client = server.connect().await;
    client
        .batch_execute("CREATE TABLE nn (id INTEGER NOT NULL)")
        .await
        .must();
    let err = client
        .simple_query("INSERT INTO nn VALUES (NULL)")
        .await
        .err()
        .must();
    let (code, message) = sqlstate(&err);
    assert_eq!(code, "23000");
    assert!(message.contains("id"), "{message}");

    client
        .batch_execute("SET GLOBAL memory_limit = '8MiB'")
        .await
        .must();
    let err = client
        .simple_query("SELECT array_length(array_agg(value)) FROM generate_series(1, 5000000)")
        .await
        .err()
        .must();
    let (code, message) = sqlstate(&err);
    assert_eq!(code, "53200");
    assert!(message.contains("memory limit"), "{message}");
}
