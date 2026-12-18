# server Specification

## Purpose
`scratchdb serve` runs one database as a server in the foreground: how it
is started and stopped, which database it holds (`--data-dir` or
`--memory`), where it listens (`--listen`, 127.0.0.1 only), how clients
authenticate (the server password), and what it refuses (`LOAD`). The
protocol it speaks is in the `flight-sql` spec; the CLI's client mode
(`scratchdb --connect`) is in the `cli-shell` spec. TLS is step 16.7 in
`ROADMAP.md`.
## Requirements
### Requirement: Serve command
`scratchdb serve` SHALL start a server in the foreground that holds one
database for the lifetime of the process and serves it over Arrow Flight
SQL (see the `flight-sql` spec) until it receives SIGINT (Ctrl-C) or
SIGTERM. The Postgres wire protocol of the reference does not exist (see
`ROADMAP.md`, "Dropped from the reference").

On startup, after the database is open and the listener is bound, it
SHALL write to stderr a line containing `listening on 127.0.0.1:<port>
(Arrow Flight SQL)` with the port actually bound, and the connection hint
of "Server password". Before that line it SHALL accept no connection.

On a signal the server SHALL stop accepting connections, end open
connections (calls in progress fail, later calls of those clients fail
with gRPC status `UNAVAILABLE`), close the database as the CLI does at
its end (a data directory is checkpointed and released), and exit with
code 0.

These SHALL fail with a usage message on stderr and exit code 2, starting
no listener:
- `-c` or `--format` with `serve`;
- `--listen` or `--memory` without `serve`;
- an argument after `serve` that is no option.

Without `serve`, the binary SHALL behave as before (shell, `-c`, stdin),
with its own database and no listener.

#### Scenario: Start and query
- **WHEN** `scratchdb serve --memory` is started and port 50051 is free, and a Flight SQL client authenticates and executes `SELECT 1 AS a`
- **THEN** stderr contains `listening on 127.0.0.1:50051 (Arrow Flight SQL)`, and the client receives the single row `1`

#### Scenario: Stop with a signal
- **WHEN** a running `scratchdb serve --memory --listen flight=0` with one authenticated Flight SQL client receives SIGTERM, and the client then executes `SELECT 1`
- **THEN** the process exits with code 0, and the client's call fails with gRPC status `UNAVAILABLE`

#### Scenario: Stop with Ctrl-C
- **WHEN** a running `scratchdb serve --memory --listen flight=0` receives SIGINT
- **THEN** the process exits with code 0

#### Scenario: The data directory is closed at the end
- **WHEN** `scratchdb serve --data-dir <tmp>/db --listen flight=0` is started, a client executes `CREATE TABLE t AS SELECT 42 AS a`, the server receives SIGTERM, and then `scratchdb --data-dir <tmp>/db -c "SELECT a FROM t" --format csv` is run
- **THEN** the server exits with code 0, and the second command prints `a\n42\n` and exits with code 0

#### Scenario: Command option with serve
- **WHEN** `scratchdb serve --memory -c "SELECT 1"` is run, and then `scratchdb serve --memory --format csv`
- **THEN** both write a usage message to stderr and exit with code 2

#### Scenario: Server options without serve
- **WHEN** `scratchdb --listen flight=6000 -c "SELECT 1"` is run, and then `scratchdb --memory -c "SELECT 1"`
- **THEN** both write a usage message to stderr naming the option and exit with code 2

#### Scenario: Stray argument
- **WHEN** `scratchdb serve --memory now` is run
- **THEN** stderr contains `now` and a usage message, and the exit code is 2

### Requirement: Database of the server
`serve` SHALL open its database as the CLI does (`--data-dir`, the
variable `SCRATCHDB_DATA_DIR`, `--config` or `SCRATCHDB_CONFIG`, and the
key `data_dir` of a named config file; see `cli-shell`), with one
addition: without any data directory it SHALL refuse to start, unless
`--memory` is given, so a server never loses its data silently. The
refusal SHALL be a usage error (exit code 2) whose message contains
`--data-dir` and `--memory`.

`--memory` SHALL hold the database in memory. With `--data-dir` it SHALL
be a usage error (exit code 2) whose message contains `--memory` and
`--data-dir`. Like an option, it wins over `SCRATCHDB_DATA_DIR` and over
a config file's `data_dir`, which are then ignored.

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
- **WHEN** `scratchdb serve --memory --data-dir <tmp>/db` is run
- **THEN** stderr contains `--memory` and `--data-dir`, the exit code is 2, and `<tmp>/db` does not exist

