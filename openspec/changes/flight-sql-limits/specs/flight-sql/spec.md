## ADDED Requirements

### Requirement: Call deadlines
The server SHALL give a call with the gRPC header `grpc-timeout` (1 to
8 digits and a unit `H`, `M`, `S`, `m`, `u` or `n`) a deadline: the
time the server received it plus the timeout. Every statement the call runs, and
a query that `DoGet` streams, SHALL stop when the deadline passes and
the call SHALL end with `DEADLINE_EXCEEDED` and a message containing
`the call's deadline passed (grpc-timeout)`. A malformed `grpc-timeout`
SHALL be ignored. The session's `statement_timeout` (`sql-admin`,
"Statement timeout setting") SHALL apply as well; whichever passes
first stops the statement, with its own message. A statement stopped by
the deadline is rolled back as one stopped by `statement_timeout`, and
the session goes on.

#### Scenario: A call's deadline stops its statement
- **WHEN** a client sends `GetFlightInfo` of `CREATE TABLE t AS SELECT range AS a FROM range(10000000000)` with `grpc-timeout: 100m`, then `SELECT count(*) FROM information_schema.tables WHERE table_name = 't'`
- **THEN** the first call fails with `DEADLINE_EXCEEDED` and a message containing `grpc-timeout`, and the count is 0

#### Scenario: A stream's deadline
- **WHEN** a client gets a `FlightInfo` for `SELECT count(*) FROM range(10000000000)` and sends `DoGet` of its ticket with `grpc-timeout: 100m`
- **THEN** the `DoGet` ends with `DEADLINE_EXCEEDED`

#### Scenario: The earlier of the two wins
- **WHEN** a client executes `SET statement_timeout = '50ms'` and sends `GetFlightInfo` of `CREATE TABLE t AS SELECT range AS a FROM range(10000000000)` with `grpc-timeout: 1M`
- **THEN** the call fails with `CANCELLED` and a message containing `statement timeout`

#### Scenario: A generous deadline changes nothing
- **WHEN** a client runs `SELECT 42 AS a` with `grpc-timeout: 10S` on `GetFlightInfo` and `DoGet`
- **THEN** the result is 42

#### Scenario: A malformed deadline is ignored
- **WHEN** a client runs `SELECT 42 AS a` with `grpc-timeout: soon`
- **THEN** the result is 42

### Requirement: Cancelling a FlightInfo
The action `CancelFlightInfo` SHALL take a `CancelFlightInfoRequest`
holding a `FlightInfo` the server gave the same token, and answer one
`Result` holding a `CancelFlightInfoResult`:

- for a ticket not yet redeemed: the ticket is dropped and the status
  is `CANCELLED`; a later `DoGet` of it fails with `NOT_FOUND`;
- for a ticket whose `DoGet` is streaming: the statement is stopped and
  the status is `CANCELLING`; the `DoGet` ends with `CANCELLED` and a
  message containing `the statement was cancelled by its client`;
- for the ticket of `CommandGetSqlInfo` or a metadata command, where
  nothing runs: `NOT_CANCELLABLE`.

A `FlightInfo` whose ticket the token does not hold (redeemed, expired,
of another token, or none) SHALL fail with `NOT_FOUND`, and a body that
is no `CancelFlightInfoRequest` with `INVALID_ARGUMENT`.

#### Scenario: Dropping a ticket
- **WHEN** a client gets a `FlightInfo` for `SELECT 1 AS a`, sends `CancelFlightInfo` with it, then `DoGet` of its ticket
- **THEN** the action answers `CANCELLED` and the `DoGet` fails with `NOT_FOUND`

#### Scenario: Stopping a stream
- **WHEN** a client gets a `FlightInfo` for `SELECT count(*) FROM range(10000000000)`, starts `DoGet` of its ticket, and a second connection with the same token sends `CancelFlightInfo` with that `FlightInfo` while it runs
- **THEN** the action answers `CANCELLING` and the `DoGet` ends with `CANCELLED` and a message containing `cancelled by its client`

#### Scenario: Nothing to cancel
- **WHEN** a client sends `CancelFlightInfo` with the `FlightInfo` of `CommandGetSqlInfo`, then with the `FlightInfo` of `SELECT 1` whose ticket it has redeemed
- **THEN** the first answers `NOT_CANCELLABLE`, the second fails with `NOT_FOUND`

