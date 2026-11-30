//! memory-management scenarios that SQL logic tests cannot express: several
//! sessions and databases, values that depend on the machine, SHOW ALL
//! contents, and queries with large results.

use datafusion::arrow::array::{Array, Int64Array, StringArray};
use datafusion::arrow::compute::cast;
use datafusion::arrow::datatypes::DataType;
use scratchdb_core::{Database, ErrorCategory, QueryResult, Session};

async fn one(session: &Session, sql: &str) -> QueryResult {
    match session.execute_statement(sql).await {
        Ok(r) => r,
        Err(e) => panic!("{sql}: {e}"),
    }
}

/// All values of column `col` as strings.
fn strings(result: &QueryResult, col: usize) -> Vec<String> {
    let mut out = Vec::new();
    for batch in &result.batches {
        let array = cast(batch.column(col), &DataType::Utf8).unwrap_or_else(|e| panic!("{e}"));
        let array = array
            .as_any()
            .downcast_ref::<StringArray>()
            .unwrap_or_else(|| panic!("not a string array"));
        out.extend(array.iter().map(|s| s.unwrap_or("NULL").to_string()));
    }
    out
}

/// The single integer value of a one-row, one-column result.
async fn int_value(session: &Session, sql: &str) -> i64 {
    let result = one(session, sql).await;
    let values: Vec<i64> = result
        .batches
        .iter()
        .flat_map(|b| {
            let array = cast(b.column(0), &DataType::Int64).unwrap_or_else(|e| panic!("{e}"));
            let array = array
                .as_any()
                .downcast_ref::<Int64Array>()
                .unwrap_or_else(|| panic!("not an Int64 array"))
                .clone();
            (0..array.len()).map(move |i| array.value(i))
        })
        .collect();
    assert_eq!(values.len(), 1, "{sql}: expected one value, got {values:?}");
    values[0]
}

async fn show_memory_limit(session: &Session) -> Vec<String> {
    let result = one(session, "SHOW memory_limit").await;
    let mut row = strings(&result, 0);
    row.extend(strings(&result, 1));
    row
}

/// Total memory available to the process, computed independently of
/// scratchdb with the same rule as memory-limit design D6: physical memory,
/// or the cgroup limit if lower.
fn total_memory() -> u64 {
    let mut system = sysinfo::System::new().unwrap_or_else(|e| panic!("{e}"));
    system.refresh_memory();
    let physical = system.total_memory();
    match system.cgroup_limits() {
        Some(cgroup) if cgroup.total_memory > 0 => physical.min(cgroup.total_memory),
        _ => physical,
    }
}

// memory-management — Process-wide memory limit: Limit applies to all sessions
#[tokio::test]
async fn limit_applies_to_open_sessions() {
    let db = Database::new();
    let a = db.session();
    let b = db.session();
    one(&a, "SET GLOBAL memory_limit = '2GiB'").await;
    assert_eq!(show_memory_limit(&b).await, ["memory_limit", "2.0 GiB"]);
}

// sql-admin — Global settings: Global setting is shared
#[tokio::test]
async fn global_setting_is_shared_with_new_sessions() {
    let db = Database::new();
    one(&db.session(), "SET GLOBAL memory_limit = '2GiB'").await;
    assert_eq!(
        show_memory_limit(&db.session()).await,
        ["memory_limit", "2.0 GiB"]
    );
}

// sql-admin — Global settings: Global settings are per database
#[tokio::test]
async fn global_settings_are_per_database() {
    let first = Database::new().session();
    let second = Database::new().session();
    one(&first, "SET GLOBAL memory_limit = '2GiB'").await;
    let limit = int_value(&second, "SELECT memory_limit FROM scratchdb_memory()").await;
    assert_ne!(limit, 2_147_483_648);
}

// memory-management — Process-wide memory limit: Default limit
#[tokio::test]
async fn default_limit_is_80_percent_of_memory() {
    let s = Database::new().session();
    let limit = int_value(&s, "SELECT memory_limit FROM scratchdb_memory()").await;
    let expected = (total_memory() as f64 * 0.8).floor() as i64;
    assert_eq!(limit, expected);
}

// memory-management — Memory sizes: Percentage
#[tokio::test]
async fn percentage_of_memory() {
    let s = Database::new().session();
    one(&s, "SET GLOBAL memory_limit = '50%'").await;
    let limit = int_value(&s, "SELECT memory_limit FROM scratchdb_memory()").await;
    let expected = (total_memory() as f64 * 0.5).floor() as i64;
    assert_eq!(limit, expected);
}

// memory-management — Show the memory limit: SHOW ALL lists the limit
#[tokio::test]
async fn show_all_lists_the_limit() {
    let s = Database::new().session();
    one(&s, "SET GLOBAL memory_limit = '3GiB'").await;
    let all = one(&s, "SHOW ALL").await;
    let names = strings(&all, 0);
    let values = strings(&all, 1);
    let rows: Vec<(&str, &str)> = names
        .iter()
        .map(String::as_str)
        .zip(values.iter().map(String::as_str))
        .collect();
    assert!(rows.contains(&("memory_limit", "3.0 GiB")), "{rows:?}");
    assert!(
        !names.iter().any(|n| n == "datafusion.runtime.memory_limit"),
        "{names:?}"
    );
    // Still sorted by name, like DataFusion's SHOW ALL.
    let mut sorted = names.clone();
    sorted.sort();
    assert_eq!(names, sorted);
}

