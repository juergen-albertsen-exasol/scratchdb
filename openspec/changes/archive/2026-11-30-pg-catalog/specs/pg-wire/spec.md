## MODIFIED Requirements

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
