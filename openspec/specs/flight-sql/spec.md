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
- Metadata calls (`GetCatalogs`, `GetDbSchemas`, `GetTables`,
  `GetTableTypes`, `GetXdbcTypeInfo`, `GetPrimaryKeys`) describe the shared
  catalog as SQL sees it; foreign-key calls return no rows.
- Bulk ingest (`CommandStatementIngest`, ADBC `adbc_ingest`) loads Arrow
  batches into a new, existing or replaced table, all or nothing.

Flight SQL transactions, Substrait plans and query cancellation are not
supported.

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
- Substrait plans;
- the transaction actions `BeginTransaction`, `EndTransaction`,
  `BeginSavepoint` and `EndSavepoint`;
- `CancelQuery` and `CancelFlightInfo`.

The session SHALL stay usable.

#### Scenario: Substrait plan
- **WHEN** a client calls `GetFlightInfo` for a `CommandStatementSubstraitPlan`, then executes `SELECT 1 AS a`
- **THEN** the first call fails with `UNIMPLEMENTED` and a message containing `Substrait`, and the query returns the single row `1`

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
- see errors with the `Error [<category>]:` message;
- list catalogs, schemas, tables with their columns, and primary keys.

ADBC SHALL also load a pyarrow table with `adbc_ingest` in each of the modes
`create`, `append`, `replace` and `create_append`.

#### Scenario: ADBC from Python
- **WHEN** a Python script connects with `adbc_driver_flightsql.dbapi.connect("grpc://127.0.0.1:<f>", db_kwargs={"username": "scratchdb", "password": <pw>})`, executes `CREATE TABLE p (id INTEGER, name VARCHAR)`, inserts `(1, 'alice')` with `?` parameters (reading `rowcount` 1), and fetches `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', CAST(NULL AS INTEGER) FROM p WHERE id = ?` with `1`, once with `fetchall()` and once with `fetch_arrow_table()`
- **THEN** `fetchall()` returns `[(1, 'alice', 1.5, Decimal('1.25'), True, date(2024, 1, 2), datetime(2024, 1, 2, 3, 4, 5), None)]`, the Arrow table has 1 row and the field `name` of type `string`, and executing `SELECT foo` raises an error whose message contains `Error [binding]:`

#### Scenario: ADBC metadata
- **WHEN** the script executes `CREATE TABLE k (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL)` and calls `adbc_get_objects(depth="all", catalog_filter="scratchdb", db_schema_filter="public")`, `adbc_get_table_schema("k")` and `adbc_get_table_types()`
- **THEN** the objects contain the catalog `scratchdb` with the schema `public`, which contains the tables `p` and `k`, and `k` has the columns `id` and `note`; the table schema of `k` has the fields `id` (`int32`, not nullable) and `note` (`string`, not nullable); and the table types are `SYSTEM TABLE`, `TABLE`, `VIEW`

#### Scenario: ADBC ingest
- **WHEN** the script calls `cursor.adbc_ingest("ing", t, mode="create")` with a pyarrow table `t` of the columns `id` (`int64`) and `name` (`string`) and 3 rows, then `adbc_ingest("ing", t, mode="append")`, then `adbc_ingest("ing", t, mode="replace")`, then `adbc_ingest("ing2", t, mode="create_append")` twice, and finally `adbc_ingest("ing", t, mode="create")`
- **THEN** every call but the last returns `3`; `SELECT count(*) FROM ing` returns `6` after the append and `3` after the replace; `SELECT count(*) FROM ing2` returns `6`; and the last call raises an error whose message contains `already exists`

