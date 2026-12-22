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
- **THEN** the columns are `name`, `value`, `source` and the rows `('allow_plaintext', NULL, 'default')`, `('checkpoint_threshold', '16.0 MiB', 'default')`, `('config_file', NULL, 'default')`, `('data_dir', NULL, 'default')`, `('file_read_directories', '[]', 'default')`, `('file_write_directories', '[]', 'default')`, `('flight_port', NULL, 'default')`, `('listen', NULL, 'default')`, `('max_temp_directory_size', '90% of available disk space', 'default')`, `('memory_limit', '1.0 GiB', 'SET GLOBAL')`, `('temp_directory', '/var/tmp/spill', 'SET GLOBAL')`, `('threads', '4', 'SET')`, `('TimeZone', 'Asia/Tokyo', 'SET')`, `('tls_cert', NULL, 'default')`, `('tls_key', NULL, 'default')`

#### Scenario: Sources and scopes
- **WHEN** `SET GLOBAL checkpoint_threshold = 1024` and `SELECT name, value, scope, source FROM information_schema.settings WHERE name NOT IN ('memory_limit', 'temp_directory', 'threads') ORDER BY lower(name)` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the rows are `('allow_plaintext', NULL, 'bootstrap', 'default')`, `('checkpoint_threshold', '1.0 KiB', 'global', 'SET GLOBAL')`, `('config_file', NULL, 'bootstrap', 'default')`, `('data_dir', NULL, 'bootstrap', 'default')`, `('file_read_directories', '[]', 'global', 'default')`, `('file_write_directories', '[]', 'global', 'default')`, `('flight_port', NULL, 'bootstrap', 'default')`, `('listen', NULL, 'bootstrap', 'default')`, `('max_temp_directory_size', '90% of available disk space', 'global', 'default')`, `('TimeZone', 'UTC', 'session', 'default')`, `('tls_cert', NULL, 'bootstrap', 'default')`, `('tls_key', NULL, 'bootstrap', 'default')`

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

### Requirement: Bootstrap settings
The values `scratchdb serve` starts with SHALL be readable through SQL as
read-only bootstrap settings (scope `bootstrap`, see "Setting scopes"):
- `flight_port`: the port the first Flight SQL listener is bound to;
  when `--listen` gave port `0`, the port the operating system chose;
- `listen`: the listener list in normal form: one entry per listener
  in the order given, `flight=<address>:<port>` with the address in its
  normal form (see the `server` spec, "Listen addresses"; `127.0.0.1`
  when the entry names none) and the port as given or the default (`0`
  stays `0`; `flight_port` holds the bound port), joined by `,`;
- `tls_cert` and `tls_key`: the absolute paths of the certificate and
  private key files the server speaks TLS with (see the `server` spec,
  "TLS"), never their contents;
- `allow_plaintext`: whether plaintext beyond localhost was allowed
  (`--allow-plaintext`, `SCRATCHDB_ALLOW_PLAINTEXT` or the config key
  `allow_plaintext`; see the `server` spec, "TLS beyond localhost"),
  `true` or `false`, also when it changed nothing.

