## ADDED Requirements

### Requirement: Bootstrap settings
The values `scratchdb serve` starts with SHALL be readable through SQL as
read-only bootstrap settings (scope `bootstrap`, see "Setting scopes"):
- `flight_port`: the port the Flight SQL listener is bound to, as text;
  when `--listen` gave port `0`, the port the operating system chose;
- `listen`: the listener list in normal form, one entry per protocol
  that is on, `flight=127.0.0.1:<port>` with the port as given or the
  default (`0` stays `0`; `flight_port` holds the bound port).

Both SHALL be SQL `NULL` when the process runs no server (shell, `-c`,
stdin). The Postgres wire protocol's `pg_port` of the reference does not
exist. For each of them:
- `SHOW <name>` SHALL return one row with the columns `name` and `value`;
- `current_setting(<name>)` SHALL return the value as `VARCHAR`;
- `SHOW ALL` and `information_schema.settings` SHALL contain a row for it;
- `SET <name> = ...`, `SET GLOBAL <name> = ...`, `RESET <name>` and
  `RESET GLOBAL <name>` SHALL fail with category `binding` and a message
  containing the name, `read-only` and `--listen`, and SHALL leave the
  value unchanged.

`listen` is also the config file key of `scratchdb serve` (see the
`server` spec, "Listener selection").

#### Scenario: No listener
- **WHEN** `SHOW flight_port`, `SHOW listen` and `SELECT current_setting('flight_port') IS NULL AS a` are executed in a session of a database that runs no server
- **THEN** the results are the single rows `('flight_port', NULL)`, `('listen', NULL)` and `true`

#### Scenario: Ports of the running server
- **WHEN** `scratchdb serve --memory --listen flight=0` listens on port `f`, and a Flight SQL client executes `SHOW flight_port` and `SHOW listen`
- **THEN** the results are the single rows `('flight_port', '<f>')` and `('listen', 'flight=127.0.0.1:0')`

#### Scenario: The default port
- **WHEN** `scratchdb serve --memory` listens on port 50051, and a Flight SQL client executes `SELECT current_setting('flight_port') AS p, current_setting('listen') AS l`
- **THEN** the result is the single row `('50051', 'flight=127.0.0.1:50051')`

#### Scenario: Listed in SHOW ALL
- **WHEN** `SELECT name FROM information_schema.settings WHERE name IN ('flight_port', 'listen') ORDER BY name` is executed
- **THEN** the result is the rows `flight_port` and `listen`

#### Scenario: Read-only
- **WHEN** `SET flight_port = 6000`, `SET GLOBAL flight_port = 6000`, `RESET listen` and `SET GLOBAL listen = 'flight=0'` are executed
- **THEN** all fail with category `binding` and a message containing the setting's name, `read-only` and `--listen`, and `SHOW flight_port` still returns `NULL`
