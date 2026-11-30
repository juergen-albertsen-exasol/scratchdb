# server Specification

## Purpose
`scratchdb serve`: one long-running process that holds one in-memory database
and serves it over network protocols: the Postgres wire protocol (`pg-wire`)
and Arrow Flight SQL (`flight-sql`). This capability covers what all protocols
share:
- starting and stopping the server;
- choosing listeners with `--listen`, where every protocol starts on its
  default port unless an entry moves it or turns it `off`;
- listening on 127.0.0.1 only;
- the single user `scratchdb` and its server password.

The ports are readable through SQL (`sql-admin` "Bootstrap settings"); the
password is not. Other addresses, users and permissions come with step 4.

## Requirements
### Requirement: Serve command
`scratchdb serve` SHALL start a server in the foreground that holds one
database for the lifetime of the process and serves it over network protocols
until it receives SIGINT (Ctrl-C) or SIGTERM. The protocols are `pg` (the
Postgres wire protocol, see the `pg-wire` spec) and `flight` (Arrow Flight SQL,
see the `flight-sql` spec). All protocols SHALL serve the same database.

On a signal the server SHALL stop accepting connections on every listener,
close open connections and streams, and exit with code 0.

On startup it SHALL write one line to stderr per started protocol:
- for `pg`, a line containing `listening on 127.0.0.1:<port> (Postgres wire
  protocol)`;
- for `flight`, a line containing `listening on 127.0.0.1:<port> (Arrow Flight
  SQL)`.

Each line SHALL give the port actually bound.

The following SHALL fail with a usage message on stderr and exit code 2:
- `--listen` without `serve`;
- `-c` or `--format` with `serve`.

Without `serve`, the binary SHALL behave as before (shell, `-c`, stdin), with
its own database and no listener.

#### Scenario: Start with the default listeners
- **WHEN** `scratchdb serve` is started and ports 5433 and 50051 are free
- **THEN** stderr contains `listening on 127.0.0.1:5433 (Postgres wire protocol)` and `listening on 127.0.0.1:50051 (Arrow Flight SQL)`, a Postgres client on port 5433 executes `SELECT 1 AS a` and receives the single row `1`, and a Flight SQL client on port 50051 executes the same query with the same result

#### Scenario: Both protocols serve one database
- **WHEN** `scratchdb serve --listen pg=0,flight=0` is started, a Postgres client executes `CREATE TABLE shared (id INTEGER)` and `INSERT INTO shared VALUES (1), (2)`, and then a Flight SQL client executes `SELECT count(*) AS n FROM shared`
- **THEN** the Flight SQL client receives the single row `2`

#### Scenario: Stop with a signal
- **WHEN** a running `scratchdb serve --listen pg=0,flight=0` with one open Postgres connection and one authenticated Flight SQL client receives SIGTERM
- **THEN** the process exits with code 0, the Postgres connection is closed, and the next call of the Flight SQL client fails with gRPC status `UNAVAILABLE`

#### Scenario: Listen option without serve
- **WHEN** `scratchdb --listen pg=6000 -c "SELECT 1"` is run
- **THEN** a usage message is written to stderr and the exit code is 2

#### Scenario: Command option with serve
- **WHEN** `scratchdb serve -c "SELECT 1"` is run
- **THEN** a usage message is written to stderr and the exit code is 2

### Requirement: Listener selection
Without `--listen`, `serve` SHALL start every protocol on its default port:
- `pg`, with default port `5433`;
- `flight`, with default port `50051`.

`serve` SHALL accept the option `--listen <list>`, a comma-separated list of
entries of the form `name[=[host:]port]` or `name=off`, where `name` is one of
the protocols above. Each entry SHALL change only the protocol it names;
protocols not listed SHALL start on their default ports. In an entry:
- no `=` means the protocol's default port;
- `0` picks a free port chosen by the operating system;
- `off` means the protocol does not start.

`serve` SHALL exit with code 2 and a usage message on stderr, starting no
listener, when `--listen` has any of these faults:
- an empty list or an empty entry;
- an unknown name (the message SHALL contain `pg` and `flight`);
- a name given twice (the message SHALL contain the name);
- a port that is not an integer from 0 to 65535 or `off` (the message SHALL
  contain the entry);
- every protocol is `off` (the message SHALL contain `at least one`).

The option `--pg-port` SHALL NOT exist. `scratchdb serve --pg-port <p>` SHALL
fail with exit code 2 and a message containing `--listen pg=<p>`.

#### Scenario: Turn one protocol off
- **WHEN** `scratchdb serve --listen pg=off` is started and port 50051 is free
- **THEN** stderr contains `listening on 127.0.0.1:50051 (Arrow Flight SQL)` and no `Postgres wire protocol` line, and `SHOW pg_port` over Flight SQL returns the single row `('pg_port', NULL)`

#### Scenario: Only Postgres wire on a chosen port
- **WHEN** `scratchdb serve --listen pg=0,flight=off` is started
- **THEN** stderr contains `listening on 127.0.0.1:<p> (Postgres wire protocol)` for some port `p` other than 0, no `Arrow Flight SQL` line, and `SHOW flight_port` over the Postgres wire returns the single row `('flight_port', NULL)`

#### Scenario: Unlisted protocols keep their defaults
- **WHEN** `scratchdb serve --listen flight=0` is started and port 5433 is free
- **THEN** stderr contains `listening on 127.0.0.1:<f> (Arrow Flight SQL)` for some port `f` other than 0 and `listening on 127.0.0.1:5433 (Postgres wire protocol)`

#### Scenario: Default port for an entry without a port
- **WHEN** `scratchdb serve --listen pg=off,flight` is started and port 50051 is free
- **THEN** stderr contains `listening on 127.0.0.1:50051 (Arrow Flight SQL)` and no `Postgres wire protocol` line

