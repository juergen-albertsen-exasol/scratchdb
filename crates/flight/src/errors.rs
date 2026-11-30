//! scratchdb errors as gRPC status (flight-sql spec "Errors as gRPC status",
//! design D8).

use scratchdb_core::{Error, ErrorCategory};
use tonic::{Code, Status};

/// The gRPC status code for an error category.
pub(crate) fn code(category: ErrorCategory) -> Code {
    match category {
        ErrorCategory::Syntax
        | ErrorCategory::Binding
        | ErrorCategory::Type
        | ErrorCategory::Execution
        | ErrorCategory::Io => Code::InvalidArgument,
        ErrorCategory::Constraint => Code::FailedPrecondition,
        ErrorCategory::Resources => Code::ResourceExhausted,
        ErrorCategory::Internal => Code::Internal,
    }
}

/// The status for a failed statement: the code of its category and the
/// error as the CLI renders it, `Error [<category>]: <message>`.
pub(crate) fn status(err: &Error) -> Status {
    Status::new(code(err.category), err.to_string())
}

/// A call this server does not support.
pub(crate) fn unsupported(command: &str) -> Status {
    Status::unimplemented(format!("{command} is not supported by scratchdb"))
}

/// A request this server cannot carry out, with the reason.
pub(crate) fn unsupported_because(reason: &str) -> Status {
    Status::unimplemented(reason.to_string())
}

/// A ticket or prepared-statement handle that is unknown in this session.
pub(crate) fn not_found(what: &str) -> Status {
    Status::not_found(format!(
        "unknown {what}; it was already used, closed, or belongs to another session"
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_category_has_a_code() {
        let expected = [
            (ErrorCategory::Syntax, Code::InvalidArgument),
            (ErrorCategory::Binding, Code::InvalidArgument),
            (ErrorCategory::Type, Code::InvalidArgument),
            (ErrorCategory::Execution, Code::InvalidArgument),
            (ErrorCategory::Io, Code::InvalidArgument),
            (ErrorCategory::Constraint, Code::FailedPrecondition),
            (ErrorCategory::Resources, Code::ResourceExhausted),
            (ErrorCategory::Internal, Code::Internal),
        ];
        for (category, code_expected) in expected {
            assert_eq!(code(category), code_expected, "{category}");
        }
    }

    #[test]
    fn message_keeps_the_category_prefix() {
        let s = status(&Error::new(ErrorCategory::Syntax, "bad"));
        assert_eq!(s.code(), Code::InvalidArgument);
        assert_eq!(s.message(), "Error [syntax]: bad");
    }
}
