//! Bulk ingest of Arrow record batches into a table (flight-sql spec "Bulk
//! ingest"; flight-sql-metadata-ingest design D4–D6).
//!
//! The load is all-or-nothing: batches are buffered under a memory
//! reservation, converted to the table's column types with one DataFusion
//! projection, and published with the same atomic `append` an `INSERT` uses.

use std::any::Any;
use std::collections::HashSet;
use std::sync::Arc;

use datafusion::arrow::datatypes::{DataType, Field, Schema, SchemaRef, TimeUnit};
use datafusion::arrow::record_batch::{RecordBatch, RecordBatchOptions};
use datafusion::catalog::{SchemaProvider, TableProvider};
use datafusion::common::{Column, Constraints, DFSchema, ScalarValue};
use datafusion::datasource::TableType;
use datafusion::execution::memory_pool::MemoryConsumer;
use datafusion::logical_expr::{Expr, cast, lit};
use futures::{Stream, StreamExt};

use crate::catalog_info::is_system_schema;
use crate::database::{CATALOG, DEFAULT_SCHEMA};
use crate::error::{Error, ErrorCategory, Result};
use crate::memory::BufferCounter;
use crate::session::Session;
use crate::table::ScratchTable;
use crate::types::sql_type_name;

/// What to do when the target table does not exist.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IfMissing {
    /// Create it from the stream's schema.
    Create,
    /// Fail with `binding`.
    Fail,
}

/// What to do when the target table exists.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IfExists {
    /// Fail with `binding`.
    Fail,
    /// Add the rows to it.
    Append,
    /// Drop it and create it from the stream's schema.
    Replace,
}

/// The table to load into.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IngestTarget {
    /// Schema name; `public` when `None`.
    pub schema: Option<String>,
    /// Table name, used exactly as given.
    pub table: String,
}

fn binding(message: String) -> Error {
    Error::new(ErrorCategory::Binding, message)
}

/// Name of the memory consumer that holds buffered ingest data.
const INGEST_CONSUMER: &str = "ingest";

/// Whether a table column can hold values of `data_type` (design D5).
fn storable(data_type: &DataType) -> bool {
    use DataType as D;
    match data_type {
        D::Boolean
        | D::Int8
        | D::Int16
        | D::Int32
        | D::Int64
        | D::UInt8
        | D::UInt16
        | D::UInt32
        | D::UInt64
        | D::Float32
        | D::Float64
        | D::Decimal32(..)
        | D::Decimal64(..)
        | D::Decimal128(..)
        | D::Decimal256(..)
        | D::Utf8
        | D::LargeUtf8
        | D::Utf8View
        | D::Binary
        | D::LargeBinary
        | D::BinaryView
        | D::FixedSizeBinary(_)
        | D::Date32
        | D::Date64
        | D::Time32(_)
        | D::Time64(_)
        | D::Timestamp(..)
        | D::Interval(_) => true,
        D::List(f) | D::LargeList(f) | D::ListView(f) | D::LargeListView(f) => {
            storable(f.data_type())
        }
        D::FixedSizeList(f, _) => storable(f.data_type()),
        D::Dictionary(_, value) => storable(value),
        D::RunEndEncoded(_, value) => storable(value.data_type()),
        _ => false,
    }
}

impl Session {
    /// The column type a table created from `field` gets: the type `CREATE
    /// TABLE` gives the field's SQL type name, except that timestamps with a
    /// time zone keep it (design D5).
    async fn column_type(&self, field: &Field) -> Result<DataType> {
        let data_type = field.data_type();
        if !storable(data_type) {
            return Err(Error::new(
                ErrorCategory::Type,
                format!(
                    "column '{}' has type {data_type}, which a table cannot store",
                    field.name()
                ),
            ));
        }
        if let DataType::Timestamp(_, Some(tz)) = data_type {
            return Ok(DataType::Timestamp(TimeUnit::Nanosecond, Some(tz.clone())));
        }
        let name = sql_type_name(data_type);
        let plan = self
            .context()
            .state()
            .create_logical_plan(&format!("SELECT CAST(NULL AS {name}) AS c"))
            .await
            .map_err(|e| {
                Error::new(
                    ErrorCategory::Type,
                    format!(
                        "column '{}' has type {data_type}, which a table cannot store: {}",
                        field.name(),
                        Error::from(e).message
                    ),
                )
            })?;
        Ok(plan.schema().field(0).data_type().clone())
    }

