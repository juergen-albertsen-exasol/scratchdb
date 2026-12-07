# sql-admin Specification

## Purpose
Administration through SQL: the settings of a session and of a database,
and the statements that read and change them (`SET`, `SHOW`, `RESET`,
`current_setting`). Today this is the session's time zone (`TimeZone`);
step 12 adds the other settings, `SET GLOBAL`, `SHOW ALL` and the system
tables, from the reference capability `openspec/reference/sql-admin/`.
## Requirements
### Requirement: Session time zone
Every session SHALL have a time zone, the setting `TimeZone`, which decides
how `TIMESTAMP WITH TIME ZONE` values are read, shown, cast and taken apart
(see the `sql-types` spec, "Timestamps with time zone"). It is the first
setting; step 12 brings the others, `SET GLOBAL` and `SHOW ALL` (decided
2026-12-04). The setting's name SHALL match case-insensitively
(`TimeZone`, `timezone`, `TIMEZONE`) and is shown as `TimeZone`.

Statements (decided 2026-12-04; PostgreSQL and DuckDB 2.0.1 spell the
setting `TimeZone`, tested; MySQL has `SET time_zone` and Snowflake `ALTER
SESSION SET TIMEZONE`, from documentation):
- `SET TimeZone = '<zone>'` and `SET TimeZone TO '<zone>'`, and the SQL
  standard's `SET TIME ZONE '<zone>'`, SHALL set the session's zone to a
  zone named as in the `sql-types` spec, "Time zone names"; the value is a
  string literal;
- `SET TimeZone = DEFAULT`, `SET TimeZone TO DEFAULT`, `SET TIME ZONE
  DEFAULT`, `SET TIME ZONE LOCAL` and `RESET TimeZone` SHALL set it back
  to the database's default;
- `SHOW TimeZone` SHALL return one row with the `VARCHAR` columns `name`
  and `value`: `('TimeZone', <zone>)`, the zone as "Time zone names" shows
  it. PostgreSQL and DuckDB 2.0.1 (tested) return one column named
  `TimeZone`; scratchdb returns the `name`/`value` row every setting will
  have (the reference spec's form, so step 12's `SHOW ALL` lists the same
  columns);
- `current_setting('<name>')` SHALL return the setting's value as
  `VARCHAR`, as PostgreSQL and DuckDB (tested); the name SHALL be a
  constant, otherwise the call fails with category `binding` and a
  message containing `current_setting` and `constant`.
`SET` and `RESET` SHALL return a result without columns and rows. A new
value applies from the next statement on; within one statement the zone
does not change.

