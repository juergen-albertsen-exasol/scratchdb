//! pg-wire spec: "Connection is a session", "Simple query protocol",
//! "Command tags", and the transaction status of "Server parameters".

mod common;

use common::{Item, Must, Raw, Server};
use tokio_postgres::SimpleQueryMessage;

fn rows(messages: &[SimpleQueryMessage]) -> Vec<Vec<Option<String>>> {
    messages
        .iter()
        .filter_map(|m| match m {
            SimpleQueryMessage::Row(row) => Some(
                (0..row.len())
                    .map(|i| row.get(i).map(str::to_string))
                    .collect(),
            ),
            _ => None,
        })
        .collect()
}

fn some(values: &[&str]) -> Vec<Option<String>> {
    values.iter().map(|v| Some((*v).to_string())).collect()
}

// Scenario: Tables are shared
#[tokio::test]
async fn tables_are_shared() {
    let server = Server::start().await;
    let a = server.connect().await;
    let b = server.connect().await;
    a.batch_execute("CREATE TABLE t (id INTEGER); INSERT INTO t VALUES (1), (2)")
        .await
        .must();
    let n = b.simple_query("SELECT count(*) AS n FROM t").await.must();
    assert_eq!(rows(&n), vec![some(&["2"])]);
}

// Scenario: Settings are per connection
#[tokio::test]
async fn settings_are_per_connection() {
    let server = Server::start().await;
    let a = server.connect().await;
    let b = server.connect().await;
    a.batch_execute("SET datafusion.execution.batch_size = 1024")
        .await
        .must();
    let shown = |m: Vec<SimpleQueryMessage>| rows(&m)[0][1].clone();
    let in_a = a
        .simple_query("SHOW datafusion.execution.batch_size")
        .await
        .must();
    let in_b = b
        .simple_query("SHOW datafusion.execution.batch_size")
        .await
        .must();
    assert_eq!(shown(in_a).as_deref(), Some("1024"));
    assert_eq!(shown(in_b).as_deref(), Some("8192"));
}

// Scenario: Global settings reach open connections
#[tokio::test]
async fn global_settings_reach_open_connections() {
    let server = Server::start().await;
    let a = server.connect().await;
    let b = server.connect().await;
    a.batch_execute("SET GLOBAL memory_limit = '2GiB'")
        .await
        .must();
    let shown = b.simple_query("SHOW memory_limit").await.must();
    assert_eq!(rows(&shown), vec![some(&["memory_limit", "2.0 GiB"])]);
}

// Scenario: Several statements
#[tokio::test]
async fn several_statements() {
    let server = Server::start().await;
    let mut raw = Raw::connect(server.port).await;
    let items = raw.simple_query("SELECT 1 AS a; SELECT 'x' AS b").await;
    assert_eq!(
        items,
        vec![
            Item::Columns(vec![("a".into(), 20)]),
            Item::Row(some(&["1"])),
            Item::Tag("SELECT 1".into()),
            Item::Columns(vec![("b".into(), 1043)]),
            Item::Row(some(&["x"])),
            Item::Tag("SELECT 1".into()),
        ]
    );
}

// Scenario: Error stops the message
#[tokio::test]
async fn error_stops_the_message() {
    let server = Server::start().await;
    let mut raw = Raw::connect(server.port).await;
    let items = raw
        .simple_query("CREATE TABLE s (id INTEGER); SELECT nope FROM s; INSERT INTO s VALUES (1)")
        .await;
    assert_eq!(items.len(), 2, "{items:?}");
    assert_eq!(items[0], Item::Tag("CREATE TABLE".into()));
    match &items[1] {
        Item::Error(code, message) => {
            assert_eq!(code, "42704");
            assert!(message.contains("nope"), "{message}");
        }
        other => panic!("expected an error, got {other:?}"),
    }
    let after = raw.simple_query("SELECT count(*) AS n FROM s").await;
    assert!(after.contains(&Item::Row(some(&["0"]))), "{after:?}");
}

// Scenario: Empty query
#[tokio::test]
async fn empty_query() {
    let server = Server::start().await;
    let mut raw = Raw::connect(server.port).await;
    assert_eq!(raw.simple_query("  -- nothing").await, vec![Item::Empty]);
    assert_eq!(raw.simple_query(";").await, vec![Item::Empty]);
}

// Scenario: Empty result
#[tokio::test]
async fn empty_result() {
    let server = Server::start().await;
    let mut raw = Raw::connect(server.port).await;
    let items = raw.simple_query("SELECT 1 AS a WHERE false").await;
    assert_eq!(
        items,
        vec![
            Item::Columns(vec![("a".into(), 20)]),
            Item::Tag("SELECT 0".into()),
        ]
    );
}

// Scenario: Tags for common statements
#[tokio::test]
async fn tags_for_common_statements() {
    let server = Server::start().await;
    let mut raw = Raw::connect(server.port).await;
    let cases = [
        ("CREATE TABLE c (id INTEGER)", "CREATE TABLE"),
        ("INSERT INTO c VALUES (1), (2)", "INSERT 0 2"),
        ("SELECT * FROM c", "SELECT 2"),
        ("CREATE TABLE c2 AS SELECT * FROM c", "SELECT 2"),
        ("SET datafusion.execution.batch_size = 1024", "SET"),
        ("DROP TABLE c2", "DROP TABLE"),
        ("CREATE VIEW v AS SELECT 1 AS x", "CREATE VIEW"),
        ("DROP VIEW v", "DROP VIEW"),
        ("CREATE SCHEMA s", "CREATE SCHEMA"),
        ("DROP SCHEMA s", "DROP SCHEMA"),
        ("BEGIN", "BEGIN"),
        ("COMMIT", "COMMIT"),
        ("ROLLBACK", "ROLLBACK"),
        ("SHOW pg_port", "SELECT 1"),
    ];
    for (sql, tag) in cases {
        let items = raw.simple_query(sql).await;
        assert_eq!(
            items.last(),
            Some(&Item::Tag(tag.into())),
            "{sql}: {items:?}"
        );
    }
    // INSERT and CREATE TABLE AS send no rows.
    let insert = raw.simple_query("INSERT INTO c VALUES (3)").await;
    assert_eq!(insert, vec![Item::Tag("INSERT 0 1".into())]);
}

// Server parameters: the transaction status is always idle.
#[tokio::test]
async fn transaction_status_is_always_idle() {
    let server = Server::start().await;
    let mut raw = Raw::connect(server.port).await;
    for sql in [
        "BEGIN",
        "SELECT 1",
        "SELECT nope",
        "COMMIT",
        "START TRANSACTION",
        "ROLLBACK",
    ] {
        assert_eq!(raw.simple_query_status(sql).await, b'I', "{sql}");
    }
}

// Port of the running server (sql-admin "Bootstrap settings").
#[tokio::test]
async fn show_pg_port_over_the_wire() {
    let server = Server::start().await;
    let client = server.connect().await;
    let shown = client.simple_query("SHOW pg_port").await.must();
    assert_eq!(
        rows(&shown),
        vec![some(&["pg_port", &server.port.to_string()])]
    );
}
