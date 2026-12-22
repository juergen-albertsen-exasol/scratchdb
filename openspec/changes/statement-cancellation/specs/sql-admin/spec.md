## ADDED Requirements

### Requirement: Statement timeout setting
The session setting `statement_timeout` (see "Setting scopes") SHALL
hold the longest time a statement may run before it is cancelled (see
the `query-execution` spec, "Cancelling statements"); `0`, the default,
means no limit. A value SHALL be an integer literal, a number of
milliseconds, or a string literal of a number (fractions allowed) with
an optional unit, case-insensitive, an optional space between: `ms`,
`s`, `min`, `h` or `d`; without a unit, milliseconds. A value SHALL be
rounded to whole milliseconds and SHALL be at most 2147483647
milliseconds (about 24.8 days, as in PostgreSQL). The value SHALL be
shown as `0` when off, else in the largest of the units `d`, `h`, `min`,
`s`, `ms` that divides it without remainder, the number directly before
the unit (`30s`, `1500ms`, `5min`). A negative value, an unknown unit,
text that is no number or a value beyond the maximum SHALL fail with
category `type` and a message containing `statement_timeout`, leaving
the value unchanged. The config file key `statement_timeout` takes the
same values (see "Config file").

A statement's time SHALL count from the moment its session starts it,
time spent waiting for other sessions' statements (the database lock)
included. It covers statements that run in a transaction (queries,
`SHOW` lists, `DESCRIBE`, DML, `COPY`, DDL); `SET`, `RESET`, `SHOW`,
`LOAD`, `CHECKPOINT`, `ATTACH`, `DETACH`, transaction statements and the
statements of users, roles and grants are never cancelled by it. A
statement that sets `statement_timeout` is not limited by the value it
sets; the next statement is.

PostgreSQL's `statement_timeout` takes the same units and shows its value
the same way (`30s`, `5min`); MySQL's `max_execution_time` is in
milliseconds and limits `SELECT` only; ClickHouse's `max_execution_time`
is in seconds (all from documentation). DuckDB has no such setting
(tested, 2.0.1).

#### Scenario: Values and how they are shown
- **WHEN** `SET statement_timeout = X` and `SHOW statement_timeout` are executed for X = `'30s'`, `1500`, `'1.5s'`, `'5 MIN'`, `'90s'`, `60000`, `'2h'`, `'1d'`, `'250'`, `0`
- **THEN** the values are `30s`, `1500ms`, `1500ms`, `5min`, `90s`, `1min`, `2h`, `1d`, `250ms` and `0`

#### Scenario: Invalid values
- **WHEN** `SET statement_timeout = -1`, `SET statement_timeout = 'lots'`, `SET statement_timeout = '5 parsecs'`, `SET statement_timeout = '25d'` and `SET statement_timeout = '-5s'` are executed, then `SHOW statement_timeout`
- **THEN** each fails with category `type` and a message containing `statement_timeout`, and `SHOW` returns `('statement_timeout', '0')`

#### Scenario: Session and global values
- **WHEN** session A executes `SET GLOBAL statement_timeout = '1min'` and `SET statement_timeout = '10s'`, a second session B of the same database executes `SHOW statement_timeout`, then A executes `SHOW statement_timeout`, `RESET statement_timeout` and `SHOW statement_timeout`
- **THEN** B's result is `('statement_timeout', '1min')`, A's results are `('statement_timeout', '10s')` and then `('statement_timeout', '1min')`

#### Scenario: Milliseconds in current_setting
- **WHEN** `SET statement_timeout = '30s'` and `SELECT current_setting('statement_timeout') AS t, typeof(current_setting('statement_timeout')) AS k` are executed
- **THEN** the row is `(30000, 'BIGINT')`

#### Scenario: From the config file
- **WHEN** a database is opened with a config file holding `statement_timeout = "2min"` and `SELECT value, scope, source FROM information_schema.settings WHERE name = 'statement_timeout'` is executed
- **THEN** the row is `('2min', 'session', 'config file')`

#### Scenario: A fast statement is not affected
- **WHEN** `SET statement_timeout = '10s'` and `SELECT 42 AS a` are executed
- **THEN** the result is the single row `42`

#### Scenario: Setting statements are not cancelled
- **WHEN** `SET statement_timeout = '1ms'`, `SHOW statement_timeout` and `RESET statement_timeout` are executed
- **THEN** each succeeds and `SHOW` returns `('statement_timeout', '1ms')`

## MODIFIED Requirements

