//! scratchdb-core: the session layer every scratchdb interface uses.
//!
//! A [`Database`] owns the shared catalog (schemas, tables, views), the
//! DataFusion runtime with the memory pool that enforces `memory_limit`, and
//! global settings; all SQL runs through a [`Session`] opened from it, which
//! wraps a DataFusion `SessionContext` and adds scratchdb's own behavior:
//! in-memory tables with enforced constraints, SQL-text column names, SQL type
//! names, categorized errors, Parquet access by path and `read_parquet`, export
//! with `COPY ... TO`, `SET GLOBAL`, and SQL introspection (including
//! `scratchdb_memory()`), read-only bootstrap settings (`pg_port`, `flight_port`), transaction
//! statements as no-ops, prepared statements with parameters for interfaces
//! that need result types before execution (Postgres wire, Flight SQL),
//! streamed results, shared credentials (`auth`), a read-only
//! Postgres `pg_catalog` for Postgres clients such as psql, a catalog listing
//! for protocol metadata calls, and all-or-nothing bulk ingest of Arrow
//! batches (Flight SQL).
//! Behavior is specified in `openspec/specs/`.

pub mod auth;
mod catalog_info;
mod client_settings;
mod copy;
mod database;
mod ddl;
mod error;
mod info_schema;
mod ingest;
mod memory;
mod naming;
mod parquet;
mod pg_catalog;
mod prepared;
mod session;
mod settings;
pub mod sql;
mod statement;
mod table;
pub mod types;

pub use catalog_info::{CatalogObject, ObjectKind};
pub use database::{Bootstrap, CATALOG, DEFAULT_SCHEMA, Database};
pub use error::{Error, ErrorCategory, Result};
pub use ingest::{IfExists, IfMissing, IngestTarget};
pub use prepared::Prepared;
pub use session::{QueryResult, ResultStream, Session};
pub use statement::StatementKind;

/// Version of scratchdb.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