// memory-management — Queries at the limit: Grouped aggregation spills under a small limit
#[tokio::test]
async fn grouped_aggregation_spills() {
    let s = Database::new().session();
    one(&s, "SET GLOBAL memory_limit = '16MiB'").await;
    let groups = int_value(
        &s,
        "SELECT count(*) FROM (SELECT value % 2500000 AS k, count(*) \
         FROM generate_series(1, 5000000) GROUP BY k)",
    )
    .await;
    assert_eq!(groups, 2_500_000);
}

// memory-management — Queries at the limit: Sort spills under a small limit
#[tokio::test]
async fn sort_spills() {
    let s = Database::new().session();
    one(&s, "SET GLOBAL memory_limit = '16MiB'").await;
    let result = one(
        &s,
        "SELECT value FROM generate_series(1, 5000000) ORDER BY value DESC",
    )
    .await;
    assert_eq!(result.num_rows(), 5_000_000);
    let first = result
        .batches
        .iter()
        .find(|b| b.num_rows() > 0)
        .unwrap_or_else(|| panic!("no rows"));
    let last = result
        .batches
        .iter()
        .rev()
        .find(|b| b.num_rows() > 0)
        .unwrap_or_else(|| panic!("no rows"));
    let value = |b: &datafusion::arrow::record_batch::RecordBatch, i: usize| {
        b.column(0)
            .as_any()
            .downcast_ref::<Int64Array>()
            .unwrap_or_else(|| panic!("not Int64"))
            .value(i)
    };
    assert_eq!(value(first, 0), 5_000_000);
    assert_eq!(value(last, last.num_rows() - 1), 1);
}

// memory-management — Queries at the limit: Query that cannot spill fails,
// and Recovery after a failed query
#[tokio::test]
async fn query_that_cannot_spill_fails_and_releases_memory() {
    let s = Database::new().session();
    one(
        &s,
        "CREATE TABLE t AS SELECT value FROM generate_series(1, 1000)",
    )
    .await;
    one(&s, "SET GLOBAL memory_limit = '16MiB'").await;
    let err = s
        .execute_statement("SELECT array_length(array_agg(value)) FROM generate_series(1, 5000000)")
        .await
        .err()
        .unwrap_or_else(|| panic!("query should fail"));
    assert_eq!(err.category, ErrorCategory::Resources, "{err}");
    assert!(err.message.contains("memory limit"), "{err}");

    // The next query that needs memory works under the same limit.
    let groups = int_value(
        &s,
        "SELECT count(*) FROM (SELECT value % 2500000 AS k, count(*) \
         FROM generate_series(1, 5000000) GROUP BY k)",
    )
    .await;
    assert_eq!(groups, 2_500_000);

    // Once nothing runs, only table data is held. Aborted tasks release
    // their memory asynchronously, so allow them a moment.
    let tables = int_value(&s, "SELECT used_by_tables FROM scratchdb_memory()").await;
    assert!(tables > 0);
    let mut used = 0;
    for _ in 0..100 {
        used = int_value(&s, "SELECT used FROM scratchdb_memory()").await;
        if used == tables {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert_eq!(used, tables);
}

/// One table holding a single batch of 5,000,000 BIGINT values (about 40 MB),
/// loaded by bulk ingest: SQL loads produce batches of the session's batch
/// size, so only ingest stores one large batch.
async fn one_large_batch(s: &Session, table: &str) {
    use std::sync::Arc;
    let values: Vec<i64> = (0..5_000_000).collect();
    let batch = datafusion::arrow::record_batch::RecordBatch::try_from_iter([(
        "v",
        Arc::new(Int64Array::from(values)) as datafusion::arrow::array::ArrayRef,
    )])
    .unwrap_or_else(|e| panic!("{e}"));
    let target = scratchdb_core::IngestTarget {
        schema: None,
        table: table.into(),
    };
    s.ingest(
        target,
        scratchdb_core::IfMissing::Create,
        scratchdb_core::IfExists::Fail,
        batch.schema(),
        futures::stream::iter([Ok(batch)]),
    )
    .await
    .unwrap_or_else(|e| panic!("{e}"));
}

/// memory-management spec, "Table data counts against the limit": a load
/// counts each buffer once, even when the scan that feeds it re-slices one
/// large stored batch into many batches sharing that buffer.
#[tokio::test]
async fn copying_a_large_batch_counts_its_buffer_once() {
    let s = Database::new().session();
    one_large_batch(&s, "src").await;
    one(&s, "SET GLOBAL memory_limit = '128MiB'").await;
    one(&s, "CREATE TABLE dst AS SELECT * FROM src").await;
    one(&s, "CREATE TABLE ins (v BIGINT)").await;
    one(&s, "INSERT INTO ins SELECT v FROM src").await;
    assert_eq!(int_value(&s, "SELECT count(*) FROM dst").await, 5_000_000);
    assert_eq!(int_value(&s, "SELECT count(*) FROM ins").await, 5_000_000);
    // Three tables of about 40 MB each: the limit still sees all of them.
    let tables = int_value(&s, "SELECT used_by_tables FROM scratchdb_memory()").await;
    assert!(
        (100_000_000..=128 * 1024 * 1024).contains(&tables),
        "used_by_tables {tables}"
    );
}
