//! flight-sql spec — Bulk ingest.

mod common;

use std::sync::Arc;

use arrow_flight::sql::{CommandStatementIngest, TableDefinitionOptions, TableExistsOption};
use common::{Client, Must, Server, arc, assert_status, column, ingest_command, rows};
use datafusion::arrow::array::Array;
use datafusion::arrow::array::{
    ArrayRef, BooleanArray, Date32Array, Decimal128Array, Float64Array, Int32Array, Int64Array,
    ListBuilder, StringArray, StringBuilder, StructArray, TimestampMicrosecondArray,
};
use datafusion::arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use datafusion::arrow::record_batch::RecordBatch;
use tonic::{Code, Status};

#[track_caller]
fn assert_prefix<T: std::fmt::Debug>(
    result: Result<T, Status>,
    code: Code,
    prefix: &str,
    fragment: &str,
) {
    match result {
        Ok(v) => panic!("expected an error, got {v:?}"),
        Err(s) => {
            assert_eq!(s.code(), code, "{}", s.message());
            assert!(s.message().starts_with(prefix), "{}", s.message());
            assert!(s.message().contains(fragment), "{}", s.message());
        }
    }
}

/// A batch whose fields are all nullable (`try_from_iter` would make fields
/// without nulls non-nullable, i.e. NOT NULL columns).
fn batch(columns: Vec<(&str, ArrayRef)>) -> RecordBatch {
    RecordBatch::try_from_iter_with_nullable(columns.into_iter().map(|(n, a)| (n, a, true))).must()
}

fn ints(name: &str, values: Vec<i32>) -> RecordBatch {
    batch(vec![(name, arc(Int32Array::from(values)))])
}

fn bigints(name: &str, values: Vec<i64>) -> RecordBatch {
    batch(vec![(name, arc(Int64Array::from(values)))])
}

async fn load(
    client: &mut Client,
    cmd: CommandStatementIngest,
    batches: Vec<RecordBatch>,
) -> Result<i64, Status> {
    let schema: SchemaRef = batches.first().must().schema();
    client.ingest(cmd, schema, batches).await
}

async fn values(client: &mut Client, sql: &str) -> Vec<String> {
    column(&client.query(sql).await.must(), 0)
}

async fn session() -> (Server, Client) {
    let server = Server::start().await;
    let client = server.login().await;
    (server, client)
}

/// `DESCRIBE` as `(name, type, nullable)` rows.
async fn describe(client: &mut Client, table: &str) -> Vec<(String, String, String)> {
    let batches = client.query(&format!("DESCRIBE {table}")).await.must();
    let names = column(&batches, 0);
    let types = column(&batches, 1);
    let nulls = column(&batches, 2);
    (0..names.len())
        .map(|i| (names[i].clone(), types[i].clone(), nulls[i].clone()))
        .collect()
}

fn described(rows: &[(&str, &str, &str)]) -> Vec<(String, String, String)> {
    rows.iter()
        .map(|(a, b, c)| (a.to_string(), b.to_string(), c.to_string()))
        .collect()
}

