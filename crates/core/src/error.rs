//! Error categories shared by every interface (see the query-execution spec).

use std::fmt;

use datafusion::arrow::error::ArrowError;
use datafusion::error::DataFusionError;

/// The stable category of an error. Specs and tests match on this, not on
/// the full message text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ErrorCategory {
    /// The SQL text could not be parsed.
    Syntax,
    /// A name (table, column, function, setting) could not be resolved, or a
    /// function was called with the wrong arguments.
    Binding,
    /// A value could not be converted to the required type.
    Type,
    /// The query failed while running (e.g. division by zero, overflow).
    Execution,
    /// A file or object could not be found, read or decoded.
    Io,
    /// A write would violate a NOT NULL, PRIMARY KEY or UNIQUE constraint.
    Constraint,
    /// The statement would exceed the memory limit (memory-management spec).
    Resources,
    /// A bug or an unexpected condition inside scratchdb or DataFusion.
    Internal,
}

impl ErrorCategory {
    /// Lower-case name used in output, e.g. `syntax`.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Syntax => "syntax",
            Self::Binding => "binding",
            Self::Type => "type",
            Self::Execution => "execution",
            Self::Io => "io",
            Self::Constraint => "constraint",
            Self::Resources => "resources",
            Self::Internal => "internal",
        }
    }
}

