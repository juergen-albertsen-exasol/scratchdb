//! table-storage and catalog scenarios that need several sessions or
//! concurrency, which SQL logic tests cannot express.

use scratchdb_core::{Database, QueryResult, Session};

async fn run(session: &Session, sql: &str) -> QueryResult {
    match session.execute_statement(sql).await {
        Ok(r) => r,
        Err(e) => panic!("{sql}: {e}"),
    }
}

async fn count(session: &Session, table: &str) -> String {
    let r = run(session, &format!("SELECT count(*) FROM {table}")).await;
    datafusion::arrow::util::display::array_value_to_string(r.batches[0].column(0), 0)
        .unwrap_or_else(|e| panic!("{e}"))
}

// catalog — Shared database: table visible in another session
#[tokio::test]
async fn table_visible_in_another_session() {
    let db = Database::new();
    let a = db.session();
    let b = db.session();
    run(&a, "CREATE TABLE shared (a INTEGER)").await;
    run(&a, "INSERT INTO shared VALUES (1)").await;
    assert_eq!(count(&b, "shared").await, "1");
}

// catalog — separate databases do not share tables
#[tokio::test]
async fn databases_are_isolated() {
    let a = Database::new().session();
    let b = Database::new().session();
    run(&a, "CREATE TABLE only_a (x INTEGER)").await;
    assert!(b.execute_statement("SELECT * FROM only_a").await.is_err());
}

// table-storage — Atomic statements: concurrent inserts lose nothing
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_inserts_lose_nothing() {
    let db = Database::new();
    run(&db.session(), "CREATE TABLE t (session INTEGER, n INTEGER)").await;
    let mut tasks = Vec::new();
    for s in 0..10 {
        let session = db.session();
        tasks.push(tokio::spawn(async move {
            let values: Vec<String> = (0..100).map(|n| format!("({s}, {n})")).collect();
            run(
                &session,
                &format!("INSERT INTO t VALUES {}", values.join(", ")),
            )
            .await;
        }));
    }
    for task in tasks {
        task.await.unwrap_or_else(|e| panic!("{e}"));
    }
    assert_eq!(count(&db.session(), "t").await, "1000");
}

// table-storage — Constraints: concurrent inserts of the same key, one wins
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_duplicate_keys_insert_once() {
    let db = Database::new();
    run(&db.session(), "CREATE TABLE t (id INTEGER PRIMARY KEY)").await;
    let mut tasks = Vec::new();
    for _ in 0..10 {
        let session = db.session();
        tasks.push(tokio::spawn(async move {
            session
                .execute_statement("INSERT INTO t VALUES (42)")
                .await
                .is_ok()
        }));
    }
    let mut successes = 0;
    for task in tasks {
        if task.await.unwrap_or_else(|e| panic!("{e}")) {
            successes += 1;
        }
    }
    assert_eq!(successes, 1);
    assert_eq!(count(&db.session(), "t").await, "1");
}

// table-storage — Snapshot reads: covered by unit tests in crates/core/src/table.rs,
// since the snapshot is taken when the physical scan is planned.
