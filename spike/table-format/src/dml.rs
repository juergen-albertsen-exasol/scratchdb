//! Copy-on-write DELETE and table replace.
//!
//! DELETE uses upstream `iceberg::cow_rewrite` (merged, #2752) to plan the
//! candidate files from the predicate, read them and write the surviving
//! rows; the predicate is evaluated per batch by DataFusion. The commit is
//! ours ([`crate::replace_files`]).

use std::sync::Arc;

use datafusion::arrow::array::{Array, BooleanArray, RecordBatch};
use datafusion::arrow::compute::kernels::boolean::not;
use datafusion::arrow::compute::{filter_record_batch, prep_null_mask_filter};
use datafusion::common::DFSchema;
use datafusion::logical_expr::simplify::SimplifyContext;
use datafusion::optimizer::simplify_expressions::ExprSimplifier;
use datafusion::physical_expr::PhysicalExpr;
use datafusion::prelude::SessionContext;
use futures::TryStreamExt;
use iceberg::arrow::schema_to_arrow_schema;
use iceberg::cow_rewrite::{CowBatchRewrite, CowBatchRewriter, CowRewriteBuilder};
use iceberg::spec::{DataFile, DataFileFormat};
use iceberg::table::Table;
use iceberg::writer::base_writer::data_file_writer::DataFileWriterBuilder;
use iceberg::writer::file_writer::ParquetWriterBuilder;
use iceberg::writer::file_writer::location_generator::{
    DefaultFileNameGenerator, DefaultLocationGenerator,
};
use iceberg::writer::file_writer::rolling_writer::RollingFileWriterBuilder;
use iceberg::writer::{IcebergWriter, IcebergWriterBuilder};
use iceberg::{Catalog, Error, ErrorKind, Result, TableIdent};
use iceberg_datafusion::read::convert_filters_to_predicate;
use uuid::Uuid;

use crate::catalog::FileCatalog;
use crate::replace_files::replace_files;

/// Outcome of a DELETE.
#[derive(Debug, PartialEq, Eq)]
pub struct DeleteStats {
    pub deleted_rows: u64,
    pub candidate_files: usize,
    pub rewritten_files: usize,
}

/// `DELETE FROM <table> WHERE <predicate_sql>`, copy-on-write.
pub async fn delete_where(
    catalog: &FileCatalog,
    ident: &TableIdent,
    predicate_sql: &str,
) -> Result<DeleteStats> {
    let table = catalog.load_table(ident).await?;
    let arrow_schema = Arc::new(schema_to_arrow_schema(table.metadata().current_schema())?);
    let df_schema = DFSchema::try_from(arrow_schema.as_ref().clone()).map_err(df_err)?;
    let ctx = SessionContext::new();
    let expr = ctx.parse_sql_expr(predicate_sql, &df_schema).map_err(df_err)?;
    // Simplify as the planner would (e.g. BETWEEN becomes >= AND <=, which
    // the iceberg predicate conversion understands).
    let simplify = SimplifyContext::default().with_schema(Arc::new(df_schema.clone()));
    let expr = ExprSimplifier::new(simplify).simplify(expr).map_err(df_err)?;
    let physical = ctx.create_physical_expr(expr.clone(), &df_schema).map_err(df_err)?;

    let mut builder = CowRewriteBuilder::new(&table).with_rewriter(Arc::new(DeleteRows(physical)));
    // File planning prunes by manifest statistics when the predicate converts.
    if let Some(predicate) = convert_filters_to_predicate(&[expr]) {
        builder = builder.with_predicate(predicate);
    }
    let result = builder.rewrite().await?;
    if result.has_changes() {
        replace_files(catalog, &table, &result.removed_data_files, result.added_data_files).await?;
    }
    Ok(DeleteStats {
        deleted_rows: result.stats.input_rows - result.stats.output_rows
            - result.unchanged_data_files.iter().map(|f| f.record_count()).sum::<u64>(),
        candidate_files: result.stats.candidate_files,
        rewritten_files: result.stats.rewritten_files,
    })
}

