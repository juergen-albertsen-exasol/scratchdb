//! The `scratchdb` binary. It parses the command line and hands off to an
//! interface crate; today that is the CLI (`scratchdb-cli`).

use std::io::{IsTerminal, Read};
use std::process::ExitCode;

use clap::Parser;
use scratchdb_cli::Format;
use scratchdb_core::Database;

/// In-memory columnar SQL analytics database.
///
/// Without -c, runs an interactive shell when stdin is a terminal, otherwise
/// executes the SQL read from stdin.
#[derive(Debug, Parser)]
#[command(name = "scratchdb", version)]
struct Args {
    /// Execute this SQL (one or more statements separated by `;`) and exit.
    #[arg(short = 'c', value_name = "SQL")]
    command: Option<String>,

    /// Output format for query results.
    #[arg(long, value_enum, default_value_t = Format::Table)]
    format: Format,
}

fn main() -> ExitCode {
    let args = Args::parse();
    let runtime = match tokio::runtime::Runtime::new() {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("Error [internal]: cannot start runtime: {e}");
            return ExitCode::FAILURE;
        }
    };
    let session = Database::new().session();

    let sql = match args.command {
        Some(sql) => sql,
        None if std::io::stdin().is_terminal() => {
            return scratchdb_cli::run_interactive(&runtime, &session, args.format);
        }
        None => {
            let mut sql = String::new();
            if let Err(e) = std::io::stdin().read_to_string(&mut sql) {
                eprintln!("Error [io]: cannot read stdin: {e}");
                return ExitCode::FAILURE;
            }
            sql
        }
    };

    let mut stdout = std::io::stdout().lock();
    let mut stderr = std::io::stderr().lock();
    let ok = scratchdb_cli::run_sql(
        &runtime,
        &session,
        &sql,
        args.format,
        &mut stdout,
        &mut stderr,
    );
    if ok {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}
