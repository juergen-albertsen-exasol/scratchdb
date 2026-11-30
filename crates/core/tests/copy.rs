//! data-export scenarios that SQL cannot observe: exact CSV/JSON file contents
//! and the state of the file system after `COPY ... TO`.

use std::path::Path;

use datafusion::arrow::datatypes::DataType;
use scratchdb_core::{Database, ErrorCategory, QueryResult, Session};
use tempfile::TempDir;

fn dir() -> TempDir {
    TempDir::new().unwrap_or_else(|e| panic!("temp dir: {e}"))
}

async fn people() -> Session {
    let s = Database::new().session();
    run(
        &s,
        "CREATE TABLE people (id INTEGER NOT NULL, name VARCHAR, age INTEGER); \
         INSERT INTO people VALUES (1, 'alice', 34), (2, 'bob', NULL), (3, 'carol', 27)",
    )
    .await;
    s
}

async fn run(session: &Session, sql: &str) -> Vec<QueryResult> {
    session
        .execute(sql)
        .await
        .unwrap_or_else(|e| panic!("{sql}: {e}"))
}

/// Run a COPY with `D` replaced by `dir`; return the `count`.
async fn copy(session: &Session, dir: &Path, sql: &str) -> u64 {
    let sql = sql.replace("'D", &format!("'{}", dir.display()));
    let results = run(session, &sql).await;
    let r = &results[0];
    assert_eq!(r.schema.fields().len(), 1);
    assert_eq!(r.schema.field(0).name(), "count");
    assert_eq!(r.schema.field(0).data_type(), &DataType::UInt64);
    let col = r.batches[0].column(0);
    datafusion::arrow::util::display::array_value_to_string(col, 0)
        .unwrap_or_else(|e| panic!("{e}"))
        .parse()
        .unwrap_or_else(|e| panic!("{e}"))
}

async fn copy_err(session: &Session, dir: &Path, sql: &str) -> scratchdb_core::Error {
    let sql = sql.replace("'D", &format!("'{}", dir.display()));
    match session.execute(&sql).await {
        Ok(_) => panic!("{sql}: expected an error"),
        Err(e) => e,
    }
}

fn lines(path: &Path) -> Vec<String> {
    std::fs::read_to_string(path)
        .unwrap_or_else(|e| panic!("{}: {e}", path.display()))
        .lines()
        .map(str::to_string)
        .collect()
}

