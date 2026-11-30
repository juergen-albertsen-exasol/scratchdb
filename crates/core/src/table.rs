//! scratchdb's in-memory table (table-storage spec): copy-on-write snapshots
//! for reads, atomic inserts, and enforced NOT NULL / PRIMARY KEY / UNIQUE.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::sync::{Arc, Mutex, RwLock};

use async_trait::async_trait;
use datafusion::arrow::array::ArrayRef;
use datafusion::arrow::datatypes::{Field, Schema, SchemaRef};
use datafusion::arrow::record_batch::RecordBatch;
use datafusion::arrow::row::{OwnedRow, RowConverter, SortField};
use datafusion::arrow::util::display::{ArrayFormatter, FormatOptions};
use datafusion::catalog::{Session as CatalogSession, TableProvider};
use datafusion::common::{Constraint, Constraints, not_impl_err};
use datafusion::datasource::TableType;
use datafusion::datasource::memory::MemorySourceConfig;
use datafusion::datasource::sink::{DataSink, DataSinkExec};
use datafusion::error::{DataFusionError, Result};
use datafusion::execution::memory_pool::{MemoryConsumer, MemoryPool, MemoryReservation};
use datafusion::execution::{SendableRecordBatchStream, TaskContext};
use datafusion::logical_expr::Expr;
use datafusion::logical_expr::dml::InsertOp;
use datafusion::physical_plan::{DisplayAs, DisplayFormatType, ExecutionPlan};
use futures::StreamExt;

use crate::error::ConstraintViolation;
use crate::memory::BufferCounter;

/// Prefix of the memory consumer that holds rows read for a load until they
/// are published (never `memory::TABLE_CONSUMER_PREFIX`: the rows are not
/// table data yet).
const LOAD_CONSUMER_PREFIX: &str = "load:";

/// A key constraint: column indices and kind.
#[derive(Debug, Clone)]
struct KeyConstraint {
    columns: Vec<usize>,
    primary: bool,
}

/// Mutable state guarded by the writer lock: one set of encoded keys per key
/// constraint, always matching the published rows.
struct KeyState {
    converters: Vec<RowConverter>,
    keys: Vec<HashSet<OwnedRow>>,
}

/// State of an in-memory table, shared by the table provider and its insert
/// sinks.
struct TableInner {
    name: String,
    /// Schema as declared: NOT NULL and primary key columns are non-nullable.
    declared: SchemaRef,
    /// Schema shown to DataFusion and used for stored batches: all columns
    /// nullable, so NOT NULL is enforced (and reported) by `conform`.
    schema: SchemaRef,
    constraints: Constraints,
    key_constraints: Vec<KeyConstraint>,
    defaults: HashMap<String, Expr>,
    /// Published rows. Readers clone the `Arc` (their snapshot); writers
    /// replace it.
    data: RwLock<Arc<Vec<RecordBatch>>>,
    /// Serializes writers and holds key sets.
    writer: Mutex<KeyState>,
    /// Memory held by the published rows, counted against the memory limit
    /// (memory-management spec; memory-limit design D7). Resized only under
    /// the writer lock; released when the table is dropped.
    reservation: MemoryReservation,
    /// The pool `reservation` belongs to; loads reserve their input in it.
    pool: Arc<dyn MemoryPool>,
}

/// An in-memory table (a DataFusion `TableProvider`).
#[derive(Clone)]
pub(crate) struct ScratchTable {
    inner: Arc<TableInner>,
}

impl fmt::Debug for ScratchTable {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ScratchTable")
            .field("name", &self.inner.name)
            .field("schema", &self.inner.schema)
            .finish()
    }
}

