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
