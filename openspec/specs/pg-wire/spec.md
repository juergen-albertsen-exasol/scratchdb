# pg-wire Specification

## Purpose
The Postgres wire protocol interface of `scratchdb serve` (see the `server`
capability for starting, listeners and the password): psql, Postgres drivers
(psycopg, pgjdbc) and tools connect to it, authenticated with SCRAM-SHA-256 as
the single user `scratchdb`. Each connection is a session of the server's one
shared in-memory database. Statements run through the same session layer as
the CLI, with results as Postgres types, Postgres command tags, and SQLSTATEs
derived from the error category. Like every interface, it only transports SQL:
psql's `\dt` and `\d` work through the `pg_catalog` schema of the `pg-catalog`
capability, which every interface has. Catalog browsing for BI tools, and
users and permissions, come later.

## Requirements
### Requirement: Password authentication
Clients SHALL authenticate with SCRAM-SHA-256 as the user `scratchdb` and the
server password (see the `server` spec "Server password"). A wrong password
SHALL fail the connection with SQLSTATE `28P01` and a message containing
`password authentication failed`. A user name other than `scratchdb` SHALL
fail the connection with SQLSTATE `28000` and a message containing
`scratchdb`. The database name given by the client SHALL be accepted whatever
it is.

#### Scenario: Wrong password
- **WHEN** a client connects as `scratchdb` with password `wrong`
- **THEN** the connection fails with SQLSTATE `28P01` and a message containing `password authentication failed`

#### Scenario: Unknown user
- **WHEN** a client connects as user `postgres` with the correct password
- **THEN** the connection fails with SQLSTATE `28000` and a message containing `scratchdb`

#### Scenario: Any database name
- **WHEN** a client connects as `scratchdb` with the correct password to the database `analytics`
- **THEN** the connection succeeds and `SELECT 1 AS a` returns the single row `1`

#### Scenario: No TLS
- **WHEN** a client connects with `sslmode=require`
- **THEN** the connection fails because the server does not offer TLS; with `sslmode=prefer` the same client connects without TLS

### Requirement: Connection is a session
Each client connection SHALL have its own session of the server's one
database. Tables, views and schemas created on one connection SHALL be visible
on all connections. `SET` SHALL apply to the executing connection only; `SET
GLOBAL` SHALL apply to all connections, including those already open.

#### Scenario: Tables are shared
- **WHEN** connection A executes `CREATE TABLE t (id INTEGER)` and `INSERT INTO t VALUES (1), (2)`, and then connection B executes `SELECT count(*) AS n FROM t`
- **THEN** connection B receives the single row `2`

#### Scenario: Settings are per connection
- **WHEN** connection A executes `SET datafusion.execution.batch_size = 1024` and connection B then executes `SHOW datafusion.execution.batch_size`
- **THEN** connection B receives the default value, not `1024`

#### Scenario: Global settings reach open connections
- **WHEN** connections A and B are open and A executes `SET GLOBAL memory_limit = '2GiB'`, then B executes `SHOW memory_limit`
- **THEN** B receives the single row `('memory_limit', '2.0 GiB')`

### Requirement: Simple query protocol
A simple-query message SHALL run its statements in order, as the session layer
splits them at `;`. Each statement that returns rows SHALL send its column
descriptions and rows; each statement SHALL end with a command tag. On the
first failing statement the server SHALL send the error and run no further
statements of that message; the connection SHALL stay usable. A message with
no statements (empty or only whitespace and comments) SHALL answer with an
empty-query response.

#### Scenario: Several statements
- **WHEN** a client sends the simple query `SELECT 1 AS a; SELECT 'x' AS b`
- **THEN** it receives two results: column `a` with row `1`, then column `b` with row `x`

#### Scenario: Error stops the message
- **WHEN** a client sends the simple query `CREATE TABLE s (id INTEGER); SELECT nope FROM s; INSERT INTO s VALUES (1)`, and then `SELECT count(*) AS n FROM s`
- **THEN** the first message ends with an error with SQLSTATE `42704` whose message contains `nope`, and the second query returns the single row `0`

#### Scenario: Empty query
- **WHEN** a client sends the simple query `  -- nothing`
- **THEN** it receives an empty-query response and no error

#### Scenario: Empty result
- **WHEN** a client sends `SELECT 1 AS a WHERE false`
- **THEN** it receives the column description for `a`, no rows, and the command tag `SELECT 0`