#### Scenario: Data directory held by another process
- **WHEN** a `scratchdb serve --data-dir <tmp>/db --listen flight=0` is running and a second `scratchdb serve --data-dir <tmp>/db --listen flight=0` is started
- **THEN** the second writes `Error [io]:` to stderr, no `listening on` line, and exits with code 1

### Requirement: Listener selection
Without `--listen`, `serve` SHALL listen for Flight SQL on port `50051`.

`serve` SHALL accept the option `--listen <list>` (also
`--listen=<list>`): a comma-separated list of entries of the form
`name[=[host:]port]` or `name=off`, where `name` is `flight`, the only
protocol (the list keeps room for later protocols). In an entry:
- no `=` means the default port;
- `0` picks a free port chosen by the operating system;
- `off` means the protocol does not start.

Without the option, the environment variable `SCRATCHDB_LISTEN` SHALL
give the list, and without both, the key `listen` of the config file (a
string). The option wins over the variable and the variable over the
file; an empty variable counts as unset.

`serve` SHALL exit with code 2 and a usage message on stderr, starting no
listener, when the list has any of these faults:
- an empty list or an empty entry;
- an unknown name (the message SHALL contain the name and `flight`);
- a name given twice (the message SHALL contain the name);
- a port that is not an integer from 0 to 65535 or `off` (the message
  SHALL contain the entry);
- every protocol is `off` (the message SHALL contain `at least one`).

A fault in the config file's `listen` SHALL be reported as other config
file errors are (`<path>:<line>:`, exit code 1).

#### Scenario: A chosen port
- **WHEN** `scratchdb serve --memory --listen flight=0` is started
- **THEN** stderr contains `listening on 127.0.0.1:<f> (Arrow Flight SQL)` for some port `f` other than 0, and a client connects to port `f`

#### Scenario: Default port for an entry without a port
- **WHEN** `scratchdb serve --memory --listen flight` is started and port 50051 is free
- **THEN** stderr contains `listening on 127.0.0.1:50051 (Arrow Flight SQL)`

#### Scenario: From the variable and the config file
- **WHEN** `scratchdb serve --memory --config <tmp>/s.toml` is started, where `<tmp>/s.toml` holds `listen = "flight=0"`, and then `scratchdb serve --memory` with `SCRATCHDB_LISTEN` set to `flight=0`
- **THEN** both write `listening on 127.0.0.1:<f> (Arrow Flight SQL)` for a port `f` other than 0 and 50051

#### Scenario: Every protocol off
- **WHEN** `scratchdb serve --memory --listen flight=off` is run
- **THEN** the exit code is 2 and stderr contains `at least one`

#### Scenario: Unknown protocol name
- **WHEN** `scratchdb serve --memory --listen pg=5433` is run
- **THEN** the exit code is 2 and stderr contains `pg` and `flight`

#### Scenario: Duplicate protocol
- **WHEN** `scratchdb serve --memory --listen flight=0,flight=off` is run
- **THEN** the exit code is 2 and stderr contains `flight`

#### Scenario: Bad port
- **WHEN** `scratchdb serve --memory --listen flight=70000` is run, and then `scratchdb serve --memory --listen flight=abc`
- **THEN** both exit with code 2, and stderr contains `flight=70000` and `flight=abc` respectively

#### Scenario: Empty entry
- **WHEN** `scratchdb serve --memory --listen flight=0,` is run, and then `scratchdb serve --memory --listen ""`
- **THEN** both exit with code 2

### Requirement: Listen on localhost only
The listener SHALL bind `127.0.0.1` only, never other addresses. An entry
of `--listen` MAY name the host `127.0.0.1`. Any other host (including
`localhost`, `0.0.0.0` and IPv6 addresses) SHALL fail with exit code 2
and a message containing `127.0.0.1`. Other hosts are reserved until
users and permissions exist (step 18).

If the port cannot be bound, `serve` SHALL write `Error [io]: ` followed
by a message containing the port number and `--listen` to stderr, close
the database, and exit with code 1, without a `listening on` line.

#### Scenario: Explicit localhost host
- **WHEN** `scratchdb serve --memory --listen flight=127.0.0.1:0` is started
- **THEN** stderr contains `listening on 127.0.0.1:<f> (Arrow Flight SQL)` for some port `f` other than 0