### Requirement: Expiring tickets, streams and sessions
The server SHALL end what a client left, by the global settings
`ticket_timeout`, `stream_timeout` and `idle_session_timeout`
(`sql-admin`, "Flight SQL limit settings"), each checked at least four
times a second:

- a ticket not redeemed `ticket_timeout` after its `GetFlightInfo` is
  dropped (a bound query is released); a later `DoGet` fails with
  `NOT_FOUND`;
- a response whose client grants no flow-control window for
  `stream_timeout` (it stopped reading) is reset with `RST_STREAM` and
  the code `CANCEL`, and its statement stops;
- a session without a call for `idle_session_timeout` ends: its open
  transaction is rolled back, its prepared statements and tickets are
  released, it leaves `information_schema.sessions`, and every later
  call with its token fails with `UNAUTHENTICATED` and a message
  containing `sign in again`.

A setting of `0` turns that expiry off. The settings apply to Flight SQL
sessions only; the local CLI's session never expires. A prepared
statement handle SHALL live until `ClosePreparedStatement` or the end of
its session.

#### Scenario: A ticket never redeemed
- **WHEN** an admin sets `ticket_timeout` to `'200ms'`, a client gets a `FlightInfo` for `SELECT 1 AS a`, waits one second and sends `DoGet` of its ticket
- **THEN** the `DoGet` fails with `NOT_FOUND`

#### Scenario: A stream nobody reads
- **WHEN** an admin sets `stream_timeout` to `'200ms'`, and a client sends `DoGet` of `SELECT range FROM range(100000000)` and stops reading after the first message
- **THEN** within two seconds the server resets the stream with `CANCEL` and `information_schema.queries` no longer lists the statement

#### Scenario: An idle session
- **WHEN** an admin sets `idle_session_timeout` to `'200ms'`, a client signs in, executes `BEGIN` and `INSERT INTO t VALUES (1)`, waits one second and executes `SELECT 1`
- **THEN** the call fails with `UNAUTHENTICATED` and a message containing `sign in again`, and `SELECT count(*) FROM t` in another session returns 0

#### Scenario: A session in use does not expire
- **WHEN** an admin sets `idle_session_timeout` to `'500ms'`, and a client executes `SELECT 1` every 200 milliseconds for two seconds
- **THEN** every call succeeds

### Requirement: Sign-in limits
The server SHALL limit sign-ins:

- **Failures per address.** The server SHALL count failed `Handshake`s
  per client address (without its port). While an address has three or
  more failures, the last of them less than 10 minutes ago, every
  `Handshake` from it SHALL wait before its password is checked: 1
  second after the third failure, twice as long after each further one,
  at most 30 seconds. A successful sign-in from the address, or 10
  minutes without a failure, SHALL clear its count. No user is ever
  locked out.
- **Password checks at once.** At most 4 password checks SHALL run at
  the same time; further sign-ins wait for one of them to end.
- **Sessions.** A `Handshake` while the server holds `max_sessions`
  Flight SQL sessions (`sql-admin`, "Flight SQL limit settings") SHALL
  fail with `RESOURCE_EXHAUSTED` and a message containing
  `max_sessions`, before the password is checked. Lowering the setting
  SHALL end no session.

MySQL delays connections after failures (`connection_control`) and can
lock accounts; PostgreSQL waits a fixed time after each failure
(`auth_delay`); its `max_connections` defaults to 100 (from
documentation).

#### Scenario: Failures slow an address down
- **WHEN** a client from 127.0.0.1 fails to sign in three times, then signs in with a wrong password once more
- **THEN** the first three failures are answered at once and the fourth after at least one second

#### Scenario: A success clears the count
- **WHEN** a client from 127.0.0.1 fails to sign in twice, signs in with the right password, then fails twice more
- **THEN** every answer comes at once

#### Scenario: Too many sessions
- **WHEN** an admin sets `max_sessions` to 2 while signed in, a second client signs in, a third tries to sign in, then the second closes its session and the third tries again
- **THEN** the third's first `Handshake` fails with `RESOURCE_EXHAUSTED` and a message containing `max_sessions`, and its second succeeds
