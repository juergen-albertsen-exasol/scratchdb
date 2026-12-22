## MODIFIED Requirements

### Requirement: Handshake and bearer tokens
A Flight SQL client SHALL authenticate with the Flight `Handshake` call,
sending the header `authorization: Basic <base64(user:password)>` (with
or without `=` padding; the user is everything before the first `:`).
With the name of a user of the database (see the `users` spec, matched
case-insensitively) and that user's password, the handshake SHALL succeed
and return the response header `authorization: Bearer <token>` (also in
the `HandshakeResponse` payload); the token's session is signed in as that
user. Each successful handshake SHALL return a new token of at least 32
random bytes.

Every other call SHALL carry `authorization: Bearer <token>` with a token
that is still valid. The handshake SHALL fail with gRPC status
`UNAUTHENTICATED`:
- for a wrong password and for a user the database does not have, with
  the same message, containing `password authentication failed for user`
  and the name sent, so that an answer does not tell whether a user
  exists;
- for a missing or malformed `authorization` header.

Calls other than the handshake SHALL fail with gRPC status
`UNAUTHENTICATED` when the bearer token is missing or unknown, or when
the call carries Basic credentials instead of a token. A token stays
valid when its user is dropped or changes password.

#### Scenario: Successful handshake
- **WHEN** a client sends `Handshake` with Basic credentials `scratchdb` and the server password, then executes `SELECT 1 AS a` with the returned bearer token
- **THEN** the handshake returns a header `authorization` starting with `Bearer `, and the query returns the single row `1`

#### Scenario: Credentials without padding
- **WHEN** the server password is `compat-pw` and a client sends `Handshake` with `authorization: Basic c2NyYXRjaGRiOmNvbXBhdC1wdw` (base64 of `scratchdb:compat-pw` without its `=`)
- **THEN** the handshake succeeds

#### Scenario: Two handshakes, two tokens
- **WHEN** a client sends two successful handshakes
- **THEN** the two bearer tokens differ

#### Scenario: Wrong password
- **WHEN** a client sends `Handshake` with Basic credentials `scratchdb` and `wrong`
- **THEN** the call fails with `UNAUTHENTICATED` and a message containing `password authentication failed for user "scratchdb"`

#### Scenario: Unknown user
- **WHEN** a client sends `Handshake` with Basic credentials `postgres` and the server password
- **THEN** the call fails with `UNAUTHENTICATED` and a message containing `password authentication failed for user "postgres"`

#### Scenario: Another user, any spelling
- **WHEN** a client signed in as `scratchdb` executes `CREATE USER alice PASSWORD 'apw'`, and another client sends `Handshake` with Basic credentials `ALICE` and `apw` and executes `SELECT current_user AS u`
- **THEN** the handshake succeeds and the query returns `alice`

#### Scenario: A password with a colon
- **WHEN** a client signed in as `scratchdb` executes `CREATE USER bob PASSWORD 'a:b'`, and another client sends `Handshake` with Basic credentials `bob:a:b`
- **THEN** the handshake succeeds

#### Scenario: Sessions outlive a dropped user
- **WHEN** a client signed in as `alice` and a client signed in as `scratchdb` executes `DROP USER alice`, and the first client then executes `SELECT 1 AS a`
- **THEN** the query returns the single row `1`

#### Scenario: Malformed credentials
- **WHEN** a client sends `Handshake` without an `authorization` header, and then with `authorization: Basic !!!`
- **THEN** both fail with `UNAUTHENTICATED`

#### Scenario: Call without a token
- **WHEN** a client calls `GetFlightInfo` for the statement query `SELECT 1` without an `authorization` header
- **THEN** the call fails with `UNAUTHENTICATED`

#### Scenario: Unknown token
- **WHEN** a client calls `GetFlightInfo` for `SELECT 1` with `authorization: Bearer not-a-token`
- **THEN** the call fails with `UNAUTHENTICATED`

#### Scenario: Basic credentials on a statement call
- **WHEN** a client calls `GetFlightInfo` for `SELECT 1` with Basic credentials `scratchdb` and the server password instead of a token
- **THEN** the call fails with `UNAUTHENTICATED`