struct DeleteRows(Arc<dyn PhysicalExpr>);

impl CowBatchRewriter for DeleteRows {
    fn rewrite_batch(&self, batch: RecordBatch) -> Result<CowBatchRewrite> {
        let matches = self
            .0
            .evaluate(&batch)
            .and_then(|v| v.into_array(batch.num_rows()))
            .map_err(df_err)?;
        let matches = matches
            .as_any()
            .downcast_ref::<BooleanArray>()
            .ok_or_else(|| Error::new(ErrorKind::DataInvalid, "predicate is not boolean"))?;
        // Rows where the predicate is NULL are kept, as in SQL.
        let keep = match matches.nulls() {
            Some(_) => not(&prep_null_mask_filter(matches)),
            None => not(matches),
        }
        .map_err(arrow_err)?;
        let deleted = batch.num_rows() - keep.true_count();
        let output = filter_record_batch(&batch, &keep).map_err(arrow_err)?;
        Ok(CowBatchRewrite {
            output: (output.num_rows() > 0).then_some(output),
            changed: deleted > 0,
        })
    }
}

/// Replaces all rows of the table with `batches` in one commit (as
/// `CREATE OR REPLACE TABLE ... AS` with an unchanged schema, or
/// `TRUNCATE` + `INSERT` atomically).
pub async fn replace_contents(
    catalog: &FileCatalog,
    ident: &TableIdent,
    batches: Vec<RecordBatch>,
) -> Result<Table> {
    let table = catalog.load_table(ident).await?;
    let live = live_data_files(&table).await?;
    let added = write_data_files(&table, batches).await?;
    replace_files(catalog, &table, &live, added).await
}

/// Writes `batches` as Parquet data files of `table` (not committed).
pub async fn write_data_files(table: &Table, batches: Vec<RecordBatch>) -> Result<Vec<DataFile>> {
    let props = table.metadata().table_properties();
    let parquet = ParquetWriterBuilder::from_table_properties(
        &props,
        table.metadata().current_schema().clone(),
    )?;
    let rolling = RollingFileWriterBuilder::new(
        parquet,
        props.write_target_file_size_bytes()?,
        table.file_io().clone(),
        DefaultLocationGenerator::new(table.metadata())?,
        DefaultFileNameGenerator::new(format!("w-{}", Uuid::now_v7()), None, DataFileFormat::Parquet),
    );
    let mut writer = DataFileWriterBuilder::new(rolling).build(None).await?;
    for batch in batches {
        writer.write(batch).await?;
    }
    writer.close().await
}

/// All live data files of the current snapshot.
pub async fn live_data_files(table: &Table) -> Result<Vec<DataFile>> {
    let Some(snapshot) = table.metadata().current_snapshot() else {
        return Ok(vec![]);
    };
    let list = table.manifest_list_reader(snapshot).load().await?;
    let mut files = vec![];
    for manifest_file in list.entries() {
        let manifest = table.manifest_reader().read(manifest_file).await?;
        files.extend(
            manifest
                .entries()
                .iter()
                .filter(|e| e.is_alive())
                .map(|e| e.data_file().clone()),
        );
    }
    Ok(files)
}

/// Paths of the data files a scan with `filter` would read (iceberg's
/// file-level pruning by manifest statistics).
pub async fn planned_files(table: &Table, filter: Option<iceberg::expr::Predicate>) -> Result<Vec<String>> {
    let mut scan = table.scan();
    if let Some(filter) = filter {
        scan = scan.with_filter(filter);
    }
    scan.build()?
        .plan_files()
        .await?
        .map_ok(|t| t.data_file_path().to_string())
        .try_collect()
        .await
}

fn df_err(e: datafusion::error::DataFusionError) -> Error {
    Error::new(ErrorKind::Unexpected, "DataFusion").with_source(e)
}

fn arrow_err(e: datafusion::arrow::error::ArrowError) -> Error {
    Error::new(ErrorKind::Unexpected, "arrow").with_source(e)
}
