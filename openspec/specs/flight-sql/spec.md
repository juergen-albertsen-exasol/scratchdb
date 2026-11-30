# flight-sql Specification

## Purpose
The Arrow Flight SQL interface, scratchdb's main programmatic interface for
ADBC drivers (Python, Go, Java, R, …) and the Arrow Flight SQL JDBC driver.
- A `Handshake` with Basic credentials returns a bearer token, and each token
  is a session of the server's one database.
- Statements and prepared statements (with `?` or `$n` parameters bound as
  Arrow batches) run through the same session layer as the CLI.
- Query results stream as Arrow batches over `DoGet`.
- Errors are gRPC status codes derived from the error category, with the
  `Error [<category>]:` message.
- `GetSqlInfo` describes the server.

Catalog metadata calls (`GetTables`, …) and bulk ingest are not supported yet
(step 3d); neither are Flight SQL transactions or Substrait plans.

## Requirements
### Requirement: Handshake and bearer tokens
A Flight SQL client SHALL authenticate with the Flight `Handshake` call,
sending the header `authorization: Basic <base64(user:password)>`. With user
`scratchdb` and the server password (see the `server` spec), the handshake
SHALL succeed and return the response header `authorization: Bearer <token>`.
Each successful handshake SHALL return a new token.

Every other call SHALL carry `authorization: Bearer <token>` with a token that
is still valid. The handshake SHALL fail with gRPC status `UNAUTHENTICATED`:
- for a wrong password, with a message containing `password authentication
  failed`;
- for a user other than `scratchdb`, with a message containing `scratchdb`;
- for a missing or malformed `authorization` header.

Calls other than the handshake SHALL fail with gRPC status `UNAUTHENTICATED`
when the bearer token is missing or unknown, or when the call carries Basic
credentials instead of a token.

#### Scenario: Successful handshake
- **WHEN** a client sends `Handshake` with Basic credentials `scratchdb` and the server password, then executes `SELECT 1 AS a` with the returned bearer token
- **THEN** the handshake returns a header `authorization` starting with `Bearer `, and the query returns the single row `1`

#### Scenario: Wrong password
- **WHEN** a client sends `Handshake` with Basic credentials `scratchdb` and `wrong`
- **THEN** the call fails with `UNAUTHENTICATED` and a message containing `password authentication failed`

#### Scenario: Unknown user
- **WHEN** a client sends `Handshake` with Basic credentials `postgres` and the server password
- **THEN** the call fails with `UNAUTHENTICATED` and a message containing `scratchdb`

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
Each bearer token SHALL have its own session of the server's one database,
created by the handshake. Every call carrying the token SHALL run in that
session:
- `SET` SHALL apply to later calls with the same token only;
- `SET GLOBAL` SHALL apply to all sessions of all protocols, including open
  ones;
- tables, views and schemas SHALL be visible to all sessions of all protocols.

The action `CloseSession` SHALL end the token's session: it SHALL return the
status `CLOSED`, and later calls with that token SHALL fail with
`UNAUTHENTICATED`. Sessions not closed SHALL live until the server stops.

#### Scenario: Settings persist across calls of one token
- **WHEN** a client executes `SET datafusion.execution.batch_size = 1024` and, in a later call with the same token, `SHOW datafusion.execution.batch_size`
- **THEN** the second call returns the single row `('datafusion.execution.batch_size', '1024')`

#### Scenario: Settings are per token
- **WHEN** token A executes `SET datafusion.execution.batch_size = 1024`, and token B from a second handshake executes `SHOW datafusion.execution.batch_size`
- **THEN** token B receives the default value, not `1024`

#### Scenario: Tables are shared
- **WHEN** token A executes `CREATE TABLE t (id INTEGER)` and `INSERT INTO t VALUES (1), (2)`, and token B then executes `SELECT count(*) AS n FROM t`
- **THEN** token B receives the single row `2`

#### Scenario: Global settings reach open sessions
- **WHEN** tokens A and B exist, A executes `SET GLOBAL memory_limit = '2GiB'`, and B then executes `SHOW memory_limit`
- **THEN** B receives the single row `('memory_limit', '2.0 GiB')`

#### Scenario: Close the session
- **WHEN** a client calls the action `CloseSession` with its token, then executes `SELECT 1` with the same token
- **THEN** the action returns the status `CLOSED`, and the query fails with `UNAUTHENTICATED`