impl fmt::Display for ErrorCategory {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// An error from executing SQL. Displays as `Error [<category>]: <message>`.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("Error [{category}]: {message}")]
pub struct Error {
    /// Stable category.
    pub category: ErrorCategory,
    /// Human-readable message.
    pub message: String,
}

/// A constraint violation raised inside DataFusion execution (e.g. by an
/// insert sink); reported with category `constraint`.
#[derive(Debug, Clone, thiserror::Error)]
#[error("{0}")]
pub(crate) struct ConstraintViolation(pub(crate) String);

impl ConstraintViolation {
    pub(crate) fn into_datafusion(self) -> DataFusionError {
        DataFusionError::External(Box::new(self))
    }
}

/// Result type of the session layer.
pub type Result<T> = std::result::Result<T, Error>;

impl Error {
    /// Create an error.
    pub fn new(category: ErrorCategory, message: impl Into<String>) -> Self {
        Self {
            category,
            message: message.into(),
        }
    }
}

impl From<DataFusionError> for Error {
    fn from(err: DataFusionError) -> Self {
        let root = err.find_root();
        Self::new(categorize(root), clean_message(root))
    }
}

impl From<ArrowError> for Error {
    fn from(err: ArrowError) -> Self {
        DataFusionError::from(err).into()
    }
}

fn categorize(err: &DataFusionError) -> ErrorCategory {
    use DataFusionError as E;
    match err {
        E::SQL(..) => ErrorCategory::Syntax,
        E::Plan(_) | E::SchemaError(..) | E::Configuration(_) | E::NotImplemented(_) => {
            ErrorCategory::Binding
        }
        E::ArrowError(arrow, _) => match arrow.as_ref() {
            ArrowError::CastError(_) | ArrowError::ParseError(_) => ErrorCategory::Type,
            ArrowError::IoError(..) => ErrorCategory::Io,
            ArrowError::ExternalError(inner) => external_category(inner.as_ref()),
            _ => ErrorCategory::Execution,
        },
        E::Execution(_) | E::ExecutionJoin(_) => ErrorCategory::Execution,
        E::ResourcesExhausted(_) => ErrorCategory::Resources,
        E::IoError(_) | E::ObjectStore(_) | E::ParquetError(_) => ErrorCategory::Io,
        E::External(inner) => external_category(inner.as_ref()),
        E::Context(_, inner) | E::Diagnostic(_, inner) => categorize(inner),
        E::Shared(inner) => categorize(inner),
        E::Collection(errs) => errs.first().map_or(ErrorCategory::Internal, categorize),
        _ => ErrorCategory::Internal,
    }
}

fn external_category(err: &(dyn std::error::Error + Send + Sync + 'static)) -> ErrorCategory {
    if err.downcast_ref::<ConstraintViolation>().is_some() {
        ErrorCategory::Constraint
    } else if let Some(df) = err.downcast_ref::<DataFusionError>() {
        categorize(df)
    } else if err.downcast_ref::<std::io::Error>().is_some() {
        ErrorCategory::Io
    } else {
        ErrorCategory::Internal
    }
}

/// DataFusion prefixes messages with the error kind ("Error during planning: ",
/// "Arrow error: ", ...). The category replaces that prefix.
fn clean_message(err: &DataFusionError) -> String {
    if let DataFusionError::SQL(parser_error, _) = err {
        use datafusion::sql::sqlparser::parser::ParserError as P;
        return match parser_error.as_ref() {
            P::ParserError(s) | P::TokenizerError(s) => s.clone(),
            other => other.to_string(),
        };
    }
    const PREFIXES: &[&str] = &[
        "Error during planning: ",
        "Execution error: ",
        "IO error: ",
        "SQL error: ",
        "Schema error: ",
        "Arrow error: ",
        "Cast error: ",
        "Parquet error: ",
        "Invalid or Unsupported Configuration: ",
        "Internal error: ",
        "This feature is not implemented: ",
        "Object Store error: ",
        "External error: ",
        "Resources exhausted: ",
    ];
    let mut msg = err.strip_backtrace().trim().to_string();
    let mut changed = true;
    while changed {
        changed = false;
        for p in PREFIXES {
            if let Some(rest) = msg.strip_prefix(p) {
                msg = rest.to_string();
                changed = true;
            }
        }
    }
    msg
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn display_includes_category() {
        let e = Error::new(ErrorCategory::Syntax, "bad");
        assert_eq!(e.to_string(), "Error [syntax]: bad");
    }

    #[test]
    fn syntax_errors_show_parser_message_only() {
        use datafusion::sql::sqlparser::parser::ParserError;
        let e: Error = DataFusionError::SQL(
            Box::new(ParserError::ParserError("Expected: x".into())),
            None,
        )
        .into();
        assert_eq!(e.category, ErrorCategory::Syntax);
        assert_eq!(e.message, "Expected: x");
    }

    #[test]
    fn constraint_violations_have_their_own_category() {
        let e: Error = ConstraintViolation("NULL in NOT NULL column id".into())
            .into_datafusion()
            .context("wrapped")
            .into();
        assert_eq!(e.category, ErrorCategory::Constraint);
        assert_eq!(e.message, "NULL in NOT NULL column id");
    }

    #[test]
    fn resource_errors_have_their_own_category() {
        let plain = DataFusionError::ResourcesExhausted("memory limit of 1.0 MiB exceeded".into());
        let wrapped = [
            DataFusionError::ResourcesExhausted("memory limit of 1.0 MiB exceeded".into()),
            plain.context("spilling"),
            DataFusionError::Shared(std::sync::Arc::new(DataFusionError::ResourcesExhausted(
                "memory limit of 1.0 MiB exceeded".into(),
            ))),
            DataFusionError::External(Box::new(DataFusionError::ResourcesExhausted(
                "memory limit of 1.0 MiB exceeded".into(),
            ))),
            DataFusionError::ArrowError(
                Box::new(ArrowError::ExternalError(Box::new(
                    DataFusionError::ResourcesExhausted("memory limit of 1.0 MiB exceeded".into()),
                ))),
                None,
            ),
        ];
        for err in wrapped {
            let e: Error = err.into();
            assert_eq!(e.category, ErrorCategory::Resources, "{e}");
            assert_eq!(e.message, "memory limit of 1.0 MiB exceeded");
        }
    }

    #[test]
    fn strips_datafusion_prefixes() {
        let e: Error = DataFusionError::Plan("table 'x' not found".into()).into();
        assert_eq!(e.category, ErrorCategory::Binding);
        assert_eq!(e.message, "table 'x' not found");
    }
}
