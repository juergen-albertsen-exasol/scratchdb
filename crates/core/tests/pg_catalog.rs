//! pg-catalog spec, "Stable OIDs": scenarios that need two sessions.

use datafusion::arrow::array::Array;
use datafusion::arrow::compute::cast;
use datafusion::arrow::datatypes::DataType;
use scratchdb_core::{Database, Session};

async fn oid_of(session: &Session, relname: &str) -> i64 {
    let result = session
        .execute_statement(&format!(
            "SELECT oid FROM pg_catalog.pg_class WHERE relname = '{relname}'"
        ))
        .await
        .unwrap_or_else(|e| panic!("catalog query failed: {e}"));
    assert_eq!(result.num_rows(), 1, "one row for {relname}");
    let column = cast(result.batches[0].column(0), &DataType::Int64)
        .unwrap_or_else(|e| panic!("oid is not an integer: {e}"));
    let values = column
        .as_any()
        .downcast_ref::<datafusion::arrow::array::Int64Array>()
        .unwrap_or_else(|| panic!("cast to Int64 yields Int64Array"));
    assert!(!values.is_null(0));
    values.value(0)
}

// Scenario: Same OID across sessions
#[tokio::test]
async fn same_oid_across_sessions() {
    let db = Database::new();
    let a = db.session();
    let b = db.session();
    a.execute_statement("CREATE TABLE t (a INTEGER)")
        .await
        .unwrap_or_else(|e| panic!("create failed: {e}"));
    let in_a = oid_of(&a, "t").await;
    let in_b = oid_of(&b, "t").await;
    assert_eq!(in_a, in_b);
    assert!(in_a >= 16384, "user OID {in_a} below 16384");
    // A new table does not change the OID of an existing one.
    b.execute_statement("CREATE TABLE t2 (a INTEGER)")
        .await
        .unwrap_or_else(|e| panic!("create failed: {e}"));
    assert_eq!(oid_of(&a, "t").await, in_a);
    assert_ne!(oid_of(&a, "t2").await, in_a);
}
