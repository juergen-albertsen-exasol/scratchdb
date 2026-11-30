//! Parquet access: files by path in `FROM`, and the `read_parquet` table
//! function (see the parquet-reader spec).

use std::fs::File;
use std::io;
use std::path::Path;
use std::sync::Arc;

use async_trait::async_trait;
use datafusion::arrow::datatypes::SchemaRef;
use datafusion::catalog::{TableFunctionArgs, TableFunctionImpl, TableProvider, UrlTableFactory};
use datafusion::common::{ScalarValue, plan_err};
use datafusion::datasource::file_format::parquet::ParquetFormat;
use datafusion::datasource::listing::{
    ListingOptions, ListingTable, ListingTableConfig, ListingTableUrl,
};
use datafusion::error::{DataFusionError, Result};
use datafusion::logical_expr::Expr;
use datafusion::parquet::arrow::arrow_reader::ParquetRecordBatchReaderBuilder;

/// Name of the table function.
pub(crate) const READ_PARQUET: &str = "read_parquet";

fn is_parquet_path(path: &str) -> bool {
    path.to_ascii_lowercase().ends_with(".parquet")
}

fn not_found(msg: String) -> DataFusionError {
    DataFusionError::IoError(io::Error::new(io::ErrorKind::NotFound, msg))
}

/// Resolves quoted table names that are Parquet paths (`FROM 'x.parquet'`).
/// Other names return `None`, so they surface as "table not found".
#[derive(Debug, Default)]
pub(crate) struct ParquetUrlTableFactory;

#[async_trait]
impl UrlTableFactory for ParquetUrlTableFactory {
    async fn try_new(&self, url: &str) -> Result<Option<Arc<dyn TableProvider>>> {
        if !is_parquet_path(url) {
            return Ok(None);
        }
        read_parquet_table(url).map(|t| Some(Arc::new(t) as Arc<dyn TableProvider>))
    }
}

/// `read_parquet('<path or glob>')`.
#[derive(Debug, Default)]
pub(crate) struct ReadParquet;

impl TableFunctionImpl for ReadParquet {
    fn call_with_args(&self, args: TableFunctionArgs) -> Result<Arc<dyn TableProvider>> {
        let pattern = match args.exprs() {
            [Expr::Literal(ScalarValue::Utf8(Some(s)), _)]
            | [Expr::Literal(ScalarValue::Utf8View(Some(s)), _)]
            | [Expr::Literal(ScalarValue::LargeUtf8(Some(s)), _)] => s.clone(),
            _ => {
                return plan_err!(
                    "{READ_PARQUET} expects exactly one string argument: a file path or glob pattern"
                );
            }
        };
        read_parquet_table(&pattern).map(|t| Arc::new(t) as Arc<dyn TableProvider>)
    }
}

fn read_parquet_table(pattern: &str) -> Result<ListingTable> {
    let entries = glob::glob(pattern)
        .map_err(|e| DataFusionError::Plan(format!("invalid pattern '{pattern}': {e}")))?;
    let mut files = Vec::new();
    for entry in entries {
        let path = entry.map_err(|e| DataFusionError::IoError(e.into()))?;
        if path.is_file() {
            files.push(path);
        }
    }
    files.sort();
    let has_wildcards = pattern.contains(['*', '?', '[']);
    if files.is_empty() && !has_wildcards {
        return Err(not_found(format!("file not found: '{pattern}'")));
    }
    if files.is_empty() {
        return Err(not_found(format!("no files match '{pattern}'")));
    }

    let schema = file_schema(&files[0])?;
    for file in &files[1..] {
        let other = file_schema(file)?;
        if other.fields() != schema.fields() {
            return plan_err!(
                "files matched by '{pattern}' have different schemas: '{}' differs from '{}'",
                file.display(),
                files[0].display()
            );
        }
    }

    let urls = files
        .iter()
        .map(|f| ListingTableUrl::parse(f.to_string_lossy()))
        .collect::<Result<Vec<_>>>()?;
    let options = ListingOptions::new(Arc::new(ParquetFormat::default())).with_file_extension("");
    let config = ListingTableConfig::new_with_multi_paths(urls)
        .with_listing_options(options)
        .with_schema(schema);
    ListingTable::try_new(config)
}

/// Read the Arrow schema from a Parquet file's footer.
fn file_schema(path: &Path) -> Result<SchemaRef> {
    let file = File::open(path).map_err(|e| {
        DataFusionError::IoError(io::Error::new(
            e.kind(),
            format!("cannot open '{}': {e}", path.display()),
        ))
    })?;
    let builder = ParquetRecordBatchReaderBuilder::try_new(file).map_err(|e| {
        DataFusionError::ParquetError(Box::new(
            datafusion::parquet::errors::ParquetError::General(format!(
                "'{}' is not a valid Parquet file: {e}",
                path.display()
            )),
        ))
    })?;
    // Metadata (e.g. the embedded Arrow schema) is irrelevant for comparisons.
    Ok(Arc::new(
        builder
            .schema()
            .as_ref()
            .clone()
            .with_metadata(std::collections::HashMap::new()),
    ))
}