impl ScratchTable {
    /// Create an empty table whose data is counted in `pool`. Primary key
    /// columns become NOT NULL.
    pub(crate) fn try_new(
        name: impl Into<String>,
        schema: SchemaRef,
        constraints: Constraints,
        defaults: Vec<(String, Expr)>,
        pool: &Arc<dyn MemoryPool>,
    ) -> Result<Self> {
        let name = name.into();
        let key_constraints: Vec<KeyConstraint> = constraints
            .iter()
            .map(|c| match c {
                Constraint::PrimaryKey(cols) => KeyConstraint {
                    columns: cols.clone(),
                    primary: true,
                },
                Constraint::Unique(cols) => KeyConstraint {
                    columns: cols.clone(),
                    primary: false,
                },
            })
            .collect();
        let primary_columns: HashSet<usize> = key_constraints
            .iter()
            .filter(|k| k.primary)
            .flat_map(|k| k.columns.iter().copied())
            .collect();
        let with_nullability = |nullable: &dyn Fn(usize, &Field) -> bool| {
            let fields: Vec<Field> = schema
                .fields()
                .iter()
                .enumerate()
                .map(|(i, f)| f.as_ref().clone().with_nullable(nullable(i, f)))
                .collect();
            Arc::new(Schema::new_with_metadata(fields, schema.metadata().clone()))
        };
        let declared = with_nullability(&|i, f| f.is_nullable() && !primary_columns.contains(&i));
        let schema = with_nullability(&|_, _| true);

        let converters = key_constraints
            .iter()
            .map(|k| {
                RowConverter::new(
                    k.columns
                        .iter()
                        .map(|&i| SortField::new(schema.field(i).data_type().clone()))
                        .collect(),
                )
            })
            .collect::<std::result::Result<Vec<_>, _>>()?;
        let keys = vec![HashSet::new(); key_constraints.len()];
        let reservation = crate::memory::table_reservation(pool, &name);
        let inner = TableInner {
            name,
            declared,
            schema,
            constraints,
            key_constraints,
            defaults: defaults.into_iter().collect(),
            data: RwLock::new(Arc::new(Vec::new())),
            writer: Mutex::new(KeyState { converters, keys }),
            reservation,
            pool: Arc::clone(pool),
        };
        Ok(Self {
            inner: Arc::new(inner),
        })
    }

    /// The current rows; later writes do not affect the returned snapshot.
    pub(crate) fn snapshot(&self) -> Arc<Vec<RecordBatch>> {
        self.inner.snapshot()
    }

    /// The schema as declared, with NOT NULL columns non-nullable.
    pub(crate) fn declared_schema(&self) -> SchemaRef {
        Arc::clone(&self.inner.declared)
    }

    /// See [`TableInner::append`]; loads use [`Self::insert_stream`] or
    /// [`Self::append_loaded`], which also account for the loaded rows.
    #[cfg(test)]
    pub(crate) fn append(&self, batches: Vec<RecordBatch>, overwrite: bool) -> Result<u64> {
        self.inner.append(batches, overwrite, None)
    }

    /// [`Self::append`] for rows whose memory `buffer` holds while they were
    /// loaded (bulk ingest); the reservation is released just before the
    /// table reserves the same rows, so they are not counted twice.
    pub(crate) fn append_loaded(
        &self,
        batches: Vec<RecordBatch>,
        overwrite: bool,
        buffer: MemoryReservation,
    ) -> Result<u64> {
        self.inner.append(batches, overwrite, Some(buffer))
    }

    /// See [`TableInner::insert_stream`].
    pub(crate) async fn insert_stream(
        &self,
        stream: SendableRecordBatchStream,
        overwrite: bool,
    ) -> Result<u64> {
        self.inner.insert_stream(stream, overwrite).await
    }
}

impl TableInner {
    /// The current rows; later writes do not affect the returned snapshot.
    pub(crate) fn snapshot(&self) -> Arc<Vec<RecordBatch>> {
        let guard = self.data.read().unwrap_or_else(|p| p.into_inner());
        Arc::clone(&guard)
    }

