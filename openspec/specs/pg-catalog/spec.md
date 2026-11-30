# pg-catalog Specification

## Purpose
The Postgres system catalog for Postgres clients: a read-only `pg_catalog`
schema in every session on every interface, whose `pg_namespace`, `pg_class`
and `pg_attribute` describe scratchdb's schemas, tables, views and columns
(stable OIDs, Postgres types that match the Postgres wire protocol) and whose
other tables hold stock Postgres data; the Postgres session and catalog
functions (`current_user`, `current_schema()`, `pg_table_is_visible`,
`format_type`, ...); and the Postgres syntax psql uses in catalog queries
(`OPERATOR(pg_catalog.~)`, `::regclass`, `COLLATE pg_catalog.default`). Scope
is what psql's `\dt` and `\d <table>` need; defaults, indexes and
constraints are not described.
## Requirements
### Requirement: The pg_catalog schema
The `scratchdb` catalog SHALL contain a schema `pg_catalog` in every session
on every interface. It SHALL hold the Postgres system catalog tables psql
reads: `pg_namespace`, `pg_class` and `pg_attribute` describe scratchdb's own
objects (see the following requirements); the other tables (among them
`pg_type`, `pg_am`, `pg_proc`, `pg_collation`, `pg_attrdef`, `pg_index`,
`pg_constraint`, `pg_description`, `pg_policy`, `pg_inherits`,
`pg_statistic_ext`, `pg_publication`, `pg_publication_namespace`,
`pg_publication_rel`, `pg_tables`, `pg_views`, `pg_roles`, `pg_database`)
SHALL hold the rows of a stock Postgres for its built-in objects (types,
access methods, functions, collations, the indexes of its system tables) and
no rows for scratchdb's objects (scratchdb has no indexes, constraints,
defaults, comments, policies, inheritance or publications in `pg_catalog`). `pg_namespace` SHALL list `pg_catalog` (OID `11`), `public` (OID
`2200`), `information_schema` and every schema created with `CREATE SCHEMA`.
The tables of `pg_catalog` SHALL be listed in `information_schema.tables` and
`SHOW TABLES` with `table_schema = 'pg_catalog'`, and SHALL NOT be listed in
`information_schema.columns`.

#### Scenario: Namespaces
- **WHEN** `CREATE SCHEMA sales` and `SELECT nspname FROM pg_catalog.pg_namespace ORDER BY nspname` are executed
- **THEN** the rows are `('information_schema')`, `('pg_catalog')`, `('public')`, `('sales')`

#### Scenario: Fixed namespace OIDs
- **WHEN** `SELECT nspname, oid FROM pg_catalog.pg_namespace WHERE nspname IN ('pg_catalog', 'public') ORDER BY nspname` is executed
- **THEN** the rows are `('pg_catalog', 11)`, `('public', 2200)`

#### Scenario: Built-in types
- **WHEN** `SELECT typname FROM pg_catalog.pg_type WHERE oid IN (23, 1043) ORDER BY oid` is executed
- **THEN** the rows are `('int4')`, `('varchar')`

