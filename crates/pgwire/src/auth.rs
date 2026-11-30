//! Startup and authentication (pg-wire spec "Password authentication" and
//! "Server parameters", design D5 and D11): SCRAM-SHA-256 for the single user
//! `scratchdb`, UTF8 only, fixed server parameters.

use std::collections::HashMap;
use std::fmt::Debug;
use std::sync::Arc;

use async_trait::async_trait;
use futures::Sink;
use pgwire::api::ClientInfo;
use pgwire::api::auth::sasl::SASLAuthStartupHandler;
use pgwire::api::auth::sasl::scram::{ScramAuth, gen_salted_password};
use pgwire::api::auth::{AuthSource, LoginInfo, Password, ServerParameterProvider, StartupHandler};
use pgwire::error::{PgWireError, PgWireResult};
use pgwire::messages::{PgWireBackendMessage, PgWireFrontendMessage};

use crate::errors::fatal_error;

/// The only user in step 3a; it becomes the built-in admin in step 4.
pub const USER: &str = "scratchdb";

const ITERATIONS: usize = 4096;

/// Startup parameters that initialize the session settings of the same name
/// (pg-wire spec "Server parameters", design D13).
pub(crate) const APPLICATION_NAME: &str = "application_name";
pub(crate) const EXTRA_FLOAT_DIGITS: &str = "extra_float_digits";

/// The salted password, computed once at startup.
#[derive(Debug)]
struct Credentials {
    salt: Vec<u8>,
    salted: Vec<u8>,
}

#[async_trait]
impl AuthSource for Credentials {
    async fn get_password(&self, login: &LoginInfo) -> PgWireResult<Password> {
        match login.user() {
            Some(USER) => Ok(Password::new(Some(self.salt.clone()), self.salted.clone())),
            Some(other) => Err(fatal_error(
                "28000",
                format!("user \"{other}\" does not exist; connect as user \"{USER}\""),
            )),
            None => Err(fatal_error(
                "28000",
                format!("no user name given; connect as user \"{USER}\""),
            )),
        }
    }
}

/// Server parameters reported after authentication.
#[derive(Debug)]
struct Parameters;

impl ServerParameterProvider for Parameters {
    fn server_parameters<C>(&self, _client: &C) -> Option<HashMap<String, String>>
    where
        C: ClientInfo,
    {
        let params = [
            (
                "server_version",
                format!("16.0 (scratchdb {})", scratchdb_core::VERSION),
            ),
            ("server_encoding", "UTF8".into()),
            ("client_encoding", "UTF8".into()),
            ("DateStyle", "ISO, MDY".into()),
            ("IntervalStyle", "postgres".into()),
            ("integer_datetimes", "on".into()),
            ("standard_conforming_strings", "on".into()),
            ("TimeZone", "UTC".into()),
        ];
        Some(
            params
                .into_iter()
                .map(|(k, v)| (k.to_string(), v))
                .collect(),
        )
    }
}

/// SCRAM startup, after checking the client encoding.
pub(crate) struct Startup {
    inner: SASLAuthStartupHandler<Parameters>,
}

impl std::fmt::Debug for Startup {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Startup").finish_non_exhaustive()
    }
}

impl Startup {
    /// Build the handler for `password`, with `salt` (16 random bytes).
    pub(crate) fn new(password: &str, salt: Vec<u8>) -> Self {
        let salted = gen_salted_password(password, &salt, ITERATIONS);
        let mut scram = ScramAuth::new(Arc::new(Credentials { salt, salted }));
        scram.set_iterations(ITERATIONS);
        let inner = SASLAuthStartupHandler::new(Arc::new(Parameters)).with_scram(scram);
        Self { inner }
    }
}

fn is_utf8(encoding: &str) -> bool {
    let e = encoding.trim_matches(|c| c == '\'' || c == '"');
    e.eq_ignore_ascii_case("UTF8")
        || e.eq_ignore_ascii_case("UTF-8")
        || e.eq_ignore_ascii_case("UNICODE")
}

#[async_trait]
impl StartupHandler for Startup {
    async fn on_startup<C>(
        &self,
        client: &mut C,
        message: PgWireFrontendMessage,
    ) -> PgWireResult<()>
    where
        C: ClientInfo + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        if let PgWireFrontendMessage::Startup(startup) = &message {
            if let Some(encoding) = startup.parameters.get("client_encoding")
                && !is_utf8(encoding)
            {
                return Err(fatal_error(
                    "22023",
                    format!("client_encoding {encoding} is not supported; scratchdb uses UTF8"),
                ));
            }
            // Same range as the session setting (sql-admin "Postgres client
            // settings"); checked here so the connection fails at startup.
            if let Some(digits) = startup.parameters.get(EXTRA_FLOAT_DIGITS)
                && !digits
                    .trim()
                    .parse::<i32>()
                    .is_ok_and(|d| (-15..=3).contains(&d))
            {
                return Err(fatal_error(
                    "22P02",
                    format!(
                        "invalid value for {EXTRA_FLOAT_DIGITS}: {digits} (an integer from -15 to 3)"
                    ),
                ));
            }
        }
        self.inner.on_startup(client, message).await
    }
}