// Scenario: Create a table from an Arrow schema
#[tokio::test]
async fn create_a_table_from_an_arrow_schema() {
    let (_server, mut client) = session().await;
    let mut tags = ListBuilder::new(StringBuilder::new());
    tags.values().append_value("a");
    tags.append(true);
    tags.append(false);
    let tags = tags.finish();
    let schema = Arc::new(Schema::new(vec![
        Field::new("id", DataType::Int32, false),
        Field::new("name", DataType::Utf8, true),
        Field::new("score", DataType::Float64, true),
        Field::new("born", DataType::Date32, true),
        Field::new(
            "seen",
            DataType::Timestamp(datafusion::arrow::datatypes::TimeUnit::Microsecond, None),
            true,
        ),
        Field::new("price", DataType::Decimal128(5, 2), true),
        Field::new("ok", DataType::Boolean, true),
        Field::new("tags", tags.data_type().clone(), true),
    ]));
    let b = RecordBatch::try_new(
        Arc::clone(&schema),
        vec![
            arc(Int32Array::from(vec![1, 2])),
            arc(StringArray::from(vec![Some("alice"), None])),
            arc(Float64Array::from(vec![Some(1.5), None])),
            arc(Date32Array::from(vec![Some(19724), None])),
            arc(TimestampMicrosecondArray::from(vec![
                Some(1_704_164_645_000_000),
                None,
            ])),
            arc(Decimal128Array::from(vec![Some(125), None])
                .with_precision_and_scale(5, 2)
                .must()),
            arc(BooleanArray::from(vec![Some(true), None])),
            arc(tags),
        ],
    )
    .must();
    let count = client
        .ingest(ingest_command("people", "create"), schema, vec![b])
        .await
        .must();
    assert_eq!(count, 2);
    assert_eq!(
        describe(&mut client, "people").await,
        described(&[
            ("id", "INTEGER", "NO"),
            ("name", "VARCHAR", "YES"),
            ("score", "DOUBLE", "YES"),
            ("born", "DATE", "YES"),
            ("seen", "TIMESTAMP", "YES"),
            ("price", "DECIMAL(5,2)", "YES"),
            ("ok", "BOOLEAN", "YES"),
            ("tags", "VARCHAR[]", "YES"),
        ])
    );
    let batches = client
        .query("SELECT id, name, seen FROM people ORDER BY id")
        .await
        .must();
    assert_eq!(column(&batches, 0), ["1", "2"]);
    assert_eq!(column(&batches, 1), ["alice", "NULL"]);
    assert_eq!(column(&batches, 2), ["2024-01-02T03:04:05", "NULL"]);
}

// Scenario: Create fails when the table exists
#[tokio::test]
async fn create_fails_when_the_table_exists() {
    let (_server, mut client) = session().await;
    client.update("CREATE TABLE t (id INTEGER)").await.must();
    client.update("INSERT INTO t VALUES (1)").await.must();
    assert_prefix(
        load(
            &mut client,
            ingest_command("t", "create"),
            vec![ints("id", vec![2])],
        )
        .await,
        Code::InvalidArgument,
        "Error [binding]:",
        "already exists",
    );
    assert_eq!(values(&mut client, "SELECT count(*) FROM t").await, ["1"]);
}

async fn table_a(client: &mut Client) {
    client
        .update("CREATE TABLE a (id INTEGER NOT NULL, name VARCHAR, n INTEGER DEFAULT 7)")
        .await
        .must();
}

// Scenario: Append by name
#[tokio::test]
async fn append_by_name() {
    let (_server, mut client) = session().await;
    table_a(&mut client).await;
    let b = batch(vec![
        ("name", arc(StringArray::from(vec!["x", "y"]))),
        ("id", arc(Int64Array::from(vec![1, 2]))),
    ]);
    let count = load(&mut client, ingest_command("a", "append"), vec![b])
        .await
        .must();
    assert_eq!(count, 2);
    let batches = client
        .query("SELECT id, name, n FROM a ORDER BY id")
        .await
        .must();
    assert_eq!(column(&batches, 0), ["1", "2"]);
    assert_eq!(column(&batches, 1), ["x", "y"]);
    assert_eq!(column(&batches, 2), ["7", "7"]);
}

// Scenario: Append fails when the table is missing
#[tokio::test]
async fn append_fails_when_the_table_is_missing() {
    let (_server, mut client) = session().await;
    assert_prefix(
        load(
            &mut client,
            ingest_command("missing", "append"),
            vec![ints("id", vec![1])],
        )
        .await,
        Code::InvalidArgument,
        "Error [binding]:",
        "does not exist",
    );
    assert!(client.query("SELECT * FROM missing").await.is_err());
}

// Scenario: Unknown column on append
#[tokio::test]
async fn unknown_column_on_append() {
    let (_server, mut client) = session().await;
    table_a(&mut client).await;
    let b = batch(vec![
        ("id", arc(Int32Array::from(vec![1]))),
        ("extra", arc(StringArray::from(vec!["e"]))),
    ]);
    assert_prefix(
        load(&mut client, ingest_command("a", "append"), vec![b]).await,
        Code::InvalidArgument,
        "Error [binding]:",
        "extra",
    );
}

// Scenario: Failed cast on append
#[tokio::test]
async fn failed_cast_on_append() {
    let (_server, mut client) = session().await;
    table_a(&mut client).await;
    let b = batch(vec![("id", arc(StringArray::from(vec!["abc"])))]);
    assert_prefix(
        load(&mut client, ingest_command("a", "append"), vec![b]).await,
        Code::InvalidArgument,
        "Error [type]:",
        "",
    );
}