#### Scenario: No rows for scratchdb objects
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)` and `SELECT count(*) AS n FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid = i.indrelid WHERE c.relname = 't'` are executed
- **THEN** the result is the single row `0`

#### Scenario: Listed in information_schema.tables
- **WHEN** `SELECT table_name FROM information_schema.tables WHERE table_schema = 'pg_catalog' AND table_name IN ('pg_class', 'pg_attribute') ORDER BY table_name` is executed
- **THEN** the rows are `('pg_attribute')`, `('pg_class')`

#### Scenario: Not listed in information_schema.columns
- **WHEN** `SELECT count(*) AS n FROM information_schema.columns WHERE table_schema = 'pg_catalog'` is executed
- **THEN** the result is the single row `0`

### Requirement: pg_catalog is read-only
Statements that would change `pg_catalog` SHALL fail with category `binding`
and a message containing `pg_catalog`: `CREATE TABLE`, `CREATE TABLE AS`,
`CREATE VIEW` and `DROP TABLE` on a name in `pg_catalog`, `INSERT` into a
`pg_catalog` table, `CREATE SCHEMA pg_catalog` and `DROP SCHEMA pg_catalog`
(with or without `CASCADE`). The failed statement SHALL change nothing.

#### Scenario: Create a table in pg_catalog
- **WHEN** `CREATE TABLE pg_catalog.mine (a INTEGER)` is executed
- **THEN** it fails with category `binding` and a message containing `pg_catalog` and `read-only`, and `SELECT count(*) AS n FROM information_schema.tables WHERE table_name = 'mine'` returns `0`

#### Scenario: Insert into a pg_catalog table
- **WHEN** `INSERT INTO pg_catalog.pg_namespace (nspname) VALUES ('x')` is executed
- **THEN** it fails with category `binding` and a message containing `pg_catalog` and `read-only`

#### Scenario: Drop a pg_catalog table
- **WHEN** `DROP TABLE pg_catalog.pg_class` is executed
- **THEN** it fails with category `binding` and a message containing `pg_catalog`, and `SELECT count(*) AS n FROM pg_catalog.pg_class` still succeeds

#### Scenario: Create or drop the schema
- **WHEN** `CREATE SCHEMA pg_catalog` is executed, then `DROP SCHEMA pg_catalog CASCADE`
- **THEN** both fail with category `binding` and a message containing `pg_catalog`

### Requirement: Relations in pg_class
`pg_catalog.pg_class` SHALL have one row per table and view in the schemas
of `pg_namespace` other than `pg_catalog` and `information_schema`, with at
least the Postgres columns `oid`, `relname`, `relnamespace` (the OID of its
schema in `pg_namespace`), `relkind` (`'r'` for tables, `'v'` for views),
`relowner` (`10`), `relnatts` (the number of columns), `relam`,
`relchecks`, `relhasindex`, `relhasrules`, `relhastriggers`,
`relrowsecurity`, `relforcerowsecurity`, `relispartition`,
`reltablespace`, `reloftype`, `relpersistence` (`'p'`), `relreplident` and
`reltoastrelid`, with the values Postgres gives a plain table or view without
indexes, rules, triggers, policies or partitions. Parquet files read by path
are not relations. A dropped table or view SHALL no longer be listed.

#### Scenario: Tables and views
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT a FROM t`, `CREATE SCHEMA s`, `CREATE TABLE s.u (b INTEGER, c VARCHAR)` and `SELECT n.nspname, c.relname, c.relkind, c.relnatts FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace ORDER BY 1, 2` are executed
- **THEN** the rows are `('public', 't', 'r', 1)`, `('public', 'v', 'v', 1)`, `('s', 'u', 'r', 2)`

#### Scenario: Empty database
- **WHEN** `SELECT count(*) AS n FROM pg_catalog.pg_class` is executed in a new database
- **THEN** the result is the single row `0`

#### Scenario: Dropped table
- **WHEN** `CREATE TABLE t (a INTEGER)`, `DROP TABLE t` and `SELECT count(*) AS n FROM pg_catalog.pg_class WHERE relname = 't'` are executed
- **THEN** the result is the single row `0`