### Requirement: Statement queries
`GetFlightInfo` with `CommandStatementQuery` SHALL accept exactly one SQL
statement of any kind. Its `FlightInfo` SHALL carry:
- the result schema;
- exactly one endpoint whose ticket `DoGet` redeems for the result's rows.

When the statement returns rows (`SELECT`, `WITH`, `VALUES`, `SHOW`,
`DESCRIBE`, `EXPLAIN`), it SHALL run when the ticket is redeemed.

Any other statement SHALL take effect before `GetFlightInfo` returns, and its
result SHALL be the same as on the CLI:
- `INSERT`, `CREATE TABLE ... AS` and `COPY ... TO` return a single `count`
  column;
- all others return no columns and no rows.

A ticket SHALL be redeemable once, and only with the token of the session that
created it. Otherwise `DoGet` SHALL fail with `NOT_FOUND`. A text with no
statement or with several statements SHALL fail with `INVALID_ARGUMENT` and a
message starting with `Error [syntax]:`.

#### Scenario: Query
- **WHEN** a client executes the statement query `SELECT id, name FROM (VALUES (1, 'alice'), (2, 'bob')) AS t(id, name) ORDER BY id`
- **THEN** the `FlightInfo` schema has the fields `id` and `name`, and `DoGet` returns the rows `(1, 'alice')` and `(2, 'bob')`

#### Scenario: Empty result
- **WHEN** a client executes the statement query `SELECT 1 AS a WHERE false`
- **THEN** the `FlightInfo` schema has the field `a`, and `DoGet` returns no rows

#### Scenario: DDL through a statement query
- **WHEN** a client calls `GetFlightInfo` for the statement query `CREATE TABLE q (id INTEGER)` and, without calling `DoGet`, executes `SELECT count(*) AS n FROM q`
- **THEN** the first `FlightInfo` schema has no fields, and the second query returns the single row `0`

#### Scenario: Insert through a statement query
- **WHEN** the table `q` exists and a client executes the statement query `INSERT INTO q VALUES (1), (2)`
- **THEN** `DoGet` returns one column `count` with the single row `2`

#### Scenario: Ticket redeemed twice
- **WHEN** a client redeems the ticket of the statement query `SELECT 1 AS a` with `DoGet` twice
- **THEN** the first `DoGet` returns the single row `1`, and the second fails with `NOT_FOUND`

#### Scenario: Ticket of another session
- **WHEN** token A gets the ticket of the statement query `SELECT 1 AS a`, and token B redeems it with `DoGet`
- **THEN** the `DoGet` fails with `NOT_FOUND`

#### Scenario: Several statements
- **WHEN** a client calls `GetFlightInfo` for the statement query `SELECT 1; SELECT 2`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [syntax]:`

#### Scenario: No statement
- **WHEN** a client calls `GetFlightInfo` for the statement query `  -- nothing`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [syntax]:`

### Requirement: Statement updates
`DoPut` with `CommandStatementUpdate` SHALL run exactly one SQL statement that
returns no rows and answer with a `DoPutUpdateResult` whose `record_count`
SHALL be:
- the number of inserted rows for `INSERT`;
- the number of rows written for `CREATE TABLE ... AS` and `COPY ... TO`;
- `0` for every other statement.

A statement that returns rows (`SELECT`, `WITH`, `VALUES`, `SHOW`, `DESCRIBE`,
`EXPLAIN`) SHALL fail with `INVALID_ARGUMENT` and a message containing
`returns rows`, without running. Several or no statements SHALL fail as for
statement queries.

#### Scenario: Update counts
- **WHEN** a client executes as statement updates, one by one, `CREATE TABLE u (id INTEGER)`, `INSERT INTO u VALUES (1), (2), (3)`, `CREATE TABLE u2 AS SELECT * FROM u WHERE id > 1`, `DROP TABLE u2`
- **THEN** the record counts are `0`, `3`, `2`, `0`

#### Scenario: Query as an update
- **WHEN** a client executes `SELECT 1` as a statement update
- **THEN** the call fails with `INVALID_ARGUMENT` and a message containing `returns rows`

### Requirement: Prepared statements
The action `CreatePreparedStatement` SHALL prepare exactly one SQL statement in
the token's session and return:
- a handle;
- the result schema (no fields for statements that return no rows);
- a parameter schema with one field per parameter `$1`, `$2`, … in order,
  named `$1`, `$2`, ….

