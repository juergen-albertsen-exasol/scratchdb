# flight-sql Specification

## Purpose
Arrow Flight SQL is the programmatic interface of scratchdb: clients such
as ADBC connect to `scratchdb serve` over gRPC, authenticate with the
server password and receive a bearer token that is their session, run
statement queries and receive the results as Arrow batches, run
statement updates with their update counts, prepare statements and bind
their parameters as Arrow values, and see errors as gRPC status with the
CLI's text. They read catalog metadata (catalogs, schemas,
tables, type information, keys) as `information_schema` shows it, and
load Arrow streams into new or existing tables with bulk ingest, also
over TLS (`grpc+tls://`). This spec covers steps 16.1 to 16.5 and 16.7.
## Requirements
### Requirement: Flight SQL over gRPC
The server SHALL speak Arrow Flight SQL: the gRPC service
`arrow.flight.protocol.FlightService` over HTTP/2 (clients connect to
`grpc://127.0.0.1:<port>`, or to `grpc+tls://127.0.0.1:<port>` when the
server speaks TLS, see the `server` spec, "TLS"; HTTP/2 with prior
knowledge, no upgrade from HTTP/1.1, also inside TLS), with Flight SQL commands packed as
`google.protobuf.Any` in `FlightDescriptor`s, tickets and actions, and
results as Arrow IPC streams in `FlightData` messages.

Each connection SHALL be served independently: several clients SHALL be
connected at the same time, each with its own calls, and their
queries SHALL run at the same time, and no statement of a client SHALL
wait for another client's running query (see query-execution, "Queries
of several sessions run at the same time"); statements that write run
one at a time. A connection that breaks the protocol (bytes that are no
HTTP/2, a malformed frame or header block) SHALL be closed without
affecting other connections. A request message larger than 256 MiB
SHALL fail with `RESOURCE_EXHAUSTED`.

#### Scenario: Two clients at once
- **WHEN** clients A and B connect and authenticate, A executes `CREATE TABLE t AS SELECT 1 AS a`, B executes `INSERT INTO t VALUES (2)`, and A executes `SELECT sum(a) AS s FROM t`
- **THEN** A receives the single row `3`

#### Scenario: A connection that is no HTTP/2
- **WHEN** a client connects and sends `GET / HTTP/1.1\r\nHost: x\r\n\r\n`, and a second client then connects, authenticates and executes `SELECT 1 AS a`
- **THEN** the server closes the first connection, and the second client receives the single row `1`

#### Scenario: A request too large
- **WHEN** a client sends a `GetFlightInfo` whose gRPC message is 300 MiB long
- **THEN** the call fails with `RESOURCE_EXHAUSTED`, and the client's next `GetFlightInfo` for `SELECT 1 AS a` on the same connection succeeds

#### Scenario: A running query does not hold up another client
- **WHEN** clients A and B connect and authenticate, `CREATE TABLE t AS SELECT 1 AS a` is executed, A executes `SELECT sum(a) AS s FROM t`, held running by a test hook, and meanwhile B executes `INSERT INTO t VALUES (2)` and `SELECT sum(a) AS s FROM t`
- **THEN** B's statements complete while A's query runs and B receives the single row `3`; A then receives the single row `1`

#### Scenario: Flight SQL inside TLS
- **WHEN** a server speaks TLS (`server` spec, "A TLS server"), and clients A and B connect over TLS, authenticate, A executes `CREATE TABLE t AS SELECT 1 AS a`, B executes `INSERT INTO t VALUES (2)`, and A executes `SELECT sum(a) AS s FROM t`
- **THEN** A receives the single row `3`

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

### Requirement: Token is a session
Each bearer token SHALL have its own session of the server's one
database, created by the handshake. Every call carrying the token SHALL
run in that session, from any connection:
- `SET` SHALL apply to later calls with the same token only;
- `SET GLOBAL` SHALL apply to all sessions, including open ones;
- tables, views and schemas SHALL be visible to all sessions;
- a transaction opened with `BEGIN` SHALL stay open across calls of the
  token until `COMMIT` or `ROLLBACK`, and its changes SHALL be invisible
  to other tokens until it commits.

The action `CloseSession` SHALL end the token's session: it SHALL return
the status `CLOSED`, roll back an open transaction, free the results the
session still holds, and later calls with that token SHALL fail with
`UNAUTHENTICATED`. Sessions not closed SHALL live until the server stops.

#### Scenario: Settings persist across calls of one token
- **WHEN** a client executes `SET TimeZone = 'Asia/Tokyo'` and, in a later call with the same token, `SHOW TimeZone`
- **THEN** the second call returns the single row `('TimeZone', 'Asia/Tokyo')`

#### Scenario: Settings are per token
- **WHEN** token A executes `SET TimeZone = 'Asia/Tokyo'`, and token B from a second handshake executes `SELECT current_setting('TimeZone') = 'Asia/Tokyo' AS same`
- **THEN** token B receives the single row `false`

#### Scenario: Tables are shared
- **WHEN** token A executes `CREATE TABLE t (id INTEGER)` and `INSERT INTO t VALUES (1), (2)`, and token B then executes `SELECT count(*) AS n FROM t`
- **THEN** token B receives the single row `2`

#### Scenario: Global settings reach open sessions
- **WHEN** tokens A and B exist, A executes `SET GLOBAL memory_limit = '2GiB'`, and B then executes `SHOW memory_limit`
- **THEN** B receives the single row `('memory_limit', '2.0 GiB')`

#### Scenario: A transaction across calls
- **WHEN** the table `t` holds 2 rows, token A executes `BEGIN` and `INSERT INTO t VALUES (3)` in separate calls, token B executes `SELECT count(*) AS n FROM t`, token A executes `COMMIT`, and token B executes the same query again
- **THEN** token B receives `2` and then `3`

#### Scenario: Close the session
- **WHEN** a client calls the action `CloseSession` with its token, then executes `SELECT 1` with the same token
- **THEN** the action returns the status `CLOSED`, and the query fails with `UNAUTHENTICATED`

#### Scenario: Closing rolls back
- **WHEN** token A executes `BEGIN` and `CREATE TABLE gone (a INTEGER)`, calls `CloseSession`, and token B executes `SELECT * FROM gone`
- **THEN** token B's query fails with `INVALID_ARGUMENT` and a message starting with `Error [binding]:`

### Requirement: Statement queries
`GetFlightInfo` with `CommandStatementQuery` SHALL accept exactly one SQL
statement of any kind the CLI accepts, in the token's session. Its
`FlightInfo` SHALL carry:
- the result's schema (see "Arrow result types");
- exactly one endpoint, without locations (the client reuses its
  connection), whose ticket `DoGet` redeems for the result's rows;
- `total_records`: `-1` for a query, the number of rows otherwise;
- `total_bytes`: `-1`.

