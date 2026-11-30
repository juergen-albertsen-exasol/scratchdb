//! scratchdb-core: the session layer every scratchdb interface uses.
//!
//! A [`Database`] owns the shared catalog (schemas, tables, views), the
//! DataFusion runtime with the memory pool that enforces `memory_limit`, and
//! global settings; all SQL runs through a [`Session`] opened from it, which
//! wraps a DataFusion `SessionContext` and adds scratchdb's own behavior:
//! in-memory tables with enforced constraints, SQL-text column names, SQL type
//! names, categorized errors, Parquet access by path and `read_parquet`, export
//! with `COPY ... TO`, `SET GLOBAL`, and SQL introspection (including
//! `scratchdb_memory()`).
//! Behavior is specified in `openspec/specs/`.

mod copy;
mod database;
mod ddl;
mod error;
mod info_schema;
mod memory;
mod naming;
mod parquet;
mod session;
mod settings;
pub mod sql;
mod table;
pub mod types;

pub use database::{CATALOG, DEFAULT_SCHEMA, Database};
pub use error::{Error, ErrorCategory, Result};
pub use session::{QueryResult, Session};

/// Version of scratchdb.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
