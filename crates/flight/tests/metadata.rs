//! flight-sql spec — Catalog metadata, Type information, Keys.

mod common;

use arrow_flight::IpcMessage;
use arrow_flight::sql::{
    CommandGetCatalogs, CommandGetCrossReference, CommandGetDbSchemas, CommandGetExportedKeys,
    CommandGetImportedKeys, CommandGetPrimaryKeys, CommandGetTableTypes, CommandGetTables,
    CommandGetXdbcTypeInfo,
};
use common::{Client, Must, Server, column, rows};
use datafusion::arrow::array::{Array, AsArray};
use datafusion::arrow::datatypes::{DataType, Schema};
use datafusion::arrow::record_batch::RecordBatch;

/// The fixture of "Catalog metadata".
async fn fixture() -> (Server, Client) {
    let server = Server::start().await;
    let mut client = server.login().await;
    for sql in [
        "CREATE SCHEMA sales",
        "CREATE TABLE sales.orders (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL, amount DECIMAL(10,2))",
        "CREATE TABLE t (a BIGINT)",
        "CREATE VIEW v AS SELECT 1 AS one",
    ] {
        client.update(sql).await.must();
    }
    (server, client)
}

fn schemas(catalog: Option<&str>, pattern: Option<&str>) -> CommandGetDbSchemas {
    CommandGetDbSchemas {
        catalog: catalog.map(str::to_string),
        db_schema_filter_pattern: pattern.map(str::to_string),
    }
}

fn tables(schema: Option<&str>, table: Option<&str>, types: &[&str]) -> CommandGetTables {
    CommandGetTables {
        catalog: None,
        db_schema_filter_pattern: schema.map(str::to_string),
        table_name_filter_pattern: table.map(str::to_string),
        table_types: types.iter().map(|t| t.to_string()).collect(),
        include_schema: false,
    }
}

/// Rows as text, one `Vec` per row over the first `n` columns.
fn table(batches: &[RecordBatch], n: usize) -> Vec<Vec<String>> {
    let columns: Vec<Vec<String>> = (0..n).map(|c| column(batches, c)).collect();
    (0..rows(batches))
        .map(|r| columns.iter().map(|c| c[r].clone()).collect())
        .collect()
}

fn row(values: &[&str]) -> Vec<String> {
    values.iter().map(|v| v.to_string()).collect()
}

// Scenario: Catalogs
#[tokio::test]
async fn catalogs() {
    let (_server, mut client) = fixture().await;
    let batches = client.metadata(CommandGetCatalogs {}).await.must();
    assert_eq!(column(&batches, 0), ["scratchdb"]);
}

// Scenario: Schemas
#[tokio::test]
async fn schemas_are_listed() {
    let (_server, mut client) = fixture().await;
    let batches = client.metadata(schemas(None, None)).await.must();
    assert_eq!(
        table(&batches, 2),
        [
            row(&["scratchdb", "information_schema"]),
            row(&["scratchdb", "pg_catalog"]),
            row(&["scratchdb", "public"]),
            row(&["scratchdb", "sales"]),
        ]
    );
}

// Scenario: Schema pattern
#[tokio::test]
async fn schema_pattern() {
    let (_server, mut client) = fixture().await;
    let batches = client.metadata(schemas(None, Some("p%"))).await.must();
    assert_eq!(column(&batches, 1), ["pg_catalog", "public"]);
    let batches = client.metadata(schemas(None, Some("SALES"))).await.must();
    assert_eq!(rows(&batches), 0);
    let batches = client.metadata(schemas(Some("other"), None)).await.must();
    assert_eq!(rows(&batches), 0);
    let batches = client
        .metadata(schemas(Some(""), Some("sales")))
        .await
        .must();
    assert_eq!(column(&batches, 1), ["sales"]);
}

// Scenario: User tables and views
#[tokio::test]
async fn user_tables_and_views() {
    let (_server, mut client) = fixture().await;
    let batches = client
        .metadata(tables(None, None, &["TABLE", "VIEW"]))
        .await
        .must();
    assert_eq!(
        table(&batches, 4),
        [
            row(&["scratchdb", "public", "t", "TABLE"]),
            row(&["scratchdb", "public", "v", "VIEW"]),
            row(&["scratchdb", "sales", "orders", "TABLE"]),
        ]
    );
}