#### Scenario: Flight SQL JDBC
- **WHEN** a Java program, running with the time zone `UTC` (the driver shifts timestamps without time zone by the JVM's offset), connects with `jdbc:arrow-flight-sql://127.0.0.1:<f>/?useEncryption=false&user=scratchdb&password=<pw>`, creates the same table, inserts the row through a `PreparedStatement` (reading the update count 1), and reads the same query through a `PreparedStatement` with `getInt`, `getString`, `getDouble`, `getBigDecimal`, `getBoolean`, `getDate`, `getTimestamp` and `getObject`
- **THEN** it reads `1`, `alice`, `1.5`, `1.25`, `true`, `2024-01-02`, `2024-01-02 03:04:05.0` and `null`, and executing `SELECT foo` throws a `SQLException` whose message contains `Error [binding]:`

#### Scenario: JDBC DatabaseMetaData
- **WHEN** the Java program executes `CREATE TABLE k (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL)` and calls `DatabaseMetaData.getCatalogs()`, `getSchemas()`, `getTables(null, "public", "%", new String[] {"TABLE"})`, `getColumns(null, "public", "k", "%")` and `getPrimaryKeys(null, "public", "k")`
- **THEN** the catalogs are `scratchdb`; the schemas include `public` and `pg_catalog`; the tables are `k` and `p`; the columns of `k` are `id` and `note`, both reported as not nullable; and the primary key is `id` with `KEY_SEQ` 1

### Requirement: Catalog metadata
The metadata calls SHALL describe the shared catalog as SQL sees it at the
time of the call. Their result columns are the ones the Flight SQL protocol
defines for each call. They SHALL NOT require any other call first.

The scenarios of this requirement and of "Keys" start from a fresh server
where one client has run:

```sql
CREATE SCHEMA sales;
CREATE TABLE sales.orders (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL, amount DECIMAL(10,2));
CREATE TABLE t (a BIGINT);
CREATE VIEW v AS SELECT 1 AS one;
```

`GetCatalogs` SHALL return the single row `scratchdb`.

`GetDbSchemas` SHALL return one row per schema, as `(catalog_name,
db_schema_name)`, ordered by schema name. The rows SHALL include
`information_schema` and `pg_catalog`.

`GetTables` SHALL return one row per table or view, as `(catalog_name,
db_schema_name, table_name, table_type)`, ordered by schema name and table
name:
- tables have `table_type` `TABLE`;
- views have `table_type` `VIEW`;
- every object in `information_schema` and `pg_catalog` has `table_type`
  `SYSTEM TABLE`.

With `include_schema`, each row SHALL also carry the object's Arrow schema,
with the same column names, types and nullability as the result of `SELECT *
FROM <object>` over Flight SQL. Columns declared `NOT NULL` or `PRIMARY KEY`
SHALL be non-nullable fields; all others SHALL be nullable.

`GetTableTypes` SHALL return the rows `SYSTEM TABLE`, `TABLE`, `VIEW`, in
this order.

Filters:
- `GetDbSchemas` and `GetTables` take a `catalog`. An empty or absent catalog
  SHALL match `scratchdb`. Any other catalog SHALL give no rows.
- `GetDbSchemas` and `GetTables` take a schema name pattern; `GetTables` also
  takes a table name pattern. In a pattern, `%` SHALL match any sequence of
  characters, `_` SHALL match one character, and `\` SHALL make the next
  character match itself. Every other character SHALL match itself, with case
  significant. An absent pattern SHALL match every name.
- `GetTables` takes a list of table types. A non-empty list SHALL keep only
  rows whose `table_type` is in it. An empty list SHALL keep all rows.

#### Scenario: Catalogs
- **WHEN** a client calls `GetCatalogs`
- **THEN** it receives the single row `scratchdb`

#### Scenario: Schemas
- **WHEN** a client calls `GetDbSchemas` without filters
- **THEN** it receives the rows `(scratchdb, information_schema)`, `(scratchdb, pg_catalog)`, `(scratchdb, public)`, `(scratchdb, sales)`, in this order

#### Scenario: Schema pattern
- **WHEN** a client calls `GetDbSchemas` with the schema pattern `p%`, then with `SALES`, then with the catalog `other`
- **THEN** the first call returns `(scratchdb, pg_catalog)` and `(scratchdb, public)`, and the second and third return no rows

#### Scenario: User tables and views
- **WHEN** a client calls `GetTables` with the table types `TABLE` and `VIEW`
- **THEN** it receives the rows `(scratchdb, public, t, TABLE)`, `(scratchdb, public, v, VIEW)`, `(scratchdb, sales, orders, TABLE)`, in this order

#### Scenario: System tables
- **WHEN** a client calls `GetTables` with the schema pattern `information_schema` and the table name pattern `col%`, then with the schema pattern `pg_catalog` and the table name pattern `pg\_class`
- **THEN** the first call returns the single row `(scratchdb, information_schema, columns, SYSTEM TABLE)`, and the second the single row `(scratchdb, pg_catalog, pg_class, SYSTEM TABLE)`

#### Scenario: Table name pattern
- **WHEN** a client calls `GetTables` with the table name pattern `_` and the table types `TABLE` and `VIEW`
- **THEN** it receives the rows for `t` and `v` only

#### Scenario: Table schemas
- **WHEN** a client calls `GetTables` with the schema pattern `sales`, the table name pattern `orders` and `include_schema`
- **THEN** the row's schema has the fields `id` (`Int32`, not nullable), `note` (`Utf8`, not nullable) and `amount` (`Decimal128(10, 2)`, nullable)

#### Scenario: Unknown table
- **WHEN** a client calls `GetTables` with the table name pattern `nope`
- **THEN** it receives no rows

#### Scenario: Metadata follows DDL
- **WHEN** client A calls `GetTables` with the table name pattern `t2`, client B executes `CREATE TABLE t2 (x INTEGER)`, and client A calls `GetTables` with the same pattern again
- **THEN** the first call returns no rows and the second returns the single row `(scratchdb, public, t2, TABLE)`

#### Scenario: Table types
- **WHEN** a client calls `GetTableTypes`
- **THEN** it receives the rows `SYSTEM TABLE`, `TABLE`, `VIEW`, in this order

### Requirement: Type information
`GetXdbcTypeInfo` SHALL describe the SQL types a table column can be declared
with, one row per type. The rows SHALL be ordered by `data_type`, then by
`type_name`. The `type_name` and `data_type` (the XDBC type code) SHALL be:

| type_name | data_type |
|---|---|
| `BOOLEAN` | -7 (BIT) |
| `TINYINT` | -6 |
| `BIGINT` | -5 |
| `BYTEA` | -3 (VARBINARY) |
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

Every row SHALL have `nullable` = 1 (nullable) and `auto_increment` = false.
`DECIMAL` SHALL have `column_size` 38, `minimum_scale` 0 and `maximum_scale`
38. `VARCHAR` SHALL have `case_sensitive` true and a NULL `column_size`.

A request with a `data_type` SHALL return only the rows with that code. A code
that no row has SHALL give no rows.

#### Scenario: All types
- **WHEN** a client calls `GetXdbcTypeInfo` without a data type
- **THEN** it receives 15 rows whose `type_name`s, in order, are `BOOLEAN`, `TINYINT`, `BIGINT`, `BYTEA`, `DECIMAL`, `INTEGER`, `SMALLINT`, `REAL`, `DOUBLE`, `INTERVAL`, `VARCHAR`, `DATE`, `TIME`, `TIMESTAMP`, `TIMESTAMP WITH TIME ZONE`, and the `DECIMAL` row has `column_size` 38 and `maximum_scale` 38

#### Scenario: One type code
- **WHEN** a client calls `GetXdbcTypeInfo` with the data type 93, then with 1 (CHAR)
- **THEN** the first call returns the rows `TIMESTAMP` and `TIMESTAMP WITH TIME ZONE`, and the second returns no rows

### Requirement: Keys
`GetPrimaryKeys` SHALL return the declared primary key of the named table,
one row per key column, as `(catalog_name, db_schema_name, table_name,
column_name, key_name, key_sequence)`:
- `key_sequence` is the column's position in the key, starting at 1;
- `key_name` is NULL (constraints have no names);
- rows are ordered by `key_sequence`.

When the request names no schema, the table SHALL be looked up in every
schema. Names SHALL match exactly; they are not patterns. A table or view
without a primary key, and a table that does not exist, SHALL give no rows.

`GetExportedKeys`, `GetImportedKeys` and `GetCrossReference` SHALL return no
rows, with the columns the protocol defines; scratchdb has no foreign keys.

#### Scenario: Single-column primary key
- **WHEN** a client calls `GetPrimaryKeys` for the schema `sales` and the table `orders`
- **THEN** it receives the single row `(scratchdb, sales, orders, id, NULL, 1)`

#### Scenario: Composite primary key without a schema
- **WHEN** a client executes `CREATE TABLE k (b INTEGER, a INTEGER, PRIMARY KEY (a, b))` and calls `GetPrimaryKeys` for the table `k` without a schema
- **THEN** it receives the rows `(scratchdb, public, k, a, NULL, 1)` and `(scratchdb, public, k, b, NULL, 2)`

#### Scenario: No primary key
- **WHEN** a client calls `GetPrimaryKeys` for the table `t`, then for the table `nope`
- **THEN** both calls return no rows

#### Scenario: Foreign keys
- **WHEN** a client calls `GetExportedKeys` and `GetImportedKeys` for the table `orders`, and `GetCrossReference` for `orders` and `t`
- **THEN** each call returns no rows

### Requirement: Bulk ingest
`DoPut` with `CommandStatementIngest` SHALL load the Arrow record batches of
its stream into a table and answer with a `DoPutUpdateResult` whose
`record_count` is the number of rows loaded.

The target:
- `table` is the table name;
- `schema` defaults to `public` when unset and SHALL name an existing schema;
- `catalog` SHALL be unset, empty or `scratchdb`.

Names are used exactly as given, with case significant; they are not SQL
identifiers.

The table definition options SHALL choose what happens when the table is
missing (`CREATE` or `FAIL`) and when it exists (`FAIL`, `APPEND` or
`REPLACE`). Every combination SHALL be accepted, so all four ADBC modes work:
- `create` is `CREATE`/`FAIL`;
- `append` is `FAIL`/`APPEND`;
- `replace` is `CREATE`/`REPLACE`;
- `create_append` is `CREATE`/`APPEND`.

Creating a table (`CREATE`, and `REPLACE`):
- it SHALL take its columns from the stream's Arrow schema, in order;
- each column SHALL get the SQL type that scratchdb shows for the field's
  Arrow type (see the `sql-types` spec), so that `DESCRIBE` and
  `information_schema.columns` show the same type a `CREATE TABLE` with that
  type would;
- timestamps with a time zone SHALL keep their time zone, so the column is
  `TIMESTAMP WITH TIME ZONE` whatever the session's time zone setting is;
- non-nullable fields SHALL become `NOT NULL` columns;
- the table SHALL have no other constraints and no defaults;
- `REPLACE` SHALL drop the old table with its constraints and defaults, and
  create the new one from the Arrow schema.

A field whose Arrow type has no scratchdb SQL type a column can be declared
with (for example structs, maps, unions, durations, half floats and the Null
type) SHALL fail the call before anything is created, with a `type` error
naming the field.

Appending (`APPEND`) SHALL match the stream's fields to the table's columns by
name, in any order:
- a table column that is not in the stream SHALL get its DEFAULT, or NULL when
  it has none;
- a field the table does not have SHALL fail with a `binding` error naming
  it;
- values SHALL be cast to the column types as `INSERT` casts them, and a
  failed cast SHALL be a `type` error.

Constraints and atomicity:
- `NOT NULL`, `PRIMARY KEY` and `UNIQUE` SHALL be enforced as for `INSERT`,
  with the same `constraint` errors.
- Ingest SHALL be all-or-nothing. Rows SHALL become visible only after the
  whole stream is read and checked, all at once. A failed call SHALL leave the
  table as it was; with `REPLACE` the old table and its rows SHALL stay, and
  with `CREATE` no table SHALL exist.
- The rows held while the stream is read SHALL count against `memory_limit`;
  exceeding it SHALL fail the call with a `resources` error.

Other errors:
- a missing table with `FAIL` SHALL be a `binding` error containing `does not
  exist`;
- an existing table with `FAIL` SHALL be a `binding` error containing `already
  exists`;
- a missing schema, a schema of system tables (`information_schema`,
  `pg_catalog`) or an object that is a view SHALL be a `binding` error naming
  it;
- a catalog other than `scratchdb` SHALL be a `binding` error whose message
  contains `scratchdb`;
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
- **WHEN** a client ingests into `people` with mode `create` the batch with fields `id` (`Int32`, not nullable), `name` (`Utf8`), `score` (`Float64`), `born` (`Date32`), `seen` (`Timestamp(Microsecond, None)`), `price` (`Decimal128(5, 2)`), `ok` (`Boolean`), `tags` (`List(Utf8)`) and the rows `(1, 'alice', 1.5, 2024-01-02, 2024-01-02 03:04:05, 1.25, true, ['a'])` and `(2, NULL, NULL, NULL, NULL, NULL, NULL, NULL)`, then executes `DESCRIBE people` and `SELECT id, name, seen FROM people ORDER BY id`
- **THEN** the record count is `2`; `DESCRIBE` shows the types `INTEGER`, `VARCHAR`, `DOUBLE`, `DATE`, `TIMESTAMP`, `DECIMAL(5,2)`, `BOOLEAN`, `VARCHAR[]`, with `id` not nullable and the other columns nullable; and the query returns `(1, 'alice', 2024-01-02 03:04:05)` and `(2, NULL, NULL)`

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
- **WHEN** a client ingests into the schema `sales` and the table `daily` with mode `create` the field `id` (`Int32`) with the row `1`, then into the schema `nope` and the table `daily`
- **THEN** the first call loads 1 row and `SELECT id FROM sales.daily` returns `1`; the second fails with `INVALID_ARGUMENT`, a message starting with `Error [binding]:` and containing `nope`

#### Scenario: Unsupported Arrow type
- **WHEN** a client ingests into `bad` with mode `create` the fields `id` (`Int32`) and `s` (`Struct(a Int32)`)
- **THEN** the call fails with `INVALID_ARGUMENT`, a message starting with `Error [type]:` and containing `s`, and no table `bad` exists

#### Scenario: Ingest into a system schema
- **WHEN** a client ingests into the schema `pg_catalog` and the table `x` with mode `create`
- **THEN** the call fails with `INVALID_ARGUMENT`, a message starting with `Error [binding]:` and containing `pg_catalog`

#### Scenario: Other catalog
- **WHEN** a client ingests into the catalog `other`, the table `x`, with mode `create`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message containing `scratchdb`

#### Scenario: Temporary table
- **WHEN** a client ingests into `tmp` with mode `create` and `temporary` set to true
- **THEN** the call fails with `UNIMPLEMENTED` and a message containing `temporary tables are not supported`, and no table `tmp` exists

#### Scenario: Unspecified table definition options
- **WHEN** a client ingests into `u` with the option for an existing table left `UNSPECIFIED`
- **THEN** the call fails with `INVALID_ARGUMENT`

