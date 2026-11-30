//! Executing SQL text and printing results; shared by both modes.

use std::io::Write;

use scratchdb_core::{Session, sql::split_statements};
use tokio::runtime::Runtime;

use crate::output::{Format, write_result};

/// Run every statement in `sql`, printing each result to `out` as it completes.
/// On the first error, print it to `err` and stop. Returns whether all
/// statements succeeded.
pub fn run_sql(
    runtime: &Runtime,
    session: &Session,
    sql: &str,
    format: Format,
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> bool {
    let statements = match split_statements(sql) {
        Ok(s) => s,
        Err(e) => {
            let _ = writeln!(err, "{e}");
            return false;
        }
    };
    for statement in statements {
        match runtime.block_on(session.execute_statement(&statement)) {
            Ok(result) => {
                if let Err(e) = write_result(out, &result, format) {
                    let _ = writeln!(err, "Error [io]: cannot write output: {e}");
                    return false;
                }
            }
            Err(e) => {
                let _ = out.flush();
                let _ = writeln!(err, "{e}");
                return false;
            }
        }
    }
    let _ = out.flush();
    true
}
