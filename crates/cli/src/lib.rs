//! scratchdb-cli: the command-line interface. Executes SQL from arguments or
//! stdin and runs the interactive shell, printing results as table, CSV or
//! JSON. Like every interface, it only transports SQL to `scratchdb-core`.

mod output;
mod run;
mod shell;

pub use output::{Format, write_result};
pub use run::run_sql;
pub use shell::{CONTINUATION_PROMPT, Line, LineSource, PROMPT, run_interactive, run_loop};