Parameters SHALL be written either `$1`, `$2`, … or `?`. Each `?` is the next
parameter in order of appearance, so `?` placeholders are numbered `$1`, `$2`,
… from left to right; ADBC and JDBC clients write `?`. A `?` inside a string
literal, quoted identifier or comment SHALL NOT be a parameter. A statement
that mixes `?` and `$n` SHALL fail with `INVALID_ARGUMENT` and a message
starting with `Error [syntax]:`.

A parameter's type SHALL be the type the statement implies, else `Utf8`.
Parameters in statements other than queries and DML (for example `SET`) SHALL
fail the action with `INVALID_ARGUMENT` and a message starting with
`Error [syntax]:`.

Binding:
- `DoPut` with `CommandPreparedStatementQuery` SHALL bind parameter values,
  given as Arrow record batches whose columns are the parameters in order.
  The values SHALL contain exactly one row in total.
- `GetFlightInfo` with `CommandPreparedStatementQuery` SHALL execute the
  statement with the values bound last, as described for statement queries.
- A statement without parameters SHALL execute without binding.

`DoPut` with `CommandPreparedStatementUpdate` SHALL take parameter values the
same way:
- it SHALL execute the statement once per row and report the sum of the
  record counts (as for statement updates);
- a statement without parameters SHALL execute once with an empty stream.

Values SHALL be cast to the parameter types. A NULL value SHALL behave as SQL
`NULL`. Each of these SHALL fail with `INVALID_ARGUMENT`:
- a value that cannot be cast, with a message starting with `Error [type]:`;
- a number of columns other than the number of parameters, with a message
  containing `parameter`;
- for a query, a number of rows other than one, with a message containing
  `parameter`;
- executing a statement with parameters but no bound values, with a message
  containing `parameter`.

The action `ClosePreparedStatement` SHALL discard the handle. A closed handle,
or a handle of another session, SHALL fail with `NOT_FOUND`.

#### Scenario: Query with a parameter
- **WHEN** a client creates `CREATE TABLE p (id INTEGER, name VARCHAR)` with rows `(1, 'alice')`, `(2, 'bob')`, prepares `SELECT name FROM p WHERE id = $1`, binds one row with the Int64 value `2` and executes it
- **THEN** the result is the single row `bob`

#### Scenario: Schemas are reported
- **WHEN** a client prepares `SELECT name FROM p WHERE id = $1`
- **THEN** the parameter schema has one field `$1` of type `Int32`, and the result schema has one field `name` of type `Utf8`

#### Scenario: Prepared statement reused
- **WHEN** a client prepares `SELECT name FROM p WHERE id = $1` once, binds `1` and executes it, then binds `2` and executes it
- **THEN** the results are `alice` and then `bob`

#### Scenario: NULL parameter
- **WHEN** a client executes `SELECT name FROM p WHERE id = $1` with a NULL value bound
- **THEN** the result has no rows

#### Scenario: Update with several parameter rows
- **WHEN** a client prepares `INSERT INTO p VALUES ($1, $2)`, executes it as an update with the two rows `(3, 'carol')` and `(4, 'dave')`, and then queries `SELECT count(*) AS n FROM p`
- **THEN** the record count is `2` and the query returns the single row `4`

#### Scenario: Question-mark parameters
- **WHEN** a client prepares `SELECT name FROM p WHERE id = ? AND name <> '?'` and executes it with the value `2` bound, then prepares `SELECT ? + $1`
- **THEN** the parameter schema of the first statement has one field `$1`, its result is the single row `bob`, and the second prepare fails with `INVALID_ARGUMENT` and a message starting with `Error [syntax]:`

#### Scenario: Prepared statement without parameters
- **WHEN** a client prepares `SELECT count(*) AS n FROM p` and executes it without binding
- **THEN** the parameter schema has no fields and the result is the single row `2`