### Requirement: Extended query protocol
The server SHALL support prepared statements through the extended query
protocol: parse, bind, describe, execute and close, for named and unnamed
statements and portals. A statement SHALL contain exactly one SQL statement.
Parameters are written `$1`, `$2`, …; their types SHALL come from the types
the client declares, else from what the query implies, else `text`. Describing
a statement SHALL return its parameter types and its result columns before it
is executed, for every statement kind including `SHOW`, `DESCRIBE`, `SET` and
`COPY`. A bound NULL parameter SHALL behave as SQL `NULL`. Binding a value that
cannot be converted to the parameter's type SHALL fail with SQLSTATE `22P02`.
Parameters in statements other than queries and DML (for example `SET`) SHALL
fail with SQLSTATE `42601`.

#### Scenario: Query with a parameter
- **WHEN** a client creates `CREATE TABLE p (id INTEGER, name VARCHAR)` with rows `(1, 'alice')`, `(2, 'bob')`, prepares `SELECT name FROM p WHERE id = $1` and executes it with the parameter `2`
- **THEN** the result is the single row `bob`

#### Scenario: Parameter types are reported
- **WHEN** a client prepares `SELECT name FROM p WHERE id = $1` and describes it
- **THEN** the parameter type is `int4` and the result has one column `name` of type `varchar`

#### Scenario: Prepared statement reused
- **WHEN** a client prepares `SELECT name FROM p WHERE id = $1` once and executes it with `1` and then with `2`
- **THEN** the results are `alice` and then `bob`

#### Scenario: NULL parameter
- **WHEN** a client executes `SELECT name FROM p WHERE id = $1` with a NULL parameter
- **THEN** the result has no rows

#### Scenario: Insert with parameters
- **WHEN** a client executes `INSERT INTO p VALUES ($1, $2)` with `3` and `'carol'`, then `SELECT name FROM p WHERE id = 3`
- **THEN** the insert's command tag is `INSERT 0 1` and the query returns the single row `carol`

#### Scenario: Unconvertible parameter
- **WHEN** a client executes `SELECT name FROM p WHERE id = $1` with the text parameter `abc`
- **THEN** the statement fails with SQLSTATE `22P02`

#### Scenario: Describe a SHOW statement
- **WHEN** a client prepares and describes `SHOW memory_limit`
- **THEN** the result columns are `name` and `value`, both of type `text`, and executing it returns one row whose `name` is `memory_limit`

#### Scenario: Several statements in one prepare
- **WHEN** a client prepares `SELECT 1; SELECT 2`
- **THEN** the prepare fails with SQLSTATE `42601`

### Requirement: Result types
Result columns SHALL be described with Postgres types and their values encoded
in the format the client requests (text or binary). SQL types (as named by the
`sql-types` capability) SHALL map as: `BOOLEAN` → `bool`; `TINYINT`,
`SMALLINT`, `TINYINT UNSIGNED` → `int2`; `INTEGER`, `SMALLINT UNSIGNED` →
`int4`; `BIGINT`, `INTEGER UNSIGNED` → `int8`; `BIGINT UNSIGNED` and
`DECIMAL(p,s)` → `numeric`; `REAL` → `float4`; `DOUBLE` → `float8`; `VARCHAR`
→ `varchar`; `BYTEA` → `bytea`; `DATE` → `date`; `TIME` → `time`; `TIMESTAMP`
→ `timestamp`; `TIMESTAMP WITH TIME ZONE` → `timestamptz`; `INTERVAL` →
`interval`; `<t>[]` → the Postgres array of `<t>`'s type when `<t>` is one of
the types above and not itself an array. Every other type SHALL be sent as
`text` with the same text that the CLI's table output shows (CSV cannot
represent nested values). NULL SHALL be sent
as SQL NULL for every type. Text-format values SHALL use Postgres' text
formats (e.g. `t`/`f`, `{1,2}`, `2024-01-02 03:04:05`).

#### Scenario: Scalar types in text format
- **WHEN** a client sends the simple query `SELECT 1 AS i, CAST(2 AS BIGINT) AS b, 1.5 AS f, CAST(1.25 AS DECIMAL(5,2)) AS d, 'x' AS s, true AS t, DATE '2024-01-02' AS dt, TIMESTAMP '2024-01-02 03:04:05' AS ts`
- **THEN** the column types are `int8` (integer literals are `BIGINT`), `int8`, `float8`, `numeric`, `varchar`, `bool`, `date`, `timestamp` and the text values are `1`, `2`, `1.5`, `1.25`, `x`, `t`, `2024-01-02`, `2024-01-02 03:04:05`

