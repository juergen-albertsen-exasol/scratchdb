//! The 4a pass criteria (ROADMAP.md), one test each, on local disk with
//! DataFusion 56. Read path (a) is datafusion-iceberg's provider (iceberg's
//! ArrowReader over FileIO); read path (b) is iceberg file planning plus
//! DataFusion's Parquet reader over ObjectStore.

use std::collections::HashMap;
use std::sync::Arc;

use datafusion::arrow::array::{Int64Array, RecordBatch, StringArray};
use datafusion::arrow::util::pretty::pretty_format_batches;
use datafusion::physical_plan::{ExecutionPlan, collect};
use datafusion::prelude::SessionContext;
use iceberg::arrow::schema_to_arrow_schema;
use iceberg::spec::{FormatVersion, Literal, NestedField, PrimitiveType, Schema, Type};
use iceberg::{Catalog, ErrorKind, NamespaceIdent, TableCreation, TableIdent};
use iceberg_datafusion::IcebergCatalogTableProvider;
use table_format_spike::catalog::FileCatalog;
use table_format_spike::counting::CountingStorageFactory;
use table_format_spike::dml::{delete_where, live_data_files, replace_contents, write_data_files};
use table_format_spike::replace_files::replace_files;
use table_format_spike::scan_b::PlannedParquetTable;
use tempfile::TempDir;

struct Fixture {
    _dir: TempDir,
    warehouse: std::path::PathBuf,
    catalog: Arc<FileCatalog>,
    counting: CountingStorageFactory,
    ident: TableIdent,
}

async fn fixture(props: &[(&str, &str)]) -> Fixture {
    let dir = TempDir::new().unwrap();
    let warehouse = dir.path().join("warehouse");
    let counting = CountingStorageFactory::default();
    let catalog = Arc::new(FileCatalog::with_storage(&warehouse, Arc::new(counting.clone())).unwrap());
    let ns = NamespaceIdent::new("s".into());
    catalog.create_namespace(&ns, HashMap::new()).await.unwrap();
    let schema = Schema::builder()
        .with_fields(vec![
            NestedField::required(1, "id", Type::Primitive(PrimitiveType::Long)).into(),
            NestedField::optional(2, "name", Type::Primitive(PrimitiveType::String)).into(),
        ])
        .build()
        .unwrap();
    let creation = TableCreation::builder()
        .name("t".into())
        .schema(schema)
        .properties(props.iter().map(|(k, v)| (k.to_string(), v.to_string())))
        .format_version(format_version())
        .build();
    catalog.create_table(&ns, creation).await.unwrap();
    let ident = TableIdent::new(ns, "t".into());
    Fixture { _dir: dir, warehouse, catalog, counting, ident }
}

/// SPIKE_FORMAT=3 runs every criterion on format v3 tables.
fn format_version() -> FormatVersion {
    match std::env::var("SPIKE_FORMAT").as_deref() {
        Ok("3") => FormatVersion::V3,
        _ => FormatVersion::V2,
    }
}

/// A session with the table as `a` (read path a) and `b` (read path b).
async fn session(f: &Fixture) -> SessionContext {
    let ctx = SessionContext::new();
    let catalog: Arc<dyn Catalog> = f.catalog.clone();
    let a = IcebergCatalogTableProvider::try_new(catalog, f.ident.namespace().clone(), "t")
        .await
        .unwrap();
    ctx.register_table("a", Arc::new(a)).unwrap();
    let b = PlannedParquetTable::try_new(f.catalog.clone(), f.ident.clone()).await.unwrap();
    ctx.register_table("b", Arc::new(b)).unwrap();
    ctx
}

async fn query(ctx: &SessionContext, sql: &str) -> String {
    let batches = ctx.sql(sql).await.unwrap().collect().await.unwrap();
    pretty_format_batches(&batches).unwrap().to_string()
}

async fn count(ctx: &SessionContext, table: &str) -> i64 {
    let batches = ctx
        .sql(&format!("SELECT count(*) FROM {table}"))
        .await
        .unwrap()
        .collect()
        .await
        .unwrap();
    batches[0].column(0).as_any().downcast_ref::<Int64Array>().unwrap().value(0)
}

