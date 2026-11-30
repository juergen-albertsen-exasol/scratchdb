//! Bearer tokens and the session behind each (flight-sql spec "Handshake and
//! bearer tokens", "Token is a session", design D4).

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use base64::Engine;
use base64::alphabet;
use base64::engine::DecodePaddingMode;
use base64::engine::general_purpose::{GeneralPurpose, GeneralPurposeConfig};
use datafusion::common::ScalarValue;
use scratchdb_core::{Database, Prepared, QueryResult, Session};
use tonic::Status;
use tonic::metadata::MetadataMap;

/// Standard base64, with or without `=` padding: the Go Flight client (used
/// by ADBC) sends Basic credentials unpadded.
const BASE64: GeneralPurpose = GeneralPurpose::new(
    &alphabet::STANDARD,
    GeneralPurposeConfig::new()
        .with_encode_padding(true)
        .with_decode_padding_mode(DecodePaddingMode::Indifferent),
);

/// Header that carries credentials and tokens.
pub(crate) const AUTHORIZATION: &str = "authorization";
const BASIC: &str = "Basic ";
const BEARER: &str = "Bearer ";

/// A statement result waiting to be redeemed by `DoGet` (design D5).
#[derive(Debug)]
pub(crate) enum Pending {
    /// A query, run when the ticket is redeemed.
    Query {
        prepared: Box<Prepared>,
        params: Vec<ScalarValue>,
    },
    /// A statement that already ran; its (small) result.
    Done(QueryResult),
}

/// A prepared statement and the parameter values bound to it last.
#[derive(Debug)]
pub(crate) struct PreparedEntry {
    pub(crate) prepared: Prepared,
    pub(crate) bound: Option<Vec<ScalarValue>>,
}

/// The state of one bearer token.
#[derive(Debug)]
pub(crate) struct SessionState {
    pub(crate) session: Session,
    tickets: Mutex<HashMap<u64, (Pending, datafusion::arrow::datatypes::SchemaRef)>>,
    prepared: Mutex<HashMap<u64, PreparedEntry>>,
    next_id: AtomicU64,
}

/// Lock a mutex; a poisoned lock only means another call panicked, and the
/// maps stay consistent (every update is a single insert or remove).
fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl SessionState {
    fn new(session: Session) -> Self {
        Self {
            session,
            tickets: Mutex::default(),
            prepared: Mutex::default(),
            next_id: AtomicU64::new(1),
        }
    }

    fn next_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    /// Store a pending result with the schema announced for it; returns its
    /// ticket id.
    pub(crate) fn add_ticket(
        &self,
        pending: Pending,
        schema: datafusion::arrow::datatypes::SchemaRef,
    ) -> u64 {
        let id = self.next_id();
        lock(&self.tickets).insert(id, (pending, schema));
        id
    }

    /// Remove and return a pending result (tickets are single-use).
    pub(crate) fn take_ticket(
        &self,
        id: u64,
    ) -> Option<(Pending, datafusion::arrow::datatypes::SchemaRef)> {
        lock(&self.tickets).remove(&id)
    }

    pub(crate) fn add_prepared(&self, prepared: Prepared) -> u64 {
        let id = self.next_id();
        lock(&self.prepared).insert(
            id,
            PreparedEntry {
                prepared,
                bound: None,
            },
        );
        id
    }

    /// The prepared statement and its bound values.
    pub(crate) fn prepared(&self, id: u64) -> Option<(Prepared, Option<Vec<ScalarValue>>)> {
        lock(&self.prepared)
            .get(&id)
            .map(|e| (e.prepared.clone(), e.bound.clone()))
    }

    /// Bind values to a prepared statement; false if it is unknown.
    pub(crate) fn bind(&self, id: u64, values: Vec<ScalarValue>) -> bool {
        match lock(&self.prepared).get_mut(&id) {
            Some(entry) => {
                entry.bound = Some(values);
                true
            }
            None => false,
        }
    }

    pub(crate) fn close_prepared(&self, id: u64) -> bool {
        lock(&self.prepared).remove(&id).is_some()
    }
}

/// Encode an id as an opaque handle or ticket.
pub(crate) fn encode_id(id: u64) -> Vec<u8> {
    id.to_be_bytes().to_vec()
}

/// Decode a handle or ticket; `None` for bytes this server did not issue.
pub(crate) fn decode_id(bytes: &[u8]) -> Option<u64> {
    <[u8; 8]>::try_from(bytes).ok().map(u64::from_be_bytes)
}

/// All open sessions, by token.
#[derive(Debug)]
pub(crate) struct Sessions {
    db: Database,
    password: String,
    by_token: Mutex<HashMap<String, Arc<SessionState>>>,
}

impl Sessions {
    pub(crate) fn new(db: Database, password: &str) -> Self {
        Self {
            db,
            password: password.to_string(),
            by_token: Mutex::default(),
        }
    }

