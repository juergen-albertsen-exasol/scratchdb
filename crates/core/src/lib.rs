//! scratchdb-core: the session layer every scratchdb interface uses.
//!
//! All SQL goes through [`Session`], which wraps a DataFusion `SessionContext`
//! and adds scratchdb's own behavior: categorized errors, Parquet access by
//! path and through `read_parquet`, SQL introspection and `version()`.
//! Behavior is specified in `openspec/specs/`.

mod error;
mod parquet;
mod session;
pub mod sql;

pub use error::{Error, ErrorCategory, Result};
pub use session::{QueryResult, Session};

/// Version of scratchdb.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