#### Scenario: Other host rejected
- **WHEN** `scratchdb serve --memory --listen flight=0.0.0.0:50051` is run, and then `scratchdb serve --memory --listen flight=localhost:0`
- **THEN** both exit with code 2 and stderr contains `127.0.0.1`

#### Scenario: Port already taken
- **WHEN** another process listens on `127.0.0.1:<p>` and `scratchdb serve --memory --listen flight=<p>` is started
- **THEN** stderr contains `Error [io]:`, the number `<p>` and `--listen`, no `listening on` line, and the exit code is 1

#### Scenario: Not reachable on other addresses
- **WHEN** `scratchdb serve --memory --listen flight=0` listens on port `f`
- **THEN** the listening socket's local address is `127.0.0.1:<f>`, not `0.0.0.0` or `::`

### Requirement: Server password
The server SHALL authenticate the single user `scratchdb` with one server
password. The password SHALL be the value of the environment variable
`SCRATCHDB_PASSWORD` when it is set and not empty. Otherwise `serve` SHALL
generate a random password of 24 characters from `[A-Za-z0-9]` at
startup, from the operating system's secure random source.

On startup `serve` SHALL write to stderr the connection hint
`grpc://127.0.0.1:<port> (user scratchdb, password <password>)`. When the
password comes from the environment, the hint SHALL instead read
`grpc://127.0.0.1:<port> (user scratchdb, password from
SCRATCHDB_PASSWORD)`, and stderr SHALL NOT contain the password. The
password SHALL NOT be readable through any SQL statement, and no setting
SHALL hold it.

#### Scenario: Generated password
- **WHEN** `scratchdb serve --memory --listen flight=0` is started without `SCRATCHDB_PASSWORD`
- **THEN** stderr contains `grpc://127.0.0.1:<f> (user scratchdb, password <pw>)` with `<pw>` of 24 characters from `[A-Za-z0-9]`, and a Flight SQL client authenticates as `scratchdb` with `<pw>`

#### Scenario: A new password per start
- **WHEN** `scratchdb serve --memory --listen flight=0` is started twice without `SCRATCHDB_PASSWORD`
- **THEN** the two printed passwords differ

#### Scenario: Password from the environment
- **WHEN** `scratchdb serve --memory --listen flight=0` is started with `SCRATCHDB_PASSWORD=s3cret-pw`
- **THEN** a Flight SQL client authenticates as `scratchdb` with `s3cret-pw`, stderr contains `grpc://127.0.0.1:<f> (user scratchdb, password from SCRATCHDB_PASSWORD)`, and stderr does not contain `s3cret-pw`

#### Scenario: Empty password variable
- **WHEN** `scratchdb serve --memory --listen flight=0` is started with `SCRATCHDB_PASSWORD` set to the empty string
- **THEN** a password is generated and printed as in "Generated password"

#### Scenario: Password not in settings
- **WHEN** the server was started with `SCRATCHDB_PASSWORD=s3cret-pw` and a client executes `SHOW ALL`
- **THEN** no row's `name` or `value` contains `password` or `s3cret-pw`

### Requirement: Extensions are not loaded by the server
On a database that `serve` holds, `LOAD '<path>'` SHALL fail with
category `binding` and a message containing `LOAD` and `server`, without
opening the file, and the session SHALL stay usable. The CLI keeps `LOAD`
(see the `extensions` spec). Reason: any client with the password could
otherwise load native code into the server process; step 29 brings the
setting `allow_extension_loading`, off for `serve`. PostgreSQL allows
`LOAD` to superusers only, MySQL's `INSTALL PLUGIN` needs privileges and
loads from `plugin_dir` only, ClickHouse loads no native code through
SQL, and DuckDB blocks loading with `enable_external_access = false`
(all from documentation).

#### Scenario: LOAD over Flight SQL
- **WHEN** a Flight SQL client executes `LOAD '<extension dir>/hello.sdbx'` (a valid test extension), then `SELECT 1 AS a`
- **THEN** the first fails with gRPC status `INVALID_ARGUMENT` and a message starting with `Error [binding]:` and containing `LOAD` and `server`, and the second returns the single row `1`

#### Scenario: A missing file is not opened
- **WHEN** a Flight SQL client executes `LOAD '/nonexistent.sdbx'`
- **THEN** the message contains `LOAD` and `server` and not `file not found`