    /// Load `batches` (all of schema `schema`) into the target table, all or
    /// nothing; the number of rows loaded.
    pub async fn ingest(
        &self,
        target: IngestTarget,
        if_missing: IfMissing,
        if_exists: IfExists,
        schema: SchemaRef,
        batches: impl Stream<Item = Result<RecordBatch>> + Send,
    ) -> Result<u64> {
        // 1. Resolve the target before reading any data.
        let schema_name = target
            .schema
            .clone()
            .unwrap_or_else(|| DEFAULT_SCHEMA.to_string());
        let table_name = target.table.clone();
        if table_name.is_empty() {
            return Err(binding("the table name is empty".into()));
        }
        let qualified = format!("{schema_name}.{table_name}");
        if is_system_schema(&schema_name) {
            return Err(binding(format!("schema '{schema_name}' is read-only")));
        }
        let provider = self
            .context()
            .catalog(CATALOG)
            .and_then(|c| c.schema(&schema_name))
            .ok_or_else(|| binding(format!("schema '{schema_name}' does not exist")))?;
        let existing = existing_table(provider.as_ref(), &table_name, &qualified).await?;
        let append_to = match (&existing, if_missing, if_exists) {
            (None, IfMissing::Fail, _) => {
                return Err(binding(format!("table '{qualified}' does not exist")));
            }
            (Some(_), _, IfExists::Fail) => {
                return Err(binding(format!("table '{qualified}' already exists")));
            }
            (Some((table, _)), _, IfExists::Append) => Some(table.clone()),
            _ => None,
        };
        check_unique_names(&schema)?;

        // 2. Plan the columns: the existing table, or a new one.
        let (table, created) = match append_to {
            Some(table) => {
                let declared = table.declared_schema();
                if let Some(extra) = schema
                    .fields()
                    .iter()
                    .find(|f| declared.field_with_name(f.name()).is_err())
                {
                    return Err(binding(format!(
                        "column '{}' does not exist in table '{qualified}'",
                        extra.name()
                    )));
                }
                (table, false)
            }
            None => {
                let mut fields = Vec::with_capacity(schema.fields().len());
                for field in schema.fields() {
                    let data_type = self.column_type(field).await?;
                    fields.push(Field::new(field.name(), data_type, field.is_nullable()));
                }
                let pool = Arc::clone(&self.context().runtime_env().memory_pool);
                let table = ScratchTable::try_new(
                    table_name.clone(),
                    Arc::new(Schema::new(fields)),
                    Constraints::default(),
                    vec![],
                    &pool,
                )?;
                (table, true)
            }
        };

        // 3. Buffer the stream; the buffer counts against the memory limit.
        let pool = Arc::clone(&self.context().runtime_env().memory_pool);
        let reservation = MemoryConsumer::new(INGEST_CONSUMER).register(&pool);
        let mut buffered = Vec::new();
        let mut counter = BufferCounter::default();
        let mut batches = std::pin::pin!(batches);
        while let Some(batch) = batches.next().await {
            let batch = batch?;
            reservation.try_grow(counter.add(&batch))?;
            buffered.push(batch);
        }

        // 4. Convert to the table's column types, as INSERT casts.
        let converted = self.convert(&table, &schema, buffered)?;

        // 5. Publish: recheck the catalog, then append atomically.
        let current = existing_table(provider.as_ref(), &table_name, &qualified).await?;
        let unchanged = match (&existing, &current) {
            (None, None) => true,
            (Some((_, a)), Some((_, b))) => same_provider(a, b),
            _ => false,
        };
        if !unchanged {
            return Err(binding(format!(
                "table '{qualified}' was changed by another session during the load"
            )));
        }
        // The buffer's reservation is handed to the table, which releases it
        // just before reserving the same rows, so they are not counted twice.
        let rows = table.append_loaded(converted, false, reservation)?;
        if created {
            if current.is_some() {
                provider.deregister_table(&table_name)?;
            }
            provider.register_table(table_name, Arc::new(table))?;
        }
        Ok(rows)
    }

