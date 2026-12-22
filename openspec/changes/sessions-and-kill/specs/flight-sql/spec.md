## ADDED Requirements

### Requirement: Sessions ended by KILL
A Flight SQL session SHALL be listed in `information_schema.sessions`
from its `Handshake` until its token is closed (`CloseSession`) or the
server stops, with protocol `flight`, the user it signed in as and the
client's address and port (`127.0.0.1:52144`, `[::1]:52144`). After
`KILL SESSION` ended it (`sql-admin`, "Stopping statements and
sessions"), every call with its token SHALL fail with `UNAUTHENTICATED`
and a message containing `the session was ended by KILL`; the client
signs in again with a new `Handshake`. A result it was streaming SHALL
end with `CANCELLED`.

#### Scenario: Listed with its address
- **WHEN** a client signs in as `scratchdb` from 127.0.0.1 and runs `SELECT user_name, protocol, client_address LIKE '127.0.0.1:%' AS local FROM information_schema.sessions WHERE protocol = 'flight'`
- **THEN** the row is `scratchdb`, `flight`, `true`

#### Scenario: The token of a killed session
- **WHEN** client A signs in, client B runs `KILL SESSION <A's session id>`, and A then runs `SELECT 1`
- **THEN** A's call fails with `UNAUTHENTICATED` and a message containing `the session was ended by KILL`, and after a new `Handshake` A's `SELECT 1` returns 1

#### Scenario: A stream of a killed statement
- **WHEN** client A gets a `FlightInfo` for `SELECT range FROM range(100000000)` and client B runs `KILL QUERY` with that statement's `query_id` from `information_schema.queries` before A sends `DoGet`
- **THEN** A's `DoGet` ends with `CANCELLED` and a message containing `the statement was cancelled by KILL`
