## ADDED Requirements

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

## MODIFIED Requirements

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
