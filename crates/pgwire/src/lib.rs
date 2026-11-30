//! scratchdb-pgwire: the Postgres wire protocol server (pg-wire spec).
//!
//! A thin transport over `scratchdb-core`, like the CLI: each connection gets
//! its own [`Session`](scratchdb_core::Session) of one shared
//! [`Database`]; statements run through the session layer, results are
//! encoded as Postgres types, and errors carry a SQLSTATE derived from the
//! error category. Authentication is SCRAM-SHA-256 for the single user
//! `scratchdb`. The server listens on 127.0.0.1 only and has no TLS. The
//! protocol itself (framing, startup, SCRAM, extended-query state) comes from
//! the `pgwire` crate.

mod auth;
mod errors;
mod handler;
mod types;

use std::future::Future;
use std::io;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;

use pgwire::api::auth::StartupHandler;
use pgwire::api::query::{ExtendedQueryHandler, SimpleQueryHandler};
use pgwire::api::{ClientInfo, ErrorHandler, PgWireServerHandlers};
use pgwire::error::PgWireError;
use scratchdb_core::Database;
use scratchdb_core::auth::USER;
use tokio::net::TcpListener;
use tokio::task::JoinSet;

use crate::auth::Startup;
use crate::handler::Backend;

/// Bind the listener on `127.0.0.1:<port>`; port 0 picks a free port.
pub async fn bind(port: u16) -> io::Result<TcpListener> {
    TcpListener::bind(SocketAddr::from((Ipv4Addr::LOCALHOST, port))).await
}

/// The handlers of one connection.
struct Connection {
    backend: Arc<Backend>,
    startup: Arc<Startup>,
}

/// Rewrites pgwire's own authentication message into Postgres' wording.
#[derive(Debug)]
struct Errors;

impl ErrorHandler for Errors {
    fn on_error<C>(&self, _client: &C, error: &mut PgWireError)
    where
        C: ClientInfo,
    {
        if matches!(error, PgWireError::InvalidPassword(_)) {
            *error = errors::fatal_error(
                "28P01",
                format!("password authentication failed for user \"{USER}\""),
            );
        }
    }
}

impl PgWireServerHandlers for Connection {
    fn error_handler(&self) -> Arc<impl ErrorHandler> {
        Arc::new(Errors)
    }

    fn simple_query_handler(&self) -> Arc<impl SimpleQueryHandler> {
        Arc::clone(&self.backend)
    }

    fn extended_query_handler(&self) -> Arc<impl ExtendedQueryHandler> {
        Arc::clone(&self.backend)
    }

    fn startup_handler(&self) -> Arc<impl StartupHandler> {
        Arc::clone(&self.startup)
    }
}

/// Accept connections on `listener` until `shutdown` completes, then close
/// all open connections and return. Each connection gets its own session of
/// `db` and must authenticate as [`USER`] with `password`.
pub async fn serve(
    listener: TcpListener,
    db: Database,
    password: &str,
    shutdown: impl Future<Output = ()>,
) -> io::Result<()> {
    let mut salt = vec![0u8; 16];
    getrandom::fill(&mut salt).map_err(io::Error::other)?;
    let startup = Arc::new(Startup::new(password, salt));
    let mut connections = JoinSet::new();
    tokio::pin!(shutdown);
    loop {
        tokio::select! {
            () = &mut shutdown => break,
            accepted = listener.accept() => {
                let (socket, peer) = match accepted {
                    Ok(a) => a,
                    Err(e) => {
                        eprintln!("scratchdb: cannot accept a connection: {e}");
                        continue;
                    }
                };
                let handlers = Connection {
                    backend: Arc::new(Backend::new(db.session())),
                    startup: Arc::clone(&startup),
                };
                connections.spawn(async move {
                    if let Err(e) = pgwire::tokio::process_socket(socket, None, handlers).await {
                        eprintln!("scratchdb: connection from {peer} failed: {e}");
                    }
                });
            }
            // Reap finished connections so the set does not grow.
            Some(_) = connections.join_next(), if !connections.is_empty() => {}
        }
    }
    connections.shutdown().await;
    Ok(())
}