#### Scenario: Every protocol off
- **WHEN** `scratchdb serve --listen pg=off,flight=off` is run
- **THEN** the exit code is 2 and stderr contains `at least one`

#### Scenario: Unknown protocol name
- **WHEN** `scratchdb serve --listen http=8080` is run
- **THEN** the exit code is 2 and stderr contains `http`, `pg` and `flight`

#### Scenario: Duplicate protocol
- **WHEN** `scratchdb serve --listen pg=0,pg=off` is run
- **THEN** the exit code is 2 and stderr contains `pg`

#### Scenario: Bad port
- **WHEN** `scratchdb serve --listen pg=70000` is run, and then `scratchdb serve --listen flight=abc`
- **THEN** both exit with code 2, and stderr contains `pg=70000` and `flight=abc` respectively

#### Scenario: Empty entry
- **WHEN** `scratchdb serve --listen pg=0,` is run, and then `scratchdb serve --listen ""`
- **THEN** both exit with code 2

#### Scenario: Removed pg-port option
- **WHEN** `scratchdb serve --pg-port 6000` is run
- **THEN** the exit code is 2 and stderr contains `--listen pg=6000`

### Requirement: Listen on localhost only
Every listener SHALL bind `127.0.0.1` only, never other addresses. An entry of
`--listen` MAY name the host `127.0.0.1`. Any other host (including
`localhost`, `0.0.0.0` and IPv6 addresses) SHALL fail with exit code 2 and a
message containing `127.0.0.1`. Other hosts are reserved until users and
permissions exist.

If a port cannot be bound, `serve` SHALL:
- write `Error [io]: ` followed by a message containing the port number and
  `--listen` to stderr;
- exit with code 1 before any listener accepts a connection.

#### Scenario: Explicit localhost host
- **WHEN** `scratchdb serve --listen pg=off,flight=127.0.0.1:0` is started
- **THEN** stderr contains `listening on 127.0.0.1:<f> (Arrow Flight SQL)` for some port `f` other than 0

#### Scenario: Other host rejected
- **WHEN** `scratchdb serve --listen pg=0.0.0.0:5433` is run, and then `scratchdb serve --listen flight=localhost:0`
- **THEN** both exit with code 2 and stderr contains `127.0.0.1`

#### Scenario: Port already taken
- **WHEN** another process listens on `127.0.0.1:<p>` and `scratchdb serve --listen pg=0,flight=<p>` is started
- **THEN** stderr contains `Error [io]:`, the number `<p>` and `--listen`, stderr contains no `listening on` line, and the exit code is 1

#### Scenario: Same port for both protocols
- **WHEN** port `p` is free and `scratchdb serve --listen pg=<p>,flight=<p>` is started
- **THEN** stderr contains `Error [io]:`, the number `<p>` and `--listen`, and the exit code is 1

#### Scenario: Not reachable on other addresses
- **WHEN** `scratchdb serve --listen pg=0,flight=0` listens on ports `p` and `f`
- **THEN** the listening sockets' local addresses are `127.0.0.1:<p>` and `127.0.0.1:<f>`, not `0.0.0.0` or `::`

### Requirement: Server password
All protocols SHALL authenticate the single user `scratchdb` with one server
password. The password SHALL be the value of the environment variable
`SCRATCHDB_PASSWORD` when it is set and not empty. Otherwise `serve` SHALL
generate a random password of 24 characters from `[A-Za-z0-9]` at startup.

On startup `serve` SHALL write to stderr, per started protocol, a ready-to-use
connection hint:
- for `pg`, `psql "postgresql://scratchdb:<password>@127.0.0.1:<port>/scratchdb"`;
- for `flight`, `grpc://127.0.0.1:<port> (user scratchdb, password <password>)`.

When the password comes from the environment, the hints SHALL instead read
`psql "postgresql://scratchdb@127.0.0.1:<port>/scratchdb"` and
`grpc://127.0.0.1:<port> (user scratchdb, password from SCRATCHDB_PASSWORD)`,
and stderr SHALL NOT contain the password. The password SHALL NOT be readable
through any SQL statement on any protocol.

#### Scenario: Generated password
- **WHEN** `scratchdb serve --listen pg=0,flight=0` is started without `SCRATCHDB_PASSWORD`
- **THEN** stderr contains `psql "postgresql://scratchdb:<pw>@127.0.0.1:<p>/scratchdb"` and `grpc://127.0.0.1:<f> (user scratchdb, password <pw>)` with the same `<pw>` of 24 characters from `[A-Za-z0-9]`, and both a Postgres client and a Flight SQL client authenticate as `scratchdb` with `<pw>`

#### Scenario: Password from the environment
- **WHEN** `scratchdb serve --listen pg=0,flight=0` is started with `SCRATCHDB_PASSWORD=s3cret-pw`
- **THEN** a Postgres client and a Flight SQL client authenticate as `scratchdb` with `s3cret-pw`, stderr contains `psql "postgresql://scratchdb@127.0.0.1:<p>/scratchdb"` and `grpc://127.0.0.1:<f> (user scratchdb, password from SCRATCHDB_PASSWORD)`, and stderr does not contain `s3cret-pw`

#### Scenario: Empty password variable
- **WHEN** `scratchdb serve --listen pg=off,flight=0` is started with `SCRATCHDB_PASSWORD` set to the empty string
- **THEN** a password is generated and printed as in "Generated password"

#### Scenario: Password not in settings
- **WHEN** the server was started with `SCRATCHDB_PASSWORD=s3cret-pw` and a client executes `SHOW ALL`
- **THEN** no row's `name` or `value` contains `password` or `s3cret-pw`