fn entries(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir)
        .unwrap_or_else(|e| panic!("{e}"))
        .map(|e| {
            e.unwrap_or_else(|e| panic!("{e}"))
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    names.sort();
    names
}

// File format — CSV by extension
#[tokio::test]
async fn csv_by_extension() {
    let (s, d) = (people().await, dir());
    let n = copy(
        &s,
        d.path(),
        "COPY (SELECT id, name FROM people ORDER BY id) TO 'D/p.csv'",
    )
    .await;
    assert_eq!(n, 3);
    assert_eq!(
        lines(&d.path().join("p.csv")),
        ["id,name", "1,alice", "2,bob", "3,carol"]
    );
}

// File format — CSV quoting and NULL
#[tokio::test]
async fn csv_quoting_and_null() {
    let (s, d) = (people().await, dir());
    copy(
        &s,
        d.path(),
        r#"COPY (SELECT * FROM (VALUES (1, 'a,"b'), (2, NULL)) AS t(n, s)) TO 'D/q.csv'"#,
    )
    .await;
    assert_eq!(
        lines(&d.path().join("q.csv")),
        ["n,s", r#"1,"a,""b""#, "2,"]
    );
}

// File format — JSON by extension, NULL leaves the key out
#[tokio::test]
async fn json_by_extension() {
    let (s, d) = (people().await, dir());
    let n = copy(
        &s,
        d.path(),
        "COPY (SELECT id, age FROM people ORDER BY id) TO 'D/p.json'",
    )
    .await;
    assert_eq!(n, 3);
    assert_eq!(
        lines(&d.path().join("p.json")),
        [
            r#"{"id":1,"age":34}"#,
            r#"{"id":2}"#,
            r#"{"id":3,"age":27}"#
        ]
    );
}

// File format — JSON lines extensions
#[tokio::test]
async fn json_lines_extensions() {
    let (s, d) = (people().await, dir());
    copy(&s, d.path(), "COPY (SELECT 1 AS a) TO 'D/a.jsonl'").await;
    copy(&s, d.path(), "COPY (SELECT 1 AS a) TO 'D/a.ndjson'").await;
    assert_eq!(lines(&d.path().join("a.jsonl")), [r#"{"a":1}"#]);
    assert_eq!(lines(&d.path().join("a.ndjson")), [r#"{"a":1}"#]);
}

// File format — FORMAT with an unrecognized extension
#[tokio::test]
async fn format_with_unrecognized_extension() {
    let (s, d) = (people().await, dir());
    copy(
        &s,
        d.path(),
        "COPY (SELECT 1 AS a) TO 'D/a.txt' (FORMAT csv)",
    )
    .await;
    assert_eq!(lines(&d.path().join("a.txt")), ["a", "1"]);
    // no stray temporary files next to the target
    assert_eq!(entries(d.path()), ["a.txt"]);
}

// File format — FORMAT as a quoted string, with WITH
#[tokio::test]
async fn format_as_string_with_with() {
    let (s, d) = (people().await, dir());
    copy(
        &s,
        d.path(),
        "COPY (SELECT 1 AS a) TO 'D/b.out' WITH (FORMAT 'JSON')",
    )
    .await;
    assert_eq!(lines(&d.path().join("b.out")), [r#"{"a":1}"#]);
}

// CSV options — no header, semicolon delimiter
#[tokio::test]
async fn csv_no_header_semicolon() {
    let (s, d) = (people().await, dir());
    copy(
        &s,
        d.path(),
        "COPY (SELECT id, name FROM people WHERE id = 1) TO 'D/e.csv' (HEADER false, DELIMITER ';')",
    )
    .await;
    assert_eq!(lines(&d.path().join("e.csv")), ["1;alice"]);
}

// CSV options — HEADER without a value
#[tokio::test]
async fn csv_header_without_value() {
    let (s, d) = (people().await, dir());
    copy(&s, d.path(), "COPY (SELECT 1 AS a) TO 'D/f.csv' (HEADER)").await;
    assert_eq!(lines(&d.path().join("f.csv")), ["a", "1"]);
}

// Copy a query or table to a file — unknown source table creates no file;
// format errors and DataFusion syntax create no file either
#[tokio::test]
async fn failed_statements_create_no_file() {
    let (s, d) = (people().await, dir());
    let e = copy_err(&s, d.path(), "COPY nosuch TO 'D/x.parquet'").await;
    assert_eq!(e.category, ErrorCategory::Binding);
    let e = copy_err(
        &s,
        d.path(),
        "COPY (SELECT 1 AS a) TO 'D/c.csv' (FORMAT parquet)",
    )
    .await;
    assert_eq!(e.category, ErrorCategory::Binding);
    let e = copy_err(
        &s,
        d.path(),
        "COPY (SELECT 1 AS a) TO 'D/l.csv' STORED AS CSV",
    )
    .await;
    assert_eq!(e.category, ErrorCategory::Syntax);
    assert!(entries(d.path()).is_empty(), "{:?}", entries(d.path()));
}

// Existing targets and OVERWRITE — target is a directory
#[tokio::test]
async fn target_is_a_directory() {
    let (s, d) = (people().await, dir());
    let target = d.path().join("sub");
    std::fs::create_dir(&target).unwrap_or_else(|e| panic!("{e}"));
    let e = copy_err(
        &s,
        d.path(),
        "COPY (SELECT 1 AS a) TO 'D/sub' (FORMAT parquet, OVERWRITE)",
    )
    .await;
    assert_eq!(e.category, ErrorCategory::Io);
    assert!(e.message.contains("directory"), "{e}");
    assert!(target.is_dir());
    assert!(entries(&target).is_empty());
}

// Targets are single files — directory target
#[tokio::test]
async fn directory_target() {
    let (s, d) = (people().await, dir());
    let e = copy_err(
        &s,
        d.path(),
        "COPY (SELECT 1 AS a) TO 'D/out/' (FORMAT parquet)",
    )
    .await;
    assert_eq!(e.category, ErrorCategory::Binding);
    assert!(e.message.contains("file"), "{e}");
    assert!(!d.path().join("out").exists());
}

// Targets are single files — missing parent directory
#[tokio::test]
async fn missing_parent_directory() {
    let (s, d) = (people().await, dir());
    let e = copy_err(&s, d.path(), "COPY (SELECT 1 AS a) TO 'D/sub/deep/q.csv'").await;
    assert_eq!(e.category, ErrorCategory::Io);
    assert!(e.message.contains("does not exist"), "{e}");
    assert!(!d.path().join("sub").exists());
}

// Atomic copy — failing query creates no file
#[tokio::test]
async fn failing_query_creates_no_file() {
    let (s, d) = (people().await, dir());
    let e = copy_err(
        &s,
        d.path(),
        "COPY (SELECT 1 / x FROM (VALUES (1), (0)) AS t(x)) TO 'D/r.parquet'",
    )
    .await;
    assert_eq!(e.category, ErrorCategory::Execution);
    assert!(entries(d.path()).is_empty(), "{:?}", entries(d.path()));
}

// Atomic copy — failing overwrite keeps the old file
#[tokio::test]
async fn failing_overwrite_keeps_old_file() {
    let (s, d) = (people().await, dir());
    copy(&s, d.path(), "COPY (SELECT 1 AS a) TO 'D/s.csv'").await;
    let e = copy_err(
        &s,
        d.path(),
        "COPY (SELECT 1 / x AS a FROM (VALUES (0)) AS t(x)) TO 'D/s.csv' (OVERWRITE)",
    )
    .await;
    assert_eq!(e.category, ErrorCategory::Execution);
    assert_eq!(lines(&d.path().join("s.csv")), ["a", "1"]);
    assert_eq!(entries(d.path()), ["s.csv"]);
}
