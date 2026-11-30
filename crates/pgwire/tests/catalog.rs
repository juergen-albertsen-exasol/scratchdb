//! pg-catalog spec over the Postgres wire protocol: "Columns in pg_attribute"
//! (catalog type matches the wire type), and a replay of the catalog queries
//! psql sends for `\dt` and `\d` (design D6), so `just check` catches
//! regressions without psql installed.

mod common;

use common::{Must, Server};
use tokio_postgres::types::Type;

// Scenario: Catalog type matches the wire type
#[tokio::test]
async fn catalog_type_matches_the_wire_type() {
    let server = Server::start().await;
    let client = server.connect().await;
    client
        .batch_execute("CREATE TABLE w (i INTEGER, v VARCHAR, d DECIMAL(10,2), ts TIMESTAMP)")
        .await
        .must();
    let stmt = client.prepare("SELECT i, v, d, ts FROM w").await.must();
    let wire: Vec<u32> = stmt.columns().iter().map(|c| c.type_().oid()).collect();
    assert_eq!(
        wire,
        vec![
            Type::INT4.oid(),
            Type::VARCHAR.oid(),
            Type::NUMERIC.oid(),
            Type::TIMESTAMP.oid()
        ]
    );
    let rows = client
        .simple_query(
            "SELECT a.atttypid FROM pg_catalog.pg_attribute a \
             JOIN pg_catalog.pg_class c ON c.oid = a.attrelid \
             WHERE c.relname = 'w' ORDER BY a.attnum",
        )
        .await
        .must();
    let catalog: Vec<u32> = rows
        .iter()
        .filter_map(|m| match m {
            tokio_postgres::SimpleQueryMessage::Row(row) => {
                Some(row.get(0).must().parse::<u32>().must())
            }
            _ => None,
        })
        .collect();
    assert_eq!(catalog, wire);
    assert_eq!(catalog, vec![23, 1043, 1700, 1114]);
}

/// The recorded psql queries, split at `-- next` lines.
fn psql_queries() -> Vec<String> {
    include_str!("data/psql_queries.sql")
        .split("\n-- next\n")
        .map(str::to_string)
        .collect()
}

// psql's \dt and \d queries run without error over the simple protocol.
#[tokio::test]
async fn psql_catalog_queries_succeed() {
    let server = Server::start().await;
    let client = server.connect().await;
    client
        .batch_execute("CREATE TABLE t (id INTEGER NOT NULL, name VARCHAR)")
        .await
        .must();
    let rows = client
        .simple_query("SELECT oid FROM pg_catalog.pg_class WHERE relname = 't'")
        .await
        .must();
    let oid = rows
        .iter()
        .find_map(|m| match m {
            tokio_postgres::SimpleQueryMessage::Row(row) => row.get(0).map(str::to_string),
            _ => None,
        })
        .must();
    let queries = psql_queries();
    assert!(queries.len() >= 2, "recorded queries missing");
    for query in queries {
        let query = query.replace("<oid>", &oid);
        if let Err(e) = client.simple_query(&query).await {
            panic!("psql query failed: {e}\n{query}");
        }
    }
}