#### Scenario: Binary format round trip
- **WHEN** a client that requests binary results executes the same query through the extended protocol
- **THEN** it decodes the values `1`, `2`, `1.5`, `1.25`, `x`, `true`, 2024-01-02, 2024-01-02T03:04:05

#### Scenario: NULLs
- **WHEN** a client executes `SELECT CAST(NULL AS INTEGER) AS i, CAST(NULL AS VARCHAR) AS s`
- **THEN** the column types are `int4` and `varchar` and both values are SQL NULL

#### Scenario: Arrays
- **WHEN** a client executes `SELECT make_array(1, 2, NULL) AS a`
- **THEN** the column type is `int8[]` (integer literals are `BIGINT`) and the text value is `{1,2,NULL}`

#### Scenario: Unmapped type falls back to text
- **WHEN** a client executes `SELECT named_struct('x', 1) AS s`
- **THEN** the column type is `text` and the value is `{x: 1}`, as in the table output of `scratchdb -c` for the same query

### Requirement: Command tags
Each completed statement SHALL end with a Postgres command tag: `SELECT <n>`
for statements that return rows (including `SHOW`, `DESCRIBE`, `VALUES`,
`EXPLAIN`), with `<n>` the number of rows; `INSERT 0 <n>` for `INSERT`, with
`<n>` the inserted rows and no result rows; `COPY <n>` for `COPY ... TO`, with
no result rows; and the statement's leading keywords for other statements
(`CREATE TABLE`, `CREATE VIEW`, `CREATE SCHEMA`, `DROP TABLE`, `DROP VIEW`,
`DROP SCHEMA`, `SET`, `BEGIN`, `COMMIT`, `ROLLBACK`). `CREATE TABLE ... AS`
SHALL report `SELECT <n>`, as in Postgres.

#### Scenario: Tags for common statements
- **WHEN** a client executes, one by one, `CREATE TABLE c (id INTEGER)`, `INSERT INTO c VALUES (1), (2)`, `SELECT * FROM c`, `CREATE TABLE c2 AS SELECT * FROM c`, `SET datafusion.execution.batch_size = 1024`, `DROP TABLE c2`
- **THEN** the command tags are `CREATE TABLE`, `INSERT 0 2`, `SELECT 2`, `SELECT 2`, `SET`, `DROP TABLE`, and the `INSERT` returns no rows

### Requirement: Errors with SQLSTATE
A failed statement SHALL send a Postgres error with severity `ERROR`, the
session layer's message, and a SQLSTATE determined by its category: `syntax`
→ `42601`, `binding` → `42704`, `type` → `22P02`, `execution` → `22000`, `io`
→ `58030`, `constraint` → `23000`, `resources` → `53200`, `internal` →
`XX000`. Errors SHALL NOT close the connection.

#### Scenario: Error categories as SQLSTATE
- **WHEN** a client executes, one by one, `SELEC 1`, `SELECT foo`, `SELECT CAST('abc' AS INTEGER)`, `SELECT x / 0 FROM (VALUES (1)) AS t(x)`, `SELECT * FROM 'testdata/does_not_exist.parquet'`
- **THEN** the SQLSTATEs are `42601`, `42704`, `22P02`, `22000`, `58030`, the second message contains `foo`, and after the last error `SELECT 1` still succeeds on the same connection

#### Scenario: Constraint and resources errors
- **WHEN** a client executes `CREATE TABLE nn (id INTEGER NOT NULL)` and `INSERT INTO nn VALUES (NULL)`, then `SET GLOBAL memory_limit = '8MiB'` and `SELECT array_length(array_agg(value)) FROM generate_series(1, 5000000)`
- **THEN** the insert fails with SQLSTATE `23000` and a message containing `id`, and the query fails with SQLSTATE `53200` and a message containing `memory limit`

### Requirement: Server parameters
After authentication the server SHALL report the parameters `server_version`
(starting with `16.0 (scratchdb ` and the package version), `server_encoding`
and `client_encoding` (`UTF8`), `DateStyle` (`ISO, MDY`),
`integer_datetimes` (`on`), `standard_conforming_strings` (`on`) and
`TimeZone` (`UTC`). The startup parameters `application_name` and
`extra_float_digits` SHALL initialize the connection's session settings of
the same names (see the `sql-admin` spec "Postgres client settings"); an
invalid `extra_float_digits` SHALL fail the connection with SQLSTATE `22P02`.
A `client_encoding` other than `UTF8` (case-insensitive, also `UTF-8`) SHALL
fail the connection with SQLSTATE `22023` and a message containing `UTF8`.
Other startup parameters SHALL be ignored. The transaction status reported after each statement SHALL
always be idle.

