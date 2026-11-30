//! SQLSTATEs for scratchdb error categories (pg-wire spec "Errors with
//! SQLSTATE", design D8): one code per category, so a client can recover the
//! category from the SQLSTATE.

use pgwire::error::{ErrorInfo, PgWireError};
use scratchdb_core::{Error, ErrorCategory};

/// The SQLSTATE sent for an error of `category`.
pub(crate) fn sqlstate(category: ErrorCategory) -> &'static str {
    match category {
        ErrorCategory::Syntax => "42601",
        ErrorCategory::Binding => "42704",
        ErrorCategory::Type => "22P02",
        ErrorCategory::Execution => "22000",
        ErrorCategory::Io => "58030",
        ErrorCategory::Constraint => "23000",
        ErrorCategory::Resources => "53200",
        ErrorCategory::Internal => "XX000",
    }
}

/// A non-fatal error response with the given SQLSTATE and message.
pub(crate) fn user_error(code: &str, message: impl Into<String>) -> PgWireError {
    PgWireError::UserError(Box::new(ErrorInfo::new(
        "ERROR".to_owned(),
        code.to_owned(),
        message.into(),
    )))
}

/// A fatal error response: the server closes the connection after sending it.
pub(crate) fn fatal_error(code: &str, message: impl Into<String>) -> PgWireError {
    PgWireError::UserError(Box::new(ErrorInfo::new(
        "FATAL".to_owned(),
        code.to_owned(),
        message.into(),
    )))
}

/// A session-layer error as a Postgres error, without the CLI's
/// `Error [<category>]:` prefix.
pub(crate) fn from_core(err: Error) -> PgWireError {
    user_error(sqlstate(err.category), err.message)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_category_has_a_distinct_sqlstate() {
        let categories = [
            (ErrorCategory::Syntax, "42601"),
            (ErrorCategory::Binding, "42704"),
            (ErrorCategory::Type, "22P02"),
            (ErrorCategory::Execution, "22000"),
            (ErrorCategory::Io, "58030"),
            (ErrorCategory::Constraint, "23000"),
            (ErrorCategory::Resources, "53200"),
            (ErrorCategory::Internal, "XX000"),
        ];
        for (category, code) in categories {
            assert_eq!(sqlstate(category), code, "{category}");
        }
        let mut codes: Vec<_> = categories.iter().map(|(c, _)| sqlstate(*c)).collect();
        codes.sort_unstable();
        codes.dedup();
        assert_eq!(codes.len(), categories.len());
    }

    #[test]
    fn message_has_no_cli_prefix() {
        let err = from_core(Error::new(ErrorCategory::Binding, "no column foo"));
        let info: ErrorInfo = err.into();
        assert_eq!(info.code, "42704");
        assert_eq!(info.message, "no column foo");
        assert_eq!(info.severity, "ERROR");
    }
}