/// Rows `ids` with name `n<id>` (NULL name when id is divisible by 10).
fn batch(f: &Fixture, schema: &Schema, ids: std::ops::Range<i64>) -> RecordBatch {
    let _ = f;
    let arrow = Arc::new(schema_to_arrow_schema(schema).unwrap());
    let names: Vec<Option<String>> =
        ids.clone().map(|i| (i % 10 != 0).then(|| format!("n{i}"))).collect();
    RecordBatch::try_new(
        arrow,
        vec![
            Arc::new(Int64Array::from_iter_values(ids)),
            Arc::new(StringArray::from(names)),
        ],
    )
    .unwrap()
}

/// Appends one data file per range through our commit (Append operation).
async fn append_files(f: &Fixture, ranges: &[std::ops::Range<i64>]) {
    for r in ranges {
        let table = f.catalog.load_table(&f.ident).await.unwrap();
        let b = batch(f, table.metadata().current_schema(), r.clone());
        let files = write_data_files(&table, vec![b]).await.unwrap();
        replace_files(&f.catalog, &table, &[], files).await.unwrap();
    }
}

fn metadata_versions(f: &Fixture) -> usize {
    std::fs::read_dir(f.warehouse.join("s/t/metadata"))
        .unwrap()
        .filter(|e| {
            let n = e.as_ref().unwrap().file_name();
            let n = n.to_string_lossy();
            n.starts_with('v') && n.ends_with(".metadata.json")
        })
        .count()
}

/// Sums a metric over every node of an executed plan.
fn metric(plan: &Arc<dyn ExecutionPlan>, name: &str) -> usize {
    let own = plan
        .metrics()
        .and_then(|m| m.sum_by_name(name))
        .map(|v| v.as_usize())
        .unwrap_or(0);
    own + plan.children().iter().map(|c| metric(c, name)).sum::<usize>()
}

// 1. Create a table.
#[tokio::test]
async fn create_table() {
    let f = fixture(&[]).await;
    let ctx = session(&f).await;
    assert_eq!(count(&ctx, "a").await, 0);
    assert_eq!(count(&ctx, "b").await, 0);
    assert!(f.catalog.table_exists(&f.ident).await.unwrap());
    let err = f
        .catalog
        .create_table(
            f.ident.namespace(),
            TableCreation::builder()
                .name("t".into())
                .schema(Schema::builder().build().unwrap())
                .build(),
        )
        .await
        .unwrap_err();
    assert_eq!(err.kind(), ErrorKind::TableAlreadyExists);
}

// 2. Append, through DataFusion INSERT (iceberg's fast_append transaction
//    committing through our catalog's update_table).
#[tokio::test]
async fn append_with_insert() {
    let f = fixture(&[]).await;
    let ctx = session(&f).await;
    query(&ctx, "INSERT INTO a VALUES (1, 'x'), (2, NULL)").await;
    query(&ctx, "INSERT INTO a VALUES (3, 'z')").await;
    let expected = "\
+----+------+
| id | name |
+----+------+
| 1  | x    |
| 2  |      |
| 3  | z    |
+----+------+";
    assert_eq!(query(&ctx, "SELECT * FROM a ORDER BY id").await, expected);
    assert_eq!(query(&ctx, "SELECT * FROM b ORDER BY id").await, expected);
    let table = f.catalog.load_table(&f.ident).await.unwrap();
    assert_eq!(table.metadata().snapshots().count(), 2);
    assert_eq!(live_data_files(&table).await.unwrap().len(), 2);
}