#### Scenario: Reported parameters
- **WHEN** a client connects
- **THEN** it receives `server_version` starting with `16.0 (scratchdb `, `server_encoding` `UTF8`, `client_encoding` `UTF8`, `DateStyle` `ISO, MDY`, `integer_datetimes` `on`, `standard_conforming_strings` `on` and `TimeZone` `UTC`

#### Scenario: Unsupported client encoding
- **WHEN** a client connects with the startup parameter `client_encoding=LATIN1`
- **THEN** the connection fails with SQLSTATE `22023` and a message containing `UTF8`

#### Scenario: Application name from startup
- **WHEN** a client connects with the startup parameter `application_name=report` and executes `SHOW application_name`
- **THEN** the result is the single row `('application_name', 'report')`

#### Scenario: Other startup parameters are ignored
- **WHEN** a client connects with the startup parameter `search_path=analytics`
- **THEN** the connection succeeds and `SELECT 1 AS a` returns the single row `1`

### Requirement: Client compatibility
The following clients SHALL work against `scratchdb serve`, tested by `just
compat`: `psql` executes queries and prints their results, lists tables with
`\dt` and describes a table with `\d <table>` (through the `pg-catalog`
capability); psycopg 3 and the
pgjdbc JDBC driver connect with user and password, run queries, run
parameterized queries, read `INTEGER`, `BIGINT`, `DOUBLE`, `DECIMAL`,
`VARCHAR`, `BOOLEAN`, `DATE`, `TIMESTAMP` and NULL values with their native
types, and see errors with the SQLSTATEs above, with the drivers' default
connection settings (pgjdbc sends `SET extra_float_digits` and `SET
application_name` after connecting). psycopg's default
(non-autocommit) mode and pgjdbc's `setAutoCommit(false)` with `commit()`
SHALL work.

#### Scenario: psql runs a query
- **WHEN** `psql "postgresql://scratchdb:<pw>@127.0.0.1:<p>/scratchdb" -c "SELECT 1 + 2 AS three"` is run against a running server
- **THEN** psql exits with code 0 and its output contains `three` and `3`

#### Scenario: psql lists tables
- **WHEN** `CREATE TABLE t (id INTEGER NOT NULL, name VARCHAR)`, `CREATE VIEW v AS SELECT id FROM t`, `CREATE SCHEMA s` and `CREATE TABLE s.u (a INTEGER)` have been executed and `psql ... -c "\dt"` is run
- **THEN** psql exits with code 0 and its output contains a row `public | t | table | scratchdb`, and contains neither `v` as a row nor `s.u` (views are listed by `\dv`, and `s` is not on the search path)

#### Scenario: psql lists tables of an empty database
- **WHEN** `psql ... -c "\dt"` is run against a new server
- **THEN** psql exits with code 0 and its output contains `Did not find any` (psql 18 continues `tables.`, older versions `relations.`)

#### Scenario: psql describes a table
- **WHEN** the table `t` above exists and `psql ... -c "\d t"` is run
- **THEN** psql exits with code 0 and its output contains `Table "public.t"`, a row for `id` with type `integer` and `not null`, and a row for `name` with type `character varying`

#### Scenario: psql describes an unknown table
- **WHEN** `psql ... -c "\d nope"` is run
- **THEN** psql's output contains `Did not find any relation named "nope"`

#### Scenario: psycopg
- **WHEN** a Python script connects with psycopg 3 (default mode), creates `CREATE TABLE p (id INTEGER, name VARCHAR)`, inserts `(1, 'alice')` with `%s` parameters, calls `commit()`, and fetches `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', CAST(NULL AS INTEGER) FROM p WHERE id = %s` with `1`
- **THEN** it receives `(1, 'alice', 1.5, Decimal('1.25'), True, date(2024, 1, 2), datetime(2024, 1, 2, 3, 4, 5), None)`, and executing `SELECT foo` raises an error whose `sqlstate` is `42704`

#### Scenario: JDBC
- **WHEN** a Java program connects with pgjdbc, calls `setAutoCommit(false)`, creates and fills the same table through a `PreparedStatement`, calls `commit()`, and reads the same query with `getInt`, `getString`, `getDouble`, `getBigDecimal`, `getBoolean`, `getDate`, `getTimestamp` and `getObject`
- **THEN** it reads `1`, `alice`, `1.5`, `1.25`, `true`, `2024-01-02`, `2024-01-02 03:04:05.0` and `null`, and executing `SELECT foo` throws a `SQLException` whose `getSQLState()` is `42704`

