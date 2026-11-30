//! The Flight `CloseSession` action (flight-sql spec "Token is a session").
//! arrow-flight 60 does not generate these messages, so they are declared
//! here as in `Flight.proto`.

/// Action type of `CloseSession`.
pub(crate) const CLOSE_SESSION: &str = "CloseSession";

/// `CloseSessionRequest`: no fields.
#[derive(Clone, PartialEq, prost::Message)]
pub(crate) struct CloseSessionRequest {}

/// `CloseSessionResult`.
#[derive(Clone, PartialEq, prost::Message)]
pub(crate) struct CloseSessionResult {
    /// `CloseSessionResult.Status`: 1 = CLOSED.
    #[prost(int32, tag = "1")]
    pub(crate) status: i32,
}

impl CloseSessionResult {
    /// `CLOSED` in `CloseSessionResult.Status`.
    pub(crate) const CLOSED: i32 = 1;

    pub(crate) fn closed() -> Self {
        Self {
            status: Self::CLOSED,
        }
    }
}
