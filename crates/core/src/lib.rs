//! scratchdb-core: the session layer every scratchdb interface uses.
//!
//! All SQL goes through [`Session`], which wraps a DataFusion `SessionContext`
//! and adds scratchdb's own behavior: categorized errors, Parquet access by
//! path and through `read_parquet`, SQL introspection and `version()`.
//! Behavior is specified in `openspec/specs/`.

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
