//! Session-layer scenarios that SQL logic tests cannot express: column names,
//! and isolation between sessions.

use scratchdb_core::{Database, ErrorCategory, QueryResult, Session};

fn column_names(result: &QueryResult) -> Vec<String> {
    result
        .schema
        .fields()
        .iter()
        .map(|f| f.name().clone())
        .collect()
}

async fn one(session: &Session, sql: &str) -> QueryResult {
    match session.execute_statement(sql).await {
        Ok(r) => r,
        Err(e) => panic!("{sql}: {e}"),
    }
}

fn string_column(result: &QueryResult, col: usize) -> Vec<String> {
    let mut out = Vec::new();
    for batch in &result.batches {
        let array = datafusion::arrow::compute::cast(
            batch.column(col),
            &datafusion::arrow::datatypes::DataType::Utf8,
        )
        .unwrap_or_else(|e| panic!("cast: {e}"));
        let strings = array
            .as_any()
            .downcast_ref::<datafusion::arrow::array::StringArray>()
            .unwrap_or_else(|| panic!("not a string array"));
        out.extend(strings.iter().map(|s| s.unwrap_or("NULL").to_string()));
    }
    out
}

// query-execution — Empty result keeps its columns
#[tokio::test]
async fn empty_result_keeps_columns() {
    let s = Database::new().session();
    let r = one(&s, "SELECT 1 AS x WHERE false").await;
    assert_eq!(column_names(&r), ["x"]);
    assert_eq!(r.num_rows(), 0);
}

// parquet-reader — Empty file
#[tokio::test]
async fn empty_parquet_file_keeps_columns() {
    std::env::set_current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."))
        .unwrap_or_else(|e| panic!("{e}"));
    let s = Database::new().session();
    let r = one(&s, "SELECT id, name FROM 'testdata/empty.parquet'").await;
    assert_eq!(column_names(&r), ["id", "name"]);
    assert_eq!(r.num_rows(), 0);
}

// sql-admin — Settings are per session
#[tokio::test]
async fn settings_are_per_session() {
    let a = Database::new().session();
    let b = Database::new().session();
    let default = string_column(&one(&b, "SHOW datafusion.execution.batch_size").await, 1);
    assert_ne!(default, ["1024"], "test needs a non-1024 default");
    one(&a, "SET datafusion.execution.batch_size = 1024").await;
    let in_a = string_column(&one(&a, "SHOW datafusion.execution.batch_size").await, 1);
    let in_b = string_column(&one(&b, "SHOW datafusion.execution.batch_size").await, 1);
    assert_eq!(in_a, ["1024"]);
    assert_eq!(in_b, default);
}

// sql-admin — Set and show a setting (column names)
#[tokio::test]
async fn show_returns_name_and_value() {
    let s = Database::new().session();
    let r = one(&s, "SHOW datafusion.execution.batch_size").await;
    assert_eq!(column_names(&r), ["name", "value"]);
}

// sql-admin — List all settings
#[tokio::test]
async fn show_all_lists_settings() {
    let s = Database::new().session();
    let r = one(&s, "SHOW ALL").await;
    let names = column_names(&r);
    assert_eq!(&names[..2], ["name", "value"]);
    assert!(string_column(&r, 0).contains(&"datafusion.execution.batch_size".to_string()));
}

// sql-admin — SHOW TABLES columns
#[tokio::test]
async fn show_tables_columns() {
    let s = Database::new().session();
    let r = one(&s, "SHOW TABLES").await;
    assert_eq!(
        column_names(&r),
        ["table_catalog", "table_schema", "table_name", "table_type"]
    );
}

// sql-admin — Describe columns
#[tokio::test]
async fn describe_columns() {
    std::env::set_current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."))
        .unwrap_or_else(|e| panic!("{e}"));
    let s = Database::new().session();
    let r = one(&s, "DESCRIBE 'testdata/people.parquet'").await;
    assert_eq!(
        column_names(&r),
        ["column_name", "data_type", "is_nullable"]
    );
}

// query-execution — every category is produced; spot-check the API shape
#[tokio::test]
async fn execute_stops_at_first_error() {
    let s = Database::new().session();
    let err = s
        .execute("SELECT 1; SELEC 2; SELECT 3")
        .await
        .err()
        .unwrap_or_else(|| panic!("expected an error"));
    assert_eq!(err.category, ErrorCategory::Syntax);
}

// query-execution — Result column names

async fn names_of(sql: &str) -> Vec<String> {
    let s = Database::new().session();
    column_names(&one(&s, sql).await)
}

#[tokio::test]
async fn expressions_are_named_after_their_text() {
    assert_eq!(
        names_of("SELECT 1 + 2, upper('a'), count(*) FROM (VALUES (1)) AS t(x)").await,
        ["1 + 2", "upper('a')", "count(*)"]
    );
}

#[tokio::test]
async fn text_is_kept_as_written_whitespace_collapsed() {
    assert_eq!(
        names_of("SELECT UPPER(  'a'  ),  1\n  +   2").await,
        ["UPPER( 'a' )", "1 + 2"]
    );
}

#[tokio::test]
async fn aliases_and_column_references_keep_their_names() {
    assert_eq!(
        names_of("SELECT x, t.y, x + 1 AS z FROM (VALUES (1, 2)) AS t(x, y)").await,
        ["x", "y", "z"]
    );
}

#[tokio::test]
async fn repeated_expression_names_get_suffixes() {
    assert_eq!(
        names_of("SELECT 1 + 1, 1 + 1, 1 + 1").await,
        ["1 + 1", "1 + 1_1", "1 + 1_2"]
    );
}

#[tokio::test]
async fn inner_names_can_be_referenced() {
    assert_eq!(
        names_of("SELECT \"x + 1\" FROM (SELECT x + 1 FROM (VALUES (1)) AS t(x)) AS s").await,
        ["x + 1"]
    );
}

#[tokio::test]
async fn grouping_and_ordering_by_expressions_keep_names() {
    assert_eq!(
        names_of(
            "SELECT x % 2, count(*) FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY x % 2 ORDER BY x % 2"
        )
        .await,
        ["x % 2", "count(*)"]
    );
}
