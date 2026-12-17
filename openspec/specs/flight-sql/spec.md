# flight-sql Specification

## Purpose
Arrow Flight SQL is the programmatic interface of scratchdb: clients such
as ADBC connect to `scratchdb serve` over gRPC, authenticate with the
server password and receive a bearer token that is their session, run
statement queries and receive the results as Arrow batches, run
statement updates with their update counts, prepare statements and bind
their parameters as Arrow values, and see errors as gRPC status with the
CLI's text. This spec covers steps 16.1 to 16.3.2 (handshake, statement
queries and updates, streamed results, prepared statements, server
information, closing a session); metadata and bulk ingest are still in
`openspec/reference/flight-sql/` and follow with steps 16.4 and 16.5.
## Requirements
### Requirement: Flight SQL over gRPC
The server SHALL speak Arrow Flight SQL: the gRPC service
`arrow.flight.protocol.FlightService` over HTTP/2 without TLS (clients
connect to `grpc://127.0.0.1:<port>`; HTTP/2 with prior knowledge, no
upgrade from HTTP/1.1), with Flight SQL commands packed as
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

### Requirement: Handshake and bearer tokens
A Flight SQL client SHALL authenticate with the Flight `Handshake` call,
sending the header `authorization: Basic <base64(user:password)>` (with
or without `=` padding). With user `scratchdb` and the server password
(see the `server` spec), the handshake SHALL succeed and return the
response header `authorization: Bearer <token>` (also in the
`HandshakeResponse` payload). Each successful handshake SHALL return a
new token of at least 32 random bytes.

Every other call SHALL carry `authorization: Bearer <token>` with a token
that is still valid. The handshake SHALL fail with gRPC status
`UNAUTHENTICATED`:
- for a wrong password, with a message containing `password
  authentication failed`;
- for a user other than `scratchdb`, with a message containing
  `scratchdb`;
- for a missing or malformed `authorization` header.

Calls other than the handshake SHALL fail with gRPC status
`UNAUTHENTICATED` when the bearer token is missing or unknown, or when
the call carries Basic credentials instead of a token.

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
- **THEN** the call fails with `UNAUTHENTICATED` and a message containing `password authentication failed`

#### Scenario: Unknown user
- **WHEN** a client sends `Handshake` with Basic credentials `postgres` and the server password
- **THEN** the call fails with `UNAUTHENTICATED` and a message containing `scratchdb`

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
- `conflict` → `ABORTED` (a concurrent transaction's change: retrying may
  succeed; the category did not exist when the reference was written);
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
  calls; SQL `BEGIN` and `COMMIT` work in statements).

A request without info ids SHALL return all of them. A request for ids
not in this list SHALL return only the listed ones it asked for.

#### Scenario: Server name and transactions
- **WHEN** a client calls `GetSqlInfo` for `FLIGHT_SQL_SERVER_NAME` and `FLIGHT_SQL_SERVER_TRANSACTION`
- **THEN** it receives two rows: the name `scratchdb` and the transaction support `NONE`

#### Scenario: All information
- **WHEN** a client calls `GetSqlInfo` without info ids
- **THEN** it receives the seven values above, with `FLIGHT_SQL_SERVER_VERSION` equal to the scratchdb package version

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
- until the steps that bring them: `DoPut` with `CommandStatementIngest`
  (step 16.5) and the metadata commands (`CommandGetCatalogs`,
  `CommandGetDbSchemas`, `CommandGetTables`, `CommandGetTableTypes`,
  `CommandGetXdbcTypeInfo`, the key commands; step 16.4);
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

#### Scenario: A command of a later step
- **WHEN** a client calls `GetFlightInfo` for `CommandGetTables`, and `DoPut` with `CommandStatementIngest`
- **THEN** both calls fail with `UNIMPLEMENTED`, with messages containing `CommandGetTables` and `CommandStatementIngest`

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
- see errors with the `Error [<category>]:` message.

Metadata (and JDBC's `DatabaseMetaData`) follows with step 16.4, ingest
with step 16.5.

#### Scenario: ADBC from Python
- **WHEN** a Python script connects with `adbc_driver_flightsql.dbapi.connect("grpc://127.0.0.1:<f>", db_kwargs={"username": "scratchdb", "password": <pw>})`, executes `CREATE TABLE p (id INTEGER, name VARCHAR)` and `INSERT INTO p VALUES (1, 'alice')`, and fetches `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', [1, 2], CAST(NULL AS INTEGER) FROM p`, once with `fetchall()` and once with `fetch_arrow_table()`
- **THEN** `fetchall()` returns `[(1, 'alice', 1.5, Decimal('1.25'), True, date(2024, 1, 2), datetime(2024, 1, 2, 3, 4, 5), [1, 2], None)]`, the Arrow table has 1 row and the field `name` of type `string`, and executing `SELECT foo` raises an error whose message contains `Error [binding]:`

#### Scenario: ADBC parameters
- **WHEN** the script then executes `INSERT INTO p VALUES (?, ?)` with `(2, 'bob')`, `SELECT name FROM p WHERE id = ?` with `(2,)`, and `executemany("INSERT INTO p VALUES (?, ?)", [(3, 'carol'), (4, 'dave')])`, and fetches `SELECT count(*) FROM p`
- **THEN** the insert's `rowcount` is 1, the query returns `[('bob',)]`, and the count is `4`

#### Scenario: Flight SQL JDBC
- **WHEN** a Java program, running with the time zone `UTC` (the driver shifts timestamps without time zone by the JVM's offset), connects with `jdbc:arrow-flight-sql://127.0.0.1:<f>/?useEncryption=false&user=scratchdb&password=<pw>`, creates `CREATE TABLE p (id INTEGER, name VARCHAR)` through a `Statement`, inserts `(1, 'alice')` through a `PreparedStatement` with `?` parameters (reading the update count 1), runs `DELETE FROM p WHERE id = 99` through `Statement.executeUpdate` (reading 0), and reads `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', CAST(NULL AS INTEGER) FROM p WHERE id = ?` with `1` through a `PreparedStatement` with `getInt`, `getString`, `getDouble`, `getBigDecimal`, `getBoolean`, `getDate`, `getTimestamp` and `getObject`
- **THEN** it reads `1`, `alice`, `1.5`, `1.25`, `true`, `2024-01-02`, `2024-01-02 03:04:05.0` and `null`, and executing `SELECT foo` throws a `SQLException` whose message contains `Error [binding]:`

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

