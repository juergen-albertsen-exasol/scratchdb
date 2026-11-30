//! The shared database: one per process, owning the catalog that every
//! session sees (catalog spec, "Shared database").

use std::sync::Arc;

use std::collections::BTreeMap;
use std::sync::RwLock;

use datafusion::catalog::{
    CatalogProvider, DynamicFileSchemaProvider, MemorySchemaProvider, SchemaProvider,
};
use datafusion::common::plan_err;
use datafusion::error::Result as DfResult;

use crate::parquet::ParquetUrlTableFactory;
use crate::session::Session;

/// Name of the database's catalog.
pub const CATALOG: &str = "scratchdb";
/// Name of the default schema.
pub const DEFAULT_SCHEMA: &str = "public";

/// A scratchdb database. Cloning is cheap and yields a handle to the same
/// database. Open sessions with [`Database::session`].
#[derive(Clone)]
pub struct Database {
    catalog: Arc<ScratchCatalog>,
}

impl std::fmt::Debug for Database {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Database")
            .field("schemas", &self.catalog.schema_names())
            .finish()
    }
}

impl Default for Database {
    fn default() -> Self {
        Self::new()
    }
}

impl Database {
    /// Create an empty database with the default schema.
    pub fn new() -> Self {
        let catalog = Arc::new(ScratchCatalog::default());
        // A fresh catalog has no schemas, so registering cannot replace one.
        let _ = catalog.register_schema(DEFAULT_SCHEMA, Arc::new(MemorySchemaProvider::new()));
        Self { catalog }
    }

    /// Open a new session on this database. Settings are per session; tables,
    /// views and schemas are shared.
    pub fn session(&self) -> Session {
        Session::open(self.clone())
    }

    /// The shared catalog.
    pub(crate) fn catalog(&self) -> Arc<dyn CatalogProvider> {
        Arc::clone(&self.catalog) as Arc<dyn CatalogProvider>
    }
}

/// The database catalog: named schemas, with support for `DROP SCHEMA`
/// (DataFusion's `MemoryCatalogProvider` cannot drop schemas).
#[derive(Debug, Default)]
struct ScratchCatalog {
    schemas: RwLock<BTreeMap<String, Arc<dyn SchemaProvider>>>,
}

impl CatalogProvider for ScratchCatalog {
    fn schema_names(&self) -> Vec<String> {
        let schemas = self.schemas.read().unwrap_or_else(|p| p.into_inner());
        schemas.keys().cloned().collect()
    }

    /// Schemas are returned wrapped so that a quoted Parquet path that is not
    /// a table name resolves to the file (parquet-reader spec).
    fn schema(&self, name: &str) -> Option<Arc<dyn SchemaProvider>> {
        let schemas = self.schemas.read().unwrap_or_else(|p| p.into_inner());
        schemas.get(name).map(|schema| {
            Arc::new(DynamicFileSchemaProvider::new(
                Arc::clone(schema),
                Arc::new(ParquetUrlTableFactory),
            )) as Arc<dyn SchemaProvider>
        })
    }

    fn register_schema(
        &self,
        name: &str,
        schema: Arc<dyn SchemaProvider>,
    ) -> DfResult<Option<Arc<dyn SchemaProvider>>> {
        let mut schemas = self.schemas.write().unwrap_or_else(|p| p.into_inner());
        Ok(schemas.insert(name.to_string(), schema))
    }

    fn deregister_schema(
        &self,
        name: &str,
        cascade: bool,
    ) -> DfResult<Option<Arc<dyn SchemaProvider>>> {
        let mut schemas = self.schemas.write().unwrap_or_else(|p| p.into_inner());
        let Some(schema) = schemas.get(name) else {
            return Ok(None);
        };
        if !cascade && !schema.table_names().is_empty() {
            return plan_err!(
                "cannot drop schema '{name}' because it is not empty; use DROP SCHEMA {name} CASCADE"
            );
        }
        Ok(schemas.remove(name))
    }
}