    /// Check Basic credentials in `headers` and open a session; returns its
    /// new token.
    pub(crate) fn login(&self, headers: &MetadataMap) -> Result<String, Status> {
        let value = header(headers)?;
        let encoded = value.strip_prefix(BASIC).ok_or_else(|| {
            Status::unauthenticated("the handshake needs Basic credentials for user scratchdb")
        })?;
        let decoded = BASE64
            .decode(encoded.trim())
            .ok()
            .and_then(|bytes| String::from_utf8(bytes).ok())
            .ok_or_else(|| Status::unauthenticated("malformed Basic credentials"))?;
        let (user, password) = decoded
            .split_once(':')
            .ok_or_else(|| Status::unauthenticated("malformed Basic credentials"))?;
        scratchdb_core::auth::check_password(user, password, &self.password)
            .map_err(|e| Status::unauthenticated(e.to_string()))?;
        let token = new_token()?;
        let state = Arc::new(SessionState::new(self.db.session()));
        lock(&self.by_token).insert(token.clone(), state);
        Ok(token)
    }

    /// The session of the bearer token in `headers`.
    pub(crate) fn session(&self, headers: &MetadataMap) -> Result<Arc<SessionState>, Status> {
        let token = bearer(headers)?;
        lock(&self.by_token)
            .get(token)
            .cloned()
            .ok_or_else(|| Status::unauthenticated("unknown or closed session token"))
    }

    /// End the session of the bearer token in `headers`.
    pub(crate) fn close(&self, headers: &MetadataMap) -> Result<(), Status> {
        let token = bearer(headers)?;
        lock(&self.by_token)
            .remove(token)
            .map(|_| ())
            .ok_or_else(|| Status::unauthenticated("unknown or closed session token"))
    }
}

fn header(headers: &MetadataMap) -> Result<&str, Status> {
    headers
        .get(AUTHORIZATION)
        .ok_or_else(|| Status::unauthenticated("missing authorization header"))?
        .to_str()
        .map_err(|_| Status::unauthenticated("malformed authorization header"))
}

fn bearer(headers: &MetadataMap) -> Result<&str, Status> {
    header(headers)?.strip_prefix(BEARER).ok_or_else(|| {
        Status::unauthenticated(
            "expected a bearer token; authenticate with the Handshake call first",
        )
    })
}

/// 32 random bytes, hex-encoded.
fn new_token() -> Result<String, Status> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes)
        .map_err(|e| Status::internal(format!("cannot create a session token: {e}")))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// The response header value for a token.
pub(crate) fn bearer_value(token: &str) -> String {
    format!("{BEARER}{token}")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn headers(value: &str) -> MetadataMap {
        let mut map = MetadataMap::new();
        if let Ok(v) = value.parse() {
            map.insert(AUTHORIZATION, v);
        }
        map
    }

    fn basic(user: &str, password: &str) -> MetadataMap {
        headers(&format!(
            "Basic {}",
            BASE64.encode(format!("{user}:{password}"))
        ))
    }

    #[test]
    fn login_then_session_then_close() {
        let sessions = Sessions::new(Database::new(), "pw");
        let token = match sessions.login(&basic("scratchdb", "pw")) {
            Ok(t) => t,
            Err(e) => panic!("{e}"),
        };
        assert_eq!(token.len(), 64);
        let with_token = headers(&bearer_value(&token));
        assert!(sessions.session(&with_token).is_ok());
        assert!(sessions.close(&with_token).is_ok());
        assert!(sessions.session(&with_token).is_err());
    }

    #[test]
    fn login_failures_are_unauthenticated() {
        let sessions = Sessions::new(Database::new(), "pw");
        for (h, fragment) in [
            (
                basic("scratchdb", "wrong"),
                "password authentication failed",
            ),
            (basic("postgres", "pw"), "scratchdb"),
            (MetadataMap::new(), "authorization"),
            (headers("Basic !!!"), "malformed"),
            (headers("Bearer x"), "Basic"),
        ] {
            match sessions.login(&h) {
                Ok(_) => panic!("accepted {h:?}"),
                Err(s) => {
                    assert_eq!(s.code(), tonic::Code::Unauthenticated);
                    assert!(s.message().contains(fragment), "{}", s.message());
                }
            }
        }
    }

    #[test]
    fn unpadded_basic_credentials() {
        use base64::engine::general_purpose::STANDARD_NO_PAD;
        let sessions = Sessions::new(Database::new(), "compat-pw");
        // "scratchdb:compat-pw" needs one `=` of padding.
        let unpadded = STANDARD_NO_PAD.encode("scratchdb:compat-pw");
        assert!(!unpadded.ends_with('='));
        assert!(
            sessions
                .login(&headers(&format!("Basic {unpadded}")))
                .is_ok()
        );
        assert!(sessions.login(&basic("scratchdb", "compat-pw")).is_ok());
    }

    #[test]
    fn ids_round_trip() {
        assert_eq!(decode_id(&encode_id(42)), Some(42));
        assert_eq!(decode_id(b"short"), None);
    }
}
