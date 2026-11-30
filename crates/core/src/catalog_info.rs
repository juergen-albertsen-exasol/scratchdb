//! A plain-Rust view of the catalog for interfaces whose protocols list
//! catalog objects themselves (Flight SQL metadata calls; flight-sql spec
//! "Catalog metadata", "Keys"; flight-sql-metadata-ingest design D1).
//!
//! Everything is read from the session's catalog, as SQL sees it, including
//! `information_schema` and `pg_catalog`.

use std::sync::Arc;

use datafusion::arrow::datatypes::SchemaRef;
use datafusion::catalog::information_schema::{INFORMATION_SCHEMA, InformationSchemaProvider};
use datafusion::catalog::{CatalogProvider, SchemaProvider, TableProvider};
use datafusion::common::Constraint;
use datafusion::datasource::TableType;

use crate::database::CATALOG;
use crate::error::{Error, ErrorCategory, Result};
use crate::pg_catalog::PG_CATALOG;
use crate::session::Session;
use crate::table::declared_schema;

/// What a catalog object is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ObjectKind {
    /// A table (`CREATE TABLE`).
    Table,
    /// A view (`CREATE VIEW`).
    View,
    /// An object in `information_schema` or `pg_catalog`.
    System,
}

/// One table, view or system table.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CatalogObject {
    /// The schema the object is in.
    pub schema: String,
    /// The object's name.
    pub name: String,
    /// What the object is.
    pub kind: ObjectKind,
}

/// Whether `schema` holds system tables (`information_schema`, `pg_catalog`).
pub(crate) fn is_system_schema(schema: &str) -> bool {
    schema == INFORMATION_SCHEMA || schema == PG_CATALOG
}

impl Session {
    fn catalog_provider(&self) -> Result<Arc<dyn CatalogProvider>> {
        self.context().catalog(CATALOG).ok_or_else(|| {
            Error::new(
                ErrorCategory::Internal,
                format!("catalog '{CATALOG}' is not registered"),
            )
        })
    }

    fn schema_provider(&self, schema: &str) -> Result<Option<Arc<dyn SchemaProvider>>> {
        if schema == INFORMATION_SCHEMA {
            let catalogs = Arc::clone(self.context().state().catalog_list());
            return Ok(Some(Arc::new(InformationSchemaProvider::new(catalogs))));
        }
        Ok(self.catalog_provider()?.schema(schema))
    }

    /// Names of all schemas SQL can query, sorted.
    pub fn schema_names(&self) -> Result<Vec<String>> {
        let mut names = self.catalog_provider()?.schema_names();
        if !names.iter().any(|n| n == INFORMATION_SCHEMA) {
            names.push(INFORMATION_SCHEMA.to_string());
        }
        names.sort();
        names.dedup();
        Ok(names)
    }

    /// All tables, views and system tables, sorted by schema and name.
    pub async fn catalog_objects(&self) -> Result<Vec<CatalogObject>> {
        let mut objects = Vec::new();
        for schema in self.schema_names()? {
            let Some(provider) = self.schema_provider(&schema)? else {
                continue;
            };
            let mut names = provider.table_names();
            names.sort();
            for name in names {
                let kind = if is_system_schema(&schema) {
                    ObjectKind::System
                } else {
                    match provider.table_type(&name).await? {
                        Some(TableType::View) => ObjectKind::View,
                        Some(_) => ObjectKind::Table,
                        None => continue,
                    }
                };
                objects.push(CatalogObject {
                    schema: schema.clone(),
                    name,
                    kind,
                });
            }
        }
        Ok(objects)
    }

    async fn provider(&self, schema: &str, name: &str) -> Result<Option<Arc<dyn TableProvider>>> {
        match self.schema_provider(schema)? {
            Some(provider) => Ok(provider.table(name).await?),
            None => Ok(None),
        }
    }

    /// The declared schema of an object (NOT NULL columns non-nullable);
    /// `None` when it does not exist.
    pub async fn object_schema(&self, schema: &str, name: &str) -> Result<Option<SchemaRef>> {
        Ok(self
            .provider(schema, name)
            .await?
            .map(|table| declared_schema(table.as_ref())))
    }

    /// The primary key columns of a table, in key order; `None` when the
    /// object does not exist or has no primary key.
    pub async fn primary_key(&self, schema: &str, name: &str) -> Result<Option<Vec<String>>> {
        let Some(table) = self.provider(schema, name).await? else {
            return Ok(None);
        };
        let Some(constraints) = table.constraints() else {
            return Ok(None);
        };
        let declared = declared_schema(table.as_ref());
        for constraint in constraints.iter() {
            if let Constraint::PrimaryKey(indices) = constraint {
                let columns = indices
                    .iter()
                    .filter_map(|&i| declared.fields().get(i))
                    .map(|f| f.name().clone())
                    .collect();
                return Ok(Some(columns));
            }
        }
        Ok(None)
    }
}
