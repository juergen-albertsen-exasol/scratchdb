//! Read path (b): iceberg plans the files, DataFusion reads them.
//!
//! iceberg prunes data files by manifest statistics (`plan_files`); the
//! surviving files are scanned by DataFusion's own Parquet reader through its
//! `ObjectStore`, which prunes row groups and pages. This is the path the 4c
//! Parquet byte cache (an `ObjectStore` layer) assumes. Valid only for
//! scratchdb's tables: no delete files (copy-on-write) and column names that
//! match the files (no renames in the spike).

use std::sync::Arc;

use async_trait::async_trait;
use datafusion::arrow::datatypes::SchemaRef;
use datafusion::catalog::{Session, TableProvider};
use datafusion::datasource::TableType;
use datafusion::error::{DataFusionError, Result};
use datafusion::execution::context::SessionState;
use datafusion::logical_expr::{Expr, TableProviderFilterPushDown};
use datafusion::physical_plan::ExecutionPlan;
use datafusion::physical_plan::empty::EmptyExec;
use datafusion::prelude::{ParquetReadOptions, SessionContext};
use iceberg::arrow::schema_to_arrow_schema;
use iceberg::{Catalog, TableIdent};
use iceberg_datafusion::read::convert_filters_to_predicate;

use crate::catalog::FileCatalog;
use crate::dml::planned_files;

#[derive(Debug)]
pub struct PlannedParquetTable {
    catalog: Arc<FileCatalog>,
    ident: TableIdent,
    schema: SchemaRef,
}

impl PlannedParquetTable {
    pub async fn try_new(catalog: Arc<FileCatalog>, ident: TableIdent) -> Result<Self> {
        let table = catalog.load_table(&ident).await.map_err(ice)?;
        let schema = Arc::new(schema_to_arrow_schema(table.metadata().current_schema()).map_err(ice)?);
        Ok(Self { catalog, ident, schema })
    }
}

#[async_trait]
impl TableProvider for PlannedParquetTable {
    fn schema(&self) -> SchemaRef {
        self.schema.clone()
    }

    fn table_type(&self) -> TableType {
        TableType::Base
    }

    fn supports_filters_pushdown(&self, filters: &[&Expr]) -> Result<Vec<TableProviderFilterPushDown>> {
        Ok(vec![TableProviderFilterPushDown::Inexact; filters.len()])
    }

    async fn scan(
        &self,
        state: &dyn Session,
        projection: Option<&[usize]>,
        filters: &[Expr],
        limit: Option<usize>,
    ) -> Result<Arc<dyn ExecutionPlan>> {
        let table = self.catalog.load_table(&self.ident).await.map_err(ice)?;
        let files = planned_files(&table, convert_filters_to_predicate(filters))
            .await
            .map_err(ice)?;
        if files.is_empty() {
            let schema = match projection {
                Some(p) => Arc::new(self.schema.project(p)?),
                None => self.schema.clone(),
            };
            return Ok(Arc::new(EmptyExec::new(schema)));
        }
        let paths: Vec<String> = files
            .iter()
            .map(|f| f.strip_prefix("file://").unwrap_or(f).to_string())
            .collect();
        let state = state
            .as_any()
            .downcast_ref::<SessionState>()
            .ok_or_else(|| DataFusionError::Internal("not a SessionState".into()))?;
        let ctx = SessionContext::new_with_state(state.clone());
        let options = ParquetReadOptions::default().schema(&self.schema);
        let df = ctx.read_parquet(paths, options).await?;
        df.into_view().scan(state, projection, filters, limit).await
    }
}

fn ice(e: iceberg::Error) -> DataFusionError {
    DataFusionError::External(Box::new(e))
}