    /// Read `stream` and publish its rows atomically, as [`Self::append`].
    ///
    /// The rows are reserved in the memory pool batch by batch while they are
    /// read, so a load beyond the memory limit fails with `resources` as soon
    /// as it crosses the limit, before the rest of the input is read (and
    /// before it can exhaust physical memory). `append` hands the reserved
    /// bytes over to the table, so the rows are never counted twice.
    pub(crate) async fn insert_stream(
        &self,
        mut stream: SendableRecordBatchStream,
        overwrite: bool,
    ) -> Result<u64> {
        let buffer = MemoryConsumer::new(format!("{LOAD_CONSUMER_PREFIX}{}", self.name))
            .register(&self.pool);
        let mut batches = Vec::new();
        let mut counter = BufferCounter::default();
        while let Some(batch) = stream.next().await {
            let batch = batch?;
            buffer.try_grow(counter.add(&batch))?;
            batches.push(batch);
        }
        self.append(batches, overwrite, Some(buffer))
    }

    /// Validate and publish `batches` atomically. With `overwrite`, they
    /// replace the current rows. `buffer`, if given, holds the batches'
    /// memory while they were read; it is released just before the table
    /// reserves the same rows. Returns the number of rows added.
    pub(crate) fn append(
        &self,
        batches: Vec<RecordBatch>,
        overwrite: bool,
        buffer: Option<MemoryReservation>,
    ) -> Result<u64> {
        let batches = batches
            .into_iter()
            .filter(|b| b.num_rows() > 0)
            .map(|b| self.conform(b))
            .collect::<Result<Vec<_>>>()?;
        let rows: usize = batches.iter().map(RecordBatch::num_rows).sum();

        let mut writer = self.writer.lock().unwrap_or_else(|p| p.into_inner());
        let mut new_keys = Vec::with_capacity(self.key_constraints.len());
        for (i, constraint) in self.key_constraints.iter().enumerate() {
            let existing = if overwrite {
                None
            } else {
                Some(&writer.keys[i])
            };
            new_keys.push(self.check_keys(
                constraint,
                &writer.converters[i],
                existing,
                &batches,
            )?);
        }

        // Reserve memory for the rows the table will hold; the last check.
        // The load buffer goes first, so the rows are not counted twice.
        drop(buffer);
        let added = BufferCounter::size_of(&batches);
        let held = if overwrite {
            added
        } else {
            self.reservation.size() + added
        };
        self.reservation.try_resize(held)?;

        // All checks passed: nothing below can fail, so the write is atomic.
        for (i, keys) in new_keys.into_iter().enumerate() {
            if overwrite {
                writer.keys[i] = keys;
            } else {
                writer.keys[i].extend(keys);
            }
        }
        let mut data = self.data.write().unwrap_or_else(|p| p.into_inner());
        let mut published = if overwrite {
            Vec::new()
        } else {
            data.as_ref().clone()
        };
        published.extend(batches);
        *data = Arc::new(published);
        Ok(rows as u64)
    }

    /// Check NOT NULL columns and give the batch the table's schema.
    fn conform(&self, batch: RecordBatch) -> Result<RecordBatch> {
        for (i, field) in self.declared.fields().iter().enumerate() {
            if !field.is_nullable() && batch.column(i).null_count() > 0 {
                return Err(ConstraintViolation(format!(
                    "NULL value in column {} violates NOT NULL constraint on table {}",
                    field.name(),
                    self.name
                ))
                .into_datafusion());
            }
        }
        Ok(RecordBatch::try_new(
            Arc::clone(&self.schema),
            batch.columns().to_vec(),
        )?)
    }

    /// Encode the keys of `batches`, rejecting duplicates among them and
    /// against `existing`. Keys containing NULL (UNIQUE only) are skipped.
    fn check_keys(
        &self,
        constraint: &KeyConstraint,
        converter: &RowConverter,
        existing: Option<&HashSet<OwnedRow>>,
        batches: &[RecordBatch],
    ) -> Result<HashSet<OwnedRow>> {
        let mut seen = HashSet::new();
        for batch in batches {
            let columns: Vec<ArrayRef> = constraint
                .columns
                .iter()
                .map(|&i| Arc::clone(batch.column(i)))
                .collect();
            let rows = converter.convert_columns(&columns)?;
            for (row_index, row) in rows.iter().enumerate() {
                if columns.iter().any(|c| c.is_null(row_index)) {
                    continue;
                }
                let duplicate =
                    existing.is_some_and(|e| e.contains(&row.owned())) || !seen.insert(row.owned());
                if duplicate {
                    return Err(self.duplicate_key_error(constraint, &columns, row_index));
                }
            }
        }
        Ok(seen)
    }