// Scenario: System tables
#[tokio::test]
async fn system_tables() {
    let (_server, mut client) = fixture().await;
    let batches = client
        .metadata(tables(Some("information_schema"), Some("col%"), &[]))
        .await
        .must();
    assert_eq!(
        table(&batches, 4),
        [row(&[
            "scratchdb",
            "information_schema",
            "columns",
            "SYSTEM TABLE"
        ])]
    );
    let batches = client
        .metadata(tables(Some("pg_catalog"), Some("pg\\_class"), &[]))
        .await
        .must();
    assert_eq!(
        table(&batches, 4),
        [row(&[
            "scratchdb",
            "pg_catalog",
            "pg_class",
            "SYSTEM TABLE"
        ])]
    );
}

// Scenario: Table name pattern
#[tokio::test]
async fn table_name_pattern() {
    let (_server, mut client) = fixture().await;
    let batches = client
        .metadata(tables(None, Some("_"), &["TABLE", "VIEW"]))
        .await
        .must();
    assert_eq!(column(&batches, 2), ["t", "v"]);
}

// Scenario: Table schemas
#[tokio::test]
async fn table_schemas() {
    let (_server, mut client) = fixture().await;
    let mut cmd = tables(Some("sales"), Some("orders"), &[]);
    cmd.include_schema = true;
    let batches = client.metadata(cmd).await.must();
    assert_eq!(rows(&batches), 1);
    let bytes = batches[0].column(4).as_binary::<i32>().value(0).to_vec();
    let schema = Schema::try_from(IpcMessage(bytes.into())).must();
    let fields: Vec<_> = schema
        .fields()
        .iter()
        .map(|f| (f.name().as_str(), f.data_type().clone(), f.is_nullable()))
        .collect();
    assert_eq!(
        fields,
        [
            ("id", DataType::Int32, false),
            ("note", DataType::Utf8, false),
            ("amount", DataType::Decimal128(10, 2), true),
        ]
    );
}

// Scenario: Unknown table
#[tokio::test]
async fn unknown_table() {
    let (_server, mut client) = fixture().await;
    let batches = client
        .metadata(tables(None, Some("nope"), &[]))
        .await
        .must();
    assert_eq!(rows(&batches), 0);
}

// Scenario: Metadata follows DDL
#[tokio::test]
async fn metadata_follows_ddl() {
    let (server, mut a) = fixture().await;
    let mut b = server.login().await;
    let before = a.metadata(tables(None, Some("t2"), &[])).await.must();
    assert_eq!(rows(&before), 0);
    b.update("CREATE TABLE t2 (x INTEGER)").await.must();
    let after = a.metadata(tables(None, Some("t2"), &[])).await.must();
    assert_eq!(
        table(&after, 4),
        [row(&["scratchdb", "public", "t2", "TABLE"])]
    );
}

// Scenario: Table types
#[tokio::test]
async fn table_types() {
    let (_server, mut client) = fixture().await;
    let batches = client.metadata(CommandGetTableTypes {}).await.must();
    assert_eq!(column(&batches, 0), ["SYSTEM TABLE", "TABLE", "VIEW"]);
}

fn xdbc(data_type: Option<i32>) -> CommandGetXdbcTypeInfo {
    CommandGetXdbcTypeInfo { data_type }
}

fn named_column<'a>(batch: &'a RecordBatch, name: &str) -> &'a dyn Array {
    batch.column_by_name(name).must().as_ref()
}