// Scenario: Constraint violation leaves the table unchanged
#[tokio::test]
async fn constraint_violation_leaves_the_table_unchanged() {
    let (_server, mut client) = session().await;
    client
        .update("CREATE TABLE k1 (id INTEGER PRIMARY KEY)")
        .await
        .must();
    client.update("INSERT INTO k1 VALUES (1)").await.must();
    assert_prefix(
        load(
            &mut client,
            ingest_command("k1", "append"),
            vec![ints("id", vec![2, 3]), ints("id", vec![3])],
        )
        .await,
        Code::FailedPrecondition,
        "Error [constraint]:",
        "",
    );
    assert_eq!(values(&mut client, "SELECT count(*) FROM k1").await, ["1"]);
}

// Scenario: NULL into a NOT NULL column
#[tokio::test]
async fn null_into_a_not_null_column() {
    let (_server, mut client) = session().await;
    table_a(&mut client).await;
    let b = batch(vec![("name", arc(StringArray::from(vec!["z"])))]);
    assert_status(
        load(&mut client, ingest_command("a", "append"), vec![b]).await,
        Code::FailedPrecondition,
        "id",
    );
}

// Scenario: Replace a table
#[tokio::test]
async fn replace_a_table() {
    let (_server, mut client) = session().await;
    client
        .update("CREATE TABLE r (id INTEGER PRIMARY KEY, x INTEGER DEFAULT 5)")
        .await
        .must();
    client
        .update("INSERT INTO r (id) VALUES (1), (2)")
        .await
        .must();
    let b = batch(vec![("y", arc(StringArray::from(vec!["p", "p"])))]);
    let count = load(&mut client, ingest_command("r", "replace"), vec![b])
        .await
        .must();
    assert_eq!(count, 2);
    assert_eq!(
        describe(&mut client, "r").await,
        described(&[("y", "VARCHAR", "YES")])
    );
    assert_eq!(values(&mut client, "SELECT y FROM r").await, ["p", "p"]);
}

// Scenario: Replace creates a missing table
#[tokio::test]
async fn replace_creates_a_missing_table() {
    let (_server, mut client) = session().await;
    let count = load(
        &mut client,
        ingest_command("fresh", "replace"),
        vec![bigints("id", vec![1])],
    )
    .await
    .must();
    assert_eq!(count, 1);
    assert_eq!(values(&mut client, "SELECT id FROM fresh").await, ["1"]);
}

// Scenario: Failed replace keeps the old table
#[tokio::test]
async fn failed_replace_keeps_the_old_table() {
    let (_server, mut client) = session().await;
    client.update("CREATE TABLE big (id INTEGER)").await.must();
    client.update("INSERT INTO big VALUES (1)").await.must();
    client
        .update("SET GLOBAL memory_limit = '8MiB'")
        .await
        .must();
    let v: Vec<i64> = (0..2_000_000).collect();
    assert_prefix(
        load(
            &mut client,
            ingest_command("big", "replace"),
            vec![bigints("v", v)],
        )
        .await,
        Code::ResourceExhausted,
        "Error [resources]:",
        "",
    );
    assert_eq!(values(&mut client, "SELECT id FROM big").await, ["1"]);
}

// Scenario: Create or append
#[tokio::test]
async fn create_or_append() {
    let (_server, mut client) = session().await;
    for v in [1, 2] {
        let count = load(
            &mut client,
            ingest_command("ca", "create_append"),
            vec![bigints("id", vec![v])],
        )
        .await
        .must();
        assert_eq!(count, 1);
    }
    assert_eq!(
        values(&mut client, "SELECT id FROM ca ORDER BY id").await,
        ["1", "2"]
    );
}

// Scenario: Empty stream
#[tokio::test]
async fn empty_stream() {
    let (_server, mut client) = session().await;
    let schema = Arc::new(Schema::new(vec![Field::new("id", DataType::Int32, true)]));
    let count = client
        .ingest(ingest_command("empty", "create"), schema, vec![])
        .await
        .must();
    assert_eq!(count, 0);
    assert_eq!(
        values(&mut client, "SELECT count(*) FROM empty").await,
        ["0"]
    );
    assert_eq!(
        describe(&mut client, "empty").await,
        described(&[("id", "INTEGER", "YES")])
    );
}

