//! scratchdb-flight: the Arrow Flight SQL server (flight-sql spec).
//!
//! A thin transport over `scratchdb-core`, like the CLI and the Postgres wire
//! server: the `Handshake` call checks Basic credentials for the single user
//! `scratchdb` and returns a bearer token; each token has its own
//! [`Session`](scratchdb_core::Session) of one shared [`Database`].
//! Statements run through the session layer; query results stream as Arrow
//! batches over `DoGet`; metadata calls list the shared catalog, and bulk
//! ingest loads Arrow batches into tables; errors become gRPC status codes derived from the
//! error category. The server listens on 127.0.0.1 only and has no TLS. The
//! protocol (gRPC, Flight SQL commands, Arrow IPC) comes from `arrow-flight`
//! and `tonic`.

mod close_session;
mod errors;
mod ingest;
mod metadata;
mod service;
mod sessions;
mod types;

use std::future::Future;
use std::io;
use std::net::SocketAddr;
use std::time::Duration;

use arrow_flight::flight_service_server::FlightServiceServer;
use scratchdb_core::Database;
use tokio::net::TcpListener;
use tokio_stream::wrappers::TcpListenerStream;

use crate::service::ScratchFlightSql;
use crate::sessions::Sessions;

/// Default port of the Flight SQL listener.
pub const DEFAULT_PORT: u16 = 50051;

/// Largest gRPC message the server decodes: one Arrow batch of an ingest
/// stream arrives as one message (flight-sql-metadata-ingest design D7).
const MAX_MESSAGE_SIZE: usize = 256 * 1024 * 1024;

/// How long open calls may continue after shutdown was requested.
const SHUTDOWN_GRACE: Duration = Duration::from_secs(1);

/// Bind the listener on `addr`.
pub async fn bind(addr: SocketAddr) -> io::Result<TcpListener> {
    TcpListener::bind(addr).await
}

/// Serve Flight SQL on `listener` until `shutdown` completes, then stop
/// accepting calls and return once open calls have finished or a short grace
/// period has passed. Each handshake gets its own session of `db` and must
/// authenticate as user `scratchdb` with `password`.
pub async fn serve(
    listener: TcpListener,
    db: Database,
    password: &str,
    shutdown: impl Future<Output = ()>,
) -> io::Result<()> {
    let service = ScratchFlightSql::new(Sessions::new(db, password));
    let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
    let server = tonic::transport::Server::builder()
        .add_service(FlightServiceServer::new(service).max_decoding_message_size(MAX_MESSAGE_SIZE))
        .serve_with_incoming_shutdown(TcpListenerStream::new(listener), async {
            let _ = stopped.await;
        });
    tokio::pin!(server);
    tokio::pin!(shutdown);
    tokio::select! {
        result = &mut server => return result.map_err(io::Error::other),
        () = &mut shutdown => {}
    }
    let _ = stop.send(());
    match tokio::time::timeout(SHUTDOWN_GRACE, server).await {
        Ok(result) => result.map_err(io::Error::other),
        // Long-running streams are cut off; dropping the server closes them.
        Err(_) => Ok(()),
    }
}
