## MODIFIED Requirements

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

## ADDED Requirements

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
