//! The `scratchdb` binary. It parses the command line and hands off to an
//! interface crate: the CLI (`scratchdb-cli`) by default, or the Postgres
//! wire server (`scratchdb-pgwire`) for `scratchdb serve`.

use std::future::Future;
use std::io::{IsTerminal, Read};
use std::pin::Pin;
use std::process::ExitCode;

use clap::{Parser, Subcommand};
use scratchdb_cli::Format;
use scratchdb_core::{Bootstrap, Database};

/// In-memory columnar SQL analytics database.
///
/// Without a command, runs an interactive shell when stdin is a terminal,
/// otherwise executes the SQL read from stdin.
#[derive(Debug, Parser)]
#[command(name = "scratchdb", version, args_conflicts_with_subcommands = true)]
struct Args {
    #[command(subcommand)]
    command: Option<Command>,

    /// Execute this SQL (one or more statements separated by `;`) and exit.
    #[arg(short = 'c', value_name = "SQL")]
    sql: Option<String>,

    /// Output format for query results.
    #[arg(long, value_enum, default_value_t = Format::Table)]
    format: Format,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Run a server that clients connect to over the Postgres wire protocol,
    /// on 127.0.0.1, until Ctrl-C or SIGTERM. Connect as user `scratchdb`
    /// with the password from SCRATCHDB_PASSWORD, or the generated one printed
    /// at startup.
    Serve {
        /// Port of the Postgres wire listener (0 picks a free port).
        #[arg(long, value_name = "PORT", default_value_t = 5433)]
        pg_port: u16,
    },
}

/// Environment variable holding the server password.
const PASSWORD_VAR: &str = "SCRATCHDB_PASSWORD";

fn main() -> ExitCode {
    let args = Args::parse();
    let runtime = match tokio::runtime::Runtime::new() {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("Error [internal]: cannot start runtime: {e}");
            return ExitCode::FAILURE;
        }
    };
    if let Some(Command::Serve { pg_port }) = args.command {
        return runtime.block_on(serve(pg_port));
    }
    let session = Database::new().session();

    let sql = match args.sql {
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

/// `scratchdb serve` (pg-wire spec "Serve command", design D10).
async fn serve(port: u16) -> ExitCode {
    let listener = match scratchdb_pgwire::bind(port).await {
        Ok(l) => l,
        Err(e) => {
            eprintln!(
                "Error [io]: cannot listen on 127.0.0.1:{port}: {e}; choose another port with \
                 --pg-port"
            );
            return ExitCode::FAILURE;
        }
    };
    let port = match listener.local_addr() {
        Ok(addr) => addr.port(),
        Err(e) => {
            eprintln!("Error [io]: cannot read the listening address: {e}");
            return ExitCode::FAILURE;
        }
    };
    let from_env = std::env::var(PASSWORD_VAR).ok().filter(|p| !p.is_empty());
    let password = match &from_env {
        Some(p) => p.clone(),
        None => match scratchdb_pgwire::generate_password() {
            Ok(p) => p,
            Err(e) => {
                eprintln!("Error [internal]: cannot generate a password: {e}");
                return ExitCode::FAILURE;
            }
        },
    };
    let shutdown = match shutdown_signal() {
        Ok(s) => s,
        Err(e) => {
            eprintln!("Error [internal]: cannot install signal handlers: {e}");
            return ExitCode::FAILURE;
        }
    };
    let db = Database::with_bootstrap(Bootstrap {
        pg_port: Some(port),
    });
    let user = scratchdb_pgwire::USER;
    eprintln!(
        "scratchdb {} listening on 127.0.0.1:{port} (Postgres wire protocol)",
        scratchdb_core::VERSION
    );
    if from_env.is_some() {
        eprintln!("connect with: psql \"postgresql://{user}@127.0.0.1:{port}/scratchdb\"");
        eprintln!("password: taken from {PASSWORD_VAR}");
    } else {
        eprintln!(
            "connect with: psql \"postgresql://{user}:{password}@127.0.0.1:{port}/scratchdb\""
        );
    }
    if let Err(e) = scratchdb_pgwire::serve(listener, db, &password, shutdown).await {
        eprintln!("Error [io]: server failed: {e}");
        return ExitCode::FAILURE;
    }
    eprintln!("scratchdb: shut down");
    ExitCode::SUCCESS
}

/// Completes on Ctrl-C (SIGINT) or SIGTERM. The handlers are installed
/// when this is called, so a signal that arrives right after startup is
/// not lost.
#[cfg(unix)]
fn shutdown_signal() -> std::io::Result<Pin<Box<dyn Future<Output = ()> + Send>>> {
    use tokio::signal::unix::{SignalKind, signal};
    let mut interrupt = signal(SignalKind::interrupt())?;
    let mut terminate = signal(SignalKind::terminate())?;
    Ok(Box::pin(async move {
        tokio::select! {
            _ = interrupt.recv() => {}
            _ = terminate.recv() => {}
        }
    }))
}

/// Completes on Ctrl-C.
#[cfg(not(unix))]
fn shutdown_signal() -> std::io::Result<Pin<Box<dyn Future<Output = ()> + Send>>> {
    Ok(Box::pin(async {
        let _ = tokio::signal::ctrl_c().await;
    }))
}
