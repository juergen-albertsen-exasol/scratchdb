//! scratchdb-core: the session layer every scratchdb interface uses.
//!
//! A [`Database`] owns the shared catalog (schemas, tables, views); all SQL runs
//! through a [`Session`] opened from it, which wraps a DataFusion
//! `SessionContext` and adds scratchdb's own behavior: in-memory tables with
//! enforced constraints, SQL-text column names, SQL type names, categorized
//! errors, Parquet access by path and `read_parquet`, export with `COPY ... TO`,
//! and SQL introspection.
//! Behavior is specified in `openspec/specs/`.

mod copy;
mod database;
mod ddl;
mod error;
mod info_schema;
mod naming;
mod parquet;
mod session;
pub mod sql;
mod table;
pub mod types;

pub use database::{CATALOG, DEFAULT_SCHEMA, Database};
pub use error::{Error, ErrorCategory, Result};
pub use session::{QueryResult, Session};

/// Version of scratchdb.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