    fn duplicate_key_error(
        &self,
        constraint: &KeyConstraint,
        columns: &[ArrayRef],
        row: usize,
    ) -> DataFusionError {
        let names: Vec<&str> = constraint
            .columns
            .iter()
            .map(|&i| self.schema.field(i).name().as_str())
            .collect();
        let options = FormatOptions::default().with_null("NULL");
        let values: Vec<String> = columns
            .iter()
            .map(|c| {
                ArrayFormatter::try_new(c.as_ref(), &options)
                    .map(|f| f.value(row).to_string())
                    .unwrap_or_else(|_| "?".into())
            })
            .collect();
        let kind = if constraint.primary {
            "PRIMARY KEY"
        } else {
            "UNIQUE"
        };
        ConstraintViolation(format!(
            "duplicate key ({}) = ({}) violates {kind} constraint on table {}",
            names.join(", "),
            values.join(", "),
            self.name
        ))
        .into_datafusion()
    }
}

#[async_trait]
impl TableProvider for ScratchTable {
    fn schema(&self) -> SchemaRef {
        Arc::clone(&self.inner.schema)
    }

    fn constraints(&self) -> Option<&Constraints> {
        Some(&self.inner.constraints)
    }

    fn table_type(&self) -> TableType {
        TableType::Base
    }

    fn get_column_default(&self, column: &str) -> Option<&Expr> {
        self.inner.defaults.get(column)
    }

    async fn scan(
        &self,
        state: &dyn CatalogSession,
        projection: Option<&[usize]>,
        _filters: &[Expr],
        _limit: Option<usize>,
    ) -> Result<Arc<dyn ExecutionPlan>> {
        let snapshot = self.snapshot();
        let target = state.config().target_partitions().max(1);
        let n = target.min(snapshot.len()).max(1);
        let mut partitions: Vec<Vec<RecordBatch>> = vec![Vec::new(); n];
        for (i, batch) in snapshot.iter().enumerate() {
            partitions[i % n].push(batch.clone());
        }
        Ok(MemorySourceConfig::try_new_exec(
            &partitions,
            Arc::clone(&self.inner.schema),
            projection.map(<[usize]>::to_vec),
        )?)
    }

    async fn insert_into(
        &self,
        _state: &dyn CatalogSession,
        input: Arc<dyn ExecutionPlan>,
        insert_op: InsertOp,
    ) -> Result<Arc<dyn ExecutionPlan>> {
        let overwrite = match insert_op {
            InsertOp::Append => false,
            InsertOp::Overwrite => true,
            InsertOp::Replace => return not_impl_err!("REPLACE INTO is not supported"),
        };
        let sink = InsertSink {
            schema: Arc::clone(&self.inner.schema),
            table: Arc::clone(&self.inner),
            overwrite,
        };
        Ok(Arc::new(DataSinkExec::new(input, Arc::new(sink), None)))
    }
}

/// The schema users declared for a table: for scratchdb tables this carries
/// NOT NULL as non-nullable columns; other providers report their own schema.
pub(crate) fn declared_schema(provider: &dyn TableProvider) -> SchemaRef {
    match (provider as &dyn std::any::Any).downcast_ref::<ScratchTable>() {
        Some(table) => table.declared_schema(),
        None => provider.schema(),
    }
}

/// Collects the whole insert input, then validates and publishes it in one
/// step, so a failing statement leaves the table unchanged.
struct InsertSink {
    table: Arc<TableInner>,
    schema: SchemaRef,
    overwrite: bool,
}

impl fmt::Debug for InsertSink {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("InsertSink")
            .field("table", &self.table.name)
            .finish()
    }
}

impl DisplayAs for InsertSink {
    fn fmt_as(&self, _t: DisplayFormatType, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "InsertSink: table={}", self.table.name)
    }
}