    /// Project `batches` onto the columns of `table` (design D6), one output
    /// batch per input batch.
    ///
    /// The expressions are evaluated batch by batch, not through a
    /// `DataFrame`: a plan re-slices large batches to the session's batch
    /// size, and every slice reports the memory of the whole buffer it shares,
    /// so the table would reserve the data many times over.
    fn convert(
        &self,
        table: &ScratchTable,
        schema: &SchemaRef,
        batches: Vec<RecordBatch>,
    ) -> Result<Vec<RecordBatch>> {
        let declared = table.declared_schema();
        let input = DFSchema::try_from(Arc::clone(schema))?;
        let mut exprs = Vec::with_capacity(declared.fields().len());
        let mut fields = Vec::with_capacity(declared.fields().len());
        for field in declared.fields() {
            let name = field.name();
            let ty = field.data_type().clone();
            let expr = if schema.field_with_name(name).is_ok() {
                cast(Expr::Column(Column::new_unqualified(name)), ty.clone())
            } else if let Some(default) = table.get_column_default(name) {
                cast(default.clone(), ty.clone())
            } else {
                lit(ScalarValue::try_from(&ty)?)
            };
            exprs.push(self.context().create_physical_expr(expr, &input)?);
            fields.push(Field::new(name, ty, true));
        }
        let output = Arc::new(Schema::new(fields));
        batches
            .into_iter()
            .map(|batch| {
                let rows = batch.num_rows();
                let columns = exprs
                    .iter()
                    .map(|e| e.evaluate(&batch)?.into_array(rows))
                    .collect::<datafusion::common::Result<Vec<_>>>()?;
                Ok(RecordBatch::try_new_with_options(
                    Arc::clone(&output),
                    columns,
                    &RecordBatchOptions::new().with_row_count(Some(rows)),
                )?)
            })
            .collect()
    }
}

/// The table `name` in `provider`, as a scratchdb table and as registered;
/// `None` when missing. Views and other objects fail with `binding`.
async fn existing_table(
    provider: &dyn SchemaProvider,
    name: &str,
    qualified: &str,
) -> Result<Option<(ScratchTable, Arc<dyn TableProvider>)>> {
    if !provider.table_exist(name) {
        return Ok(None);
    }
    let Some(registered) = provider.table(name).await? else {
        return Ok(None);
    };
    if registered.table_type() == TableType::View {
        return Err(binding(format!("'{qualified}' is a view")));
    }
    match (registered.as_ref() as &dyn Any).downcast_ref::<ScratchTable>() {
        Some(table) => Ok(Some((table.clone(), registered))),
        None => Err(binding(format!("cannot load into '{qualified}'"))),
    }
}

fn same_provider(a: &Arc<dyn TableProvider>, b: &Arc<dyn TableProvider>) -> bool {
    std::ptr::addr_eq(Arc::as_ptr(a), Arc::as_ptr(b))
}

fn check_unique_names(schema: &Schema) -> Result<()> {
    let mut seen = HashSet::new();
    for field in schema.fields() {
        if !seen.insert(field.name().as_str()) {
            return Err(binding(format!(
                "column '{}' is given more than once",
                field.name()
            )));
        }
    }
    Ok(())
}
