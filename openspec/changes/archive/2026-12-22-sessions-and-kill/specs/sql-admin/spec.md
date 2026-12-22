## ADDED Requirements

### Requirement: Sessions and running statements
`information_schema.sessions` SHALL have one row per open session of the
database, ordered by `session_id`, with the columns:

- `session_id` (`BIGINT`): the session's id;
- `user_name` (`VARCHAR`): the user it signed in as, NULL for the local
  CLI's session (signed in as no one);
- `client_address` (`VARCHAR`): the client's address and port for a
  Flight SQL session (`127.0.0.1:52144`, `[::1]:52144`), NULL for the
  local CLI's;
- `protocol` (`VARCHAR`): `local` for the local CLI's session, `flight`
  for a Flight SQL session;
- `started_at` (`TIMESTAMP WITH TIME ZONE`): when the session began;
- `state` (`VARCHAR`): `active` while one of its statements is listed in
  `queries`, else `idle in transaction` inside `BEGIN`, else `idle`.

`information_schema.queries` SHALL have one row per running statement,
ordered by `query_id`: a statement from the moment its session starts it
(waiting for another session's write included) until it ends, and a
Flight SQL query until its client has read its last result or dropped
it. The statement that reads `queries` is one of them. Columns:

- `query_id` (`BIGINT`): the statement's id;
- `session_id` (`BIGINT`): its session's id;
- `user_name` (`VARCHAR`): its session's user, NULL for the local CLI;
- `started_at` (`TIMESTAMP WITH TIME ZONE`): when its session started it;
- `state` (`VARCHAR`): `waiting for client` for a Flight SQL query whose
  client has not asked for its results yet, or has stopped reading them
  while they wait for room; else `running`;
- `statement` (`VARCHAR`): its text as the session received it (an
  `EXECUTE` shows its own text, a Flight SQL prepared statement the
  prepared text,
  a bulk ingest `bulk ingest into <table>`);
- `rows` (`BIGINT`): rows it has produced so far: sent towards its
  client, or for `INSERT`, `UPDATE`, `DELETE`, `MERGE`, `COPY` and
  `CREATE TABLE ... AS` passed to their writing;
- `memory` (`BIGINT`): bytes the statement holds now, as far as its own
  threads allocated them (0 when it freed more than it allocated, as a
  `DROP TABLE` does).

Ids SHALL be counted up per database from 1, one sequence for sessions
and one for statements, and never reused while the database is open.
For a user who is not an admin, both tables SHALL hold only the rows of
sessions signed in as that user; admins and the local CLI see every row.
Both tables are the same in every catalog's `information_schema`.

PostgreSQL lists sessions and their current statement in
`pg_stat_activity`, every row to everyone but other users' text hidden;
ClickHouse lists running queries in `system.processes`; MySQL in
`SHOW PROCESSLIST` with small connection ids; DuckDB has only
`current_connection_id()` (from documentation, DuckDB tested).

#### Scenario: The local session and its statement
- **WHEN** the local CLI executes `SELECT session_id, user_name, client_address, protocol, state FROM information_schema.sessions` and `SELECT session_id, state, statement, rows FROM information_schema.queries` on a new database
- **THEN** the first result is `(1, NULL, NULL, 'local', 'active')`, and the second `(1, 'running', 'SELECT session_id, state, statement, rows FROM information_schema.queries', 0)`

#### Scenario: Idle sessions
- **WHEN** session B executes `BEGIN`, session C executes `SELECT 1`, and session A then executes `SELECT session_id, state FROM information_schema.sessions ORDER BY session_id`
- **THEN** the rows are `(1, 'active')` for A, `(2, 'idle in transaction')` for B and `(3, 'idle')` for C

#### Scenario: Start times
- **WHEN** `SELECT count(*) FROM information_schema.sessions AS s JOIN information_schema.queries AS q USING (session_id) WHERE q.started_at >= s.started_at AND q.started_at <= now()` is executed
- **THEN** the count is `1`

#### Scenario: Rows and memory of a running statement
- **WHEN** session A runs `SELECT x FROM range(1000000) AS t(x) ORDER BY x DESC` as a streamed query whose client reads nothing, and session B then executes `SELECT state, rows > 0, memory > 1000000 FROM information_schema.queries WHERE statement LIKE '%ORDER BY x DESC'`
- **THEN** the row is `('waiting for client', true, true)`

#### Scenario: What a user sees
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'`, `CREATE USER bob PASSWORD 'b'`, sessions signed in as `alice` and as `bob` each execute `SELECT 1`, and then the session of `alice` executes `SELECT user_name FROM information_schema.sessions` and the local CLI `SELECT count(*) FROM information_schema.sessions`
- **THEN** `alice` sees only `('alice')`, and the local CLI counts 3

### Requirement: Stopping statements and sessions
`KILL QUERY <id>` SHALL stop the running statement with that `query_id`:
it fails with category `cancelled` and a message containing `the
statement was cancelled by KILL` (`query-execution`, "Cancelling
statements"); a Flight SQL query not yet read fails when its client asks
for its results. `KILL SESSION <id>` SHALL end the session with that
`session_id`: its running statements stop as by `KILL QUERY`, its open
transaction is rolled back, it leaves `sessions` at once, and every later
statement of it fails with category `cancelled` and a message containing
`the session was ended by KILL` (for Flight SQL, see the `flight-sql`
spec, "Sessions ended by KILL"). Both SHALL return no rows and return as
soon as the stop is requested, without waiting for the statement to end.

The id SHALL be an integer literal. An id of no running statement (or no
open session), or of one the user may not see (see "Sessions and running
statements"), SHALL fail with category `execution` and a message
containing `no running statement has id <id>` (or `no open session has
id <id>`). `KILL SESSION` of the session's own id SHALL fail with
category `execution` and a message containing `cannot end the session it
runs in`. So admins and the local CLI may stop every statement and
session, other users only their own. `KILL` is a statement's first word
only and runs outside transactions (inside `BEGIN` too, which it leaves
open). `KILL` without `QUERY` or `SESSION`, or without an integer, SHALL
fail with category `syntax`.

MySQL has `KILL [QUERY | CONNECTION] <id>`, PostgreSQL the functions
`pg_cancel_backend(pid)` and `pg_terminate_backend(pid)` (both allow
admins everything and users their own sessions), ClickHouse `KILL QUERY
WHERE <condition>`; DuckDB has none (from documentation).

#### Scenario: Stopping a running statement
- **WHEN** session A runs `SELECT count(*) FROM range(10000000000)`, and session B executes `KILL QUERY` with that statement's `query_id`
- **THEN** `KILL QUERY` returns no rows, A's statement fails with category `cancelled` and a message containing `the statement was cancelled by KILL`, and A's next `SELECT 1` returns 1

#### Scenario: Ending a session
- **WHEN** session B executes `BEGIN` and `CREATE TABLE t (a INTEGER)`, session A executes `KILL SESSION 2` (B's id) and `SELECT count(*) FROM information_schema.sessions WHERE session_id = 2`, then B executes `SELECT 1`, and A `SELECT count(*) FROM information_schema.tables WHERE table_name = 't'`
- **THEN** A counts 0 sessions, B's `SELECT 1` fails with category `cancelled` and a message containing `the session was ended by KILL`, and A counts 0 tables

#### Scenario: Unknown ids
- **WHEN** `KILL QUERY 999` and `KILL SESSION 999` are executed
- **THEN** they fail with category `execution` and messages containing `no running statement has id 999` and `no open session has id 999`

#### Scenario: The own session
- **WHEN** the local CLI executes `KILL SESSION 1`, its own id
- **THEN** it fails with category `execution` and a message containing `cannot end the session it runs in`, and `SELECT 1` then returns 1

#### Scenario: Other users' sessions
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'` and `CREATE USER bob PASSWORD 'b'`, a session signed in as `bob` executes `SELECT 1`, and a session signed in as `alice` executes `KILL SESSION` with bob's id, then the local CLI does the same
- **THEN** alice's `KILL` fails with category `execution` and a message containing `no open session has id`, and the local CLI's succeeds

#### Scenario: Syntax
- **WHEN** `KILL 5`, `KILL QUERY` and `KILL QUERY 'x'` are executed
- **THEN** each fails with category `syntax`

#### Scenario: Inside a transaction
- **WHEN** `BEGIN`, `CREATE TABLE t (a INTEGER)`, `KILL QUERY 999`, `INSERT INTO t VALUES (1)`, `COMMIT` and `SELECT count(*) FROM t` are executed
- **THEN** `KILL QUERY 999` fails with category `execution`, the transaction stays open, and the count is 1

## MODIFIED Requirements

### Requirement: information_schema
Every catalog SHALL have the read-only schema `information_schema` with
these tables, whose columns are `VARCHAR` except `ordinal_position`
(`INTEGER`):

- `catalogs`: `catalog_name`, `data_dir` (the catalog's data directory,
  NULL for one held in memory), one row per catalog, the main catalog
  `scratchdb` first, then the attached ones in the order they were
  attached;
- `schemata`: `catalog_name`, `schema_name`, `schema_owner` (the user
  who created the schema, NULL without one), one row per schema,
  `information_schema` included;
- `tables`: `table_catalog`, `table_schema`, `table_name`, `table_type`
  (`'BASE TABLE'` for a table, `'VIEW'` for a view and for
  `information_schema`'s own tables), `table_owner` (the user who
  created the table or view, NULL without one);
- `columns`: `table_catalog`, `table_schema`, `table_name`,
  `column_name`, `ordinal_position` (from 1), `column_default` (the
  default's SQL text, else NULL), `is_nullable` (`'YES'` or `'NO'`),
  `data_type` (the SQL type name of the `sql-types` capability), one row
  per column of every table and view; a view whose query no longer
  binds has no rows;
- `views`: `table_catalog`, `table_schema`, `table_name`,
  `view_definition` (the view's query text);
- `routines`: `routine_name`, `routine_type` (`'FUNCTION'`),
  `function_type` (`'scalar'`, `'aggregate'`, `'window'` or `'table'`),
  `extension` (the path a loaded extension's function came from, NULL
  for a built-in function), one row per function name and kind,
  aliases included;
- `settings`: one row per setting, as "Listing settings" describes.
- `prepared_statements`: `name`, `statement` (the prepared statement's
  text, without `PREPARE name AS`), one row per prepared statement of the
  statement's session, in the order they were prepared;
- `prepared_statement_parameters`: `statement_name`, `ordinal_position`
  (from 1), `parameter_name` (`$1`, `$2`, ...), `data_type` (the SQL type
  name, as in `columns`), one row per parameter of every prepared
  statement of the statement's session;
- `table_constraints`: `constraint_catalog`, `constraint_schema`,
  `constraint_name`, `table_catalog`, `table_schema`, `table_name`,
  `constraint_type` (`'PRIMARY KEY'` or `'UNIQUE'`), one row per key of
  every table, its primary key first, then its `UNIQUE` keys in the order
  the table declares them;
- `key_column_usage`: `constraint_catalog`, `constraint_schema`,
  `constraint_name`, `table_catalog`, `table_schema`, `table_name`,
  `column_name`, `ordinal_position` (the column's position in the key,
  from 1), one row per column of every key;
- `users`: `user_name`, `is_admin`, one row per user of the database,
  ordered by name (see the `users` spec, "Listing users");
- `roles`, `role_members`, `grants`, `table_privileges`: see the
  `privileges` spec, "Listing grants and roles".
- `sessions`, `queries`: the database's sessions and running statements,
  see "Sessions and running statements".

A key's name is generated, as DuckDB generates it: the table's name and
the key's columns in key order, joined by `_`, then `_pkey` for a primary
key or `_key` for a `UNIQUE` key (`orders_id_pkey`, `k_a_b_pkey`,
`u_x_key`). A key's catalog and schema are its table's. `NOT NULL` is no
row of `table_constraints`.

The prepared statements are the session's own and the users, roles,
memberships, sessions and running statements the database's, whichever catalog's `information_schema` is named. The other listings SHALL cover every catalog, whichever catalog's
`information_schema` is named, and SHALL show the catalog as the
statement sees it: its own transaction's changes included. For a user who is not an admin,
the listings of schemas, tables, views, columns, keys and grants hold only
what the `privileges` spec, "What a user sees", allows. The schema
name is matched case-insensitively. `information_schema.<name>` refers
to the default catalog's schema and `<catalog>.information_schema.<name>`
to that catalog's. An unknown table name in it SHALL fail with category
`binding` and a message containing the name.

The schema SHALL be read-only and its name reserved. `INSERT`, `UPDATE`,
`DELETE`, `MERGE`, `CREATE TABLE`, `CREATE VIEW`, `DROP TABLE` and `DROP
VIEW` on it SHALL fail with category `binding` and a message containing
`information_schema is read-only`. `CREATE SCHEMA information_schema`,
`DROP SCHEMA information_schema` and `ATTACH ... AS information_schema`
SHALL fail with category `binding` and a message containing
`information_schema is reserved`.

#### Scenario: information_schema lists its own tables
- **WHEN** `SELECT table_name FROM information_schema.tables WHERE table_schema = 'information_schema' AND table_name IN ('tables', 'columns') ORDER BY table_name` is executed
- **THEN** the rows are `('columns')`, `('tables')`

#### Scenario: Functions are discoverable
- **WHEN** `SELECT DISTINCT routine_name, function_type FROM information_schema.routines WHERE routine_name IN ('upper', 'sum', 'row_number', 'unnest') ORDER BY routine_name` is executed
- **THEN** the rows are `('row_number', 'window')`, `('sum', 'aggregate')`, `('unnest', 'table')`, `('upper', 'scalar')`

#### Scenario: Schemata and catalogs
- **WHEN** `CREATE SCHEMA sales` and `SELECT catalog_name, schema_name FROM information_schema.schemata ORDER BY schema_name` are executed in a database held in memory, then `SELECT catalog_name, data_dir FROM information_schema.catalogs`
- **THEN** the first result is `('scratchdb', 'information_schema')`, `('scratchdb', 'public')`, `('scratchdb', 'sales')`, and the second `('scratchdb', NULL)`

#### Scenario: Attached catalogs are listed
- **WHEN** a directory is attached with `ATTACH '<dir>' AS att`, `CREATE TABLE att.t (a INTEGER)` is executed, then `SELECT table_catalog, table_name FROM att.information_schema.tables WHERE table_schema = 'public'` and `SELECT catalog_name FROM information_schema.catalogs`
- **THEN** the first result is `('att', 't')`, and the second `('scratchdb')`, `('att')` in that order

#### Scenario: Uncommitted changes of the own transaction
- **WHEN** session A executes `BEGIN` and `CREATE TABLE t (a INTEGER)`, then sessions A and B both execute `SELECT count(*) FROM information_schema.tables WHERE table_name = 't'`
- **THEN** session A counts 1 and session B counts 0

#### Scenario: Views and their definitions
- **WHEN** `CREATE VIEW v AS SELECT 1 AS one` and `SELECT table_name, view_definition FROM information_schema.views` are executed
- **THEN** the result is `('v', 'SELECT 1 AS one')`

#### Scenario: Read-only and reserved
- **WHEN** `INSERT INTO information_schema.tables VALUES ('a', 'b', 'c', 'd')`, `DELETE FROM information_schema.tables`, `CREATE TABLE information_schema.x (a INTEGER)` and `CREATE SCHEMA information_schema` are executed
- **THEN** the first three fail with category `binding` and a message containing `information_schema is read-only`, and the last with category `binding` and a message containing `information_schema is reserved`

#### Scenario: Unknown information_schema table
- **WHEN** `SELECT * FROM information_schema.nope` is executed
- **THEN** it fails with category `binding` and a message containing `nope`

#### Scenario: Queries over information_schema
- **WHEN** `CREATE TABLE a (x INTEGER, y INTEGER)`, `CREATE TABLE b (x INTEGER)` and `SELECT t.table_name, count(*) FROM information_schema.tables AS t JOIN information_schema.columns AS c ON c.table_name = t.table_name AND c.table_schema = t.table_schema WHERE t.table_schema = 'public' GROUP BY t.table_name ORDER BY 1` are executed
- **THEN** the rows are `('a', 2)`, `('b', 1)`

#### Scenario: Prepared statements are listed
- **WHEN** `PREPARE by_id AS SELECT $1 + 1 AS a`, `SELECT name, statement FROM information_schema.prepared_statements` and `SELECT statement_name, ordinal_position, parameter_name, data_type FROM information_schema.prepared_statement_parameters` are executed
- **THEN** the first result is `('by_id', 'SELECT $1 + 1 AS a')` and the second `('by_id', 1, '$1', 'BIGINT')`

#### Scenario: Keys are listed
- **WHEN** `CREATE TABLE k (b INTEGER, a INTEGER, c VARCHAR UNIQUE, PRIMARY KEY (a, b))`, `SELECT constraint_name, table_name, constraint_type FROM information_schema.table_constraints` and `SELECT constraint_name, column_name, ordinal_position FROM information_schema.key_column_usage` are executed
- **THEN** the first result is `('k_a_b_pkey', 'k', 'PRIMARY KEY')`, `('k_c_key', 'k', 'UNIQUE')` and the second `('k_a_b_pkey', 'a', 1)`, `('k_a_b_pkey', 'b', 2)`, `('k_c_key', 'c', 1)`

#### Scenario: A table without keys
- **WHEN** `CREATE TABLE n (x INTEGER NOT NULL)` and `SELECT count(*) FROM information_schema.table_constraints WHERE table_name = 'n'` are executed
- **THEN** the count is `0`

#### Scenario: Users are listed in every catalog
- **WHEN** `CREATE USER alice PASSWORD 'pw'`, `ATTACH '<dir>' AS att`, `SELECT user_name FROM information_schema.users` and `SELECT user_name FROM att.information_schema.users` are executed
- **THEN** both return the single row `('alice')`

#### Scenario: Owners are listed
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `GRANT CREATE ON CATALOG scratchdb TO alice`, and a session signed in as `alice` executes `CREATE SCHEMA s`, `CREATE TABLE s.t (a INTEGER)`, `SELECT schema_owner FROM information_schema.schemata WHERE schema_name = 's'` and `SELECT table_owner FROM information_schema.tables WHERE table_name = 't'`
- **THEN** both queries return `alice`