// Scenario: Large ingest
#[tokio::test]
async fn large_ingest() {
    let (_server, mut client) = session().await;
    let v: Vec<i64> = (1..=1_000_000).collect();
    let count = load(
        &mut client,
        ingest_command("large", "create"),
        vec![bigints("v", v)],
    )
    .await
    .must();
    assert_eq!(count, 1_000_000);
    assert_eq!(
        values(&mut client, "SELECT sum(v) FROM large").await,
        ["500000500000"]
    );
}

// Scenario: Ingest into another schema
#[tokio::test]
async fn ingest_into_another_schema() {
    let (_server, mut client) = session().await;
    client.update("CREATE SCHEMA sales").await.must();
    let mut cmd = ingest_command("daily", "create");
    cmd.schema = Some("sales".into());
    let count = load(&mut client, cmd, vec![ints("id", vec![1])])
        .await
        .must();
    assert_eq!(count, 1);
    assert_eq!(
        values(&mut client, "SELECT id FROM sales.daily").await,
        ["1"]
    );
    let mut cmd = ingest_command("daily", "create");
    cmd.schema = Some("nope".into());
    assert_prefix(
        load(&mut client, cmd, vec![ints("id", vec![1])]).await,
        Code::InvalidArgument,
        "Error [binding]:",
        "nope",
    );
}

// Scenario: Unsupported Arrow type
#[tokio::test]
async fn unsupported_arrow_type() {
    let (_server, mut client) = session().await;
    let inner: ArrayRef = arc(Int32Array::from(vec![1]));
    let s = StructArray::from(vec![(
        Arc::new(Field::new("a", DataType::Int32, true)),
        inner,
    )]);
    let b = batch(vec![("id", arc(Int32Array::from(vec![1]))), ("s", arc(s))]);
    assert_prefix(
        load(&mut client, ingest_command("bad", "create"), vec![b]).await,
        Code::InvalidArgument,
        "Error [type]:",
        "'s'",
    );
    assert!(client.query("SELECT * FROM bad").await.is_err());
}

// Scenario: Ingest into a system schema
#[tokio::test]
async fn ingest_into_a_system_schema() {
    let (_server, mut client) = session().await;
    let mut cmd = ingest_command("x", "create");
    cmd.schema = Some("pg_catalog".into());
    assert_prefix(
        load(&mut client, cmd, vec![ints("id", vec![1])]).await,
        Code::InvalidArgument,
        "Error [binding]:",
        "pg_catalog",
    );
}

// Scenario: Other catalog
#[tokio::test]
async fn other_catalog() {
    let (_server, mut client) = session().await;
    let mut cmd = ingest_command("x", "create");
    cmd.catalog = Some("other".into());
    assert_status(
        load(&mut client, cmd, vec![ints("id", vec![1])]).await,
        Code::InvalidArgument,
        "scratchdb",
    );
}

// Scenario: Temporary table
#[tokio::test]
async fn temporary_table() {
    let (_server, mut client) = session().await;
    let mut cmd = ingest_command("tmp", "create");
    cmd.temporary = true;
    assert_status(
        load(&mut client, cmd, vec![ints("id", vec![1])]).await,
        Code::Unimplemented,
        "temporary tables are not supported",
    );
    assert!(client.query("SELECT * FROM tmp").await.is_err());
}

// Scenario: Unspecified table definition options
#[tokio::test]
async fn unspecified_table_definition_options() {
    let (_server, mut client) = session().await;
    let mut cmd = ingest_command("u", "create");
    cmd.table_definition_options = Some(TableDefinitionOptions {
        if_exists: TableExistsOption::Unspecified as i32,
        ..cmd.table_definition_options.must()
    });
    assert_status(
        load(&mut client, cmd, vec![ints("id", vec![1])]).await,
        Code::InvalidArgument,
        "",
    );
    let mut cmd = ingest_command("u", "create");
    cmd.table_definition_options = None;
    assert_status(
        load(&mut client, cmd, vec![ints("id", vec![1])]).await,
        Code::InvalidArgument,
        "",
    );
    assert_eq!(rows(&client.query("SELECT 1").await.must()), 1);
}