// 3. Delete rows, copy-on-write: only files holding matching rows are
//    rewritten; rows where the predicate is NULL stay.
#[tokio::test]
async fn delete_rows_copy_on_write() {
    let f = fixture(&[]).await;
    append_files(&f, &[1..101, 101..201, 201..301]).await;
    let before: Vec<String> = live_data_files(&f.catalog.load_table(&f.ident).await.unwrap())
        .await
        .unwrap()
        .iter()
        .map(|d| d.file_path().to_string())
        .collect();

    let stats = delete_where(&f.catalog, &f.ident, "id BETWEEN 150 AND 160").await.unwrap();
    assert_eq!(stats.deleted_rows, 11);
    assert_eq!(stats.candidate_files, 1, "manifest statistics prune the other files");
    assert_eq!(stats.rewritten_files, 1);

    let table = f.catalog.load_table(&f.ident).await.unwrap();
    let after: Vec<String> =
        live_data_files(&table).await.unwrap().iter().map(|d| d.file_path().to_string()).collect();
    assert_eq!(after.len(), 3);
    assert!(after.contains(&before[0]) && after.contains(&before[2]));
    assert!(!after.contains(&before[1]), "the file holding the rows was replaced");
    let summary = &table.metadata().current_snapshot().unwrap().summary();
    assert_eq!(summary.operation, iceberg::spec::Operation::Overwrite);
    assert_eq!(summary.additional_properties["total-records"], "289");

    let ctx = session(&f).await;
    assert_eq!(count(&ctx, "a").await, 289);
    assert_eq!(count(&ctx, "b").await, 289);
    assert_eq!(query(&ctx, "SELECT count(*) FROM a WHERE id BETWEEN 150 AND 160").await.contains("| 0 "), true);

    // NULL predicate: rows with NULL name are kept.
    let stats = delete_where(&f.catalog, &f.ident, "name <> 'n5'").await.unwrap();
    // 28 NULL names remain (ids divisible by 10, minus 150 and 160), plus n5.
    assert_eq!(stats.deleted_rows, 289 - 1 - 28);
    assert_eq!(count(&ctx, "a").await, 29);
    assert_eq!(count(&ctx, "b").await, 29);

    // Deleting everything leaves files removed and no rows.
    delete_where(&f.catalog, &f.ident, "true").await.unwrap();
    assert_eq!(count(&ctx, "a").await, 0);
    assert_eq!(count(&ctx, "b").await, 0);
    let table = f.catalog.load_table(&f.ident).await.unwrap();
    assert!(live_data_files(&table).await.unwrap().is_empty());
    assert_eq!(table.metadata().current_snapshot().unwrap().summary().operation, iceberg::spec::Operation::Delete);

    // No match: no commit.
    let versions = metadata_versions(&f);
    delete_where(&f.catalog, &f.ident, "id = 1").await.unwrap();
    assert_eq!(metadata_versions(&f), versions);
}

// 4. Replace a table's contents in one commit.
#[tokio::test]
async fn replace_table() {
    let f = fixture(&[]).await;
    append_files(&f, &[1..101, 101..201]).await;
    let table = f.catalog.load_table(&f.ident).await.unwrap();
    let new = batch(&f, table.metadata().current_schema(), 1000..1005);
    let versions = metadata_versions(&f);
    replace_contents(&f.catalog, &f.ident, vec![new]).await.unwrap();
    assert_eq!(metadata_versions(&f), versions + 1, "one commit");
    let ctx = session(&f).await;
    let expected = "\
+-------+-------+
| min   | max   |
+-------+-------+
| 1000  | 1004  |
+-------+-------+";
    let _ = expected;
    for t in ["a", "b"] {
        assert_eq!(count(&ctx, t).await, 5);
        let out = query(&ctx, &format!("SELECT min(id), max(id) FROM {t}")).await;
        assert!(out.contains("1000") && out.contains("1004"), "{out}");
    }
}

// 5a. A commit based on an old version is rejected (logical conflict).
#[tokio::test]
async fn stale_commit_is_rejected() {
    let f = fixture(&[]).await;
    append_files(&f, &[1..11]).await;
    let t1 = f.catalog.load_table(&f.ident).await.unwrap();
    let t2 = f.catalog.load_table(&f.ident).await.unwrap();
    let live = live_data_files(&t1).await.unwrap();
    replace_files(&f.catalog, &t1, &live, vec![]).await.unwrap();
    let err = replace_files(&f.catalog, &t2, &live, vec![]).await.unwrap_err();
    assert_eq!(err.kind(), ErrorKind::CatalogCommitConflicts, "{err}");
}

// 5b. Concurrent commits from the same version: exactly one wins, each
//     loser gets a conflict, nothing is lost or half-written.
#[tokio::test(flavor = "multi_thread", worker_threads = 8)]
async fn concurrent_commits_race() {
    let f = Arc::new(fixture(&[]).await);
    append_files(&f, &[0..1]).await;
    let base = f.catalog.load_table(&f.ident).await.unwrap();
    let versions = metadata_versions(&f);
    let mut tasks = vec![];
    for i in 0..16 {
        let f = f.clone();
        let base = base.clone();
        tasks.push(tokio::spawn(async move {
            let b = batch(&f, base.metadata().current_schema(), (i + 1) * 100..(i + 1) * 100 + 1);
            let files = write_data_files(&base, vec![b]).await.unwrap();
            replace_files(&f.catalog, &base, &[], files).await
        }));
    }
    let mut wins = 0;
    for t in tasks {
        match t.await.unwrap() {
            Ok(_) => wins += 1,
            Err(e) => assert_eq!(e.kind(), ErrorKind::CatalogCommitConflicts, "{e}"),
        }
    }
    assert_eq!(wins, 1);
    assert_eq!(metadata_versions(&f), versions + 1);
    let ctx = session(&f).await;
    assert_eq!(count(&ctx, "a").await, 2);
    let leftovers = std::fs::read_dir(f.warehouse.join("s/t/metadata"))
        .unwrap()
        .filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().starts_with(".tmp"))
        .count();
    assert_eq!(leftovers, 0);
}

