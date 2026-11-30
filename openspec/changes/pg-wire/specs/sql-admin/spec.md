## ADDED Requirements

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