#### Scenario: Unconvertible parameter
- **WHEN** a client executes `SELECT name FROM p WHERE id = $1` with the Utf8 value `abc` bound
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [type]:`

#### Scenario: Wrong number of parameter columns
- **WHEN** a client binds two columns to `SELECT name FROM p WHERE id = $1`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message containing `parameter`

#### Scenario: Several parameter rows for a query
- **WHEN** a client binds the two rows `1` and `2` to `SELECT name FROM p WHERE id = $1`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message containing `parameter`

#### Scenario: Missing parameter values
- **WHEN** a client prepares `SELECT name FROM p WHERE id = $1` and executes it without binding
- **THEN** the call fails with `INVALID_ARGUMENT` and a message containing `parameter`

#### Scenario: Parameter in SET
- **WHEN** a client prepares `SET datafusion.execution.batch_size = $1`
- **THEN** the action fails with `INVALID_ARGUMENT` and a message starting with `Error [syntax]:`

#### Scenario: Closed handle
- **WHEN** a client closes a prepared statement and then executes it
- **THEN** the call fails with `NOT_FOUND`

#### Scenario: Handle of another session
- **WHEN** token A prepares `SELECT 1 AS a` and token B executes its handle
- **THEN** the call fails with `NOT_FOUND`

### Requirement: Streamed results
`DoGet` SHALL send a result's record batches as the query produces them,
without first collecting the whole result. A query that fails after producing
rows SHALL end its stream with the error, after the batches already sent.

#### Scenario: Large result
- **WHEN** a client executes `SELECT value FROM generate_series(1, 1000000)` and sums the received values
- **THEN** it receives 1000000 rows with the sum `500000500000`

#### Scenario: Error after the first rows
- **WHEN** a client executes `SELECT 1 / (value - 100000) AS x FROM generate_series(1, 200000)`
- **THEN** it receives at least one record batch before the stream ends with `INVALID_ARGUMENT` and a message starting with `Error [execution]:`

### Requirement: Arrow result types
Result schemas SHALL use the result's column names, as the CLI shows them.
Column types SHALL be the Arrow types the query produces, with two exceptions:
- `VARCHAR` SHALL be sent as `Utf8` (not `Utf8View`);
- `BYTEA` SHALL be sent as `Binary` (not `BinaryView`);

This also applies inside lists and structs. NULL values SHALL be Arrow nulls.

#### Scenario: Scalar types
- **WHEN** a client executes `SELECT 1 AS i, CAST(2 AS INTEGER) AS n, 1.5 AS f, CAST(1.25 AS DECIMAL(5,2)) AS d, 'x' AS s, true AS t, DATE '2024-01-02' AS dt, CAST(NULL AS VARCHAR) AS z`
- **THEN** the field types are `Int64`, `Int32`, `Float64`, `Decimal128(5, 2)`, `Utf8`, `Boolean`, `Date32`, `Utf8`, and the values are `1`, `2`, `1.5`, `1.25`, `x`, `true`, 2024-01-02 and null

#### Scenario: Table column of type VARCHAR
- **WHEN** the table `p` above exists and a client executes `SELECT name FROM p ORDER BY id`
- **THEN** the field `name` has the type `Utf8` and the values are `alice`, `bob`

#### Scenario: Lists
- **WHEN** a client executes `SELECT make_array('a', NULL) AS l`
- **THEN** the field `l` is a list of `Utf8` and the value is the list `['a', null]`

### Requirement: Errors as gRPC status
A failed call SHALL fail with a gRPC status whose message is the error as the
CLI renders it, `Error [<category>]: <message>`. The status code SHALL be
determined by the category:
- `syntax`, `binding`, `type`, `execution` and `io` → `INVALID_ARGUMENT`;
- `constraint` → `FAILED_PRECONDITION`;
- `resources` → `RESOURCE_EXHAUSTED`;
- `internal` → `INTERNAL`.

Errors SHALL NOT end the session.

#### Scenario: Error categories as status codes
- **WHEN** a client executes, one by one, `SELEC 1`, `SELECT foo`, `SELECT CAST('abc' AS INTEGER)`, `SELECT * FROM 'testdata/does_not_exist.parquet'`
- **THEN** each call fails with `INVALID_ARGUMENT` and messages starting with `Error [syntax]:`, `Error [binding]:`, `Error [type]:` and `Error [io]:`, the second message contains `foo`, and afterwards `SELECT 1 AS a` with the same token returns the single row `1`

#### Scenario: Constraint and resources errors
- **WHEN** a client executes `CREATE TABLE nn (id INTEGER NOT NULL)` and `INSERT INTO nn VALUES (NULL)`, then `SET GLOBAL memory_limit = '8MiB'` and `SELECT array_length(array_agg(value)) FROM generate_series(1, 5000000)`
- **THEN** the insert fails with `FAILED_PRECONDITION` and a message containing `id`, and the query fails with `RESOURCE_EXHAUSTED` and a message containing `memory limit`

### Requirement: Server information
`GetSqlInfo` SHALL report:
- `FLIGHT_SQL_SERVER_NAME` = `scratchdb`;
- `FLIGHT_SQL_SERVER_VERSION` = the package version (as `SELECT version()`
  contains it);
- `FLIGHT_SQL_SERVER_ARROW_VERSION` = the Arrow version;
- `FLIGHT_SQL_SERVER_READ_ONLY` = `false`;
- `FLIGHT_SQL_SERVER_SQL` = `true`;
- `FLIGHT_SQL_SERVER_SUBSTRAIT` = `false`;
- `FLIGHT_SQL_SERVER_TRANSACTION` = `NONE`.

A request without info ids SHALL return all of them. A request for ids not in
this list SHALL return only the listed ones it asked for.

#### Scenario: Server name and transactions
- **WHEN** a client calls `GetSqlInfo` for `FLIGHT_SQL_SERVER_NAME` and `FLIGHT_SQL_SERVER_TRANSACTION`
- **THEN** it receives the name `scratchdb` and the transaction support `NONE`

#### Scenario: All information
- **WHEN** a client calls `GetSqlInfo` without info ids
- **THEN** it receives the seven values above, with `FLIGHT_SQL_SERVER_VERSION` equal to the scratchdb package version

### Requirement: Unsupported commands
These calls SHALL fail with `UNIMPLEMENTED` and a message naming the command:
- `GetCatalogs`, `GetDbSchemas`, `GetTables`, `GetTableTypes`,
  `GetXdbcTypeInfo`, `GetPrimaryKeys`, `GetExportedKeys`, `GetImportedKeys`,
  `GetCrossReference`;
- `CommandStatementIngest`;
- Substrait plans;
- the transaction actions `BeginTransaction`, `EndTransaction`,
  `BeginSavepoint` and `EndSavepoint`;
- `CancelQuery` and `CancelFlightInfo`.

The session SHALL stay usable.

#### Scenario: Metadata call
- **WHEN** a client calls `GetCatalogs`, then executes `SELECT 1 AS a`
- **THEN** the first call fails with `UNIMPLEMENTED` and a message containing `GetCatalogs`, and the query returns the single row `1`

#### Scenario: Transactions
- **WHEN** a client calls the action `BeginTransaction`
- **THEN** the call fails with `UNIMPLEMENTED`

### Requirement: Client compatibility
The following clients SHALL work against `scratchdb serve`, tested by
`just compat`. Each connects with user `scratchdb` and the server password:
- the Python ADBC driver `adbc-driver-flightsql`, through its DB-API;
- the Arrow Flight SQL JDBC driver.

Each SHALL:
- run queries and parameterized queries;
- run DDL and DML and read their update counts;
- read `INTEGER`, `BIGINT`, `DOUBLE`, `DECIMAL`, `VARCHAR`, `BOOLEAN`, `DATE`,
  `TIMESTAMP` and NULL values with their native types;
- see errors with the `Error [<category>]:` message.

#### Scenario: ADBC from Python
- **WHEN** a Python script connects with `adbc_driver_flightsql.dbapi.connect("grpc://127.0.0.1:<f>", db_kwargs={"username": "scratchdb", "password": <pw>})`, executes `CREATE TABLE p (id INTEGER, name VARCHAR)`, inserts `(1, 'alice')` with `?` parameters (reading `rowcount` 1), and fetches `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', CAST(NULL AS INTEGER) FROM p WHERE id = ?` with `1`, once with `fetchall()` and once with `fetch_arrow_table()`
- **THEN** `fetchall()` returns `[(1, 'alice', 1.5, Decimal('1.25'), True, date(2024, 1, 2), datetime(2024, 1, 2, 3, 4, 5), None)]`, the Arrow table has 1 row and the field `name` of type `string`, and executing `SELECT foo` raises an error whose message contains `Error [binding]:`

#### Scenario: Flight SQL JDBC
- **WHEN** a Java program, running with the time zone `UTC` (the driver shifts timestamps without time zone by the JVM's offset), connects with `jdbc:arrow-flight-sql://127.0.0.1:<f>/?useEncryption=false&user=scratchdb&password=<pw>`, creates the same table, inserts the row through a `PreparedStatement` (reading the update count 1), and reads the same query through a `PreparedStatement` with `getInt`, `getString`, `getDouble`, `getBigDecimal`, `getBoolean`, `getDate`, `getTimestamp` and `getObject`
- **THEN** it reads `1`, `alice`, `1.5`, `1.25`, `true`, `2024-01-02`, `2024-01-02 03:04:05.0` and `null`, and executing `SELECT foo` throws a `SQLException` whose message contains `Error [binding]:`

