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
use datafusion::execution::runtime_env::{RuntimeEnv, RuntimeEnvBuilder};

use crate::memory::ScratchMemoryPool;

use crate::parquet::ParquetUrlTableFactory;
use crate::pg_catalog::{Oids, PG_CATALOG, ScratchPgCatalog};
use crate::session::Session;

/// Name of the database's catalog.
pub const CATALOG: &str = "scratchdb";
/// Name of the default schema.
pub const DEFAULT_SCHEMA: &str = "public";

/// Values fixed when the process starts (command-line options), readable
/// through SQL as read-only settings (sql-admin spec "Bootstrap settings").
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Bootstrap {
    /// Port of the Postgres wire listener; `None` when the process runs none.
    pub pg_port: Option<u16>,
    /// Port of the Arrow Flight SQL listener; `None` when the process runs none.
    pub flight_port: Option<u16>,
}

/// A scratchdb database. Cloning is cheap and yields a handle to the same
/// database. Open sessions with [`Database::session`].
///
/// A database also owns the DataFusion runtime that all its sessions share,
/// with the memory pool that enforces `memory_limit` (memory-management
/// spec). Global settings (`SET GLOBAL`) are per database.
#[derive(Clone)]
pub struct Database {
    catalog: Arc<ScratchCatalog>,
    pool: Arc<ScratchMemoryPool>,
    runtime: Arc<RuntimeEnv>,
    bootstrap: Bootstrap,
    /// OIDs of schemas and relations for `pg_catalog` (pg-catalog design D3).
    oids: Arc<Oids>,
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
    /// Create an empty database with the default schema and no listener.
    pub fn new() -> Self {
        Self::with_bootstrap(Bootstrap::default())
    }

    /// Create an empty database with the given bootstrap settings.
    pub fn with_bootstrap(bootstrap: Bootstrap) -> Self {
        let oids = Arc::new(Oids::default());
        let catalog = Arc::new_cyclic(|weak: &std::sync::Weak<ScratchCatalog>| ScratchCatalog {
            schemas: RwLock::default(),
            pg_catalog: Arc::new(ScratchPgCatalog::new(
                weak.clone() as std::sync::Weak<dyn CatalogProvider>,
                Arc::clone(&oids),
            )),
        });
        // A fresh catalog has no schemas, so registering cannot replace one.
        let _ = catalog.register_schema(DEFAULT_SCHEMA, Arc::new(MemorySchemaProvider::new()));
        let pool = Arc::new(ScratchMemoryPool::new(crate::memory::total_memory()));
        // Building fails only for disk-manager settings scratchdb does not
        // use; the fallback still enforces the limit.
        let runtime = RuntimeEnvBuilder::new()
            .with_memory_pool(Arc::clone(&pool) as _)
            .build_arc()
            .unwrap_or_else(|_| {
                Arc::new(RuntimeEnv {
                    memory_pool: Arc::clone(&pool) as _,
                    ..RuntimeEnv::default()
                })
            });
        Self {
            catalog,
            pool,
            runtime,
            bootstrap,
            oids,
        }
    }

    /// Open a new session on this database. Settings are per session; tables,
    /// views and schemas are shared.
    pub fn session(&self) -> Session {
        Session::open(self.clone())
    }

    /// The bootstrap settings this database was created with.
    pub fn bootstrap(&self) -> Bootstrap {
        self.bootstrap
    }

    /// The memory pool shared by tables and queries.
    pub(crate) fn pool(&self) -> &Arc<ScratchMemoryPool> {
        &self.pool
    }

    /// The DataFusion runtime shared by all sessions.
    pub(crate) fn runtime(&self) -> Arc<RuntimeEnv> {
        Arc::clone(&self.runtime)
    }

    /// OIDs of the database's objects in `pg_catalog`.
    pub(crate) fn oids(&self) -> &Arc<Oids> {
        &self.oids
    }

    /// The shared catalog.
    pub(crate) fn catalog(&self) -> Arc<dyn CatalogProvider> {
        Arc::clone(&self.catalog) as Arc<dyn CatalogProvider>
    }
}

/// The database catalog: named schemas, with support for `DROP SCHEMA`
/// (DataFusion's `MemoryCatalogProvider` cannot drop schemas), and the
/// read-only `pg_catalog` schema, which is never in `schemas`.
#[derive(Debug)]
struct ScratchCatalog {
    schemas: RwLock<BTreeMap<String, Arc<dyn SchemaProvider>>>,
    pg_catalog: Arc<ScratchPgCatalog>,
}

impl CatalogProvider for ScratchCatalog {
    fn schema_names(&self) -> Vec<String> {
        let schemas = self.schemas.read().unwrap_or_else(|p| p.into_inner());
        let mut names: Vec<String> = schemas.keys().cloned().collect();
        names.push(PG_CATALOG.to_string());
        names
    }

    /// Schemas are returned wrapped so that a quoted Parquet path that is not
    /// a table name resolves to the file (parquet-reader spec).
    fn schema(&self, name: &str) -> Option<Arc<dyn SchemaProvider>> {
        if name == PG_CATALOG {
            return Some(Arc::clone(&self.pg_catalog) as Arc<dyn SchemaProvider>);
        }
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
        if name == PG_CATALOG {
            return plan_err!("schema '{PG_CATALOG}' already exists and is read-only");
        }
        let mut schemas = self.schemas.write().unwrap_or_else(|p| p.into_inner());
        Ok(schemas.insert(name.to_string(), schema))
    }

    fn deregister_schema(
        &self,
        name: &str,
        cascade: bool,
    ) -> DfResult<Option<Arc<dyn SchemaProvider>>> {
        if name == PG_CATALOG {
            return plan_err!("cannot drop schema '{PG_CATALOG}': it is read-only");
        }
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
