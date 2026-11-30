//! Session-layer scenarios that SQL logic tests cannot express: column names,
//! and isolation between sessions.

use datafusion::arrow::datatypes::DataType;
use datafusion::common::ScalarValue;
use scratchdb_core::types::sql_type_name;
use scratchdb_core::{Database, ErrorCategory, QueryResult, Session, StatementKind};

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

// sql-admin — Bootstrap settings: Listed in SHOW ALL; ports of a database
// created with listener ports.
#[tokio::test]
async fn bootstrap_ports() {
    let session = Database::new().session();
    let all = one(&session, "SHOW ALL").await;
    let names = string_column(&all, 0);
    let values = string_column(&all, 1);
    for setting in ["pg_port", "flight_port"] {
        let pos = names.iter().position(|n| n == setting);
        assert_eq!(pos.map(|i| values[i].as_str()), Some("NULL"), "{setting}");
    }

    let db = Database::with_bootstrap(scratchdb_core::Bootstrap {
        pg_port: Some(5433),
        flight_port: Some(50051),
    });
    let shown = one(&db.session(), "SHOW pg_port").await;
    assert_eq!(string_column(&shown, 1), vec!["5433"]);
    let shown = one(&db.session(), "SHOW flight_port").await;
    assert_eq!(string_column(&shown, 1), vec!["50051"]);
}

/// Column names and SQL type names (VARCHAR may be Utf8 or Utf8View).
fn field_list(schema: &datafusion::arrow::datatypes::SchemaRef) -> Vec<(String, String)> {
    schema
        .fields()
        .iter()
        .map(|f| (f.name().clone(), sql_type_name(f.data_type())))
        .collect()
}

fn sql_types(types: &[Option<DataType>]) -> Vec<Option<String>> {
    types
        .iter()
        .map(|t| t.as_ref().map(sql_type_name))
        .collect()
}

// pg-wire — Extended query protocol (session-layer part, design D2):
// parameter types and result columns before execution, for every kind.
#[tokio::test]
async fn prepare_reports_types_and_schema() {
    let session = Database::new().session();
    one(&session, "CREATE TABLE p (id INTEGER, name VARCHAR)").await;
    one(&session, "INSERT INTO p VALUES (1, 'alice'), (2, 'bob')").await;

    let q = session
        .prepare("SELECT name FROM p WHERE id = $1")
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(sql_types(q.parameter_types()), vec![Some("INTEGER".into())]);
    assert_eq!(
        field_list(&q.result_schema()),
        vec![("name".into(), "VARCHAR".into())]
    );
    assert_eq!(q.kind(), &StatementKind::Query);

    let ins = session
        .prepare("INSERT INTO p VALUES ($1, $2)")
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(
        sql_types(ins.parameter_types()),
        vec![Some("INTEGER".into()), Some("VARCHAR".into())]
    );
    assert_eq!(ins.kind(), &StatementKind::Insert);
    assert_eq!(
        field_list(&ins.result_schema()),
        vec![("count".into(), "BIGINT UNSIGNED".into())]
    );

    let dir = tempfile::tempdir().unwrap_or_else(|e| panic!("{e}"));
    let copy_sql = format!("COPY p TO '{}'", dir.path().join("p.csv").display());
    let cases: &[(&str, Vec<&str>)] = &[
        ("SHOW memory_limit", vec!["name", "value"]),
        ("SHOW pg_port", vec!["name", "value"]),
        ("SHOW ALL", vec!["name", "value"]),
        (
            "SHOW datafusion.execution.batch_size",
            vec!["name", "value"],
        ),
        (
            "DESCRIBE p",
            vec!["column_name", "data_type", "is_nullable"],
        ),
        ("SET datafusion.execution.batch_size = 1024", vec![]),
        ("SET GLOBAL memory_limit = '2GiB'", vec![]),
        (copy_sql.as_str(), vec!["count"]),
        ("BEGIN", vec![]),
        ("CREATE TABLE p2 AS SELECT * FROM p", vec!["count"]),
        ("CREATE TABLE p3 (id INTEGER)", vec![]),
    ];
    for (sql, columns) in cases {
        let prepared = session
            .prepare(sql)
            .await
            .unwrap_or_else(|e| panic!("{sql}: {e}"));
        assert!(prepared.parameter_types().is_empty(), "{sql}");
        let names: Vec<String> = field_list(&prepared.result_schema())
            .into_iter()
            .map(|(n, _)| n)
            .collect();
        assert_eq!(names, *columns, "{sql}");
        // Executing it yields exactly the described columns.
        let result = session
            .execute_prepared(&prepared, &[])
            .await
            .unwrap_or_else(|e| panic!("{sql}: {e}"));
        let got: Vec<String> = column_names(&result);
        assert_eq!(got, *columns, "{sql} executed");
    }
}

