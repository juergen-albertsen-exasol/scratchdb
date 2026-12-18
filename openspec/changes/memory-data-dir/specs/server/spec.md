## MODIFIED Requirements

### Requirement: Database of the server
`serve` SHALL open its database as the CLI does (`--data-dir`, the
variable `SCRATCHDB_DATA_DIR`, `--config` or `SCRATCHDB_CONFIG`, and the
key `data_dir` of a named config file; see `cli-shell`), with one
addition: without any data directory it SHALL refuse to start, unless
`--memory` is given or the data directory chosen is `:memory:` (from the
option, the variable or the config file; see `cli-shell`, "Data directory
option"), so a server never loses its data silently. The refusal SHALL be
a usage error (exit code 2) whose message contains `--data-dir` and
`--memory`.

`--memory` SHALL hold the database in memory. With `--data-dir` (any
value, `:memory:` included) it SHALL be a usage error (exit code 2) whose
message contains `--memory` and `--data-dir`. Like an option, it wins
over `SCRATCHDB_DATA_DIR` and over a config file's `data_dir`, which are
then ignored. The data directory `:memory:` SHALL hold the database in
memory as `--memory` does.

When the database cannot be opened (for example, another process holds
the data directory), `serve` SHALL write the error as the CLI does
(`Error [<category>]: ...`), bind no port, and exit with code 1.

#### Scenario: Neither a data directory nor --memory
- **WHEN** `scratchdb serve` is run with `SCRATCHDB_DATA_DIR` unset and no config file
- **THEN** stderr contains `--data-dir` and `--memory`, no `listening on` line, and the exit code is 2

#### Scenario: Data directory from the variable
- **WHEN** `scratchdb serve --listen flight=0` is started with `SCRATCHDB_DATA_DIR` set to `<tmp>/db`, and a client executes `SELECT current_setting('data_dir') LIKE '%/db' AS d`
- **THEN** the client receives the single row `true`

#### Scenario: --memory wins over the variable
- **WHEN** `scratchdb serve --memory --listen flight=0` is started with `SCRATCHDB_DATA_DIR` set to `<tmp>/other`, and a client executes `SELECT current_setting('data_dir') IS NULL AS mem`
- **THEN** the client receives the single row `true`, and `<tmp>/other` does not exist

#### Scenario: --memory with --data-dir
- **WHEN** `scratchdb serve --memory --data-dir <tmp>/db` is run, and then `scratchdb serve --memory --data-dir :memory:`
- **THEN** both write `--memory` and `--data-dir` to stderr and exit with code 2, and `<tmp>/db` does not exist

#### Scenario: Data directory held by another process
- **WHEN** a `scratchdb serve --data-dir <tmp>/db --listen flight=0` is running and a second `scratchdb serve --data-dir <tmp>/db --listen flight=0` is started
- **THEN** the second writes `Error [io]:` to stderr, no `listening on` line, and exits with code 1

#### Scenario: In memory from the config file
- **WHEN** `scratchdb serve --config <tmp>/s.toml` is started, where `<tmp>/s.toml` holds `data_dir = ":memory:"` and `listen = "flight=0"`, and a client executes `SELECT current_setting('data_dir') IS NULL AS mem`
- **THEN** stderr contains `listening on 127.0.0.1:<f> (Arrow Flight SQL)`, the client receives the single row `true`, and `<tmp>` holds only `s.toml`

#### Scenario: In memory from the option and the variable
- **WHEN** `scratchdb serve --data-dir :memory: --listen flight=0` is started, and then `scratchdb serve --listen flight=0` with `SCRATCHDB_DATA_DIR` set to `:memory:`
- **THEN** both start, and a client of each receives `true` for `SELECT current_setting('data_dir') IS NULL AS mem`