### Requirement: Stable OIDs
Every schema, table and view SHALL have an OID that is the same in every
session of the database and in every statement for as long as the object
exists. OIDs of scratchdb objects other than `public` SHALL be at least
`16384` (Postgres's first user OID) and distinct from each other.

#### Scenario: Same OID across sessions
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)` and `SELECT oid FROM pg_catalog.pg_class WHERE relname = 't'`, and session B of the same database executes the same query
- **THEN** both return the same single value, and it is at least `16384`

#### Scenario: Distinct OIDs
- **WHEN** `CREATE TABLE t1 (a INTEGER)`, `CREATE TABLE t2 (a INTEGER)`, `CREATE SCHEMA s` and `SELECT count(DISTINCT oid) AS n FROM (SELECT oid FROM pg_catalog.pg_class UNION ALL SELECT oid FROM pg_catalog.pg_namespace WHERE nspname = 's') AS x` are executed
- **THEN** the result is the single row `3`

### Requirement: Columns in pg_attribute
`pg_catalog.pg_attribute` SHALL have one row per column of every relation in
`pg_class`, with at least the Postgres columns `attrelid` (the relation's
`pg_class.oid`), `attname`, `attnum` (1 for the first column, in declaration
order), `atttypid`, `atttypmod`, `attlen`, `attnotnull` (true for columns
declared `NOT NULL` or `PRIMARY KEY`), `atthasdef` (false), `attidentity`
and `attgenerated` (empty strings), `attisdropped` (false) and
`attcollation` (`0`). `atttypid` SHALL be the OID of the Postgres type the
Postgres wire protocol sends for the column (pg-wire spec "Result types"),
and `atttypmod` SHALL be `((p << 16) | s) + 4` for `DECIMAL(p,s)` and `-1`
otherwise, so that `format_type(atttypid, atttypmod)` gives these names:

| SQL type | `pg_type.typname` | `format_type` |
|---|---|---|
| `BOOLEAN` | `bool` | `boolean` |
| `TINYINT`, `SMALLINT` | `int2` | `smallint` |
| `INTEGER`, `SMALLINT UNSIGNED` | `int4` | `integer` |
| `BIGINT`, `INTEGER UNSIGNED` | `int8` | `bigint` |
| `BIGINT UNSIGNED` | `numeric` | `numeric` |
| `REAL` | `float4` | `real` |
| `DOUBLE` | `float8` | `double precision` |
| `DECIMAL(p,s)` | `numeric` | `numeric(p,s)` |
| `VARCHAR` | `varchar` | `character varying` |
| `BYTEA` | `bytea` | `bytea` |
| `DATE` | `date` | `date` |
| `TIME` | `time` | `time without time zone` |
| `TIMESTAMP` | `timestamp` | `timestamp without time zone` |
| `TIMESTAMP WITH TIME ZONE` | `timestamptz` | `timestamp with time zone` |
| `INTERVAL` | `interval` | `interval` |
| `T[]` | the array type of `T` | `T`'s name followed by `[]` |
| any other type | `text` | `text` |

#### Scenario: Columns of a table
- **WHEN** `CREATE TABLE items (id INTEGER NOT NULL, name VARCHAR, price DECIMAL(10,2))` and `SELECT a.attnum, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.attnotnull FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid WHERE c.relname = 'items' ORDER BY a.attnum` are executed
- **THEN** the rows are `(1, 'id', 'integer', true)`, `(2, 'name', 'character varying', false)`, `(3, 'price', 'numeric(10,2)', false)`

#### Scenario: Type names
- **WHEN** `CREATE TABLE ty (b BOOLEAN, si SMALLINT, bi BIGINT, r REAL, d DOUBLE, by BYTEA, dt DATE, tm TIME, ts TIMESTAMP)` and `SELECT t.typname, pg_catalog.format_type(a.atttypid, a.atttypmod) FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid JOIN pg_catalog.pg_type t ON t.oid = a.atttypid WHERE c.relname = 'ty' ORDER BY a.attnum` are executed
- **THEN** the rows are `('bool', 'boolean')`, `('int2', 'smallint')`, `('int8', 'bigint')`, `('float4', 'real')`, `('float8', 'double precision')`, `('bytea', 'bytea')`, `('date', 'date')`, `('time', 'time without time zone')`, `('timestamp', 'timestamp without time zone')`

#### Scenario: Primary key columns are not null
- **WHEN** `CREATE TABLE k (id INTEGER PRIMARY KEY, v VARCHAR)` and `SELECT a.attname, a.attnotnull FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid WHERE c.relname = 'k' ORDER BY a.attnum` are executed
- **THEN** the rows are `('id', true)`, `('v', false)`

#### Scenario: Columns of a view
- **WHEN** `CREATE TABLE t (a INTEGER NOT NULL)`, `CREATE VIEW v AS SELECT a, a * 2 AS b FROM t` and `SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod) FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid WHERE c.relname = 'v' ORDER BY a.attnum` are executed
- **THEN** the rows are `('a', 'integer')`, `('b', 'bigint')`

#### Scenario: Catalog type matches the wire type
- **WHEN** a client connected over the Postgres wire protocol creates `CREATE TABLE w (i INTEGER, v VARCHAR, d DECIMAL(10,2), ts TIMESTAMP)`, reads the result column types of `SELECT i, v, d, ts FROM w`, and reads `SELECT a.atttypid FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid WHERE c.relname = 'w' ORDER BY a.attnum`
- **THEN** the type OIDs are the same, in order: `23`, `1043`, `1700`, `1114`

### Requirement: Session and catalog functions
The system SHALL provide these Postgres functions in every session, also
callable qualified as `pg_catalog.<name>`:

| Function | Result |
|---|---|
| `current_database()` | `'scratchdb'` |
| `current_schema()` | `'public'` |
| `current_schemas(bool)` | `['pg_catalog', 'public']` for `true`, `['public']` for `false` |
| `current_user`, `session_user` (without parentheses) | `'scratchdb'` |
| `pg_get_userbyid(oid)` | `'scratchdb'` for `10` |
| `pg_table_is_visible(oid)` | `true` for relations in `public`, `false` for relations in other schemas, `NULL` for an OID that is no relation |
| `format_type(type_oid, typmod)` | the Postgres name of the type, as in "Columns in pg_attribute" |
| `has_table_privilege`, `has_schema_privilege`, `has_database_privilege`, `has_any_column_privilege` | `true` (there is one user, who may do everything, until users and permissions exist) |

`pg_get_expr`, `pg_get_constraintdef`, `quote_ident`, `pg_encoding_to_char`,
`pg_relation_is_publishable`, `pg_get_statisticsobjdef_columns`,
`array_upper` and `array_lower` SHALL be accepted with Postgres's arguments.
A `NULL` argument SHALL yield `NULL` for `pg_get_userbyid`,
`pg_table_is_visible` and `format_type`. `version()` remains scratchdb's own.

#### Scenario: Session information
- **WHEN** `SELECT current_database(), current_schema(), current_user, session_user` is executed
- **THEN** the row is `('scratchdb', 'public', 'scratchdb', 'scratchdb')`

#### Scenario: Schemas on the search path
- **WHEN** `SELECT current_schemas(true), current_schemas(false)` is executed
- **THEN** the row is `(['pg_catalog', 'public'], ['public'])`

#### Scenario: Visibility
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE SCHEMA s`, `CREATE TABLE s.u (a INTEGER)` and `SELECT c.relname, pg_catalog.pg_table_is_visible(c.oid), pg_catalog.pg_get_userbyid(c.relowner) FROM pg_catalog.pg_class c ORDER BY 1` are executed
- **THEN** the rows are `('t', true, 'scratchdb')`, `('u', false, 'scratchdb')`

