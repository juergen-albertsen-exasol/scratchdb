## ADDED Requirements

### Requirement: Threads setting
The session setting `threads` (see "Setting scopes") SHALL hold the most
threads one query of the session uses (see the `query-execution` spec,
"Parallel execution"). Its default SHALL be the number of cores the
process may use (1 when that is unknown). A value SHALL be an integer
from 1 to 1024, given as an integer literal or a string literal of one
(spaces around it allowed), and SHALL be shown as the number. Any other
value SHALL fail with category `type` and a message containing
`threads`, leaving the value unchanged. The config file key `threads`
takes the same values (see "Config file").

#### Scenario: Default
- **WHEN** `SELECT CAST(current_setting('threads') AS INTEGER) >= 1` is executed in a new database
- **THEN** the result is `true`

#### Scenario: Set for the session and globally
- **WHEN** session A executes `SET GLOBAL threads = 3` and `SET threads = '2'`, and a second session B of the same database executes `SHOW threads`, then A executes `SHOW threads`, `RESET threads` and `SHOW threads`
- **THEN** B's result is `('threads', '3')`, A's results are `('threads', '2')` and then `('threads', '3')`

#### Scenario: Invalid values
- **WHEN** `SET threads = 0`, `SET threads = 1025`, `SET threads = 'many'`, `SET threads = '2.5'` and `SET threads = -1` are executed, then `SET threads = 4` and `SHOW threads`
- **THEN** each of the first five fails with category `type` and a message containing `threads`, and `SHOW threads` returns `('threads', '4')`

#### Scenario: From the config file
- **WHEN** a database is opened with a config file holding `threads = 2` and `SELECT value, source FROM information_schema.settings WHERE name = 'threads'` is executed
- **THEN** the row is `('2', 'config file')`

## MODIFIED Requirements

### Requirement: Listing settings
`information_schema` SHALL also have the table `settings`, one row per
setting with the `VARCHAR` columns `name` (as the setting writes it),
`value` (as `SHOW` returns it), `scope` (`'session'`, `'global'` or
`'bootstrap'`), `source`, `source_file` and `description`. `source`
SHALL be `'default'`; `'SET'` for a session's own value; `'SET GLOBAL'`
for a database-wide value, also one saved in a data directory; `'config
file'` for a value the config file gave (see "Config file"); or, for a
bootstrap setting given when the process starts, `'command line'` or
`'environment'`. `source_file` SHALL be the absolute path of the config
file when the source is `'config file'`, else NULL. The rows SHALL
reflect the session that reads them.

`SHOW ALL` SHALL return the columns `name`, `value` and `source`, one row
per setting, ordered by name ignoring case.

#### Scenario: SHOW ALL
- **WHEN** `SET GLOBAL memory_limit = '1GiB'`, `SET GLOBAL temp_directory = '/var/tmp/spill'`, `SET TimeZone = 'Asia/Tokyo'`, `SET threads = 4` and `SHOW ALL` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the columns are `name`, `value`, `source` and the rows `('checkpoint_threshold', '16.0 MiB', 'default')`, `('config_file', NULL, 'default')`, `('data_dir', NULL, 'default')`, `('max_temp_directory_size', '90% of available disk space', 'default')`, `('memory_limit', '1.0 GiB', 'SET GLOBAL')`, `('temp_directory', '/var/tmp/spill', 'SET GLOBAL')`, `('threads', '4', 'SET')`, `('TimeZone', 'Asia/Tokyo', 'SET')`

#### Scenario: Sources and scopes
- **WHEN** `SET GLOBAL checkpoint_threshold = 1024` and `SELECT name, value, scope, source FROM information_schema.settings WHERE name NOT IN ('memory_limit', 'temp_directory', 'threads') ORDER BY lower(name)` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the rows are `('checkpoint_threshold', '1.0 KiB', 'global', 'SET GLOBAL')`, `('config_file', NULL, 'bootstrap', 'default')`, `('data_dir', NULL, 'bootstrap', 'default')`, `('max_temp_directory_size', '90% of available disk space', 'global', 'default')`, `('TimeZone', 'UTC', 'session', 'default')`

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