// Scenario: All types
#[tokio::test]
async fn all_types() {
    let (_server, mut client) = fixture().await;
    let batches = client.metadata(xdbc(None)).await.must();
    assert_eq!(
        column(&batches, 0),
        [
            "BOOLEAN",
            "TINYINT",
            "BIGINT",
            "BYTEA",
            "DECIMAL",
            "INTEGER",
            "SMALLINT",
            "REAL",
            "DOUBLE",
            "INTERVAL",
            "VARCHAR",
            "DATE",
            "TIME",
            "TIMESTAMP",
            "TIMESTAMP WITH TIME ZONE",
        ]
    );
    assert_eq!(
        column(&batches, 1),
        [
            "-7", "-6", "-5", "-3", "3", "4", "5", "7", "8", "10", "12", "91", "92", "93", "93"
        ]
    );
    let batch = &batches[0];
    let i32s = |name: &str| {
        named_column(batch, name)
            .as_primitive::<datafusion::arrow::datatypes::Int32Type>()
            .clone()
    };
    let decimal = 4;
    let varchar = 10;
    assert_eq!(i32s("column_size").value(decimal), 38);
    assert_eq!(i32s("minimum_scale").value(decimal), 0);
    assert_eq!(i32s("maximum_scale").value(decimal), 38);
    assert!(i32s("column_size").is_null(varchar));
    assert!(
        named_column(batch, "case_sensitive")
            .as_boolean()
            .value(varchar)
    );
    let nullable = i32s("nullable");
    assert!((0..batch.num_rows()).all(|r| nullable.value(r) == 1));
    let auto = named_column(batch, "auto_increment").as_boolean();
    assert!((0..batch.num_rows()).all(|r| !auto.value(r)));
}

// Scenario: One type code
#[tokio::test]
async fn one_type_code() {
    let (_server, mut client) = fixture().await;
    let batches = client.metadata(xdbc(Some(93))).await.must();
    assert_eq!(
        column(&batches, 0),
        ["TIMESTAMP", "TIMESTAMP WITH TIME ZONE"]
    );
    let batches = client.metadata(xdbc(Some(1))).await.must();
    assert_eq!(rows(&batches), 0);
}

fn primary_keys(schema: Option<&str>, table: &str) -> CommandGetPrimaryKeys {
    CommandGetPrimaryKeys {
        catalog: None,
        db_schema: schema.map(str::to_string),
        table: table.to_string(),
    }
}

// Scenario: Single-column primary key
#[tokio::test]
async fn single_column_primary_key() {
    let (_server, mut client) = fixture().await;
    let batches = client
        .metadata(primary_keys(Some("sales"), "orders"))
        .await
        .must();
    assert_eq!(
        table(&batches, 6),
        [row(&["scratchdb", "sales", "orders", "id", "NULL", "1"])]
    );
}

// Scenario: Composite primary key without a schema
#[tokio::test]
async fn composite_primary_key_without_a_schema() {
    let (_server, mut client) = fixture().await;
    client
        .update("CREATE TABLE k (b INTEGER, a INTEGER, PRIMARY KEY (a, b))")
        .await
        .must();
    let batches = client.metadata(primary_keys(None, "k")).await.must();
    assert_eq!(
        table(&batches, 6),
        [
            row(&["scratchdb", "public", "k", "a", "NULL", "1"]),
            row(&["scratchdb", "public", "k", "b", "NULL", "2"]),
        ]
    );
}

// Scenario: No primary key
#[tokio::test]
async fn no_primary_key() {
    let (_server, mut client) = fixture().await;
    for name in ["t", "nope"] {
        let batches = client.metadata(primary_keys(None, name)).await.must();
        assert_eq!(rows(&batches), 0, "{name}");
    }
}

// Scenario: Foreign keys
#[tokio::test]
async fn foreign_keys() {
    let (_server, mut client) = fixture().await;
    let exported = client
        .metadata(CommandGetExportedKeys {
            catalog: None,
            db_schema: None,
            table: "orders".into(),
        })
        .await
        .must();
    let imported = client
        .metadata(CommandGetImportedKeys {
            catalog: None,
            db_schema: None,
            table: "orders".into(),
        })
        .await
        .must();
    let cross = client
        .metadata(CommandGetCrossReference {
            pk_catalog: None,
            pk_db_schema: None,
            pk_table: "orders".into(),
            fk_catalog: None,
            fk_db_schema: None,
            fk_table: "t".into(),
        })
        .await
        .must();
    for batches in [exported, imported, cross] {
        assert_eq!(rows(&batches), 0);
    }
}
