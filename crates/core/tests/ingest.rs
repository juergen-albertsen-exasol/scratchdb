//! `Session::ingest` directly (flight-sql spec "Bulk ingest";
//! flight-sql-metadata-ingest design D4–D6): the parts the Flight tests do not
//! reach.

use std::sync::Arc;

use datafusion::arrow::array::{
    ArrayRef, Date64Array, Decimal64Array, Int32Array, Int64Array, LargeStringArray,
    TimestampMicrosecondArray,
};
use datafusion::arrow::compute::cast;
use datafusion::arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use datafusion::arrow::record_batch::RecordBatch;
use futures::stream;
use scratchdb_core::{
    Database, ErrorCategory, IfExists, IfMissing, IngestTarget, QueryResult, Result, Session,
};

async fn one(session: &Session, sql: &str) -> QueryResult {
    match session.execute_statement(sql).await {
        Ok(r) => r,
        Err(e) => panic!("{sql}: {e}"),
    }
}

fn strings(result: &QueryResult, col: usize) -> Vec<String> {
    let mut out = Vec::new();
    for batch in &result.batches {
        let array = cast(batch.column(col), &DataType::Utf8).unwrap_or_else(|e| panic!("{e}"));
        let array = array
            .as_any()
            .downcast_ref::<datafusion::arrow::array::StringArray>()
            .unwrap_or_else(|| panic!("not strings"));
        out.extend(array.iter().map(|v| v.unwrap_or("NULL").to_string()));
    }
    out
}

fn target(table: &str) -> IngestTarget {
    IngestTarget {
        schema: None,
        table: table.into(),
    }
}

fn batch(columns: Vec<(&str, ArrayRef)>) -> RecordBatch {
    RecordBatch::try_from_iter(columns).unwrap_or_else(|e| panic!("{e}"))
}

async fn ingest(
    s: &Session,
    table: &str,
    if_missing: IfMissing,
    if_exists: IfExists,
    batches: Vec<RecordBatch>,
) -> Result<u64> {
    let schema: SchemaRef = batches
        .first()
        .map(|b| b.schema())
        .unwrap_or_else(|| Arc::new(Schema::empty()));
    s.ingest(
        target(table),
        if_missing,
        if_exists,
        schema,
        stream::iter(batches.into_iter().map(Ok)),
    )
    .await
}

#[tokio::test]
async fn arrow_types_map_to_create_table_types() {
    let s = Database::new().session();
    let b = batch(vec![
        ("s", Arc::new(LargeStringArray::from(vec!["x"])) as ArrayRef),
        ("d", Arc::new(Date64Array::from(vec![86_400_000]))),
        (
            "m",
            Arc::new(
                Decimal64Array::from(vec![125])
                    .with_precision_and_scale(5, 2)
                    .unwrap_or_else(|e| panic!("{e}")),
            ),
        ),
        (
            "ts",
            Arc::new(TimestampMicrosecondArray::from(vec![1_000_000])),
        ),
        (
            "tz",
            Arc::new(TimestampMicrosecondArray::from(vec![1_000_000]).with_timezone("+01:00")),
        ),
    ]);
    let rows = ingest(&s, "m", IfMissing::Create, IfExists::Fail, vec![b])
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(rows, 1);
    let r = one(
        &s,
        "SELECT arrow_typeof(s), arrow_typeof(d), arrow_typeof(m), arrow_typeof(ts), \
         arrow_typeof(tz), s, d, m, ts FROM m",
    )
    .await;
    let row: Vec<String> = (0..9).flat_map(|c| strings(&r, c)).collect();
    assert_eq!(
        row,
        [
            "Utf8View",
            "Date32",
            "Decimal128(5, 2)",
            "Timestamp(ns)",
            "Timestamp(ns, \"+01:00\")",
            "x",
            "1970-01-02",
            "1.25",
            "1970-01-01T00:00:01",
        ]
    );
    let d = one(&s, "SELECT data_type FROM information_schema.columns WHERE table_name = 'm' ORDER BY ordinal_position").await;
    assert_eq!(
        strings(&d, 0),
        [
            "VARCHAR",
            "DATE",
            "DECIMAL(5,2)",
            "TIMESTAMP",
            "TIMESTAMP WITH TIME ZONE"
        ]
    );
}