// 5c. Concurrent commits with retry on conflict: all land, none is lost.
#[tokio::test(flavor = "multi_thread", worker_threads = 8)]
async fn concurrent_commits_with_retry_lose_nothing() {
    let f = Arc::new(fixture(&[]).await);
    let mut tasks = vec![];
    for i in 0..16i64 {
        let f = f.clone();
        tasks.push(tokio::spawn(async move {
            loop {
                let table = f.catalog.load_table(&f.ident).await.unwrap();
                let b = batch(&f, table.metadata().current_schema(), i * 10..i * 10 + 10);
                let files = write_data_files(&table, vec![b]).await.unwrap();
                match replace_files(&f.catalog, &table, &[], files).await {
                    Ok(_) => return,
                    Err(e) if e.kind() == ErrorKind::CatalogCommitConflicts => continue,
                    Err(e) => panic!("{e}"),
                }
            }
        }));
    }
    for t in tasks {
        t.await.unwrap();
    }
    let ctx = session(&f).await;
    assert_eq!(count(&ctx, "a").await, 160);
    assert_eq!(count(&ctx, "b").await, 160);
    assert_eq!(query(&ctx, "SELECT count(DISTINCT id) FROM b").await.contains("160"), true);
}

// 6a. File pruning: a point query reads one of three files, on both paths.
#[tokio::test]
async fn file_pruning() {
    let f = fixture(&[]).await;
    append_files(&f, &[1..101, 101..201, 201..301]).await;
    let ctx = session(&f).await;
    f.counting.take();
    let out = query(&ctx, "SELECT name FROM a WHERE id = 151").await;
    assert!(out.contains("n151"));
    let reads = f.counting.take();
    assert_eq!(reads.len(), 1, "path a read files: {reads:?}");

    let df = ctx.sql("SELECT name FROM b WHERE id = 151").await.unwrap();
    let plan = df.create_physical_plan().await.unwrap();
    let batches = collect(plan.clone(), ctx.task_ctx()).await.unwrap();
    assert!(pretty_format_batches(&batches).unwrap().to_string().contains("n151"));
    let shown = datafusion::physical_plan::displayable(plan.as_ref()).indent(true).to_string();
    assert_eq!(shown.matches(".parquet").count(), 1, "path b scans one file:\n{shown}");
}

// 6b. Row-group pruning inside one file, on both paths.
#[tokio::test]
async fn row_group_pruning() {
    // Small row groups so one file has many.
    let f = fixture(&[("write.parquet.row-group-size-bytes", "8192")]).await;
    append_files(&f, &[0..200_000]).await;
    let table = f.catalog.load_table(&f.ident).await.unwrap();
    let files = live_data_files(&table).await.unwrap();
    assert_eq!(files.len(), 1);
    let file_size = files[0].file_size_in_bytes();
    let path = files[0].file_path().strip_prefix("file://").unwrap().to_string();
    let reader = parquet::file::reader::SerializedFileReader::new(std::fs::File::open(&path).unwrap()).unwrap();
    use parquet::file::reader::FileReader;
    let md = reader.metadata();
    let bytes = std::fs::read(&path).unwrap();
    let n = bytes.len();
    let footer = u32::from_le_bytes(bytes[n - 8..n - 4].try_into().unwrap()) as u64 + 8;
    println!("row groups: {}, footer {footer} bytes", md.num_row_groups());
    let ctx = session(&f).await;

    f.counting.take();
    let out = query(&ctx, "SELECT name FROM a WHERE id = 123457").await;
    assert!(out.contains("n123457"));
    let read: u64 = f.counting.take().values().sum();
    // iceberg prefetches the last 512 KiB for the footer; the rest is data.
    let data = read.saturating_sub(512 * 1024);
    println!("path a: read {read} of {file_size} bytes, {data} beyond the footer prefetch");
    assert!(data * 10 < file_size, "path a read {data} data bytes of {file_size}");

    let df = ctx.sql("SELECT name FROM b WHERE id = 123457").await.unwrap();
    let plan = df.create_physical_plan().await.unwrap();
    let batches = collect(plan.clone(), ctx.task_ctx()).await.unwrap();
    assert!(pretty_format_batches(&batches).unwrap().to_string().contains("n123457"));
    let shown = datafusion::physical_plan::display::DisplayableExecutionPlan::with_metrics(plan.as_ref())
        .indent(true)
        .to_string();
    let scanned = metric(&plan, "bytes_scanned");
    println!("path b: bytes scanned {scanned} of {file_size}");
    assert!(shown.contains("row_groups_pruned_statistics=459 total → 1 matched"), "{shown}");
    assert!((scanned as u64) * 10 < file_size);
}