### Requirement: Listing settings
`information_schema` SHALL also have the table `settings`, one row per
setting with the `VARCHAR` columns `name` (as the setting writes it),
`value` (as `SHOW` returns it), `scope` (`'session'`, `'global'` or
`'bootstrap'`), `source`, `source_file` and `description`. `source`
SHALL be `'default'`; `'SET'` for a session's own value; `'SET GLOBAL'`
for a database-wide value, also one saved in a data directory; `'config
file'` for a value the config file gave (see "Config file"); or, for a
bootstrap setting given when the process starts, `'command line'`,
`'environment'` or `'config file'` (`flight_port` and `listen` take the
source of the listener list; without a list, `'default'`; `tls_cert`,
`tls_key` and `allow_plaintext` take their own sources). `source_file` SHALL be the absolute path of the config
file when the source is `'config file'`, else NULL. The rows SHALL
reflect the session that reads them.

`SHOW ALL` SHALL return the columns `name`, `value` and `source`, one row
per setting, ordered by name ignoring case.

#### Scenario: SHOW ALL
- **WHEN** `SET GLOBAL memory_limit = '1GiB'`, `SET GLOBAL temp_directory = '/var/tmp/spill'`, `SET TimeZone = 'Asia/Tokyo'`, `SET threads = 4` and `SHOW ALL` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the columns are `name`, `value`, `source` and the rows `('allow_plaintext', NULL, 'default')`, `('checkpoint_threshold', '16.0 MiB', 'default')`, `('config_file', NULL, 'default')`, `('data_dir', NULL, 'default')`, `('file_read_directories', '[]', 'default')`, `('file_write_directories', '[]', 'default')`, `('flight_port', NULL, 'default')`, `('listen', NULL, 'default')`, `('max_temp_directory_size', '90% of available disk space', 'default')`, `('memory_limit', '1.0 GiB', 'SET GLOBAL')`, `('statement_timeout', '0', 'default')`, `('temp_directory', '/var/tmp/spill', 'SET GLOBAL')`, `('threads', '4', 'SET')`, `('TimeZone', 'Asia/Tokyo', 'SET')`, `('tls_cert', NULL, 'default')`, `('tls_key', NULL, 'default')`

#### Scenario: Sources and scopes
- **WHEN** `SET GLOBAL checkpoint_threshold = 1024` and `SELECT name, value, scope, source FROM information_schema.settings WHERE name NOT IN ('memory_limit', 'temp_directory', 'threads') ORDER BY lower(name)` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the rows are `('allow_plaintext', NULL, 'bootstrap', 'default')`, `('checkpoint_threshold', '1.0 KiB', 'global', 'SET GLOBAL')`, `('config_file', NULL, 'bootstrap', 'default')`, `('data_dir', NULL, 'bootstrap', 'default')`, `('file_read_directories', '[]', 'global', 'default')`, `('file_write_directories', '[]', 'global', 'default')`, `('flight_port', NULL, 'bootstrap', 'default')`, `('listen', NULL, 'bootstrap', 'default')`, `('max_temp_directory_size', '90% of available disk space', 'global', 'default')`, `('statement_timeout', '0', 'session', 'default')`, `('TimeZone', 'UTC', 'session', 'default')`, `('tls_cert', NULL, 'bootstrap', 'default')`, `('tls_key', NULL, 'bootstrap', 'default')`

#### Scenario: The memory limit's row
- **WHEN** `SELECT scope, source FROM information_schema.settings WHERE name = 'memory_limit'` is executed in a new database held in memory
- **THEN** the row is `('global', 'default')`

#### Scenario: The temporary directory's row
- **WHEN** `SELECT scope, source FROM information_schema.settings WHERE name = 'temp_directory'` is executed in a new database held in memory
- **THEN** the row is `('global', 'default')`

#### Scenario: The threads row
- **WHEN** `SELECT scope, source FROM information_schema.settings WHERE name = 'threads'` is executed in a new database held in memory
- **THEN** the row is `('session', 'default')`

#### Scenario: Described
- **WHEN** `SELECT count(*) FROM information_schema.settings WHERE description IS NULL OR description = ''` is executed
- **THEN** the count is 0

### Requirement: Typed setting values
`current_setting(<name>)` SHALL return the value of the setting `<name>`
the session uses, typed by the setting (decided 2026-12-22):

| Setting | Type | Value |
|---|---|---|
| `checkpoint_threshold`, `memory_limit` | `BIGINT` | the number of bytes |
| `threads` | `BIGINT` | the number of threads |
| `statement_timeout` | `BIGINT` | the number of milliseconds, `0` when off |
| `flight_port` | `BIGINT` | the bound port, NULL without a server |
| `allow_plaintext` | `BOOLEAN` | whether plaintext beyond localhost was allowed, NULL without a server |
| `file_read_directories`, `file_write_directories` | `VARCHAR[]` | the paths in order, `[]` when there are none |
| `max_temp_directory_size` | `VARCHAR` | the text `SHOW` gives (`'90% of available disk space'`, `'2.0 GiB'`) |
| `TimeZone`, `data_dir`, `config_file`, `temp_directory`, `listen`, `tls_cert`, `tls_key` | `VARCHAR` | the text `SHOW` gives |