The database's default zone is given when it is opened. The binary SHALL
open it with the operating system's zone (decided 2026-12-04, as DuckDB
2.0.1, tested; PostgreSQL's `initdb` writes the system's zone into its
configuration, and ClickHouse uses the server's system zone, from
documentation): the environment variable `TZ` if it names a zone (a
leading `:` ignored; an absolute path inside the zoneinfo directory names
the zone of that path), otherwise the zone that `/etc/localtime` links to
(the part of the link's target after its last `zoneinfo/`), otherwise the
name in `/etc/timezone`, otherwise `UTC`. A value that names no zone
SHALL fall back to the next source without an error. The SQL logic test
runner opens its databases with `UTC`. A server (step 16) shows its host's
zone unless a client sets one.

A value that names no zone SHALL fail with category `binding` and a
message containing the value and `time zone`, and leave the setting
unchanged. A value that is not a string literal (`SET TimeZone = 2`)
SHALL fail with category `binding` and a message containing `TimeZone`.
`SET`, `RESET`, `SHOW` or `current_setting` of a name other than
`TimeZone` and `data_dir` (see "Data directory setting") SHALL fail with
category `binding` and a message containing the name. `SET GLOBAL
TimeZone = ...` SHALL fail with category `binding` and a message containing
`TimeZone` and `not a global setting`. Other statements beginning with
`SET`, `SHOW` or `RESET` (`SET GLOBAL memory_limit = ...`, `SHOW ALL`,
`SHOW TABLES`) SHALL fail with category `syntax` and a message containing
`not supported yet`, as statements of later steps do.

#### Scenario: Set and show the time zone
- **WHEN** `SET TimeZone = 'America/New_York'`, then `SHOW TimeZone`, `SELECT current_setting('timezone') AS z, typeof(current_setting('TimeZone')) AS t` and `SELECT TIMESTAMPTZ '2024-07-01 12:00+00'` are executed in one session
- **THEN** `SET` returns no columns and no rows, `SHOW` returns the columns `name` and `value` and the single row `('TimeZone', 'America/New_York')`, the first query `('America/New_York', 'VARCHAR')` and the second `('2024-07-01 08:00:00-04')`

#### Scenario: Other spellings
- **WHEN** `SET TIME ZONE 'Asia/Tokyo'` and `SELECT current_setting('TimeZone')`, then `SET timezone TO '+05:30'` and `SELECT current_setting('TimeZone')`, then `SET TIMEZONE = 'z'` and `SELECT current_setting('TimeZone')` are executed
- **THEN** the three queries return `('Asia/Tokyo')`, `('+05:30')` and `('UTC')`

#### Scenario: Back to the default
- **WHEN** a session of a database opened with the default zone `UTC` executes `SET TimeZone = 'Asia/Tokyo'`, `RESET TimeZone`, `SHOW TimeZone`, `SET TIME ZONE 'Asia/Tokyo'`, `SET TIME ZONE LOCAL`, `SHOW TimeZone`, `SET TimeZone = 'Asia/Tokyo'`, `SET TimeZone TO DEFAULT` and `SHOW TimeZone`
- **THEN** each `SHOW` returns `('TimeZone', 'UTC')`

#### Scenario: Settings are per session
- **WHEN** one session of a database executes `SET TimeZone = 'Asia/Tokyo'` and a second session of the same database executes `SHOW TimeZone`
- **THEN** the second session's value is the database's default

#### Scenario: Default from the operating system
- **WHEN** the binary runs `scratchdb -c "SELECT current_setting('TimeZone')" --format csv` with the environment variable `TZ` set to `Asia/Tokyo`, to `:Asia/Tokyo`, to `/usr/share/zoneinfo/Asia/Tokyo`, and to `Nowhere/City` while `/etc/localtime` does not name a zone
- **THEN** the first three print the value `Asia/Tokyo`, and the last `UTC`

#### Scenario: Setting errors
- **WHEN** `SET TimeZone = 'Mars/Olympus'`, `SET TimeZone = 2`, `SET nope = 1`, `SHOW nope`, `RESET nope`, `SELECT current_setting('nope')`, `SET GLOBAL TimeZone = 'UTC'`, `SELECT current_setting(x) FROM (VALUES ('TimeZone')) AS t(x)` and `SHOW ALL` are executed in a session whose time zone is `UTC`, followed by `SHOW TimeZone`
- **THEN** the first fails with category `binding` and a message containing `Mars/Olympus` and `time zone`; the second with category `binding` and a message containing `TimeZone`; the next four with category `binding` and messages containing `nope`; the seventh with category `binding` and a message containing `TimeZone` and `not a global setting`; the eighth with category `binding` and a message containing `current_setting` and `constant`; the ninth with category `syntax` and a message containing `not supported yet`; and `SHOW TimeZone` returns `('TimeZone', 'UTC')`

### Requirement: Data directory setting
The read-only setting `data_dir` SHALL hold the absolute path of the
database's data directory, or SQL `NULL` for a database in memory (see the
`persistence` spec). It is process bootstrap (the `--data-dir` option),
readable through SQL as the reference `sql-admin` spec makes bootstrap
settings readable. PostgreSQL shows `data_directory` (from documentation)
and MySQL `@@datadir` (from documentation); DuckDB lists database paths in
`duckdb_databases()` (from documentation). The name follows the option, as
the config file key `data_dir` does (`ROADMAP.md`, "Config file for
bootstrap settings"). The name SHALL match case-insensitively.
- `SHOW data_dir` SHALL return one row with the `VARCHAR` columns `name`
  and `value`: `('data_dir', <path>)`;
- `current_setting('data_dir')` SHALL return the path as `VARCHAR`;
- `SET data_dir = ...`, `SET GLOBAL data_dir = ...` and `RESET data_dir`
  SHALL fail with category `binding` and a message containing `data_dir`,
  `read-only` and `--data-dir`, and SHALL leave the value unchanged.

#### Scenario: In memory
- **WHEN** `SHOW data_dir` and `SELECT current_setting('DATA_DIR') IS NULL AS mem, typeof(current_setting('data_dir')) AS t` are executed in a database without a data directory
- **THEN** the results are `('data_dir', NULL)` and `(true, 'VARCHAR')`

#### Scenario: With a data directory
- **WHEN** a database is opened with the relative data directory `<rel>/db` and `SELECT current_setting('data_dir')` is executed
- **THEN** the result is the absolute path of `<rel>/db`: it starts with `/` and ends with `/db`

#### Scenario: Read-only
- **WHEN** `SET data_dir = '/tmp/x'`, `SET GLOBAL data_dir = '/tmp/x'` and `RESET data_dir` are executed in a database without a data directory, followed by `SHOW data_dir`
- **THEN** the three fail with category `binding` and messages containing `data_dir`, `read-only` and `--data-dir`, and `SHOW data_dir` returns `('data_dir', NULL)`