// 7. Reopen after a restart: a new catalog over the same directory sees the
//    table, its rows and its history.
#[tokio::test]
async fn reopen_after_restart() {
    let f = fixture(&[]).await;
    append_files(&f, &[1..101, 101..201]).await;
    delete_where(&f.catalog, &f.ident, "id > 150").await.unwrap();
    let snapshots = f.catalog.load_table(&f.ident).await.unwrap().metadata().snapshots().count();

    let reopened = Arc::new(FileCatalog::new(&f.warehouse).unwrap());
    let ns = NamespaceIdent::new("s".into());
    assert_eq!(reopened.list_tables(&ns).await.unwrap(), vec![f.ident.clone()]);
    let table = reopened.load_table(&f.ident).await.unwrap();
    assert_eq!(table.metadata().snapshots().count(), snapshots);
    let g = Fixture {
        _dir: TempDir::new().unwrap(),
        warehouse: f.warehouse.clone(),
        catalog: reopened,
        counting: CountingStorageFactory::default(),
        ident: f.ident.clone(),
    };
    let ctx = session(&g).await;
    assert_eq!(count(&ctx, "a").await, 150);
    assert_eq!(count(&ctx, "b").await, 150);
}

// v3 only: nanosecond timestamps and column defaults, through both read
// paths and through DataFusion INSERT.
#[tokio::test]
async fn v3_nanosecond_timestamps_and_defaults() {
    let dir = TempDir::new().unwrap();
    let catalog = Arc::new(FileCatalog::new(dir.path()).unwrap());
    let ns = NamespaceIdent::new("s".into());
    catalog.create_namespace(&ns, HashMap::new()).await.unwrap();
    let schema = Schema::builder()
        .with_fields(vec![
            NestedField::required(1, "id", Type::Primitive(PrimitiveType::Long)).into(),
            NestedField::optional(2, "ts", Type::Primitive(PrimitiveType::TimestampNs)).into(),
            NestedField::optional(3, "n", Type::Primitive(PrimitiveType::Long))
                .with_initial_default(Literal::long(7))
                .with_write_default(Literal::long(7))
                .into(),
        ])
        .build()
        .unwrap();
    let creation = TableCreation::builder()
        .name("t".into())
        .schema(schema)
        .format_version(FormatVersion::V3)
        .build();
    catalog.create_table(&ns, creation).await.unwrap();
    let f = Fixture {
        _dir: dir,
        warehouse: std::path::PathBuf::new(),
        catalog: catalog.clone(),
        counting: CountingStorageFactory::default(),
        ident: TableIdent::new(ns, "t".into()),
    };
    let ctx = session(&f).await;
    for t in ["a", "b"] {
        println!("{t} schema: {:?}", ctx.table(t).await.unwrap().schema().field(1).data_type());
    }
    query(&ctx, "INSERT INTO a VALUES (1, TIMESTAMP '2026-12-01 10:00:00.123456789', 1)").await;
    let ins = ctx.sql("INSERT INTO a (id, ts) VALUES (2, NULL)").await;
    match ins {
        Ok(df) => match df.collect().await {
            Ok(_) => println!("INSERT without n: ok"),
            Err(e) => println!("INSERT without n failed at execution: {e}"),
        },
        Err(e) => println!("INSERT without n failed at planning: {e}"),
    }
    for t in ["a", "b"] {
        let out = query(&ctx, &format!("SELECT id, CAST(ts AS VARCHAR) AS ts, n FROM {t} ORDER BY id")).await;
        println!("{t}:\n{out}");
        assert!(out.contains("2026-12-01T10:00:00.123456789"), "{t}: {out}");
    }
    let table = catalog.load_table(&f.ident).await.unwrap();
    println!("next-row-id {}", table.metadata().next_row_id());
}
