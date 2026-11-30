# sql-admin Specification

## Purpose
Inspecting and configuring scratchdb through SQL, so that no capability needs a
non-SQL interface: session settings (`SET`, `SHOW`), process-wide settings
(`SET GLOBAL`), read-only bootstrap settings (`pg_port`), the Postgres
client settings drivers set (`application_name`, `extra_float_digits`),
catalog introspection
(`information_schema`, `SHOW TABLES`), `DESCRIBE` on Parquet sources, and
`version()`.
## Requirements
### Requirement: Session settings through SQL
The system SHALL expose its settings through SQL: `SET <name> = <value>` changes
a setting for the current session only, `SHOW <name>` returns one row with
columns `name` and `value`, and `SHOW ALL` lists every setting. Setting an
unknown name SHALL fail with category `binding` and a message containing the name.

#### Scenario: Set and show a setting
- **WHEN** `SET datafusion.execution.batch_size = 1024` and then `SHOW datafusion.execution.batch_size` are executed in one session
- **THEN** the result is the single row `('datafusion.execution.batch_size', '1024')`

#### Scenario: Settings are per session
- **WHEN** one session executes `SET datafusion.execution.batch_size = 1024` and a second, new session executes `SHOW datafusion.execution.batch_size`
- **THEN** the second session's value is the default, not `1024`

#### Scenario: List all settings
- **WHEN** `SHOW ALL` is executed
- **THEN** the result has columns `name` and `value` and contains a row whose `name` is `datafusion.execution.batch_size`

#### Scenario: Unknown setting
- **WHEN** `SET nope.missing = 1` is executed
- **THEN** an error with category `binding` is returned and its message contains `nope.missing`

### Requirement: Catalog introspection through SQL
The system SHALL provide the standard `information_schema` views `tables`,
`columns` and `routines`, and `SHOW TABLES` returning columns `table_catalog`,
`table_schema`, `table_name`, `table_type`.

#### Scenario: information_schema lists its own views
- **WHEN** `SELECT table_name FROM information_schema.tables WHERE table_schema = 'information_schema' AND table_name IN ('tables', 'columns') ORDER BY table_name` is executed
- **THEN** the result rows are `('columns')`, `('tables')`

#### Scenario: SHOW TABLES columns
- **WHEN** `SHOW TABLES` is executed
- **THEN** the result has columns `table_catalog`, `table_schema`, `table_name`, `table_type`

#### Scenario: Functions are discoverable
- **WHEN** `SELECT DISTINCT routine_name FROM information_schema.routines WHERE routine_name = 'upper'` is executed
- **THEN** the result is the single row `('upper')`

### Requirement: Describe a Parquet source
`DESCRIBE` SHALL accept a quoted Parquet path or a `read_parquet(...)` call and
return one row per column in file order, with columns `column_name`,
`data_type` and `is_nullable` (`'YES'` or `'NO'`). `data_type` SHALL use the
SQL type names defined by the `sql-types` capability.

#### Scenario: Describe a file
- **WHEN** `DESCRIBE 'testdata/people.parquet'` is executed (fixture as defined in the parquet-reader spec)
- **THEN** the rows are `('id', 'INTEGER', 'NO')`, `('name', 'VARCHAR', 'YES')`, `('age', 'INTEGER', 'YES')` in that order

#### Scenario: Describe a glob
- **WHEN** `DESCRIBE read_parquet('testdata/sales/*.parquet')` is executed
- **THEN** the `column_name`/`data_type` pairs are `('region', 'VARCHAR')`, `('amount', 'INTEGER')` in that order

#### Scenario: Describe a missing file
- **WHEN** `DESCRIBE 'testdata/does_not_exist.parquet'` is executed
- **THEN** an error with category `io` is returned and its message contains `does_not_exist.parquet`

### Requirement: Version through SQL
`SELECT version()` SHALL return a single string starting with `scratchdb `
followed by the package version, and naming the DataFusion version.

#### Scenario: Version function
- **WHEN** `SELECT version() AS v` is executed
- **THEN** `v` starts with `scratchdb ` followed by the same version that `scratchdb --version` prints, and contains `DataFusion`

### Requirement: Describe a table by name
The system SHALL support `DESCRIBE <name>`, where `<name>` is an optionally
qualified table or view name, returning the same columns as describing a Parquet source, using SQL type
names. An unknown name SHALL fail with category `binding` and a message
containing the name.

#### Scenario: Describe an information_schema view
- **WHEN** `DESCRIBE information_schema.tables` is executed
- **THEN** the result contains the row with `column_name = 'table_name'` and `data_type = 'VARCHAR'`

#### Scenario: Describe an unknown table
- **WHEN** `DESCRIBE no_such_table` is executed
- **THEN** an error with category `binding` is returned and its message contains `no_such_table`

### Requirement: Global settings
`SET GLOBAL <name> = <value>` SHALL change a setting that applies to the whole
process, for all sessions including those already open. Only global settings
SHALL be accepted; today the only global setting is `memory_limit` (see the
`memory-management` spec). `SET GLOBAL` on a session setting SHALL fail with
category `binding` and a message containing the name and `not a global
setting`. `SET GLOBAL` on an unknown name SHALL fail with category `binding`
and a message containing the name. `SET <name> = <value>` without `GLOBAL` on a
global setting SHALL fail with category `binding` and a message containing `SET
GLOBAL`. A failed `SET GLOBAL` SHALL leave the setting unchanged. `SHOW <name>`
and `SHOW ALL` SHALL show global settings like session settings.