#[async_trait]
impl DataSink for InsertSink {
    fn schema(&self) -> &SchemaRef {
        &self.schema
    }

    async fn write_all(
        &self,
        data: SendableRecordBatchStream,
        _context: &Arc<TaskContext>,
    ) -> Result<u64> {
        self.table.insert_stream(data, self.overwrite).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use datafusion::arrow::array::Int32Array;
    use datafusion::arrow::datatypes::DataType;
    use datafusion::execution::memory_pool::{GreedyMemoryPool, UnboundedMemoryPool};
    use datafusion::physical_plan::stream::RecordBatchStreamAdapter;
    use datafusion::prelude::SessionContext;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn int_table(constraints: Constraints) -> ScratchTable {
        let schema = Arc::new(Schema::new(vec![Field::new("a", DataType::Int32, true)]));
        let pool: Arc<dyn MemoryPool> = Arc::new(UnboundedMemoryPool::default());
        ScratchTable::try_new("t", schema, constraints, vec![], &pool)
            .unwrap_or_else(|e| panic!("{e}"))
    }

    fn batch(table: &ScratchTable, values: Vec<Option<i32>>) -> RecordBatch {
        RecordBatch::try_new(
            table.schema(),
            vec![Arc::new(Int32Array::from(values)) as ArrayRef],
        )
        .unwrap_or_else(|e| panic!("{e}"))
    }

    fn rows(batches: &[RecordBatch]) -> usize {
        batches.iter().map(RecordBatch::num_rows).sum()
    }

    // table-storage — Snapshot reads: Insert during a scan
    #[tokio::test]
    async fn planned_scan_ignores_later_inserts() {
        let table = int_table(Constraints::default());
        let three = batch(&table, vec![Some(1), Some(2), Some(3)]);
        table
            .append(vec![three], false)
            .unwrap_or_else(|e| panic!("{e}"));

        let ctx = SessionContext::new();
        let plan = table
            .scan(&ctx.state(), None, &[], None)
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        let two = batch(&table, vec![Some(4), Some(5)]);
        table
            .append(vec![two], false)
            .unwrap_or_else(|e| panic!("{e}"));

        let scanned = datafusion::physical_plan::collect(plan, ctx.task_ctx())
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(rows(&scanned), 3);
        assert_eq!(rows(&table.snapshot()), 5);
    }

    #[test]
    fn failed_append_publishes_nothing() {
        let table = int_table(Constraints::new_unverified(vec![Constraint::PrimaryKey(
            vec![0],
        )]));
        let ok = batch(&table, vec![Some(1)]);
        table
            .append(vec![ok], false)
            .unwrap_or_else(|e| panic!("{e}"));
        let dup = batch(&table, vec![Some(2), Some(1)]);
        assert!(table.append(vec![dup], false).is_err());
        assert_eq!(rows(&table.snapshot()), 1);
        // The rejected key 2 was not recorded either.
        let two = batch(&table, vec![Some(2)]);
        assert!(table.append(vec![two], false).is_ok());
    }

    #[test]
    fn overwrite_replaces_rows_and_keys() {
        let table = int_table(Constraints::new_unverified(vec![Constraint::Unique(vec![
            0,
        ])]));
        let first = batch(&table, vec![Some(1), Some(2)]);
        table
            .append(vec![first], false)
            .unwrap_or_else(|e| panic!("{e}"));
        let again = batch(&table, vec![Some(1)]);
        table
            .append(vec![again], true)
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(rows(&table.snapshot()), 1);
        let two = batch(&table, vec![Some(2)]);
        assert!(table.append(vec![two], false).is_ok());
    }

    #[test]
    fn append_beyond_the_memory_limit_publishes_nothing() {
        let schema = Arc::new(Schema::new(vec![Field::new("a", DataType::Int32, true)]));
        let constraints = Constraints::new_unverified(vec![Constraint::PrimaryKey(vec![0])]);
        let pool: Arc<dyn MemoryPool> = Arc::new(GreedyMemoryPool::new(4096));
        let table = ScratchTable::try_new("t", schema, constraints, vec![], &pool)
            .unwrap_or_else(|e| panic!("{e}"));
        let small = batch(&table, vec![Some(1)]);
        let small_size = BufferCounter::size_of(std::slice::from_ref(&small));
        table
            .append(vec![small], false)
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(pool.reserved(), small_size);

        let big = batch(&table, (2..2000).map(Some).collect());
        let err = table.append(vec![big], false).err();
        assert!(
            matches!(err, Some(DataFusionError::ResourcesExhausted(_))),
            "{err:?}"
        );
        assert_eq!(rows(&table.snapshot()), 1);
        assert_eq!(pool.reserved(), small_size);
        // The rejected keys were not recorded.
        let two = batch(&table, vec![Some(2)]);
        assert!(table.append(vec![two], false).is_ok());

        // Overwrite holds only the new rows; dropping the table frees them.
        let three = batch(&table, vec![Some(3)]);
        let three_size = BufferCounter::size_of(std::slice::from_ref(&three));
        table
            .append(vec![three], true)
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(pool.reserved(), three_size);
        drop(table);
        assert_eq!(pool.reserved(), 0);
    }

    /// `count` batches of 1000 integers each, as a stream that counts how
    /// many batches were pulled from it.
    fn counted_stream(
        table: &ScratchTable,
        count: usize,
        pulled: &Arc<AtomicUsize>,
    ) -> SendableRecordBatchStream {
        let batches: Vec<RecordBatch> = (0..count)
            .map(|_| batch(table, (0..1000).map(Some).collect()))
            .collect();
        let pulled = Arc::clone(pulled);
        let stream = futures::stream::iter(batches).map(move |b| {
            pulled.fetch_add(1, Ordering::SeqCst);
            Ok(b)
        });
        Box::pin(RecordBatchStreamAdapter::new(table.schema(), stream))
    }

    fn limited_table(limit: usize) -> (ScratchTable, Arc<dyn MemoryPool>) {
        let schema = Arc::new(Schema::new(vec![Field::new("a", DataType::Int32, true)]));
        let pool: Arc<dyn MemoryPool> = Arc::new(GreedyMemoryPool::new(limit));
        let table = ScratchTable::try_new("t", schema, Constraints::default(), vec![], &pool)
            .unwrap_or_else(|e| panic!("{e}"));
        (table, pool)
    }

    // memory-management — Table data counts against the limit: a load beyond
    // the limit fails when it crosses the limit, not after reading all input.
    #[tokio::test]
    async fn load_beyond_the_memory_limit_stops_reading() {
        let (table, pool) = limited_table(16 * 1024);
        let one = BufferCounter::size_of(&[batch(&table, (0..1000).map(Some).collect())]);
        let fits = 16 * 1024 / one;
        let pulled = Arc::new(AtomicUsize::new(0));

        let stream = counted_stream(&table, 100, &pulled);
        let err = table.insert_stream(stream, false).await.err();

        assert!(
            matches!(err, Some(DataFusionError::ResourcesExhausted(_))),
            "{err:?}"
        );
        assert_eq!(pulled.load(Ordering::SeqCst), fits + 1);
        assert_eq!(rows(&table.snapshot()), 0);
        assert_eq!(pool.reserved(), 0);
    }

    // memory-management — Table data counts against the limit: rows read for
    // a load are counted once, so a load of more than half the limit fits.
    #[tokio::test]
    async fn load_within_the_limit_is_counted_once() {
        let probe = limited_table(usize::MAX).0;
        let size = 10 * BufferCounter::size_of(&[batch(&probe, (0..1000).map(Some).collect())]);
        let (table, pool) = limited_table(size * 3 / 2);
        let pulled = Arc::new(AtomicUsize::new(0));

        let stream = counted_stream(&table, 10, &pulled);
        let added = table
            .insert_stream(stream, false)
            .await
            .unwrap_or_else(|e| panic!("{e}"));

        assert_eq!(added, 10_000);
        assert_eq!(rows(&table.snapshot()), 10_000);
        assert_eq!(pool.reserved(), size);
    }
}