All five SHALL be SQL `NULL` when the process runs no server (shell, `-c`,
stdin); `tls_cert` and `tls_key` also when the server speaks plaintext. The Postgres wire protocol's `pg_port` of the reference does not
exist. For each of them:
- `SHOW <name>` SHALL return one row with the columns `name` and `value`;
- `current_setting(<name>)` SHALL return the value as `BIGINT` for
  `flight_port`, as `BOOLEAN` for `allow_plaintext` and as `VARCHAR` for
  the others (see "Typed setting
  values"), and `SHOW` as text;
- `SHOW ALL` and `information_schema.settings` SHALL contain a row for it;
- `SET <name> = ...`, `SET GLOBAL <name> = ...`, `RESET <name>` and
  `RESET GLOBAL <name>` SHALL fail with category `binding` and a message
  containing the name, `read-only` and its option (`--listen` for
  `flight_port` and `listen`, `--tls-cert` for `tls_cert`, `--tls-key`
  for `tls_key`, `--allow-plaintext` for `allow_plaintext`), and SHALL
  leave the value unchanged.

`listen`, `tls_cert`, `tls_key` and `allow_plaintext` are also config
file keys of
`scratchdb serve` (see the `server` spec, "Listener selection" and
"TLS").

#### Scenario: No listener
- **WHEN** `SHOW flight_port`, `SHOW listen`, `SHOW tls_cert`, `SHOW tls_key`, `SHOW allow_plaintext` and `SELECT current_setting('flight_port') IS NULL AS a, current_setting('allow_plaintext') IS NULL AS b` are executed in a session of a database that runs no server
- **THEN** the results are the single rows `('flight_port', NULL)`, `('listen', NULL)`, `('tls_cert', NULL)`, `('tls_key', NULL)`, `('allow_plaintext', NULL)` and `(true, true)`

#### Scenario: Ports of the running server
- **WHEN** `scratchdb serve --memory --listen flight=0` listens on port `f`, and a Flight SQL client executes `SHOW flight_port` and `SHOW listen`
- **THEN** the results are the single rows `('flight_port', '<f>')` and `('listen', 'flight=127.0.0.1:0')`

#### Scenario: The default port
- **WHEN** `scratchdb serve --memory` listens on port 50051, and a Flight SQL client executes `SELECT current_setting('flight_port') AS p, current_setting('listen') AS l`
- **THEN** the result is the single row `(50051, 'flight=127.0.0.1:50051')`

#### Scenario: Listed in SHOW ALL
- **WHEN** `SELECT name FROM information_schema.settings WHERE name IN ('allow_plaintext', 'flight_port', 'listen', 'tls_cert', 'tls_key') ORDER BY name` is executed
- **THEN** the result is the rows `allow_plaintext`, `flight_port`, `listen`, `tls_cert` and `tls_key`

#### Scenario: Read-only
- **WHEN** `SET flight_port = 6000`, `SET GLOBAL flight_port = 6000`, `RESET listen`, `SET GLOBAL listen = 'flight=0'`, `SET tls_cert = 'c.pem'`, `RESET GLOBAL tls_key` and `SET GLOBAL allow_plaintext = 'true'` are executed
- **THEN** all fail with category `binding` and a message containing the setting's name and `read-only`, the first four also `--listen`, the fifth `--tls-cert`, the sixth `--tls-key` and the seventh `--allow-plaintext`, and `SHOW flight_port` and `SHOW tls_cert` still return `NULL`

#### Scenario: Paths of a TLS server
- **WHEN** `scratchdb serve --memory --listen flight=0 --tls-cert testdata/tls/server-ec.pem --tls-key testdata/tls/server-ec.key` is started in the repository root `<root>`, and a TLS client executes `SELECT current_setting('tls_cert') AS c, current_setting('tls_key') AS k` and `SELECT source FROM information_schema.settings WHERE name = 'tls_cert'`
- **THEN** the results are the single rows `('<root>/testdata/tls/server-ec.pem', '<root>/testdata/tls/server-ec.key')` and `('command line')`

#### Scenario: A plaintext server
- **WHEN** `scratchdb serve --memory --listen flight=0` runs and a client executes `SHOW tls_cert`
- **THEN** the result is the single row `('tls_cert', NULL)`

#### Scenario: Several listeners and plaintext
- **WHEN** `scratchdb serve --memory --listen flight=0.0.0.0:0,flight=[::1]:6000 --allow-plaintext` listens on port `f` for its first listener, and a Flight SQL client executes `SELECT current_setting('listen') AS l, current_setting('flight_port') = <f> AS p, current_setting('allow_plaintext') AS a, typeof(current_setting('allow_plaintext')) AS t` and `SELECT source FROM information_schema.settings WHERE name = 'allow_plaintext'`
- **THEN** the results are the single rows `('flight=0.0.0.0:0,flight=[::1]:6000', true, true, 'BOOLEAN')` and `('command line')`

#### Scenario: Plaintext not allowed
- **WHEN** `scratchdb serve --memory --listen flight=localhost:0` runs and a client executes `SELECT current_setting('allow_plaintext') AS a, current_setting('listen') AS l`
- **THEN** the result is the single row `(false, 'flight=127.0.0.1:0')`

### Requirement: Typed setting values
`current_setting(<name>)` SHALL return the value of the setting `<name>`
the session uses, typed by the setting (decided 2026-12-22):

| Setting | Type | Value |
|---|---|---|
| `checkpoint_threshold`, `memory_limit` | `BIGINT` | the number of bytes |
| `threads` | `BIGINT` | the number of threads |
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