A query (`SELECT`, `VALUES`, `WITH`, a set operation, `SHOW TABLES`,
`SHOW SCHEMAS`, `SHOW DATABASES`, `SHOW ALL`) SHALL be parsed and bound
at `GetFlightInfo`, and SHALL run when its ticket is redeemed (see
"Streamed results"), reading the data as of `GetFlightInfo`, as a
PostgreSQL cursor reads the snapshot of its `DECLARE`. A query that does
not parse or bind SHALL fail `GetFlightInfo` (see "Errors as gRPC
status") and give no ticket; an error while it runs reaches the client
in `DoGet`.

Any other statement SHALL run before `GetFlightInfo` returns, as the CLI
runs it, and its result SHALL be the same as on the CLI: statements that
return no rows on the CLI (`CREATE`, `DROP`, `SET`, `BEGIN`, ...) SHALL
return a schema without fields and no rows; `INSERT`, `CREATE TABLE ...
AS` and `COPY ... TO` SHALL return their single `count` column; `SHOW
<setting>` and `DESCRIBE` their rows. A statement that fails SHALL fail
`GetFlightInfo` and give no ticket. The reference also runs `SHOW
<setting>` and `DESCRIBE` at `DoGet`; here their rows come from
`GetFlightInfo`, which differs only when the session changes the setting
in between.

A ticket SHALL be redeemable once, and only with the token of the
session that created it. Otherwise `DoGet` SHALL fail with `NOT_FOUND`.
A text with no statement or with several statements SHALL fail with
`INVALID_ARGUMENT` and a message starting with `Error [syntax]:`.

#### Scenario: Query
- **WHEN** a client executes the statement query `SELECT id, name FROM (VALUES (1, 'alice'), (2, 'bob')) AS t(id, name) ORDER BY id`
- **THEN** the `FlightInfo` schema has the fields `id` and `name`, `total_records` is -1, and `DoGet` returns the rows `(1, 'alice')` and `(2, 'bob')`

#### Scenario: Empty result
- **WHEN** a client executes the statement query `SELECT 1 AS a WHERE false`
- **THEN** the `FlightInfo` schema has the field `a`, `total_records` is -1, and `DoGet` returns no rows

#### Scenario: DDL through a statement query
- **WHEN** a client calls `GetFlightInfo` for the statement query `CREATE TABLE q (id INTEGER)` and, without calling `DoGet`, executes `SELECT count(*) AS n FROM q`
- **THEN** the first `FlightInfo` schema has no fields, and the second query returns the single row `0`

#### Scenario: Insert through a statement query
- **WHEN** the table `q` exists and a client executes the statement query `INSERT INTO q VALUES (1), (2)`
- **THEN** `total_records` is 1 and `DoGet` returns one column `count` with the single row `2`

#### Scenario: Ticket redeemed twice
- **WHEN** a client redeems the ticket of the statement query `SELECT 1 AS a` with `DoGet` twice
- **THEN** the first `DoGet` returns the single row `1`, and the second fails with `NOT_FOUND`

#### Scenario: Ticket of another session
- **WHEN** token A gets the ticket of the statement query `SELECT 1 AS a`, and token B redeems it with `DoGet`
- **THEN** the `DoGet` fails with `NOT_FOUND`, and token A can still redeem it and receives the single row `1`

#### Scenario: A ticket that was never issued
- **WHEN** a client calls `DoGet` with the ticket bytes `nope`
- **THEN** the call fails with `NOT_FOUND`

#### Scenario: Several statements
- **WHEN** a client calls `GetFlightInfo` for the statement query `SELECT 1; SELECT 2`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [syntax]:`

#### Scenario: No statement
- **WHEN** a client calls `GetFlightInfo` for the statement query `  -- nothing`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [syntax]:`

#### Scenario: A query that does not bind
- **WHEN** a client calls `GetFlightInfo` for the statement query `SELECT nope FROM (VALUES (1)) AS t(a)`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [binding]:`, and no ticket is returned

#### Scenario: A query reads the data as of GetFlightInfo
- **WHEN** `CREATE TABLE t AS SELECT 1 AS a` is executed, token A gets the `FlightInfo` of `SELECT sum(a) AS s FROM t`, token B executes `INSERT INTO t VALUES (2)`, and A then redeems its ticket
- **THEN** A receives the single row `1`, and a new `SELECT sum(a) AS s FROM t` returns `3`

#### Scenario: A query bound in a transaction that ended
- **WHEN** `CREATE TABLE t AS SELECT 1 AS a` is executed, a client executes `BEGIN` and `INSERT INTO t VALUES (2)`, gets the `FlightInfo` of `SELECT sum(a) AS s FROM t`, executes `ROLLBACK`, and then redeems the ticket
- **THEN** it receives the single row `3`, and a new `SELECT sum(a) AS s FROM t` returns `1`

#### Scenario: SHOW TABLES at DoGet
- **WHEN** a client gets the `FlightInfo` of `SHOW TABLES` and then redeems its ticket
- **THEN** the schema has the fields `table_catalog`, `table_schema`, `table_name` and `table_type`, and `total_records` is -1

### Requirement: Sending results
`DoGet` SHALL send the ticket's result as an Arrow IPC stream: the
schema, then the rows in record batches in result order, then the end of
the stream, and finish the call with status `OK`. A record batch SHALL
hold at most 2,048 rows, and a `FlightData` message SHALL be at most
4 MiB unless one row alone is larger, so clients with gRPC's default
receive limit of 4 MiB read every result. An empty result SHALL send the
schema and no batch.

A ticket SHALL be held by the session from `GetFlightInfo` until it is
redeemed or the session is closed: a statement's collected result, whose
memory SHALL count against `memory_limit`, or a query bound but not yet
run, which holds the tables it read. Sending SHALL NOT hold the
database's lock: other sessions' statements SHALL run while a client
reads a result.

#### Scenario: Large result
- **WHEN** a client executes `SELECT generate_series AS v FROM generate_series(1, 1000000)` and sums the received values
- **THEN** it receives 1000000 rows in batches of at most 2048 rows, with the sum `500000500000`

#### Scenario: Long strings
- **WHEN** a client executes `SELECT repeat('x', 1000000) AS s FROM generate_series(1, 20)`
- **THEN** it receives 20 rows, each a string of 1000000 characters, and no `FlightData` message is longer than 4 MiB

#### Scenario: Error while the query runs
- **WHEN** a client executes `SELECT 1 / (generate_series - 100000) AS x FROM generate_series(1, 200000)`
- **THEN** `GetFlightInfo` succeeds, and `DoGet` sends at least one record batch and then fails with `INVALID_ARGUMENT` and a message starting with `Error [execution]:`

#### Scenario: Another session runs while a result is held
- **WHEN** token A gets the `FlightInfo` of `SELECT generate_series FROM generate_series(1, 1000000)` without redeeming its ticket, and token B executes `SELECT 1 AS a`
- **THEN** token B receives the single row `1`, and token A then redeems its ticket and receives 1000000 rows

### Requirement: Arrow result types
Result schemas SHALL use the result's column names, as the CLI shows
them, and every field SHALL be nullable. Column types SHALL map to Arrow
types as follows, inside lists, arrays, structs and maps too:

| SQL type | Arrow type |
|---|---|
| the type of `NULL` | `Null` |
| `BOOLEAN` | `Bool` |
| `TINYINT`, `SMALLINT`, `INTEGER`, `BIGINT` | `Int8`, `Int16`, `Int32`, `Int64` |
| `REAL`, `DOUBLE` | `Float32`, `Float64` |
| `DECIMAL(p,s)` | `Decimal128(p, s)` |
| `VARCHAR` | `Utf8` (never `Utf8View`) |
| `BYTEA` | `Binary` (never `BinaryView`) |
| `DATE` | `Date32` |
| `TIME` | `Time64(microsecond)` |
| `TIMESTAMP` | `Timestamp(microsecond)` without time zone |
| `TIMESTAMP WITH TIME ZONE` | `Timestamp(microsecond, <zone>)`, the session's time zone when the statement ran |
| `INTERVAL` | `Interval(MONTH_DAY_NANO)` |
| `UUID` | `FixedSizeBinary(16)` with the extension name `arrow.uuid`, its 16 bytes in order |
| `T[]` | `List<T>` |
| `T[n]` | `FixedSizeList<T>(n)` |
| `STRUCT(...)` | `Struct` with the same field names |
| `MAP(K, V)` | `Map` of the entries `key` (not nullable) and `value` |

NULL values SHALL be Arrow nulls. An `INTERVAL`'s microseconds SHALL be
sent as nanoseconds; a value whose microseconds exceed about ±292 years
(beyond `i64` nanoseconds) SHALL fail the stream at that value's batch,
after the batches before it, with category `execution` and a message
containing `INTERVAL` (decided with step 5's
dates and times, design D1 of dates-and-times).

#### Scenario: Scalar types
- **WHEN** a client executes `SELECT 1 AS i, CAST(2 AS INTEGER) AS n, CAST(1.5 AS DOUBLE) AS f, 1.25 AS d, 'x' AS s, true AS t, DATE '2024-01-02' AS dt, CAST(NULL AS VARCHAR) AS z, NULL AS u`
- **THEN** the field types are `Int64`, `Int32`, `Float64`, `Decimal128(3, 2)`, `Utf8`, `Bool`, `Date32`, `Utf8`, `Null`, and the values are `1`, `2`, `1.5`, `1.25`, `x`, `true`, 2024-01-02, null and null

#### Scenario: Small integers, floats and bytes
- **WHEN** a client executes `SELECT CAST(-1 AS TINYINT) AS a, CAST(300 AS SMALLINT) AS b, CAST(0.5 AS REAL) AS c, X'00FF' AS d`
- **THEN** the field types are `Int8`, `Int16`, `Float32`, `Binary`, and the values are `-1`, `300`, `0.5` and the bytes `00 ff`

#### Scenario: Dates and times
- **WHEN** a client executes `SET TimeZone = 'Europe/Berlin'` and then `SELECT TIME '01:02:03.5' AS t, TIMESTAMP '2024-01-02 03:04:05' AS ts, TIMESTAMPTZ '2024-01-02 03:04:05+00' AS tz, INTERVAL '1 month 2 days 3 seconds' AS iv`
- **THEN** the field types are `Time64(microsecond)`, `Timestamp(microsecond)` without zone, `Timestamp(microsecond, "Europe/Berlin")` and `Interval(MONTH_DAY_NANO)`; the values are 3723500000 µs, 1704164645000000 µs, 1704164645000000 µs and (1 month, 2 days, 3000000000 ns)

#### Scenario: An interval too long for nanoseconds
- **WHEN** a client executes `SELECT INTERVAL '3000000 hours' AS iv` (1.08 × 10^16 microseconds, more than `i64` nanoseconds hold), and then `SELECT INTERVAL '2000000 hours' AS iv`
- **THEN** the first query's `DoGet` fails with `INVALID_ARGUMENT` and a message starting with `Error [execution]:` and containing `INTERVAL`, and the second returns (0 months, 0 days, 7200000000000000000 ns)

#### Scenario: UUID
- **WHEN** a client executes `SELECT CAST('00112233-4455-6677-8899-aabbccddeeff' AS UUID) AS u`
- **THEN** the field type is `FixedSizeBinary(16)` with the metadata `ARROW:extension:name` = `arrow.uuid`, and the value is the bytes `00 11 22 33 44 55 66 77 88 99 aa bb cc dd ee ff`

#### Scenario: Table column of type VARCHAR
- **WHEN** a client executes `CREATE TABLE p (id INTEGER, name VARCHAR)`, `INSERT INTO p VALUES (1, 'alice'), (2, 'bob')` and `SELECT name FROM p ORDER BY id`
- **THEN** the field `name` has the type `Utf8` and the values are `alice`, `bob`

#### Scenario: Nested types
- **WHEN** a client executes `SELECT ['a', NULL] AS l, CAST([1, 2] AS INTEGER[2]) AS a, {'k': 1, 'v': 'x'} AS s, MAP {'one': 1} AS m, CAST(NULL AS VARCHAR[]) AS n`
- **THEN** `l` is a `List<Utf8>` with the value `['a', null]`, `a` a `FixedSizeList<Int32>(2)` with `[1, 2]`, `s` a `Struct` of `k` (`Int64`) and `v` (`Utf8`) with `{k: 1, v: 'x'}`, `m` a `Map` of `Utf8` to `Int64` with `{'one': 1}`, and `n` a `List<Utf8>` whose value is null

#### Scenario: Column names
- **WHEN** a client executes `SELECT 1 + 1, 2 AS "Two words"`
- **THEN** the field names are `1 + 1` and `Two words`, as the CLI shows them

### Requirement: Errors as gRPC status
A failed call SHALL fail with a gRPC status whose message is the error as
the CLI renders it, `Error [<category>]: <message>`, followed by
`\nHint: <hint>` when the error has a hint. The status code SHALL be
determined by the category:
- `syntax`, `binding`, `type`, `execution` and `io` → `INVALID_ARGUMENT`;
- `constraint` → `FAILED_PRECONDITION`;
- `permission` → `PERMISSION_DENIED`;
- `conflict` → `ABORTED` (a concurrent transaction's change: retrying may
  succeed; the category did not exist when the reference was written);
- `cancelled` → `CANCELLED` (a statement stopped while it ran: by its
  timeout, and with later steps by `KILL QUERY` or the client);
- `resources` → `RESOURCE_EXHAUSTED`;
- `internal` → `INTERNAL`.

Errors SHALL NOT end the session.

#### Scenario: Error categories as status codes
- **WHEN** a client executes, one by one, `SELEC 1`, `SELECT foo`, `SELECT CAST('abc' AS INTEGER)`, `SELECT 1 / 0`, `SELECT * FROM 'testdata/does_not_exist.parquet'`
- **THEN** each call fails with `INVALID_ARGUMENT` and messages starting with `Error [syntax]:`, `Error [binding]:`, `Error [type]:`, `Error [execution]:` and `Error [io]:`, the second message contains `foo`, the fourth contains `Hint:` and `NULLIF`, and afterwards `SELECT 1 AS a` with the same token returns the single row `1`

#### Scenario: Constraint errors
- **WHEN** a client executes `CREATE TABLE nn (id INTEGER NOT NULL)` and `INSERT INTO nn VALUES (NULL)`
- **THEN** the insert fails with `FAILED_PRECONDITION` and a message starting with `Error [constraint]:` and containing `id`

#### Scenario: Conflict errors
- **WHEN** token A executes `BEGIN` and `CREATE TABLE c (a INTEGER)`; token B executes `BEGIN` and `CREATE TABLE c (b INTEGER)`; token A executes `COMMIT`; token B executes `COMMIT`
- **THEN** token B's `COMMIT` fails with `ABORTED` and a message starting with `Error [conflict]:`

#### Scenario: Resources errors
- **WHEN** a client executes `SET GLOBAL memory_limit = '8MiB'` and `SELECT length(string_agg(generate_series::VARCHAR, ',')) AS n FROM generate_series(1, 5000000)` (one string of about 39 MB)
- **THEN** the query fails with `RESOURCE_EXHAUSTED` and a message containing `memory limit`, and after `RESET GLOBAL memory_limit` the token's `SELECT 1 AS a` returns the single row `1`

#### Scenario: Permission errors
- **WHEN** a client signed in as `scratchdb` executes `CREATE USER alice PASSWORD 'pw'` and `CREATE TABLE t (a INTEGER)`, and a client signed in as `alice` executes `SELECT * FROM t`, then `SELECT 1 AS a`
- **THEN** the query fails with `PERMISSION_DENIED` and a message starting with `Error [permission]:` and containing `t`, and `SELECT 1 AS a` returns the single row `1`

#### Scenario: Cancelled errors
- **WHEN** a client executes `SET statement_timeout = '50ms'` and `SELECT count(*) FROM range(10000000000)`, then `RESET statement_timeout` and `SELECT 1 AS a`
- **THEN** the query fails with `CANCELLED` and a message starting with `Error [cancelled]:` and containing `statement timeout`, and `SELECT 1 AS a` returns the single row `1`

#### Scenario: A stream its client does not read
- **WHEN** a client executes `SET statement_timeout = '200ms'`, asks for `SELECT range FROM range(100000000)` with `GetFlightInfo`, waits one second, and then reads its ticket with `DoGet`
- **THEN** the stream ends with `CANCELLED` and a message containing `statement timeout`, after the batches sent before the timeout

### Requirement: Server information
The server SHALL answer `GetFlightInfo` with `CommandGetSqlInfo`, and
`DoGet` of its ticket, with these values in the Flight SQL `GetSqlInfo`
schema:
- `FLIGHT_SQL_SERVER_NAME` = `scratchdb`;
- `FLIGHT_SQL_SERVER_VERSION` = the package version (as `SELECT
  version()` contains it);
- `FLIGHT_SQL_SERVER_ARROW_VERSION` = the version of the Arrow columnar
  format the server writes;
- `FLIGHT_SQL_SERVER_READ_ONLY` = `false`;
- `FLIGHT_SQL_SERVER_SQL` = `true`;
- `FLIGHT_SQL_SERVER_SUBSTRAIT` = `false`;
- `FLIGHT_SQL_SERVER_TRANSACTION` = `NONE` (Flight SQL's transaction
  calls; SQL `BEGIN` and `COMMIT` work in statements);
- `FLIGHT_SQL_SERVER_BULK_INGESTION` = `true`;
- `FLIGHT_SQL_SERVER_INGEST_TRANSACTIONS_SUPPORTED` = `false`.

A request without info ids SHALL return all of them. A request for ids
not in this list SHALL return only the listed ones it asked for.

#### Scenario: Server name and transactions
- **WHEN** a client calls `GetSqlInfo` for `FLIGHT_SQL_SERVER_NAME` and `FLIGHT_SQL_SERVER_TRANSACTION`
- **THEN** it receives two rows: the name `scratchdb` and the transaction support `NONE`

#### Scenario: All information
- **WHEN** a client calls `GetSqlInfo` without info ids
- **THEN** it receives the nine values above, with `FLIGHT_SQL_SERVER_VERSION` equal to the scratchdb package version and `FLIGHT_SQL_SERVER_BULK_INGESTION` `true`

#### Scenario: Unknown ids
- **WHEN** a client calls `GetSqlInfo` for `FLIGHT_SQL_SERVER_NAME` and the id `999999`
- **THEN** it receives the single row of the name

### Requirement: Unsupported commands
These calls SHALL fail with `UNIMPLEMENTED` and a message naming the
command (`<command> is not supported`):
- Substrait plans (`CommandStatementSubstraitPlan`);
- the actions `BeginTransaction`, `EndTransaction`, `BeginSavepoint` and
  `EndSavepoint`;
- `CancelQuery` and `CancelFlightInfo`;
- `ListFlights`, `DoExchange`, `PollFlightInfo`, `GetSchema`, other
  actions, `DoPut` with other commands, and descriptors whose command is
  unknown.

The session SHALL stay usable.

#### Scenario: Substrait plan
- **WHEN** a client calls `GetFlightInfo` for a `CommandStatementSubstraitPlan`, then executes `SELECT 1 AS a`
- **THEN** the first call fails with `UNIMPLEMENTED` and a message containing `Substrait`, and the query returns the single row `1`

#### Scenario: Transactions
- **WHEN** a client calls the action `BeginTransaction`
- **THEN** the call fails with `UNIMPLEMENTED` and a message containing `BeginTransaction`

#### Scenario: DoPut with another command
- **WHEN** a client calls `DoPut` with `CommandGetCatalogs`
- **THEN** the call fails with `UNIMPLEMENTED`, with a message containing `CommandGetCatalogs`

#### Scenario: An unknown command
- **WHEN** a client calls `GetFlightInfo` with a command packed as `type.googleapis.com/x.Unknown`
- **THEN** the call fails with `UNIMPLEMENTED` and a message containing `x.Unknown`

### Requirement: Client compatibility
The following clients SHALL work against `scratchdb serve`, tested by
`zig build compat`. Each connects with user `scratchdb` and the server
password:
- the Python ADBC driver `adbc-driver-flightsql`, through its DB-API;
- the Arrow Flight SQL JDBC driver, which prepares every statement.

Each SHALL:
- run queries and parameterized queries;
- run DDL and DML, also with parameters, and read their update counts;
- read `INTEGER`, `BIGINT`, `DOUBLE`, `DECIMAL`, `VARCHAR`, `BOOLEAN`,
  `DATE`, `TIMESTAMP` and NULL values with their native types (ADBC also
  lists, through `fetchall()` and `fetch_arrow_table()`);
- see errors with the `Error [<category>]:` message;
- list catalogs, schemas, tables, their columns with types and
  nullability, and primary keys through its metadata API.

ADBC SHALL also load a pyarrow table with `adbc_ingest` in each of the
modes `create`, `append`, `replace` and `create_append`.

Each client SHALL do all of this both over plaintext and over TLS, against
a server started with the test certificate `testdata/tls/server-ec.pem`
(issued for `127.0.0.1` by the test authority `testdata/tls/ca.pem`),
trusting `ca.pem` and verifying the certificate.

#### Scenario: ADBC from Python
- **WHEN** a Python script connects with `adbc_driver_flightsql.dbapi.connect("grpc://127.0.0.1:<f>", db_kwargs={"username": "scratchdb", "password": <pw>})`, executes `CREATE TABLE p (id INTEGER, name VARCHAR)` and `INSERT INTO p VALUES (1, 'alice')`, and fetches `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', [1, 2], CAST(NULL AS INTEGER) FROM p`, once with `fetchall()` and once with `fetch_arrow_table()`
- **THEN** `fetchall()` returns `[(1, 'alice', 1.5, Decimal('1.25'), True, date(2024, 1, 2), datetime(2024, 1, 2, 3, 4, 5), [1, 2], None)]`, the Arrow table has 1 row and the field `name` of type `string`, and executing `SELECT foo` raises an error whose message contains `Error [binding]:`

#### Scenario: ADBC parameters
- **WHEN** the script then executes `INSERT INTO p VALUES (?, ?)` with `(2, 'bob')`, `SELECT name FROM p WHERE id = ?` with `(2,)`, and `executemany("INSERT INTO p VALUES (?, ?)", [(3, 'carol'), (4, 'dave')])`, and fetches `SELECT count(*) FROM p`
- **THEN** the insert's `rowcount` is 1, the query returns `[('bob',)]`, and the count is `4`

#### Scenario: ADBC metadata
- **WHEN** the script then executes `CREATE TABLE k (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL)`, and calls `adbc_get_objects(depth="all", catalog_filter="scratchdb", db_schema_filter="public")`, `adbc_get_table_schema("k")` and `adbc_get_table_types()`
- **THEN** the objects hold the single catalog `scratchdb` with the single schema `public`, whose tables include `p` and `k`, the columns of `k` being `id` and `note`; the schema of `k` has `id` as a non-nullable `int32` and `note` as a non-nullable `string`; and the table types are `["SYSTEM TABLE", "TABLE", "VIEW"]`

#### Scenario: ADBC ingest
- **WHEN** the script calls `cursor.adbc_ingest("ing", t, mode="create")` with a pyarrow table `t` of the columns `id` (`int64`) and `name` (`string`) and 3 rows, then `adbc_ingest("ing", t, mode="append")`, then `adbc_ingest("ing", t, mode="replace")`, then `adbc_ingest("ing2", t, mode="create_append")` twice, then `adbc_ingest("ing", t, mode="create")`, and finally `adbc_ingest("nest", n, mode="create")` with a table `n` of a `large_string`, a `list<int64>` and a `struct<x: int64>` column
- **THEN** every call but the fifth returns `3` (the last `1`); `SELECT count(*) FROM ing` returns `6` after the append and `3` after the replace; `SELECT count(*) FROM ing2` returns `6`; the fifth call raises an error whose message contains `already exists`; and `SELECT * FROM nest` reads back the values of `n`

#### Scenario: Flight SQL JDBC
- **WHEN** a Java program, running with the time zone `UTC` (the driver shifts timestamps without time zone by the JVM's offset), connects with `jdbc:arrow-flight-sql://127.0.0.1:<f>/?useEncryption=false&user=scratchdb&password=<pw>`, creates `CREATE TABLE p (id INTEGER, name VARCHAR)` through a `Statement`, inserts `(1, 'alice')` through a `PreparedStatement` with `?` parameters (reading the update count 1), runs `DELETE FROM p WHERE id = 99` through `Statement.executeUpdate` (reading 0), and reads `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', CAST(NULL AS INTEGER) FROM p WHERE id = ?` with `1` through a `PreparedStatement` with `getInt`, `getString`, `getDouble`, `getBigDecimal`, `getBoolean`, `getDate`, `getTimestamp` and `getObject`
- **THEN** it reads `1`, `alice`, `1.5`, `1.25`, `true`, `2024-01-02`, `2024-01-02 03:04:05.0` and `null`, and executing `SELECT foo` throws a `SQLException` whose message contains `Error [binding]:`

#### Scenario: JDBC DatabaseMetaData
- **WHEN** the program then executes `CREATE TABLE k (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL)` and calls `getCatalogs()`, `getSchemas()`, `getTables(null, "public", "%", {"TABLE"})`, `getColumns(null, "public", "k", "%")` and `getPrimaryKeys(null, "public", "k")`
- **THEN** the catalogs are `["scratchdb"]`, the schemas include `public`, the tables are `["k", "p"]`, the columns are `id` and `note`, both `columnNoNulls`, and the primary key is the single row with `COLUMN_NAME` `id` and `KEY_SEQ` 1

#### Scenario: ADBC over TLS
- **WHEN** the scenarios "ADBC from Python" to "ADBC ingest" are run with `adbc_driver_flightsql.dbapi.connect("grpc+tls://127.0.0.1:<f>", db_kwargs={"username": "scratchdb", "password": <pw>, "adbc.flight.sql.client_option.tls_root_certs": <contents of ca.pem>})` against a server speaking TLS
- **THEN** their results are those of the plaintext runs

#### Scenario: Flight SQL JDBC over TLS
- **WHEN** the scenarios "Flight SQL JDBC" and "JDBC DatabaseMetaData" are run with `jdbc:arrow-flight-sql://127.0.0.1:<f>/?useEncryption=true&tlsRootCerts=<path of ca.pem>&user=scratchdb&password=<pw>` against a server speaking TLS
- **THEN** their results are those of the plaintext runs

### Requirement: Streamed results
`DoGet` of a query SHALL run it and send its record batches as the query
produces them, without first collecting the whole result. A query that
fails after producing rows SHALL end its stream with the error, after
the batches already sent.

A client that reads slowly SHALL hold up only its own query: between the
query and the client at most about 4 MiB of rows SHALL wait, and the
query SHALL wait while they do. Other clients' statements SHALL NOT wait
for it, and `CHECKPOINT` and `DETACH` SHALL NOT wait for a client that
stops reading (see persistence, "Checkpoints"). A client that goes away
while its query runs SHALL end the query.

#### Scenario: Large result
- **WHEN** a client executes `SELECT generate_series AS value FROM generate_series(1, 1000000)` and sums the received values
- **THEN** it receives 1000000 rows with the sum `500000500000`

#### Scenario: Error after the first rows
- **WHEN** a client executes `SELECT 1 / (generate_series - 100000) AS x FROM generate_series(1, 200000)`
- **THEN** it receives at least one record batch before the stream ends with `INVALID_ARGUMENT` and a message starting with `Error [execution]:`

#### Scenario: A client that stops reading holds up only its own query
- **WHEN** client A executes `SELECT generate_series AS v FROM generate_series(1, 3000000)` and stops reading after the first messages, and, while that query waits for A, client B executes `CREATE TABLE t AS SELECT 1 AS a` and `SELECT count(*) AS n FROM t`
- **THEN** B's statements return and B receives the single row `1`; A then reads 3000000 rows with the sum `4500001500000`

#### Scenario: A client that goes away
- **WHEN** client A executes `SELECT generate_series AS v FROM generate_series(1, 3000000)`, reads the first messages and closes its connection, and client B then executes `CHECKPOINT` and `SELECT 1 AS a`
- **THEN** B receives an empty result and then the single row `1`, and no query runs any more

### Requirement: Statement updates
`DoPut` with `CommandStatementUpdate` SHALL run exactly one SQL statement
that returns no rows, in the token's session, as the CLI runs it, and
answer with one `PutResult` whose `app_metadata` is a
`DoPutUpdateResult`. Its `record_count` SHALL be the number of rows the
statement reports in its `count` column (`INSERT`, `CREATE TABLE ... AS`,
`COPY ... TO`, `DELETE`, `UPDATE`, `MERGE`), and `0` for every other
statement. (The reference reports `0` for `DELETE`, `UPDATE` and
`MERGE`; JDBC's `executeUpdate` and ADBC's update count expect the rows
changed, so scratchdb reports them.)

A statement that returns rows (a query, `SHOW`, the `SHOW` lists,
`DESCRIBE`, `EXECUTE` of a prepared query) SHALL fail with
`INVALID_ARGUMENT` and a message starting with `Error [binding]:` and
containing `returns rows`, without running. Several or no statements
SHALL fail as for statement queries; a failing statement fails the call
as a statement query does (see "Errors as gRPC status"). A command with
a `transaction_id` SHALL fail with `UNIMPLEMENTED`. The server SHALL
answer as soon as the stream's first message has arrived, without
waiting for the client to end its request stream (the Flight SQL JDBC
driver ends it only after the answer).

#### Scenario: Update counts
- **WHEN** a client executes as statement updates, one by one, `CREATE TABLE u (id INTEGER)`, `INSERT INTO u VALUES (1), (2), (3)`, `CREATE TABLE u2 AS SELECT * FROM u WHERE id > 1`, `DELETE FROM u WHERE id < 3`, `UPDATE u SET id = 4`, `DROP TABLE u2`
- **THEN** the record counts are `0`, `3`, `2`, `2`, `1`, `0`, and the statement query `SELECT id FROM u` returns the single row `4`

#### Scenario: Answer before the request ends
- **WHEN** a client sends `INSERT INTO u VALUES (5)` as a statement update after the scenario "Update counts" and does not end its request stream until the answer has come
- **THEN** the record count is `1`, and `SELECT count(*) AS n FROM u` returns `2`

#### Scenario: Query as an update
- **WHEN** a client executes `SELECT 1` and then `SHOW threads` as statement updates
- **THEN** each call fails with `INVALID_ARGUMENT` and a message starting with `Error [binding]:` and containing `returns rows`

#### Scenario: A failing update
- **WHEN** a client executes `INSERT INTO nope VALUES (1)` as a statement update
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [binding]:`

#### Scenario: Several statements as an update
- **WHEN** a client executes `CREATE TABLE a (x INTEGER); CREATE TABLE b (x INTEGER)` as a statement update
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [syntax]:`, and `SELECT count(*) AS n FROM information_schema.tables WHERE table_name IN ('a', 'b')` returns `0`

### Requirement: Prepared statements
The action `CreatePreparedStatement` SHALL prepare exactly one SQL
statement in the token's session, as `PREPARE` prepares a statement
(see prepared-statements: parameters `$1`, `$2`, ... or `?`, typed from
their context; a query or DML statement bound now, so binding errors fail
the action), without a name: the handle is not listed in
`information_schema.prepared_statements`. It SHALL return:
- a handle, valid for the token's session only;
- the result schema: a query's columns, the columns of `SHOW <setting>`,
  the `SHOW` lists and `DESCRIBE`, and no fields for every other
  statement;
- the parameter schema: one nullable field per parameter, named `$1`,
  `$2`, ... in order, of the Arrow type of the parameter's SQL type (see
  "Arrow result types").

A statement that cannot be prepared fails the action with the status of
its error category and its message (see "Errors as gRPC status"): a
statement that mixes `?` and `$n`, parameters in a statement other than
a query or DML, and `PREPARE`, `EXECUTE` or `DEALLOCATE` fail with
`INVALID_ARGUMENT` and a message starting with `Error [syntax]:`. Several
or no statements SHALL fail as for statement queries, and a request with
a `transaction_id` with `UNIMPLEMENTED`.

Binding:
- `DoPut` with `CommandPreparedStatementQuery` SHALL bind parameter
  values to the handle, given as Arrow record batches whose columns are
  the parameters in order. The values SHALL contain exactly one row in
  total (none for a statement without parameters). The call SHALL answer
  with one `PutResult` whose `app_metadata` is a
  `DoPutPreparedStatementResult` naming the same handle. Values bound
  again replace the earlier ones.
- `GetFlightInfo` with `CommandPreparedStatementQuery` SHALL execute the
  statement with the values bound last, as `EXECUTE` would, and answer as
  for statement queries (a query binds now and runs at `DoGet`; any other
  statement runs now). A statement without parameters SHALL execute
  without binding.
- `DoPut` with `CommandPreparedStatementUpdate` SHALL take its own
  parameter values in the same way (it does not use or change the bound
  ones), execute the statement once per row, and answer with a
  `DoPutUpdateResult` whose `record_count` is the sum of the rows'
  record counts (as for statement updates). A statement without
  parameters SHALL execute once, whatever the stream holds. Several rows
  SHALL run in one transaction when the session has none open, so that a
  failing row leaves none of the rows' changes; inside an open
  transaction the rows before a failing one stay in the transaction, as
  separate statements would. A statement that returns rows SHALL fail as
  for statement updates, without running.

Values SHALL be converted to the parameter types as `EXECUTE` converts
its values. Each Arrow value is a value of the SQL type that "Arrow result
types" maps to its Arrow type, except that:
- a `Utf8` value SHALL be read like a quoted literal (`'2'` into an
  `INTEGER` parameter is `2`);
- `UInt8`, `UInt16`, `UInt32` and `UInt64` SHALL be `SMALLINT`,
  `INTEGER`, `BIGINT` and `DECIMAL(20,0)`;
- `Binary` and `FixedSizeBinary` other than `arrow.uuid` SHALL be
  `BYTEA`;
- `Time32`, `Time64` and `Timestamp` of any unit SHALL be converted to
  microseconds (nanoseconds rounded half up, as Parquet times are), a
  `Timestamp` with a time zone being `TIMESTAMP WITH TIME ZONE`;
- a NULL value (also of the `Null` type) SHALL behave as SQL `NULL`.

Each of these SHALL fail with `INVALID_ARGUMENT`:
- a value that cannot be converted to its parameter's type, with a
  message starting with `Error [type]:`, when the statement is executed;
- a value of an Arrow type not listed above (nested, dictionary-encoded,
  `LargeUtf8`, ...), with a message starting with `Error [type]:` and
  containing `parameter`, when the values are given;
- a number of columns other than the number of parameters, with a
  message starting with `Error [binding]:` and containing `parameter`;
- for `CommandPreparedStatementQuery`, a number of rows other than one,
  with a message starting with `Error [binding]:` and containing
  `parameter`;
- executing a statement with parameters but no values (nothing bound for
  `CommandPreparedStatementQuery`, no rows for
  `CommandPreparedStatementUpdate`), with a message starting with
  `Error [binding]:` and containing `parameter`.

The action `ClosePreparedStatement` SHALL discard the handle and its
bound values, and return no results. A closed handle, a handle never
issued, or a handle of another session SHALL fail every call that names
it with `NOT_FOUND`. `CloseSession` SHALL discard the session's handles.

#### Scenario: Query with a parameter
- **WHEN** a client creates `CREATE TABLE p (id INTEGER, name VARCHAR)` with rows `(1, 'alice')`, `(2, 'bob')`, prepares `SELECT name FROM p WHERE id = $1`, binds one row with the Int64 value `2` and executes it
- **THEN** the result is the single row `bob`

#### Scenario: Schemas are reported
- **WHEN** a client prepares `SELECT name FROM p WHERE id = $1` and `INSERT INTO p VALUES (?, ?)`
- **THEN** the first parameter schema has one field `$1` of type `Int32` and the first result schema one field `name` of type `Utf8`; the second parameter schema has the fields `$1` (`Int32`) and `$2` (`Utf8`) and the second result schema no fields

#### Scenario: Schemas of SHOW and DESCRIBE
- **WHEN** a client prepares `SHOW threads`, `SHOW TABLES` and `DESCRIBE p`
- **THEN** the result schemas have the fields `name`, `value`; `table_catalog`, `table_schema`, `table_name`, `table_type`; and `column_name`, `data_type`, `is_nullable`

#### Scenario: Prepared statement reused
- **WHEN** a client prepares `SELECT name FROM p WHERE id = $1` once, binds `1` and executes it, executes it again, then binds `2` and executes it
- **THEN** the results are `alice`, `alice` and then `bob`

#### Scenario: Text parameter values
- **WHEN** a client executes `SELECT name FROM p WHERE id = $1` with the Utf8 value `2` bound
- **THEN** the result is the single row `bob`

#### Scenario: NULL parameter
- **WHEN** a client executes `SELECT name FROM p WHERE id = $1` with a NULL value bound
- **THEN** the result has no rows

#### Scenario: Update with several parameter rows
- **WHEN** a client prepares `INSERT INTO p VALUES ($1, $2)`, executes it as an update with the two rows `(3, 'carol')` and `(4, 'dave')`, and then queries `SELECT count(*) AS n FROM p`
- **THEN** the record count is `2` and the query returns the single row `4`

#### Scenario: A failing row leaves no rows
- **WHEN** a client executes the prepared update `INSERT INTO p VALUES ($1, $2)` with the Utf8 rows `('5', 'eve')` and `('x', 'frank')`, and then queries `SELECT count(*) AS n FROM p`
- **THEN** the update fails with `INVALID_ARGUMENT` and a message starting with `Error [type]:`, and the query returns the single row `2`

#### Scenario: Update without parameters
- **WHEN** a client prepares `CREATE TABLE q (a INTEGER)` and executes it as an update without values, then prepares `SELECT 1 AS a` and executes it as an update
- **THEN** the first record count is `0` and the table `q` exists; the second call fails with `INVALID_ARGUMENT` and a message containing `returns rows`

#### Scenario: DML through a prepared query
- **WHEN** a client prepares `INSERT INTO p VALUES ($1, $2)`, binds `(5, 'eve')` and executes it with `GetFlightInfo`
- **THEN** `total_records` is 1, `DoGet` returns one column `count` with the single row `1`

#### Scenario: Question-mark parameters
- **WHEN** a client prepares `SELECT name FROM p WHERE id = ? AND name <> '?'` and executes it with the value `2` bound, then prepares `SELECT ? + $1`
- **THEN** the parameter schema of the first statement has one field `$1`, its result is the single row `bob`, and the second prepare fails with `INVALID_ARGUMENT` and a message starting with `Error [syntax]:`

#### Scenario: Prepared statement without parameters
- **WHEN** a client prepares `SELECT count(*) AS n FROM p` and executes it without binding
- **THEN** the parameter schema has no fields and the result is the single row `2`

#### Scenario: Binding errors at prepare
- **WHEN** a client prepares `SELECT nope FROM p`
- **THEN** the action fails with `INVALID_ARGUMENT` and a message starting with `Error [binding]:`, and gives no handle

#### Scenario: Unconvertible parameter
- **WHEN** a client executes `SELECT name FROM p WHERE id = $1` with the Utf8 value `abc` bound
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [type]:`

#### Scenario: Unsupported Arrow type
- **WHEN** a client binds a `List<Int64>` column to `SELECT name FROM p WHERE id = $1`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [type]:` and containing `parameter`

#### Scenario: Wrong number of parameter columns
- **WHEN** a client binds two columns to `SELECT name FROM p WHERE id = $1`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [binding]:` and containing `parameter`

#### Scenario: Several parameter rows for a query
- **WHEN** a client binds the two rows `1` and `2` to `SELECT name FROM p WHERE id = $1`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message containing `parameter`

#### Scenario: Missing parameter values
- **WHEN** a client prepares `SELECT name FROM p WHERE id = $1` and executes it without binding, and executes `INSERT INTO p VALUES ($1, $2)` as an update with no rows
- **THEN** both calls fail with `INVALID_ARGUMENT` and a message containing `parameter`

#### Scenario: Parameter in SET
- **WHEN** a client prepares `SET threads = $1`
- **THEN** the action fails with `INVALID_ARGUMENT` and a message starting with `Error [syntax]:`

#### Scenario: Closed handle
- **WHEN** a client closes a prepared statement and then executes it, and closes it a second time
- **THEN** both calls fail with `NOT_FOUND`

#### Scenario: Handle of another session
- **WHEN** token A prepares `SELECT 1 AS a` and token B executes its handle
- **THEN** the call fails with `NOT_FOUND`

### Requirement: Catalog metadata
The metadata calls SHALL describe the catalogs as SQL sees them in the
token's session at the time of the call: what `information_schema`
shows, the session's own uncommitted changes included. Their result
columns are the ones the Flight SQL protocol defines for each call. They
SHALL NOT require any other call first. `GetFlightInfo` of a metadata
command SHALL answer its result schema and a ticket; `DoGet` of the
ticket SHALL send the rows, read at that time.

The scenarios of this requirement and of "Keys" start from a fresh server
held in memory where one client has run:

```sql
CREATE SCHEMA sales;
CREATE TABLE sales.orders (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL, amount DECIMAL(10,2));
CREATE TABLE t (a BIGINT);
CREATE VIEW v AS SELECT 1 AS one;
```

`GetCatalogs` SHALL return one row per catalog, the main catalog
`scratchdb` and every attached one, ordered by name.

`GetDbSchemas` SHALL return one row per schema, as `(catalog_name,
db_schema_name)`, ordered by catalog name and schema name. The rows
SHALL include each catalog's `information_schema`.

`GetTables` SHALL return one row per table or view, as `(catalog_name,
db_schema_name, table_name, table_type)`, ordered by catalog name,
schema name and table name:
- tables have `table_type` `TABLE`;
- views have `table_type` `VIEW`;
- the tables of `information_schema` have `table_type` `SYSTEM TABLE`.

With `include_schema`, each row SHALL also carry the object's Arrow schema
(an encapsulated IPC schema message), with the same column names and
types as the result of `SELECT * FROM <object>` over Flight SQL. Columns
declared `NOT NULL` or `PRIMARY KEY` SHALL be non-nullable fields; all
others SHALL be nullable. A view whose query no longer binds SHALL carry
a schema without fields.

`GetTableTypes` SHALL return the rows `SYSTEM TABLE`, `TABLE`, `VIEW`, in
this order.

Filters:
- `GetDbSchemas` and `GetTables` take a `catalog`. An absent catalog SHALL
  match every catalog; a given one SHALL match the catalog of exactly
  that name. The empty catalog `""` (the protocol's "objects without a
  catalog") SHALL match nothing.
- `GetDbSchemas` and `GetTables` take a schema name pattern; `GetTables`
  also takes a table name pattern. In a pattern, `%` SHALL match any
  sequence of characters, `_` SHALL match one character, and `\` SHALL
  make the next character match itself. Every other character SHALL match
  itself, with case significant. An absent pattern SHALL match every name.
  A pattern that ends in a single `\` SHALL fail the call with
  `INVALID_ARGUMENT`, category `execution`, and the session SHALL stay
  usable.
- `GetTables` takes a list of table types. A non-empty list SHALL keep only
  rows whose `table_type` is in it. An empty list SHALL keep all rows.

#### Scenario: Catalogs
- **WHEN** a client calls `GetCatalogs`
- **THEN** it receives the single row `scratchdb`

#### Scenario: Attached catalogs
- **WHEN** a client executes `ATTACH '<dir>' AS att` and `CREATE TABLE att.t3 (x INTEGER)`, calls `GetCatalogs`, then `GetTables` with the catalog `att` and the table types `TABLE`
- **THEN** the first call returns the rows `att`, `scratchdb`, in this order, and the second the single row `(att, public, t3, TABLE)`

#### Scenario: Schemas
- **WHEN** a client calls `GetDbSchemas` without filters
- **THEN** it receives the rows `(scratchdb, information_schema)`, `(scratchdb, public)`, `(scratchdb, sales)`, in this order

#### Scenario: Schema pattern
- **WHEN** a client calls `GetDbSchemas` with the schema pattern `p%`, then with `SALES`, then with the catalog `other`, then with the catalog `""`
- **THEN** the first call returns the single row `(scratchdb, public)`, and the other three return no rows

#### Scenario: User tables and views
- **WHEN** a client calls `GetTables` with the table types `TABLE` and `VIEW`
- **THEN** it receives the rows `(scratchdb, public, t, TABLE)`, `(scratchdb, public, v, VIEW)`, `(scratchdb, sales, orders, TABLE)`, in this order

#### Scenario: System tables
- **WHEN** a client calls `GetTables` with the schema pattern `information_schema` and the table name pattern `col%`, then with the schema pattern `information\_schema` and the table name pattern `t_bles`, then with the table name pattern `t\_bles`
- **THEN** the first call returns the single row `(scratchdb, information_schema, columns, SYSTEM TABLE)`, the second the single row `(scratchdb, information_schema, tables, SYSTEM TABLE)`, and the third no rows

#### Scenario: A pattern ending in the escape character
- **WHEN** a client calls `GetTables` with the table name pattern `x\`, then executes `SELECT 1 AS a`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [execution]:` and containing `escape`, and the query returns the single row `1`

#### Scenario: Table name pattern
- **WHEN** a client calls `GetTables` with the table name pattern `_` and the table types `TABLE` and `VIEW`
- **THEN** it receives the rows for `t` and `v` only

#### Scenario: Table schemas
- **WHEN** a client calls `GetTables` with the schema pattern `sales`, the table name pattern `orders` and `include_schema`, then with the table name pattern `v` and `include_schema`
- **THEN** the first row's schema has the fields `id` (`Int32`, not nullable), `note` (`Utf8`, not nullable) and `amount` (`Decimal128(10, 2)`, nullable), and the second row's schema the single field `one` (`Int64`, nullable)

#### Scenario: A view that no longer binds
- **WHEN** a client executes `CREATE TABLE b (x INTEGER)`, `CREATE VIEW w AS SELECT x FROM b` and `DROP TABLE b`, then calls `GetTables` with the table name pattern `w` and `include_schema`
- **THEN** it receives the single row `(scratchdb, public, w, VIEW)`, whose schema has no fields

#### Scenario: Unknown table
- **WHEN** a client calls `GetTables` with the table name pattern `nope`
- **THEN** it receives no rows

#### Scenario: Metadata follows DDL
- **WHEN** client A calls `GetTables` with the table name pattern `t2`, client B executes `CREATE TABLE t2 (x INTEGER)`, and client A calls `GetTables` with the same pattern again
- **THEN** the first call returns no rows and the second returns the single row `(scratchdb, public, t2, TABLE)`

#### Scenario: Uncommitted DDL of the own session
- **WHEN** client A executes `BEGIN` and `CREATE TABLE t4 (x INTEGER)`, and clients A and B call `GetTables` with the table name pattern `t4`
- **THEN** client A receives the single row `(scratchdb, public, t4, TABLE)` and client B no rows

#### Scenario: Table types
- **WHEN** a client calls `GetTableTypes`
- **THEN** it receives the rows `SYSTEM TABLE`, `TABLE`, `VIEW`, in this order

#### Scenario: Ticket from GetFlightInfo
- **WHEN** a client calls `GetFlightInfo` for `CommandGetTables` with `include_schema`
- **THEN** the answer's schema has the fields `catalog_name`, `db_schema_name`, `table_name`, `table_type` and `table_schema` (`Binary`, not nullable), and `DoGet` of its ticket returns the rows of the call

### Requirement: Type information
`GetXdbcTypeInfo` SHALL describe the scalar SQL types a table column can
be declared with, one row per type. The rows SHALL be ordered by
`data_type`, then by `type_name`. The `type_name` and `data_type` (the
XDBC type code) SHALL be:

| type_name | data_type |
|---|---|
| `BOOLEAN` | -7 (BIT) |
| `TINYINT` | -6 |
| `BIGINT` | -5 |
| `BYTEA` | -3 (VARBINARY) |
| `UUID` | -2 (BINARY) |
| `DECIMAL` | 3 |
| `INTEGER` | 4 |
| `SMALLINT` | 5 |
| `REAL` | 7 |
| `DOUBLE` | 8 |
| `INTERVAL` | 10 |
| `VARCHAR` | 12 |
| `DATE` | 91 |
| `TIME` | 92 |
| `TIMESTAMP` | 93 |
| `TIMESTAMP WITH TIME ZONE` | 93 |

Lists, arrays, structs, maps and types added by extensions SHALL NOT be
listed: XDBC has no codes for them.

Every row SHALL have `nullable` = 1 (nullable) and `auto_increment` =
false. `DECIMAL` SHALL have `column_size` 38, `create_params` `precision`
and `scale`, `minimum_scale` 0 and `maximum_scale` 38. `VARCHAR` SHALL have
`case_sensitive` true and a NULL `column_size`; every other type SHALL have
`case_sensitive` false.

A request with a `data_type` SHALL return only the rows with that code. A
code that no row has SHALL give no rows.

#### Scenario: All types
- **WHEN** a client calls `GetXdbcTypeInfo` without a data type
- **THEN** it receives 16 rows whose `type_name`s, in order, are `BOOLEAN`, `TINYINT`, `BIGINT`, `BYTEA`, `UUID`, `DECIMAL`, `INTEGER`, `SMALLINT`, `REAL`, `DOUBLE`, `INTERVAL`, `VARCHAR`, `DATE`, `TIME`, `TIMESTAMP`, `TIMESTAMP WITH TIME ZONE`, and the `DECIMAL` row has `column_size` 38, `maximum_scale` 38 and the `create_params` `precision`, `scale`

#### Scenario: One type code
- **WHEN** a client calls `GetXdbcTypeInfo` with the data type 93, then with 1 (CHAR)
- **THEN** the first call returns the rows `TIMESTAMP` and `TIMESTAMP WITH TIME ZONE`, and the second returns no rows

### Requirement: Keys
`GetPrimaryKeys` SHALL return the declared primary key of the named table,
one row per key column, as `(catalog_name, db_schema_name, table_name,
column_name, key_name, key_sequence)`:
- `key_sequence` is the column's position in the key, starting at 1;
- `key_name` is the key's name in `information_schema.table_constraints`;
- rows are ordered by catalog, schema, table and `key_sequence`.

When the request names no catalog or no schema, the table SHALL be looked
up in every catalog or schema. Names SHALL match exactly; they are not
patterns. A table or view without a primary key, and a table that does not
exist, SHALL give no rows.

`GetExportedKeys`, `GetImportedKeys` and `GetCrossReference` SHALL return
no rows, with the columns the protocol defines; scratchdb has no foreign
keys.

#### Scenario: Single-column primary key
- **WHEN** a client calls `GetPrimaryKeys` for the schema `sales` and the table `orders`
- **THEN** it receives the single row `(scratchdb, sales, orders, id, orders_id_pkey, 1)`

#### Scenario: Composite primary key without a schema
- **WHEN** a client executes `CREATE TABLE k (b INTEGER, a INTEGER, PRIMARY KEY (a, b))` and calls `GetPrimaryKeys` for the table `k` without a schema
- **THEN** it receives the rows `(scratchdb, public, k, a, k_a_b_pkey, 1)` and `(scratchdb, public, k, b, k_a_b_pkey, 2)`

#### Scenario: No primary key
- **WHEN** a client executes `CREATE TABLE u (x INTEGER UNIQUE)` and calls `GetPrimaryKeys` for the table `u`, then for the table `t`, then for the table `nope`, then for the table `ORDERS`
- **THEN** every call returns no rows

#### Scenario: Foreign keys
- **WHEN** a client calls `GetExportedKeys` and `GetImportedKeys` for the table `orders`, and `GetCrossReference` for `orders` and `t`
- **THEN** each call returns no rows, with the fields `pk_catalog_name` to `delete_rule` (13 fields)

### Requirement: Bulk ingest
`DoPut` with `CommandStatementIngest` SHALL load the Arrow record batches of
its stream into a table and answer with a `DoPutUpdateResult` whose
`record_count` is the number of rows loaded.

The target:
- `table` is the table name; an empty one SHALL be a `binding` error;
- `schema` defaults to `public` when unset or empty;
- `catalog` defaults to the main catalog `scratchdb` when unset or empty,
  and MAY name an attached catalog.

Names are used as given, as SQL uses a quoted name: the spelling is kept
for a created table, and existing objects are found as SQL finds them.

The table definition options SHALL choose what happens when the table is
missing (`CREATE` or `FAIL`) and when it exists (`FAIL`, `APPEND` or
`REPLACE`). Every combination SHALL be accepted, so all four ADBC modes work:
- `create` is `CREATE`/`FAIL`;
- `append` is `FAIL`/`APPEND`;
- `replace` is `CREATE`/`REPLACE`;
- `create_append` is `CREATE`/`APPEND`.

Creating a table (`CREATE`, and `REPLACE`):
- it SHALL take its columns from the stream's Arrow schema, in order;
- each column SHALL get the SQL type of the field's Arrow type, as
  `DESCRIBE` and `information_schema.columns` show it:
  - `Bool` `BOOLEAN`; `Int8`, `Int16`, `Int32`, `Int64` `TINYINT`,
    `SMALLINT`, `INTEGER`, `BIGINT`; `UInt8`, `UInt16`, `UInt32`,
    `UInt64` `SMALLINT`, `INTEGER`, `BIGINT`, `DECIMAL(20,0)`;
  - `Float32` `REAL`, `Float64` `DOUBLE`; `Decimal128(p, s)`
    `DECIMAL(p,s)`;
  - `Utf8` and `LargeUtf8` `VARCHAR`; `Binary`, `LargeBinary` and
    `FixedSizeBinary` `BYTEA`, except `FixedSizeBinary(16)` with the
    extension `arrow.uuid`, which is `UUID`;
  - `Date32` `DATE`; `Time32` and `Time64` `TIME`; `Timestamp` without a
    time zone `TIMESTAMP`, with one `TIMESTAMP WITH TIME ZONE` (whatever
    the session's time zone setting is); `Interval(MONTH_DAY_NANO)`
    `INTERVAL`;
  - `List` and `LargeList` a list of the element's type (`T[]`),
    `FixedSizeList(n)` an array (`T[n]`), `Struct` a `STRUCT` of its
    fields' names and types, `Map` a `MAP` of its key and value types;
- non-nullable fields SHALL become `NOT NULL` columns;
- the table SHALL have no other constraints and no defaults;
- `REPLACE` SHALL drop the old table with its constraints and defaults, and
  create the new one from the Arrow schema.

A field whose Arrow type has no SQL type (dictionary-encoded fields,
view types, run-end encoding, `Date64`, `Duration`, other interval units,
`Decimal256`, `Float16`, unions, the `Null` type, a struct without fields)
SHALL fail the call before anything is created, with a `type` error; it
names the field when the stream's schema could be read.

Values are read as the types above say: times and timestamps in
microseconds (nanoseconds rounded half up), `UInt64` as a decimal.
A value that is out of range for its SQL type (a date or timestamp
outside the years 1 to 9999, a decimal with more digits than its
precision, text that is not UTF-8) SHALL be a `type` error naming the
field. A map with a NULL key or a key that repeats SHALL be an `execution`
error, as for a map built in SQL.

Appending (`APPEND`) SHALL match the stream's fields to the table's columns
by name, in any order, as `INSERT INTO t (<fields>) SELECT ...` does:
- a table column that is not in the stream SHALL get its DEFAULT, or NULL
  when it has none;
- a field the table does not have SHALL fail with a `binding` error naming
  it;
- values SHALL be converted to the column types as `INSERT` converts them,
  with `INSERT`'s errors (a text that is no valid number is a `type`
  error).

Constraints and atomicity:
- `NOT NULL`, `PRIMARY KEY` and `UNIQUE` SHALL be enforced as for `INSERT`,
  with the same `constraint` errors.
- An ingest SHALL be one statement, all or nothing: a failed call SHALL
  leave everything as it was; with `REPLACE` the old table and its rows
  stay, and with `CREATE` no table exists. Without an open transaction its
  rows become visible to others at once when it succeeds; in the
  session's open transaction (`BEGIN` through a statement) they become
  part of it.
- The rows held while the stream is loaded SHALL count against
  `memory_limit`; exceeding it SHALL fail the call with a `resources`
  error.

Other errors:
- a missing table with `FAIL` SHALL be a `binding` error containing `does
  not exist`;
- an existing table with `FAIL` SHALL be a `binding` error containing
  `already exists`;
- a missing schema or catalog, a view of the name, and `information_schema`
  SHALL be `binding` errors naming it, as `CREATE TABLE` and `INSERT` give
  them;
- missing table definition options, or an option left `UNSPECIFIED`, SHALL
  fail with `INVALID_ARGUMENT`;
- `temporary` set to true SHALL fail with `UNIMPLEMENTED` and a message
  containing `temporary tables are not supported`;
- a transaction id SHALL fail with `UNIMPLEMENTED` and a message containing
  `transactions`.

Backend-specific `options` SHALL be ignored. Errors SHALL map to gRPC status
codes as in "Errors as gRPC status".

A stream with a schema and no batches SHALL load zero rows. With `CREATE` it
still creates the table.

#### Scenario: Create a table from an Arrow schema
- **WHEN** a client ingests into `people` with mode `create` the batch with fields `id` (`Int32`, not nullable), `name` (`Utf8`), `score` (`Float64`), `born` (`Date32`), `seen` (`Timestamp(Microsecond, None)`), `price` (`Decimal128(5, 2)`), `ok` (`Boolean`), `tags` (`List(Utf8)`) and the rows `(1, 'alice', 1.5, 2024-01-02, 2024-01-02 03:04:05, 1.25, true, ['a'])` and `(2, NULL, NULL, NULL, NULL, NULL, NULL, NULL)`, then executes `DESCRIBE people` and `SELECT id, name, seen, tags FROM people ORDER BY id`
- **THEN** the record count is `2`; `DESCRIBE` shows the types `INTEGER`, `VARCHAR`, `DOUBLE`, `DATE`, `TIMESTAMP`, `DECIMAL(5,2)`, `BOOLEAN`, `VARCHAR[]`, with `id` not nullable and the other columns nullable; and the query returns `(1, 'alice', 2024-01-02 03:04:05, [a])` and `(2, NULL, NULL, NULL)`

#### Scenario: Nested and other types
- **WHEN** a client ingests into `nested` with mode `create` the fields `p` (`Struct(x Int64, y Utf8)`), `m` (`Map(Utf8, Int32)`), `v` (`FixedSizeList(2, Float32)`), `l` (`LargeList(Int64)`), `s` (`LargeUtf8`), `u` (`UInt64`), `z` (`Timestamp(Nanosecond, "UTC")`) and the row `({x: 1, y: 'a'}, {'k': 7}, [0.5, 1.5], [1, NULL], 'é', 18446744073709551615, 1970-01-01 00:00:00.000001500)`, then executes `DESCRIBE nested` and `SELECT p.y, m['k'], v[2], l, s, u, z = TIMESTAMPTZ '1970-01-01 00:00:00.000002+00' FROM nested`
- **THEN** `DESCRIBE` shows the types `STRUCT(x BIGINT, y VARCHAR)`, `MAP(VARCHAR, INTEGER)`, `REAL[2]`, `BIGINT[]`, `VARCHAR`, `DECIMAL(20,0)`, `TIMESTAMP WITH TIME ZONE`, and the query returns `('a', 7, 1.5, [1, NULL], 'é', 18446744073709551615, true)`

#### Scenario: Create fails when the table exists
- **WHEN** the table `t` exists with one row and a client ingests one batch into `t` with mode `create`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [binding]:` and containing `already exists`, and `SELECT count(*) FROM t` still returns `1`

#### Scenario: Append by name
- **WHEN** a client executes `CREATE TABLE a (id INTEGER NOT NULL, name VARCHAR, n INTEGER DEFAULT 7)`, ingests into `a` with mode `append` the fields `name` (`Utf8`) and `id` (`Int64`), in this order, with the rows `('x', 1)` and `('y', 2)`, and executes `SELECT id, name, n FROM a ORDER BY id`
- **THEN** the record count is `2` and the query returns `(1, 'x', 7)` and `(2, 'y', 7)`

#### Scenario: Append fails when the table is missing
- **WHEN** a client ingests into `missing` with mode `append`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [binding]:` and containing `does not exist`, and no table `missing` exists

#### Scenario: Unknown column on append
- **WHEN** the table `a` exists and a client ingests into it with mode `append` the fields `id` (`Int32`) and `extra` (`Utf8`)
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [binding]:` and containing `extra`

#### Scenario: Failed cast on append
- **WHEN** the table `a` exists and a client ingests into it with mode `append` the field `id` (`Utf8`) with the row `'abc'`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [type]:`

#### Scenario: Constraint violation leaves the table unchanged
- **WHEN** a client executes `CREATE TABLE k1 (id INTEGER PRIMARY KEY)` and `INSERT INTO k1 VALUES (1)`, then ingests into `k1` with mode `append` two batches of the field `id` (`Int32`): first `2`, `3`, then `3`
- **THEN** the call fails with `FAILED_PRECONDITION` and a message starting with `Error [constraint]:`, and `SELECT count(*) FROM k1` returns `1`

#### Scenario: NULL into a NOT NULL column
- **WHEN** the table `a` exists and a client ingests into it with mode `append` the field `name` (`Utf8`) with the row `'z'`, so `id` gets NULL
- **THEN** the call fails with `FAILED_PRECONDITION` and a message containing `id`

#### Scenario: Replace a table
- **WHEN** a client executes `CREATE TABLE r (id INTEGER PRIMARY KEY, x INTEGER DEFAULT 5)` and `INSERT INTO r (id) VALUES (1), (2)`, then ingests into `r` with mode `replace` the field `y` (`Utf8`) with the rows `'p'` and `'p'`, and executes `DESCRIBE r` and `SELECT y FROM r`
- **THEN** the record count is `2`, `DESCRIBE` shows the single nullable column `y` of type `VARCHAR`, and the query returns two rows `p`

#### Scenario: Replace creates a missing table
- **WHEN** a client ingests into `fresh` with mode `replace` the field `id` (`Int64`) with the row `1`
- **THEN** the record count is `1` and `SELECT id FROM fresh` returns `1`

#### Scenario: Replace fails when the table is missing and may not be created
- **WHEN** a client ingests into `nothere` with the options `FAIL` for a missing table and `REPLACE` for an existing one
- **THEN** the call fails with `INVALID_ARGUMENT` and a message containing `does not exist`

#### Scenario: Failed replace keeps the old table
- **WHEN** a client executes `CREATE TABLE big (id INTEGER)` and `INSERT INTO big VALUES (1)` and `SET GLOBAL memory_limit = '8MiB'`, then ingests into `big` with mode `replace` the field `v` (`Int64`) with 2000000 rows
- **THEN** the call fails with `RESOURCE_EXHAUSTED` and a message starting with `Error [resources]:`, and `SELECT id FROM big` still returns the single row `1`

#### Scenario: Create or append
- **WHEN** a client ingests into `ca` with mode `create_append` the field `id` (`Int64`) with the row `1`, then again with the row `2`
- **THEN** both record counts are `1` and `SELECT id FROM ca ORDER BY id` returns `1` and `2`

#### Scenario: Empty stream
- **WHEN** a client ingests into `empty` with mode `create` a stream with the schema of the field `id` (`Int32`) and no batches
- **THEN** the record count is `0`, `SELECT count(*) FROM empty` returns `0`, and `DESCRIBE empty` shows the column `id` of type `INTEGER`

#### Scenario: Large ingest
- **WHEN** a client ingests into `large` with mode `create` one batch of the field `v` (`Int64`) with the values 1 to 1000000
- **THEN** the record count is `1000000` and `SELECT sum(v) FROM large` returns `500000500000`

#### Scenario: Ingest into another schema
- **WHEN** a client executes `CREATE SCHEMA sales`, ingests into the schema `sales` and the table `daily` with mode `create` the field `id` (`Int32`) with the row `1`, then into the schema `nope` and the table `daily`
- **THEN** the first call loads 1 row and `SELECT id FROM sales.daily` returns `1`; the second fails with `INVALID_ARGUMENT`, a message starting with `Error [binding]:` and containing `nope`

#### Scenario: Ingest into an attached catalog
- **WHEN** a client executes `ATTACH '<dir>' AS side` and ingests into the catalog `side`, the table `t`, with mode `create` the field `id` (`Int64`) with the row `1`, then into the catalog `other`
- **THEN** the first call loads 1 row and `SELECT id FROM side.public.t` returns `1`; the second fails with `INVALID_ARGUMENT`, a message starting with `Error [binding]:` and containing `other`

#### Scenario: Names keep their spelling
- **WHEN** a client ingests into `Mixed Case` with mode `create` the field `Col A` (`Int64`) with the row `1`, then into `mixed case` with mode `append` the field `col a` with the row `2`
- **THEN** both calls load 1 row, `SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' AND table_name ILIKE 'mixed%'` returns `Mixed Case`, and `SELECT "Col A" FROM "Mixed Case" ORDER BY 1` returns `1` and `2`

#### Scenario: Ingest in an open transaction
- **WHEN** a client executes `BEGIN`, ingests into `tx` with mode `create` the field `id` (`Int64`) with the row `1`, and executes `ROLLBACK`
- **THEN** the ingest loads 1 row and afterwards no table `tx` exists

#### Scenario: Unsupported Arrow type
- **WHEN** a client ingests into `bad` with mode `create` the fields `id` (`Int32`) and `h` (`Float16`)
- **THEN** the call fails with `INVALID_ARGUMENT`, a message starting with `Error [type]:` and containing `h`, and no table `bad` exists

#### Scenario: Values out of range
- **WHEN** a client ingests into `bad` with mode `create` the field `d` (`Decimal128(3, 0)`) with the value `12345`, or the field `day` (`Date32`) with a day after the year 9999
- **THEN** each call fails with `INVALID_ARGUMENT`, a message starting with `Error [type]:` and naming the field, and no table `bad` exists

#### Scenario: A map with a repeated key
- **WHEN** a client ingests into `bad` with mode `create` the field `m` (`Map(Utf8, Int32)`) with the row `{'k': 1, 'k': 2}`
- **THEN** the call fails with a message starting with `Error [execution]:`, and no table `bad` exists

#### Scenario: Ingest into a system schema
- **WHEN** a client ingests into the schema `information_schema` and the table `x` with mode `create`, then into the schema `pg_catalog`
- **THEN** both calls fail with `INVALID_ARGUMENT` and a message starting with `Error [binding]:`, the first containing `information_schema`, the second `pg_catalog`

#### Scenario: Ingest over a view
- **WHEN** a client executes `CREATE VIEW vw AS SELECT 1 AS id` and ingests into `vw` with mode `replace`
- **THEN** the call fails with `INVALID_ARGUMENT`, a message starting with `Error [binding]:` and containing `vw`, and `SELECT id FROM vw` still returns `1`

#### Scenario: Temporary table
- **WHEN** a client ingests into `tmp` with mode `create` and `temporary` set to true
- **THEN** the call fails with `UNIMPLEMENTED` and a message containing `temporary tables are not supported`, and no table `tmp` exists

#### Scenario: Transaction id
- **WHEN** a client ingests into `tmp` with mode `create` and a transaction id
- **THEN** the call fails with `UNIMPLEMENTED` and a message containing `transactions`

#### Scenario: Unspecified table definition options
- **WHEN** a client ingests into `u` with the option for an existing table left `UNSPECIFIED`, or without table definition options
- **THEN** each call fails with `INVALID_ARGUMENT`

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