#### Scenario: Unknown OID and NULL arguments
- **WHEN** `SELECT pg_table_is_visible(1), pg_table_is_visible(NULL), format_type(NULL, NULL), pg_get_userbyid(NULL)` is executed
- **THEN** the row is `(NULL, NULL, NULL, NULL)`

#### Scenario: Type names by OID
- **WHEN** `SELECT format_type(23, -1), format_type(1043, -1), format_type(1700, 655366), format_type(1114, -1)` is executed
- **THEN** the row is `('integer', 'character varying', 'numeric(10,2)', 'timestamp without time zone')`

#### Scenario: Privileges
- **WHEN** `CREATE TABLE t (a INTEGER)` and `SELECT has_table_privilege('t', 'SELECT'), has_schema_privilege('public', 'USAGE')` are executed
- **THEN** the row is `(true, true)`

### Requirement: Postgres syntax in catalog statements
The system SHALL accept the Postgres syntax psql uses in statements that
mention `pg_catalog`, a `pg_catalog` table by its unqualified name,
`current_user`, `session_user`, or a cast to `regclass`, `regtype`,
`regnamespace` or `regproc`: `OPERATOR(pg_catalog.<op>)` for an operator,
`COLLATE pg_catalog.default` (which changes nothing), functions and types
qualified with `pg_catalog.`, `= ANY(<array>)`, a text literal compared with
an OID column, and casts of a name to `regclass` (the relation's OID in
`pg_class`, the name resolved in `public` unless qualified),
`regnamespace`, `regtype` and `regproc`. An unqualified name of a
`pg_catalog` table SHALL resolve to that table, as in Postgres, where
`pg_catalog` is searched first. A name cast to `regclass` that names no
relation SHALL yield `NULL` (Postgres fails instead). All other statements
SHALL be parsed and named exactly as before.

#### Scenario: psql's name match
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE TABLE tt (a INTEGER)` and `SELECT c.relname FROM pg_catalog.pg_class c WHERE c.relname OPERATOR(pg_catalog.~) '^(t)$' COLLATE pg_catalog.default AND pg_catalog.pg_table_is_visible(c.oid)` are executed
- **THEN** the result is the single row `('t')`

#### Scenario: Unqualified catalog table and regclass
- **WHEN** `CREATE TABLE t (a INTEGER)` and `SELECT relname FROM pg_class WHERE oid = 't'::regclass` are executed
- **THEN** the result is the single row `('t')`

#### Scenario: Qualified regclass and unknown names
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE s.u (a INTEGER)` and `SELECT 's.u'::regclass = (SELECT oid FROM pg_class WHERE relname = 'u'), 'nope'::regclass IS NULL` are executed
- **THEN** the row is `(true, true)`

#### Scenario: Text literal compared with an OID
- **WHEN** `SELECT nspname FROM pg_catalog.pg_namespace WHERE oid = '2200'` is executed
- **THEN** the result is the single row `('public')`

#### Scenario: Other statements are unchanged
- **WHEN** `CREATE TABLE pg_stats_daily (a INTEGER)`, `INSERT INTO pg_stats_daily VALUES (1)` and `SELECT a + 1 FROM pg_stats_daily` are executed
- **THEN** the select returns the single row `2` in a column named `a + 1`

