## ADDED Requirements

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

## MODIFIED Requirements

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