#[tokio::test]
async fn prepare_errors() {
    let session = Database::new().session();
    for sql in [
        "SET datafusion.execution.batch_size = $1",
        "SELECT 1; SELECT 2",
        "SHOW $1",
    ] {
        let err = session.prepare(sql).await.err();
        assert_eq!(
            err.map(|e| e.category),
            Some(ErrorCategory::Syntax),
            "{sql}"
        );
    }
}

// pg-wire — Query with a parameter, statement reused, NULL parameter,
// insert with parameters, unconvertible parameter (session-layer part).
#[tokio::test]
async fn execute_prepared_matches_literal_text() {
    let session = Database::new().session();
    one(&session, "CREATE TABLE p (id INTEGER, name VARCHAR)").await;
    one(&session, "INSERT INTO p VALUES (1, 'alice'), (2, 'bob')").await;
    let q = session
        .prepare("SELECT name FROM p WHERE id = $1")
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    for (id, expected) in [(1, vec!["alice"]), (2, vec!["bob"])] {
        let r = session
            .execute_prepared(&q, &[ScalarValue::Int32(Some(id))])
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(string_column(&r, 0), expected);
        let literal = one(&session, &format!("SELECT name FROM p WHERE id = {id}")).await;
        assert_eq!(column_names(&r), column_names(&literal));
    }
    let none = session
        .execute_prepared(&q, &[ScalarValue::Int32(None)])
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(none.num_rows(), 0);

    // Text values are converted to the parameter's type; failures are `type`.
    let two = session
        .execute_prepared(&q, &[ScalarValue::Utf8(Some("2".into()))])
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(string_column(&two, 0), vec!["bob"]);
    let err = session
        .execute_prepared(&q, &[ScalarValue::Utf8(Some("abc".into()))])
        .await
        .err();
    assert_eq!(err.map(|e| e.category), Some(ErrorCategory::Type));

    // Wrong number of values.
    let err = session.execute_prepared(&q, &[]).await.err();
    assert_eq!(err.map(|e| e.category), Some(ErrorCategory::Binding));

    let ins = session
        .prepare("INSERT INTO p VALUES ($1, $2)")
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    let r = session
        .execute_prepared(
            &ins,
            &[
                ScalarValue::Int32(Some(3)),
                ScalarValue::Utf8(Some("carol".into())),
            ],
        )
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(string_column(&r, 0), vec!["1"]);
    let carol = one(&session, "SELECT name FROM p WHERE id = 3").await;
    assert_eq!(string_column(&carol, 0), vec!["carol"]);

    // Untyped parameter: no inferred type.
    let untyped = session
        .prepare("SELECT $1 AS x")
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(untyped.parameter_types(), &[None]);
    let r = session
        .execute_prepared(&untyped, &[ScalarValue::Utf8(Some("hi".into()))])
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(string_column(&r, 0), vec!["hi"]);
}

// sql-admin — Postgres client settings: Per session; Listed in SHOW ALL.
#[tokio::test]
async fn postgres_client_settings() {
    let db = Database::new();
    let a = db.session();
    let b = db.session();
    one(&a, "SET application_name = 'a'").await;
    let in_a = one(&a, "SHOW application_name").await;
    let in_b = one(&b, "SHOW application_name").await;
    assert_eq!(string_column(&in_a, 1), vec!["a"]);
    assert_eq!(string_column(&in_b, 1), vec![""]);

    one(&a, "SET extra_float_digits = 3").await;
    let all = one(&a, "SHOW ALL").await;
    let names = string_column(&all, 0);
    let values = string_column(&all, 1);
    let value_of = |name: &str| {
        names
            .iter()
            .position(|n| n == name)
            .map(|i| values[i].clone())
    };
    assert_eq!(value_of("application_name").as_deref(), Some("a"));
    assert_eq!(value_of("extra_float_digits").as_deref(), Some("3"));
}