#[tokio::test]
async fn a_view_is_not_a_target() {
    let s = Database::new().session();
    one(&s, "CREATE VIEW v AS SELECT 1 AS id").await;
    let b = batch(vec![(
        "id",
        Arc::new(Int32Array::from(vec![1])) as ArrayRef,
    )]);
    for if_exists in [IfExists::Append, IfExists::Replace] {
        let err = ingest(&s, "v", IfMissing::Create, if_exists, vec![b.clone()])
            .await
            .err()
            .unwrap_or_else(|| panic!("ingest into a view succeeded"));
        assert_eq!(err.category, ErrorCategory::Binding);
        assert!(err.message.contains("view"), "{}", err.message);
    }
}

#[tokio::test]
async fn table_dropped_during_the_load() {
    let db = Database::new();
    let s = db.session();
    let other = db.session();
    one(&s, "CREATE TABLE d (id INTEGER)").await;
    let b = batch(vec![(
        "id",
        Arc::new(Int32Array::from(vec![1])) as ArrayRef,
    )]);
    let schema = b.schema();
    // The stream is read after the target was resolved: drop the table then.
    let batches = futures::stream::once(async move {
        one(&other, "DROP TABLE d").await;
        Ok(b)
    });
    let err = s
        .ingest(
            target("d"),
            IfMissing::Fail,
            IfExists::Append,
            schema,
            batches,
        )
        .await
        .err()
        .unwrap_or_else(|| panic!("ingest succeeded"));
    assert_eq!(err.category, ErrorCategory::Binding);
    assert!(err.message.contains("another session"), "{}", err.message);
    let missing = s.execute_statement("SELECT * FROM d").await;
    assert!(missing.is_err());
}

async fn used(s: &Session) -> i64 {
    let r = one(s, "SELECT used - used_by_tables FROM scratchdb_memory()").await;
    strings(&r, 0)[0].parse().unwrap_or_else(|e| panic!("{e}"))
}

#[tokio::test]
async fn buffer_memory_is_released() {
    let s = Database::new().session();
    let before = used(&s).await;
    let values: Vec<i64> = (0..100_000).collect();
    let b = batch(vec![("v", Arc::new(Int64Array::from(values)) as ArrayRef)]);
    ingest(&s, "ok", IfMissing::Create, IfExists::Fail, vec![b.clone()])
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(used(&s).await, before);
    // Fails after buffering: the column does not cast to the table's type.
    one(&s, "CREATE TABLE bad (v INTEGER)").await;
    let text: Vec<String> = (0..100_000).map(|i| format!("x{i}")).collect();
    let b = batch(vec![(
        "v",
        Arc::new(LargeStringArray::from(text)) as ArrayRef,
    )]);
    let err = ingest(&s, "bad", IfMissing::Fail, IfExists::Append, vec![b])
        .await
        .err()
        .unwrap_or_else(|| panic!("ingest succeeded"));
    assert_eq!(err.category, ErrorCategory::Type, "{}", err.message);
    assert_eq!(used(&s).await, before);
}

#[tokio::test]
async fn duplicate_field_names() {
    let s = Database::new().session();
    let schema = Arc::new(Schema::new(vec![
        Field::new("a", DataType::Int32, true),
        Field::new("a", DataType::Int32, true),
    ]));
    let err = s
        .ingest(
            target("dup"),
            IfMissing::Create,
            IfExists::Fail,
            schema,
            stream::empty(),
        )
        .await
        .err()
        .unwrap_or_else(|| panic!("ingest succeeded"));
    assert_eq!(err.category, ErrorCategory::Binding);
    assert!(err.message.contains("more than once"), "{}", err.message);
}

/// memory-management spec, "Table data counts against the limit": the
/// buffered rows are handed to the table at publish, not counted twice, so a
/// load larger than half the limit still fits.
#[tokio::test]
async fn ingest_larger_than_half_the_limit_fits() {
    let s = Database::new().session();
    one(&s, "SET GLOBAL memory_limit = '64MiB'").await;
    // 5,000,000 BIGINT values: about 40 MB, more than half of 64 MiB.
    let values: Vec<i64> = (0..5_000_000).collect();
    let b = batch(vec![("v", Arc::new(Int64Array::from(values)) as ArrayRef)]);
    let rows = ingest(&s, "half", IfMissing::Create, IfExists::Fail, vec![b])
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(rows, 5_000_000);
    let r = one(&s, "SELECT count(*) FROM half").await;
    assert_eq!(strings(&r, 0), ["5000000"]);
}

