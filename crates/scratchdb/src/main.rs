//! The `scratchdb` binary. It parses the command line and hands off to the
//! interface crates: the CLI (`scratchdb-cli`) by default, or, for
//! `scratchdb serve`, the Postgres wire server (`scratchdb-pgwire`) and the
//! Arrow Flight SQL server (`scratchdb-flight`) on one shared database.

mod listen;

use std::future::Future;
use std::io::{IsTerminal, Read};
use std::net::{Ipv4Addr, SocketAddr};
use std::pin::Pin;
use std::process::ExitCode;
use std::sync::Arc;

use clap::{CommandFactory, Parser, Subcommand};
use listen::Protocol;
use scratchdb_cli::Format;
use scratchdb_core::{Bootstrap, Database};
use tokio::net::TcpListener;
use tokio::task::JoinSet;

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
    /// Run a server on 127.0.0.1 until Ctrl-C or SIGTERM. Clients connect
    /// over the Postgres wire protocol (port 5433) and Arrow Flight SQL
    /// (port 50051), as user `scratchdb` with the password from
    /// SCRATCHDB_PASSWORD, or the generated one printed at startup.
    Serve {
        /// Change where protocols listen: comma-separated entries
        /// `name[=[127.0.0.1:]port]` or `name=off`, with name `pg` (default
        /// port 5433) or `flight` (50051). Protocols not listed keep their
        /// default port; 0 picks a free port. Example: `--listen pg=off`.
        #[arg(long, value_name = "LIST", value_parser = listen::parse)]
        listen: Option<listen::Listeners>,

        /// Removed; use `--listen pg=<port>`.
        #[arg(long, value_name = "PORT", hide = true)]
        pg_port: Option<String>,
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
    if let Some(Command::Serve { listen, pg_port }) = args.command {
        if let Some(port) = pg_port {
            Args::command()
                .error(
                    clap::error::ErrorKind::UnknownArgument,
                    format!("--pg-port was removed; use --listen pg={port}"),
                )
                .exit();
        }
        let listeners = listen.unwrap_or_default();
        return runtime.block_on(serve(listeners));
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

/// `scratchdb serve` (server spec; flight-sql design D2): bind every
/// listener first, then serve all protocols on one database until a signal.
async fn serve(listeners: listen::Listeners) -> ExitCode {
    let mut bound = Vec::new();
    for listener in listeners.iter() {
        let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, listener.port));
        match TcpListener::bind(addr).await {
            Ok(socket) => bound.push((listener.protocol, socket)),
            Err(e) => {
                eprintln!(
                    "Error [io]: cannot listen on {addr}: {e}; choose another port with --listen"
                );
                return ExitCode::FAILURE;
            }
        }
    }
    let mut ports = Vec::new();
    for (protocol, socket) in &bound {
        match socket.local_addr() {
            Ok(addr) => ports.push((*protocol, addr.port())),
            Err(e) => {
                eprintln!("Error [io]: cannot read the listening address: {e}");
                return ExitCode::FAILURE;
            }
        }
    }
    let port_of = |protocol| ports.iter().find(|(p, _)| *p == protocol).map(|(_, n)| *n);
    let from_env = std::env::var(PASSWORD_VAR).ok().filter(|p| !p.is_empty());
    let password = match &from_env {
        Some(p) => p.clone(),
        None => match scratchdb_core::auth::generate_password() {
            Ok(p) => p,
            Err(e) => {
                eprintln!("Error [internal]: cannot generate a password: {e}");
                return ExitCode::FAILURE;
            }
        },
    };
    let signal = match shutdown_signal() {
        Ok(s) => s,
        Err(e) => {
            eprintln!("Error [internal]: cannot install signal handlers: {e}");
            return ExitCode::FAILURE;
        }
    };
    let db = Database::with_bootstrap(Bootstrap {
        pg_port: port_of(Protocol::Pg),
        flight_port: port_of(Protocol::Flight),
    });
    for (protocol, port) in &ports {
        eprintln!(
            "scratchdb {} listening on 127.0.0.1:{port} ({})",
            scratchdb_core::VERSION,
            protocol.label()
        );
    }
    let user = scratchdb_core::auth::USER;
    for (protocol, port) in &ports {
        match (protocol, &from_env) {
            (Protocol::Pg, Some(_)) => {
                eprintln!("connect with: psql \"postgresql://{user}@127.0.0.1:{port}/scratchdb\"")
            }
            (Protocol::Pg, None) => eprintln!(
                "connect with: psql \"postgresql://{user}:{password}@127.0.0.1:{port}/scratchdb\""
            ),
            (Protocol::Flight, Some(_)) => eprintln!(
                "connect with: grpc://127.0.0.1:{port} (user {user}, password from {PASSWORD_VAR})"
            ),
            (Protocol::Flight, None) => eprintln!(
                "connect with: grpc://127.0.0.1:{port} (user {user}, password {password})"
            ),
        }
    }

    // One shutdown for all servers: the signal, or the first server failure.
    let (stop, stopped) = tokio::sync::watch::channel(false);
    let stop = Arc::new(stop);
    let on_signal = Arc::clone(&stop);
    tokio::spawn(async move {
        signal.await;
        let _ = on_signal.send(true);
    });
    let mut servers = JoinSet::new();
    for (protocol, socket) in bound {
        let db = db.clone();
        let password = password.clone();
        let mut stopped = stopped.clone();
        let shutdown = async move {
            let _ = stopped.wait_for(|stop| *stop).await;
        };
        servers.spawn(async move {
            let result = match protocol {
                Protocol::Pg => scratchdb_pgwire::serve(socket, db, &password, shutdown).await,
                Protocol::Flight => scratchdb_flight::serve(socket, db, &password, shutdown).await,
            };
            (protocol, result)
        });
    }
    let mut failed = false;
    while let Some(joined) = servers.join_next().await {
        let error = match joined {
            Ok((_, Ok(()))) => continue,
            Ok((protocol, Err(e))) => format!("{} server failed: {e}", protocol.label()),
            Err(e) => format!("server task failed: {e}"),
        };
        eprintln!("Error [io]: {error}");
        failed = true;
        let _ = stop.send(true);
    }
    if failed {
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