// flight-sql design D6 — streamed execution yields the same results as
// collected execution, for queries and for statements scratchdb handles itself.
#[tokio::test]
async fn execute_stream_matches_execute_statement() {
    let s = Database::new().session();
    one(&s, "CREATE TABLE st (id INTEGER)").await;
    for sql in [
        "INSERT INTO st VALUES (1), (2)",
        "SELECT id FROM st ORDER BY id",
        "SHOW memory_limit",
        "SET datafusion.execution.batch_size = 1024",
        "SELECT 1 AS a WHERE false",
    ] {
        let streamed = match s.execute_stream(sql).await {
            Ok(stream) => stream.collect().await,
            Err(e) => Err(e),
        };
        let streamed = streamed.unwrap_or_else(|e| panic!("{sql}: {e}"));
        let collected = one(&s, sql).await;
        // Run the INSERT once more through execute_statement above: compare
        // shapes rather than table contents for it.
        assert_eq!(streamed.schema, collected.schema, "{sql}");
        assert_eq!(streamed.num_rows(), collected.num_rows(), "{sql}");
        if !sql.starts_with("INSERT") {
            for col in 0..streamed.schema.fields().len() {
                assert_eq!(
                    string_column(&streamed, col),
                    string_column(&collected, col),
                    "{sql}"
                );
            }
        }
    }
}

// flight-sql — Streamed results: Error after the first rows (session layer).
#[tokio::test]
async fn stream_yields_batches_then_a_categorized_error() {
    use futures::StreamExt;
    let s = Database::new().session();
    let mut stream = match s
        .execute_stream("SELECT 1 / (value - 100000) AS x FROM generate_series(1, 200000)")
        .await
    {
        Ok(stream) => stream,
        Err(e) => panic!("{e}"),
    };
    let mut rows = 0;
    let mut error = None;
    while let Some(item) = stream.batches.next().await {
        match item {
            Ok(batch) => rows += batch.num_rows(),
            Err(e) => {
                error = Some(e);
                break;
            }
        }
    }
    assert!(rows > 0, "no rows before the error");
    assert!(rows < 100000, "{rows} rows before the error");
    let error = error.unwrap_or_else(|| panic!("no error"));
    assert_eq!(error.category, ErrorCategory::Execution, "{error}");
}

// flight-sql design D5/D6 — typed parameters through the streaming prepared
// path: Int64 for an Int32 parameter, NULL, overflow and text are type errors.
#[tokio::test]
async fn execute_prepared_stream_with_typed_parameters() {
    let s = Database::new().session();
    one(&s, "CREATE TABLE pp (id INTEGER, name VARCHAR)").await;
    one(&s, "INSERT INTO pp VALUES (1, 'alice'), (2, 'bob')").await;
    let prepared = match s.prepare("SELECT name FROM pp WHERE id = $1").await {
        Ok(p) => p,
        Err(e) => panic!("{e}"),
    };
    let run = |value: ScalarValue| {
        let s = &s;
        let prepared = &prepared;
        async move {
            match s.execute_prepared_stream(prepared, &[value]).await {
                Ok(stream) => stream.collect().await,
                Err(e) => Err(e),
            }
        }
    };
    let bob = run(ScalarValue::Int64(Some(2)))
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(string_column(&bob, 0), ["bob"]);
    let none = run(ScalarValue::Int64(None))
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(none.num_rows(), 0);
    for bad in [
        ScalarValue::Int64(Some(i64::MAX)),
        ScalarValue::Utf8(Some("abc".into())),
    ] {
        match run(bad.clone()).await {
            Err(e) => assert_eq!(e.category, ErrorCategory::Type, "{bad}: {e}"),
            Ok(_) => panic!("{bad} was accepted"),
        }
    }
}
