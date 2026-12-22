## ADDED Requirements

### Requirement: Flight SQL limit settings
The database SHALL hold the Flight SQL server's limits as global
settings (see "Setting scopes"; `flight-sql`, "Expiring tickets,
streams and sessions" and "Sign-in limits"), saved in a data directory like other global
settings and accepted as config file keys:

| Setting | Default | Meaning |
|---|---|---|
| `ticket_timeout` | `5min` | how long a ticket waits for its `DoGet` |
| `stream_timeout` | `5min` | how long a response waits for a client that reads nothing |
| `idle_session_timeout` | `1h` | how long a Flight SQL session lives without a call |
| `max_sessions` | `100` | the most Flight SQL sessions at once |

The three timeouts SHALL take, show and refuse values as
`statement_timeout` does (see "Statement timeout setting"), with their
own names in messages; `0` turns one off. `max_sessions` SHALL be an
integer literal or a string literal of an integer from 1 to 1000000; any
other value SHALL fail with category `type` and a message containing
`max_sessions`, leaving the value unchanged. A changed value SHALL apply
from the next check on, to sessions and tickets that exist already. The
settings have no effect without a server.

PostgreSQL's `idle_session_timeout` (off by default) and
`max_connections` (100 by default) correspond to two of them (from
documentation); scratchdb turns its timeouts on by default, since a
server may listen beyond localhost.

#### Scenario: Defaults
- **WHEN** `SHOW ticket_timeout`, `SHOW stream_timeout`, `SHOW idle_session_timeout` and `SHOW max_sessions` are executed in a new database
- **THEN** the results are `('ticket_timeout', '5min')`, `('stream_timeout', '5min')`, `('idle_session_timeout', '1h')` and `('max_sessions', '100')`

#### Scenario: Changed and reset
- **WHEN** `SET GLOBAL ticket_timeout = '30s'`, `SET GLOBAL idle_session_timeout = 0`, `SET GLOBAL max_sessions = 5`, the three `SHOW`s, `RESET GLOBAL max_sessions` and `SHOW max_sessions` are executed
- **THEN** the shows return `('ticket_timeout', '30s')`, `('idle_session_timeout', '0')`, `('max_sessions', '5')` and `('max_sessions', '100')`

#### Scenario: Global only
- **WHEN** `SET stream_timeout = '1min'` is executed
- **THEN** it fails with category `binding` and a message containing `SET GLOBAL`

#### Scenario: Invalid values
- **WHEN** `SET GLOBAL max_sessions = 0`, `SET GLOBAL max_sessions = 'many'`, `SET GLOBAL max_sessions = 2000000` and `SET GLOBAL stream_timeout = '5 parsecs'` are executed, then `SHOW max_sessions` and `SHOW stream_timeout`
- **THEN** the first three fail with category `type` and a message containing `max_sessions`, the fourth with category `type` and a message containing `stream_timeout`, and the shows return `('max_sessions', '100')` and `('stream_timeout', '5min')`

#### Scenario: As numbers
- **WHEN** `SET GLOBAL stream_timeout = '2min'` and `SELECT current_setting('stream_timeout') AS s, current_setting('max_sessions') AS m, typeof(current_setting('ticket_timeout')) AS t` are executed
- **THEN** the row is `(120000, 100, 'BIGINT')`

#### Scenario: From the config file
- **WHEN** a database is opened with a config file holding `max_sessions = 20` and `idle_session_timeout = "10min"`, and `SELECT name, value, source FROM information_schema.settings WHERE name IN ('max_sessions', 'idle_session_timeout') ORDER BY name` is executed
- **THEN** the rows are `('idle_session_timeout', '10min', 'config file')` and `('max_sessions', '20', 'config file')`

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
- **THEN** the columns are `name`, `value`, `source` and the rows `('allow_plaintext', NULL, 'default')`, `('checkpoint_threshold', '16.0 MiB', 'default')`, `('config_file', NULL, 'default')`, `('data_dir', NULL, 'default')`, `('file_read_directories', '[]', 'default')`, `('file_write_directories', '[]', 'default')`, `('flight_port', NULL, 'default')`, `('idle_session_timeout', '1h', 'default')`, `('listen', NULL, 'default')`, `('max_sessions', '100', 'default')`, `('max_temp_directory_size', '90% of available disk space', 'default')`, `('memory_limit', '1.0 GiB', 'SET GLOBAL')`, `('statement_timeout', '0', 'default')`, `('stream_timeout', '5min', 'default')`, `('temp_directory', '/var/tmp/spill', 'SET GLOBAL')`, `('threads', '4', 'SET')`, `('ticket_timeout', '5min', 'default')`, `('TimeZone', 'Asia/Tokyo', 'SET')`, `('tls_cert', NULL, 'default')`, `('tls_key', NULL, 'default')`

#### Scenario: Sources and scopes
- **WHEN** `SET GLOBAL checkpoint_threshold = 1024` and `SELECT name, value, scope, source FROM information_schema.settings WHERE name NOT IN ('memory_limit', 'temp_directory', 'threads') ORDER BY lower(name)` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the rows are `('allow_plaintext', NULL, 'bootstrap', 'default')`, `('checkpoint_threshold', '1.0 KiB', 'global', 'SET GLOBAL')`, `('config_file', NULL, 'bootstrap', 'default')`, `('data_dir', NULL, 'bootstrap', 'default')`, `('file_read_directories', '[]', 'global', 'default')`, `('file_write_directories', '[]', 'global', 'default')`, `('flight_port', NULL, 'bootstrap', 'default')`, `('idle_session_timeout', '1h', 'global', 'default')`, `('listen', NULL, 'bootstrap', 'default')`, `('max_sessions', '100', 'global', 'default')`, `('max_temp_directory_size', '90% of available disk space', 'global', 'default')`, `('statement_timeout', '0', 'session', 'default')`, `('stream_timeout', '5min', 'global', 'default')`, `('ticket_timeout', '5min', 'global', 'default')`, `('TimeZone', 'UTC', 'session', 'default')`, `('tls_cert', NULL, 'bootstrap', 'default')`, `('tls_key', NULL, 'bootstrap', 'default')`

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
| `statement_timeout`, `ticket_timeout`, `stream_timeout`, `idle_session_timeout` | `BIGINT` | the number of milliseconds, `0` when off |
| `max_sessions` | `BIGINT` | the number of sessions |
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
