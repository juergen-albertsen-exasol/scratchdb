## MODIFIED Requirements

### Requirement: Bootstrap settings
The system SHALL make values set when the process starts (command-line options
of `scratchdb serve`) readable through SQL as read-only settings. Each
bootstrap setting SHALL hold the port its listener is bound to, or SQL `NULL`
when the process runs no listener for that protocol (shell, `-c`, stdin, or
`serve` with that protocol `off` in `--listen`). When `--listen` gave port `0`,
the setting SHALL hold the actual port. The settings are:
- `pg_port`, for the Postgres wire listener;
- `flight_port`, for the Arrow Flight SQL listener.

For each of them:
- `SHOW <name>` SHALL return one row with the columns `name` and `value`;
- `SHOW ALL` SHALL contain a row for it;
- `SET <name> = ...` and `SET GLOBAL <name> = ...` SHALL fail with category
  `binding` and a message containing the name, `read-only` and `--listen`,
  and SHALL leave the value unchanged.

#### Scenario: No listener
- **WHEN** `SHOW pg_port` and then `SHOW flight_port` are executed in a session of a database that runs no listener
- **THEN** the results are the single rows `('pg_port', NULL)` and `('flight_port', NULL)`

#### Scenario: Ports of the running server
- **WHEN** `scratchdb serve --listen pg=0,flight=0` listens on ports `p` and `f`, and a client connected over either protocol executes `SHOW pg_port` and `SHOW flight_port`
- **THEN** the results are the single rows `('pg_port', '<p>')` and `('flight_port', '<f>')`

#### Scenario: Listed in SHOW ALL
- **WHEN** `SHOW ALL` is executed
- **THEN** the result contains a row whose `name` is `pg_port` and a row whose `name` is `flight_port`

#### Scenario: Read-only
- **WHEN** `SET pg_port = 6000`, `SET GLOBAL pg_port = 6000`, `SET flight_port = 6000` and `SET GLOBAL flight_port = 6000` are executed
- **THEN** all fail with category `binding` and a message containing the setting's name, `read-only` and `--listen`, and `SHOW pg_port` and `SHOW flight_port` still return `NULL`
