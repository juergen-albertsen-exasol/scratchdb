//! cli-shell scenarios, run against the built `scratchdb` binary.

use assert_cmd::Command;
use predicates::prelude::*;

const REPO_ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");
const VERSION: &str = env!("CARGO_PKG_VERSION");

fn scratchdb() -> Command {
    let mut cmd = Command::cargo_bin("scratchdb").unwrap_or_else(|e| panic!("{e}"));
    cmd.current_dir(REPO_ROOT);
    cmd
}

fn stdout_of(args: &[&str]) -> String {
    let out = scratchdb()
        .args(args)
        .output()
        .unwrap_or_else(|e| panic!("{e}"));
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).into_owned()
}

// Single binary — Version
#[test]
fn version() {
    scratchdb()
        .arg("--version")
        .assert()
        .success()
        .stdout(format!("scratchdb {VERSION}\n"));
}

// Single binary — Unknown option
#[test]
fn unknown_option() {
    scratchdb()
        .arg("--no-such-flag")
        .assert()
        .code(2)
        .stderr(predicate::str::contains("Usage"));
}

// Non-interactive execution — Single statement with -c
#[test]
fn single_statement() {
    scratchdb()
        .args(["-c", "SELECT 1 AS a", "--format", "csv"])
        .assert()
        .success()
        .stdout("a\n1\n");
}

// Non-interactive execution — Several statements
#[test]
fn several_statements() {
    scratchdb()
        .args(["-c", "SELECT 1 AS a; SELECT 2 AS b", "--format", "csv"])
        .assert()
        .success()
        .stdout("a\n1\nb\n2\n");
}

// Non-interactive execution — SQL from stdin
#[test]
fn sql_from_stdin() {
    scratchdb()
        .args(["--format", "csv"])
        .write_stdin("SELECT 1 AS a;\n")
        .assert()
        .success()
        .stdout("a\n1\n");
}

// Non-interactive execution — Error stops execution
#[test]
fn error_stops_execution() {
    scratchdb()
        .args([
            "-c",
            "SELECT 1 AS a; SELEC 2; SELECT 3 AS c",
            "--format",
            "csv",
        ])
        .assert()
        .code(1)
        .stdout("a\n1\n")
        .stderr(predicate::str::contains("Error [syntax]:"));
}

// Output formats — Table output
#[test]
fn table_output() {
    let out = stdout_of(&["-c", "SELECT 1 AS a, NULL AS b"]);
    let lines: Vec<&str> = out.lines().collect();
    assert!(
        lines
            .iter()
            .any(|l| l.contains("| a ") && l.contains("| b ")),
        "{out}"
    );
    assert!(
        lines
            .iter()
            .any(|l| l.contains("| 1 ") && l.contains("NULL")),
        "{out}"
    );
    assert!(out.starts_with('+'), "bordered table expected:\n{out}");
}

// Output formats — CSV output with NULL and quoting
#[test]
fn csv_null_and_quoting() {
    scratchdb()
        .args([
            "-c",
            "SELECT 'x,y' AS s, CAST(NULL AS INTEGER) AS n",
            "--format",
            "csv",
        ])
        .assert()
        .success()
        .stdout("s,n\n\"x,y\",\n");
}

// Output formats — JSON output
#[test]
fn json_output() {
    let out = stdout_of(&[
        "-c",
        "SELECT id, age FROM 'testdata/people.parquet' ORDER BY id",
        "--format",
        "json",
    ]);
    let actual: serde_json::Value =
        serde_json::from_str(&out).unwrap_or_else(|e| panic!("{e}: {out}"));
    let expected = serde_json::json!([
        {"id": 1, "age": 34},
        {"id": 2, "age": null},
        {"id": 3, "age": 27}
    ]);
    assert_eq!(actual, expected);
}

// Output formats — JSON output of empty result
#[test]
fn json_empty_result() {
    let out = stdout_of(&["-c", "SELECT 1 AS x WHERE false", "--format", "json"]);
    let actual: serde_json::Value =
        serde_json::from_str(&out).unwrap_or_else(|e| panic!("{e}: {out}"));
    assert_eq!(actual, serde_json::json!([]));
}

// Error output — Binding error message
#[test]
fn binding_error_message() {
    scratchdb()
        .args(["-c", "SELECT foo"])
        .assert()
        .code(1)
        .stderr(predicate::str::contains("Error [binding]:").and(predicate::str::contains("foo")));
}

// Shared session layer — Same result through library and CLI
#[test]
fn same_result_as_session_api() {
    let runtime = tokio::runtime::Runtime::new().unwrap_or_else(|e| panic!("{e}"));
    let session = scratchdb_core::Database::new().session();
    let results = runtime
        .block_on(session.execute("SELECT 1 + 2 AS three"))
        .unwrap_or_else(|e| panic!("{e}"));
    let result = &results[0];
    assert_eq!(result.schema.field(0).name(), "three");
    let value =
        datafusion::arrow::util::display::array_value_to_string(result.batches[0].column(0), 0)
            .unwrap_or_else(|e| panic!("{e}"));
    let cli = stdout_of(&["-c", "SELECT 1 + 2 AS three", "--format", "csv"]);
    assert_eq!(cli, format!("three\n{value}\n"));
}

// Version through SQL — matches --version
#[test]
fn sql_version_matches_cli_version() {
    let out = stdout_of(&["-c", "SELECT version() AS v", "--format", "csv"]);
    let value = out.lines().nth(1).unwrap_or_default();
    assert!(
        value.starts_with(&format!("scratchdb {VERSION} ")),
        "{value}"
    );
    assert!(value.contains("DataFusion"), "{value}");
}
