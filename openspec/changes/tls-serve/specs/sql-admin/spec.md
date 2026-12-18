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
source of the listener list; without a list, `'default'`; `tls_cert` and
`tls_key` take their own sources). `source_file` SHALL be the absolute path of the config
file when the source is `'config file'`, else NULL. The rows SHALL
reflect the session that reads them.

`SHOW ALL` SHALL return the columns `name`, `value` and `source`, one row
per setting, ordered by name ignoring case.

#### Scenario: SHOW ALL
- **WHEN** `SET GLOBAL memory_limit = '1GiB'`, `SET GLOBAL temp_directory = '/var/tmp/spill'`, `SET TimeZone = 'Asia/Tokyo'`, `SET threads = 4` and `SHOW ALL` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the columns are `name`, `value`, `source` and the rows `('checkpoint_threshold', '16.0 MiB', 'default')`, `('config_file', NULL, 'default')`, `('data_dir', NULL, 'default')`, `('flight_port', NULL, 'default')`, `('listen', NULL, 'default')`, `('max_temp_directory_size', '90% of available disk space', 'default')`, `('memory_limit', '1.0 GiB', 'SET GLOBAL')`, `('temp_directory', '/var/tmp/spill', 'SET GLOBAL')`, `('threads', '4', 'SET')`, `('TimeZone', 'Asia/Tokyo', 'SET')`, `('tls_cert', NULL, 'default')`, `('tls_key', NULL, 'default')`

#### Scenario: Sources and scopes
- **WHEN** `SET GLOBAL checkpoint_threshold = 1024` and `SELECT name, value, scope, source FROM information_schema.settings WHERE name NOT IN ('memory_limit', 'temp_directory', 'threads') ORDER BY lower(name)` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the rows are `('checkpoint_threshold', '1.0 KiB', 'global', 'SET GLOBAL')`, `('config_file', NULL, 'bootstrap', 'default')`, `('data_dir', NULL, 'bootstrap', 'default')`, `('flight_port', NULL, 'bootstrap', 'default')`, `('listen', NULL, 'bootstrap', 'default')`, `('max_temp_directory_size', '90% of available disk space', 'global', 'default')`, `('TimeZone', 'UTC', 'session', 'default')`, `('tls_cert', NULL, 'bootstrap', 'default')`, `('tls_key', NULL, 'bootstrap', 'default')`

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
- `flight_port`: the port the Flight SQL listener is bound to, as text;
  when `--listen` gave port `0`, the port the operating system chose;
- `listen`: the listener list in normal form, one entry per protocol
  that is on, `flight=127.0.0.1:<port>` with the port as given or the
  default (`0` stays `0`; `flight_port` holds the bound port);
- `tls_cert` and `tls_key`: the absolute paths of the certificate and
  private key files the server speaks TLS with (see the `server` spec,
  "TLS"), never their contents.

All four SHALL be SQL `NULL` when the process runs no server (shell, `-c`,
stdin); `tls_cert` and `tls_key` also when the server speaks plaintext. The Postgres wire protocol's `pg_port` of the reference does not
exist. For each of them:
- `SHOW <name>` SHALL return one row with the columns `name` and `value`;
- `current_setting(<name>)` SHALL return the value as `VARCHAR`;
- `SHOW ALL` and `information_schema.settings` SHALL contain a row for it;
- `SET <name> = ...`, `SET GLOBAL <name> = ...`, `RESET <name>` and
  `RESET GLOBAL <name>` SHALL fail with category `binding` and a message
  containing the name, `read-only` and its option (`--listen` for
  `flight_port` and `listen`, `--tls-cert` for `tls_cert`, `--tls-key`
  for `tls_key`), and SHALL leave the value unchanged.

`listen`, `tls_cert` and `tls_key` are also config file keys of
`scratchdb serve` (see the `server` spec, "Listener selection" and
"TLS").

#### Scenario: No listener
- **WHEN** `SHOW flight_port`, `SHOW listen`, `SHOW tls_cert`, `SHOW tls_key` and `SELECT current_setting('flight_port') IS NULL AS a` are executed in a session of a database that runs no server
- **THEN** the results are the single rows `('flight_port', NULL)`, `('listen', NULL)`, `('tls_cert', NULL)`, `('tls_key', NULL)` and `true`

#### Scenario: Ports of the running server
- **WHEN** `scratchdb serve --memory --listen flight=0` listens on port `f`, and a Flight SQL client executes `SHOW flight_port` and `SHOW listen`
- **THEN** the results are the single rows `('flight_port', '<f>')` and `('listen', 'flight=127.0.0.1:0')`

#### Scenario: The default port
- **WHEN** `scratchdb serve --memory` listens on port 50051, and a Flight SQL client executes `SELECT current_setting('flight_port') AS p, current_setting('listen') AS l`
- **THEN** the result is the single row `('50051', 'flight=127.0.0.1:50051')`

#### Scenario: Listed in SHOW ALL
- **WHEN** `SELECT name FROM information_schema.settings WHERE name IN ('flight_port', 'listen', 'tls_cert', 'tls_key') ORDER BY name` is executed
- **THEN** the result is the rows `flight_port`, `listen`, `tls_cert` and `tls_key`

#### Scenario: Read-only
- **WHEN** `SET flight_port = 6000`, `SET GLOBAL flight_port = 6000`, `RESET listen`, `SET GLOBAL listen = 'flight=0'`, `SET tls_cert = 'c.pem'` and `RESET GLOBAL tls_key` are executed
- **THEN** all fail with category `binding` and a message containing the setting's name and `read-only`, the first four also `--listen`, the fifth `--tls-cert` and the sixth `--tls-key`, and `SHOW flight_port` and `SHOW tls_cert` still return `NULL`

#### Scenario: Paths of a TLS server
- **WHEN** `scratchdb serve --memory --listen flight=0 --tls-cert testdata/tls/server-ec.pem --tls-key testdata/tls/server-ec.key` is started in the repository root `<root>`, and a TLS client executes `SELECT current_setting('tls_cert') AS c, current_setting('tls_key') AS k` and `SELECT source FROM information_schema.settings WHERE name = 'tls_cert'`
- **THEN** the results are the single rows `('<root>/testdata/tls/server-ec.pem', '<root>/testdata/tls/server-ec.key')` and `('command line')`

#### Scenario: A plaintext server
- **WHEN** `scratchdb serve --memory --listen flight=0` runs and a client executes `SHOW tls_cert`
- **THEN** the result is the single row `('tls_cert', NULL)`