#### Scenario: Session setting with SET GLOBAL
- **WHEN** `SET GLOBAL datafusion.execution.batch_size = 1024` is executed
- **THEN** it fails with category `binding` and a message containing `datafusion.execution.batch_size` and `not a global setting`, and `SHOW datafusion.execution.batch_size` returns the default value

#### Scenario: Unknown global setting
- **WHEN** `SET GLOBAL nope.missing = 1` is executed
- **THEN** it fails with category `binding` and a message containing `nope.missing`

#### Scenario: Global setting without GLOBAL
- **WHEN** `SET memory_limit = '1GiB'` is executed
- **THEN** it fails with category `binding` and a message containing `SET GLOBAL`, and `SHOW memory_limit` returns the previous value

#### Scenario: Global setting is shared
- **WHEN** session A executes `SET GLOBAL memory_limit = '2GiB'`, then a new session B of the same database executes `SHOW memory_limit`
- **THEN** session B's result is the single row `('memory_limit', '2.0 GiB')`

#### Scenario: Global settings are per database
- **WHEN** a session of one database executes `SET GLOBAL memory_limit = '2GiB'` and a session of a second, separately created database executes `SELECT memory_limit FROM scratchdb_memory()`
- **THEN** the second value is the default, not `2147483648`

### Requirement: Bootstrap settings
The system SHALL make values set when the process starts (command-line options
of `scratchdb serve`) readable through SQL as read-only settings. The bootstrap setting
`pg_port` SHALL hold the port the Postgres wire listener is bound to (the
actual port when `--pg-port 0` was given), and SQL `NULL` when the process
runs no listener (shell, `-c`, stdin). `SHOW pg_port` SHALL return one row with
columns `name` and `value`, and `SHOW ALL` SHALL contain a row for `pg_port`.
`SET pg_port = ...` and `SET GLOBAL pg_port = ...` SHALL fail with category
`binding` and a message containing `pg_port`, `read-only` and `--pg-port`, and
leave the value unchanged.

#### Scenario: No listener
- **WHEN** `SHOW pg_port` is executed in a session of a database that runs no listener
- **THEN** the result is the single row `('pg_port', NULL)`

#### Scenario: Port of the running server
- **WHEN** `scratchdb serve --pg-port 0` listens on port `p` and a client connected over the wire executes `SHOW pg_port`
- **THEN** the result is the single row `('pg_port', '<p>')`

#### Scenario: Listed in SHOW ALL
- **WHEN** `SHOW ALL` is executed
- **THEN** the result contains a row whose `name` is `pg_port`

#### Scenario: Read-only
- **WHEN** `SET pg_port = 6000` is executed, then `SET GLOBAL pg_port = 6000`
- **THEN** both fail with category `binding` and a message containing `pg_port`, `read-only` and `--pg-port`, and `SHOW pg_port` still returns `NULL`

### Requirement: Postgres client settings
The system SHALL provide the session settings `application_name` and
`extra_float_digits`, which Postgres drivers set when they connect. They SHALL
behave like other session settings (`SET` and `SHOW` per session, listed by
`SHOW ALL`, `SET GLOBAL` fails as for any session setting).
`application_name` SHALL hold any text, default the empty string; it names
the client and does not change query behavior. `extra_float_digits` SHALL hold
an integer from -15 to 3, default `1`; scratchdb always returns the shortest
text that reads back as the same floating-point value (as Postgres 12 and
later do for values above 0), so the setting does not change results. A value
outside -15..3 or not an integer SHALL fail with category `type` and a message
containing `extra_float_digits`, and leave the setting unchanged.

#### Scenario: Set and show the application name
- **WHEN** `SET application_name = 'report'` and then `SHOW application_name` are executed
- **THEN** the result is the single row `('application_name', 'report')`

#### Scenario: Defaults
- **WHEN** `SHOW application_name` and `SHOW extra_float_digits` are executed in a new session
- **THEN** the results are `('application_name', '')` and `('extra_float_digits', '1')`

#### Scenario: Set extra_float_digits
- **WHEN** `SET extra_float_digits = 3` and then `SHOW extra_float_digits` are executed
- **THEN** the result is the single row `('extra_float_digits', '3')`

#### Scenario: Invalid extra_float_digits
- **WHEN** `SET extra_float_digits = 4` is executed, then `SET extra_float_digits = 'abc'`
- **THEN** both fail with category `type` and a message containing `extra_float_digits`, and `SHOW extra_float_digits` returns `1`

#### Scenario: Per session
- **WHEN** one session executes `SET application_name = 'a'` and a second session of the same database executes `SHOW application_name`
- **THEN** the second session's value is the empty string

#### Scenario: Listed in SHOW ALL
- **WHEN** `SHOW ALL` is executed
- **THEN** the result contains rows whose `name` is `application_name` and `extra_float_digits`

#### Scenario: Not global
- **WHEN** `SET GLOBAL application_name = 'x'` is executed
- **THEN** it fails with category `binding` and a message containing `application_name` and `not a global setting`