A setting without a value SHALL give SQL `NULL` of its type. `SHOW
<name>`, `SHOW ALL` and `information_schema.settings` SHALL keep giving
every value as text. The type SHALL be known when the statement is bound,
so `typeof(current_setting(<name>))` is the type in the table even when
the value is `NULL`, and the value is a constant of the statement as
before.

DuckDB 2.0.1 (tested) returns each setting in its input type (`threads`
`BIGINT`, `allowed_directories` `VARCHAR[]`, booleans `BOOLEAN`) but
sizes as text (`memory_limit` → `'38.3 GiB'`); PostgreSQL returns text
for every setting (from documentation). scratchdb returns sizes as
numbers of bytes, so they compare and compute without parsing; `SHOW`
keeps the readable form.

#### Scenario: Sizes as bytes
- **WHEN** `SET GLOBAL checkpoint_threshold = '64MiB'`, then `SELECT current_setting('checkpoint_threshold') AS c, typeof(current_setting('checkpoint_threshold')) AS t` and `SHOW checkpoint_threshold` are executed
- **THEN** the results are `(67108864, 'BIGINT')` and `('checkpoint_threshold', '64.0 MiB')`

#### Scenario: Memory limit as bytes
- **WHEN** `SET GLOBAL memory_limit = '1gb'` and `SELECT current_setting('memory_limit') AS m, current_setting('memory_limit') = (SELECT memory_limit FROM scratchdb_memory()) AS same` are executed
- **THEN** the row is `(1000000000, true)`

#### Scenario: Threads as a number
- **WHEN** `SET threads = 3` and `SELECT current_setting('threads') * 2 AS d, typeof(current_setting('threads')) AS t` are executed
- **THEN** the row is `(6, 'BIGINT')`

#### Scenario: A list without a cast
- **WHEN** `SET GLOBAL file_read_directories = ['/data', '/exports']`, then `SELECT typeof(current_setting('file_read_directories')) AS t, list_contains(current_setting('file_read_directories'), '/data') AS has, len(current_setting('file_read_directories')) AS n` are executed
- **THEN** the row is `('VARCHAR[]', true, 2)`

#### Scenario: An empty list is no NULL
- **WHEN** `SELECT current_setting('file_write_directories') IS NULL AS n, len(current_setting('file_write_directories')) AS l` is executed in a new database
- **THEN** the row is `(false, 0)`

#### Scenario: Text settings
- **WHEN** `SET TimeZone = 'Asia/Tokyo'` and `SELECT typeof(current_setting('TimeZone')) AS z, typeof(current_setting('max_temp_directory_size')) AS m, current_setting('max_temp_directory_size') AS v, typeof(current_setting('temp_directory')) AS d` are executed in a new database
- **THEN** the row is `('VARCHAR', 'VARCHAR', '90% of available disk space', 'VARCHAR')`

#### Scenario: NULL of the setting's type
- **WHEN** `SELECT current_setting('flight_port') IS NULL AS p, typeof(current_setting('flight_port')) AS t, typeof(current_setting('data_dir')) AS d` is executed in a database held in memory that runs no server
- **THEN** the row is `(true, 'BIGINT', 'VARCHAR')`

#### Scenario: Old casts keep working
- **WHEN** `SELECT CAST(current_setting('threads') AS INTEGER) >= 1 AS a, current_setting('file_read_directories')::VARCHAR[] = [] AS b` is executed in a new database
- **THEN** the row is `(true, true)`

#### Scenario: A size compared with text
- **WHEN** `SELECT current_setting('checkpoint_threshold') = '16.0 MiB'` is executed
- **THEN** it fails with category `type`, as any `BIGINT` compared with text that is no number does

#### Scenario: SHOW and information_schema stay text
- **WHEN** `SET GLOBAL memory_limit = '2GiB'`, `SHOW memory_limit` and `SELECT value, typeof(value) AS t FROM information_schema.settings WHERE name = 'threads'` are executed
- **THEN** the results are `('memory_limit', '2.0 GiB')` and a row whose `t` is `'VARCHAR'`

#### Scenario: A boolean setting
- **WHEN** `SELECT typeof(current_setting('allow_plaintext')) AS t, current_setting('allow_plaintext') IS NULL AS n` is executed in a database that runs no server
- **THEN** the row is `('BOOLEAN', true)`

