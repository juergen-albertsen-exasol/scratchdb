## MODIFIED Requirements

### Requirement: Serve command
`scratchdb serve` SHALL start a server in the foreground that holds one
database for the lifetime of the process and serves it over Arrow Flight
SQL (see the `flight-sql` spec) until it receives SIGINT (Ctrl-C) or
SIGTERM. The Postgres wire protocol of the reference does not exist (see
`ROADMAP.md`, "Dropped from the reference").

On startup, after the database is open and every listener is bound, it
SHALL write to stderr, for each listener in the order of the listener
list, a line containing `listening on <address>:<port> (Arrow Flight
SQL)` with the listener's address (see "Listen addresses") and the port
actually bound (`(Arrow Flight SQL over TLS)` when it speaks TLS, see
"TLS"), and then the connection hint of "Server password". Before those
lines it SHALL accept no connection.

On a signal the server SHALL stop accepting connections on every
listener, end open connections (calls in progress fail, later calls of
those clients fail with gRPC status `UNAVAILABLE`), close the database as
the CLI does at its end (a data directory is checkpointed and released),
and exit with code 0.

These SHALL fail with a usage message on stderr and exit code 2, starting
no listener:
- `-c` or `--format` with `serve`;
- `--listen`, `--memory`, `--tls-cert`, `--tls-key` or
  `--allow-plaintext` without `serve`;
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

#### Scenario: Stop with several listeners
- **WHEN** a running `scratchdb serve --memory --listen flight=0,flight=[::1]:0` receives SIGTERM
- **THEN** the process exits with code 0

#### Scenario: The data directory is closed at the end
- **WHEN** `scratchdb serve --data-dir <tmp>/db --listen flight=0` is started, a client executes `CREATE TABLE t AS SELECT 42 AS a`, the server receives SIGTERM, and then `scratchdb --data-dir <tmp>/db -c "SELECT a FROM t" --format csv` is run
- **THEN** the server exits with code 0, and the second command prints `a\n42\n` and exits with code 0

#### Scenario: Command option with serve
- **WHEN** `scratchdb serve --memory -c "SELECT 1"` is run, and then `scratchdb serve --memory --format csv`
- **THEN** both write a usage message to stderr and exit with code 2

#### Scenario: Server options without serve
- **WHEN** `scratchdb --listen flight=6000 -c "SELECT 1"` is run, then `scratchdb --memory -c "SELECT 1"`, then `scratchdb --tls-cert c.pem -c "SELECT 1"`, then `scratchdb --tls-key k.pem -c "SELECT 1"` and then `scratchdb --allow-plaintext -c "SELECT 1"`
- **THEN** each writes a usage message to stderr naming the option and exit with code 2

#### Scenario: Stray argument
- **WHEN** `scratchdb serve --memory now` is run
- **THEN** stderr contains `now` and a usage message, and the exit code is 2

### Requirement: Listener selection
Without `--listen`, `serve` SHALL listen for Flight SQL on
`127.0.0.1:50051`.

`serve` SHALL accept the option `--listen <list>` (also
`--listen=<list>`): a comma-separated list of entries of the form
`name[=[host:]port]`, `name=host` or `name=off`, where `name` is
`flight`, the only protocol (the list keeps room for later protocols),
and `host` is an address as "Listen addresses" describes. Each entry
that is not `off` SHALL be one listener. In an entry:
- no `=` means `127.0.0.1` and the default port `50051`;
- a port without a host means `127.0.0.1`;
- a host without a port means the default port;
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
- `name=off` together with another entry of the same name (the message
  SHALL contain the name and `off`);
- an entry whose address and port equal an earlier entry's, the port not
  being `0` (the message SHALL contain the entry and `twice`);
- more than 16 entries (the message SHALL contain `16`);
- a port that is not an integer from 0 to 65535 or `off` (the message
  SHALL contain the entry);
- a host "Listen addresses" refuses;
- every protocol is `off` (the message SHALL contain `at least one`).

A fault in the config file's `listen` SHALL be reported as other config
file errors are (`<path>:<line>:`, exit code 1).

#### Scenario: A chosen port
- **WHEN** `scratchdb serve --memory --listen flight=0` is started
- **THEN** stderr contains `listening on 127.0.0.1:<f> (Arrow Flight SQL)` for some port `f` other than 0, and a client connects to port `f`

#### Scenario: Default port for an entry without a port
- **WHEN** `scratchdb serve --memory --listen flight` is started and port 50051 is free
- **THEN** stderr contains `listening on 127.0.0.1:50051 (Arrow Flight SQL)`

#### Scenario: Default port for a host without a port
- **WHEN** `scratchdb serve --memory --listen flight=[::1]` is started and port 50051 of `::1` is free
- **THEN** stderr contains `listening on [::1]:50051 (Arrow Flight SQL)`

#### Scenario: From the variable and the config file
- **WHEN** `scratchdb serve --memory --config <tmp>/s.toml` is started, where `<tmp>/s.toml` holds `listen = "flight=0"`, and then `scratchdb serve --memory` with `SCRATCHDB_LISTEN` set to `flight=0`
- **THEN** both write `listening on 127.0.0.1:<f> (Arrow Flight SQL)` for a port `f` other than 0 and 50051

#### Scenario: Several listeners
- **WHEN** `scratchdb serve --memory --listen flight=0,flight=[::1]:0` is started, and one client connects to `127.0.0.1:<f>` and another to `[::1]:<g>`, each executing `SELECT 1 AS a`
- **THEN** stderr contains `listening on 127.0.0.1:<f> (Arrow Flight SQL)` and, after it, `listening on [::1]:<g> (Arrow Flight SQL)`, and both clients receive the single row `1`

#### Scenario: Every protocol off
- **WHEN** `scratchdb serve --memory --listen flight=off` is run
- **THEN** the exit code is 2 and stderr contains `at least one`

#### Scenario: Unknown protocol name
- **WHEN** `scratchdb serve --memory --listen pg=5433` is run
- **THEN** the exit code is 2 and stderr contains `pg` and `flight`

#### Scenario: Off next to a listener
- **WHEN** `scratchdb serve --memory --listen flight=0,flight=off` is run
- **THEN** the exit code is 2 and stderr contains `flight` and `off`

#### Scenario: An entry twice
- **WHEN** `scratchdb serve --memory --listen flight=6000,flight=127.0.0.1:6000` is run, and then `scratchdb serve --memory --listen flight=localhost:6001,flight=6001`
- **THEN** both exit with code 2, and stderr contains `twice` and `flight=127.0.0.1:6000` and `flight=6001` respectively

#### Scenario: Two free ports on one address
- **WHEN** `scratchdb serve --memory --listen flight=0,flight=0` is started
- **THEN** stderr contains two `listening on 127.0.0.1:` lines with different ports

#### Scenario: Too many entries
- **WHEN** `scratchdb serve --memory --listen` is run with a list of 17 entries `flight=0`
- **THEN** the exit code is 2 and stderr contains `16`

#### Scenario: Bad port
- **WHEN** `scratchdb serve --memory --listen flight=70000` is run, and then `scratchdb serve --memory --listen flight=abc`
- **THEN** both exit with code 2, and stderr contains `flight=70000` and `flight=abc` respectively

#### Scenario: Empty entry
- **WHEN** `scratchdb serve --memory --listen flight=0,` is run, and then `scratchdb serve --memory --listen ""`
- **THEN** both exit with code 2

### Requirement: Server password
`serve` SHALL create the user `scratchdb` when it starts on a database
without users (see the `users` spec, "The first admin"), with a password:
the value of the environment variable `SCRATCHDB_PASSWORD` when it is set
and not empty, otherwise a random password of 24 characters from
`[A-Za-z0-9]`, generated from the operating system's secure random source.
A database held in memory has no users at startup, so every `--memory`
start creates `scratchdb` anew.

On startup `serve` SHALL write to stderr a connection hint, where
`<host>:<port>` is the first listener's: its address as "Listen
addresses" shows it, except that `0.0.0.0` SHALL be shown as `127.0.0.1`
and `[::]` as `[::1]`, and its bound port:
- after creating `scratchdb` with a generated password,
  `grpc://<host>:<port> (user scratchdb, password <password>)`;
- after creating it with the password from the environment,
  `grpc://<host>:<port> (user scratchdb, password from
  SCRATCHDB_PASSWORD)`, and stderr SHALL NOT contain the password;
- when the database has users already, `grpc://<host>:<port> (users of
  the data directory)`; when `SCRATCHDB_PASSWORD` is then set and not
  empty, also a line containing `SCRATCHDB_PASSWORD is ignored`, and
  stderr SHALL NOT contain its value.

When the server speaks TLS (see "TLS"), every hint SHALL begin with
`grpc+tls://<host>:<port>` instead. No password SHALL be readable
through any SQL statement, and no setting SHALL hold one.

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

#### Scenario: A data directory with users
- **WHEN** `scratchdb serve --data-dir d --listen flight=0` is started on a data directory that has the user `alice`, with `SCRATCHDB_PASSWORD=s3cret-pw`
- **THEN** stderr contains `grpc://127.0.0.1:<f> (users of the data directory)` and `SCRATCHDB_PASSWORD is ignored`, does not contain `s3cret-pw`, and no user `scratchdb` is created

#### Scenario: A generated password is printed once
- **WHEN** `scratchdb serve --data-dir d --listen flight=0` is started on a new data directory without `SCRATCHDB_PASSWORD`, stopped and started again
- **THEN** the first run prints `(user scratchdb, password <pw>)`, the second `(users of the data directory)`, and `scratchdb` signs in with `<pw>` in the second run

#### Scenario: Password not in settings
- **WHEN** the server was started with `SCRATCHDB_PASSWORD=s3cret-pw` and a client executes `SHOW ALL`
- **THEN** no row's `name` or `value` contains `password` or `s3cret-pw`

#### Scenario: The hint names the first listener
- **WHEN** `scratchdb serve --memory --listen flight=[::1]:0,flight=0` is started with `SCRATCHDB_PASSWORD=pw`, and then `scratchdb serve --memory --listen flight=0.0.0.0:0 --allow-plaintext` with `SCRATCHDB_PASSWORD=pw`
- **THEN** the first writes `connect: grpc://[::1]:<g> (user scratchdb, password from SCRATCHDB_PASSWORD)` with `<g>` the port of its `[::1]` listener, and the second `connect: grpc://127.0.0.1:<f>` with `<f>` the port of its `0.0.0.0` listener

## REMOVED Requirements

### Requirement: Listen on localhost only
**Reason**: Users, privileges, file access (step 18) and TLS (step 16.7) exist, so the server may listen on other addresses (step 18.5).
**Migration**: None needed: every list that was accepted is still accepted and binds the same address; "Listen addresses" and "TLS beyond localhost" replace it.

## ADDED Requirements

### Requirement: Listen addresses
A listener SHALL bind the address its entry names, and only that
address. The host of an entry SHALL be one of:
- an IPv4 address in dotted decimal form (`10.0.0.5`, `0.0.0.0`);
- an IPv6 address in brackets (`[::1]`, `[::]`, `[fd00::5]`);
- `localhost` in any case, meaning `127.0.0.1`.

`0.0.0.0` SHALL accept connections on every IPv4 address of the machine,
and `[::]` on every IPv6 address, and on IPv4 addresses too where the
operating system makes such sockets accept both (Linux and macOS do by
default). Whether `0.0.0.0` and `[::]` can share a port, and which of
them then accepts IPv4 connections, is the operating system's choice. An
address the machine does not have SHALL fail when it is bound.

These hosts SHALL be refused as a listener list fault (exit code 2, or
the config file's error for its key `listen`):
- any other host name (the message SHALL contain the host and `IP
  address`, and the hint SHALL say that host names other than
  `localhost` are not accepted);
- an IPv6 address without brackets, as in `flight=::1:6000` (the message
  SHALL contain the entry and the hint SHALL show the brackets);
- an IPv6 address with a zone (`[fe80::1%en0]`; the message SHALL
  contain `zone`).

An address is *local* when it is a loopback address: `127.0.0.0/8`, `::1`
or an IPv4-mapped loopback address (`::ffff:127.0.0.1`). `0.0.0.0`, `[::]`
and every other address are not local.

Addresses SHALL be shown (in `listening on` lines, messages and the
setting `listen`) in their normal form: IPv4 in dotted decimal, IPv6 in
brackets in the shortest form of RFC 5952 (`[::1]`, `[fd00::5]`),
`localhost` as `127.0.0.1`.

If a listener cannot be bound (its port is taken, or its address is not
one of the machine's), `serve` SHALL write `Error [io]: ` followed by a
message containing the address and port and `--listen` to stderr, close
every listener it bound and the database, and exit with code 1, without
a `listening on` line.

#### Scenario: The default binds localhost only
- **WHEN** `scratchdb serve --memory --listen flight=0` listens on port `f`
- **THEN** the listening socket's local address is `127.0.0.1:<f>`, not `0.0.0.0` or `::`

#### Scenario: Explicit localhost host
- **WHEN** `scratchdb serve --memory --listen flight=127.0.0.1:0` is started, and then `scratchdb serve --memory --listen flight=LOCALHOST:0`
- **THEN** both write `listening on 127.0.0.1:<f> (Arrow Flight SQL)` for some port `f` other than 0

#### Scenario: Every address of the machine
- **WHEN** `scratchdb serve --memory --listen flight=0.0.0.0:0 --allow-plaintext` is started, and a client connects to `127.0.0.1:<f>` and executes `SELECT 1 AS a`
- **THEN** stderr contains `listening on 0.0.0.0:<f> (Arrow Flight SQL)`, and the client receives the single row `1`

#### Scenario: Every IPv6 address of the machine
- **WHEN** `scratchdb serve --memory --listen flight=[::]:0 --allow-plaintext` is started, and a client connects to `[::1]:<f>` and executes `SELECT 1 AS a`
- **THEN** stderr contains `listening on [::]:<f> (Arrow Flight SQL)`, and the client receives the single row `1`

#### Scenario: A host name
- **WHEN** `scratchdb serve --memory --listen flight=db.example.com:6000` is run
- **THEN** the exit code is 2 and stderr contains `db.example.com` and `IP address`

#### Scenario: IPv6 without brackets
- **WHEN** `scratchdb serve --memory --listen flight=::1:6000` is run
- **THEN** the exit code is 2 and stderr contains `flight=::1:6000` and `[`

#### Scenario: An IPv6 zone
- **WHEN** `scratchdb serve --memory --listen flight=[fe80::1%en0]:6000` is run
- **THEN** the exit code is 2 and stderr contains `zone`

#### Scenario: Normal form of an IPv6 address
- **WHEN** `scratchdb serve --memory --listen flight=[0:0:0:0:0:0:0:1]:0` is started
- **THEN** stderr contains `listening on [::1]:<f> (Arrow Flight SQL)`

#### Scenario: Port already taken
- **WHEN** another process listens on `127.0.0.1:<p>` and `scratchdb serve --memory --listen flight=<p>` is started
- **THEN** stderr contains `Error [io]:`, `127.0.0.1:<p>` and `--listen`, no `listening on` line, and the exit code is 1

#### Scenario: The second listener cannot be bound
- **WHEN** another process listens on `127.0.0.1:<p>` and `scratchdb serve --memory --listen flight=[::1]:0,flight=<p>` is started
- **THEN** stderr contains `Error [io]:` and `127.0.0.1:<p>`, no `listening on` line, and the exit code is 1

### Requirement: TLS beyond localhost
`serve` SHALL refuse to start when any listener's address is not local
(see "Listen addresses") and the server has no certificate and key (see
"TLS"), writing a usage message to stderr that contains that listener's
address and port, `--tls-cert` and `--allow-plaintext`, and exit with
code 2 without binding any listener, unless plaintext is allowed.
Reason: Flight SQL clients send passwords with basic authentication, in
clear text without TLS (decided 2026-12-18, "TLS beyond localhost" in
`ROADMAP.md`). Listeners on local addresses SHALL never need TLS.

Plaintext SHALL be allowed by the option `--allow-plaintext` (it takes
no value), else the environment variable `SCRATCHDB_ALLOW_PLAINTEXT`,
else the config file key `allow_plaintext` (a boolean). The variable
SHALL take `true`, `false`, `1` or `0` in any case; an empty variable
counts as unset, and any other value SHALL be a usage error naming the
variable (exit code 2). A config file value that is no boolean SHALL be
reported as other config file errors are (`<path>:<line>:`, exit code
1). The option wins over the variable and the variable over the file.

When plaintext is allowed and the server has no certificate, `serve`
SHALL write, before the `listening on` lines, one line per listener whose
address is not local, starting with `warning:` and containing the
listener's address and port and `clear text`. With a certificate, or
with only local listeners, allowing plaintext SHALL change nothing and
write nothing.

Compared (from documentation): CockroachDB refuses to start without
certificates unless `--insecure` (which also turns authentication off);
PostgreSQL, MySQL and ClickHouse listen in plaintext on any address and
require TLS only when configured to.

#### Scenario: Refused without TLS
- **WHEN** `scratchdb serve --memory --listen flight=0.0.0.0:0` is run, and then `scratchdb serve --memory --listen flight=0,flight=[::]:6000`
- **THEN** both exit with code 2 and stderr contains `--tls-cert` and `--allow-plaintext`, the first also `0.0.0.0:0` and the second `[::]:6000`, and no `listening on` line

#### Scenario: With TLS
- **WHEN** `scratchdb serve --memory --listen flight=0.0.0.0:0 --tls-cert testdata/tls/server-ec.pem --tls-key testdata/tls/server-ec.key` is started, and `scratchdb --connect grpc+tls://localhost:<f> --tls-ca testdata/tls/ca.pem --password pw -c "SELECT 1 AS a" --format csv` is run with `SCRATCHDB_PASSWORD=pw` given to the server
- **THEN** stderr contains `listening on 0.0.0.0:<f> (Arrow Flight SQL over TLS)` and no `warning:` line, and the client prints `a\n1\n`

#### Scenario: Plaintext allowed, with a warning
- **WHEN** `scratchdb serve --memory --listen flight=0,flight=0.0.0.0:0 --allow-plaintext` is started
- **THEN** stderr contains exactly one line starting with `warning:`, which contains `0.0.0.0:0` and `clear text`, before the `listening on` lines

#### Scenario: Plaintext allowed by the variable and the config file
- **WHEN** `scratchdb serve --memory --listen flight=0.0.0.0:0` is started with `SCRATCHDB_ALLOW_PLAINTEXT=TRUE`, and then `scratchdb serve --memory --config <tmp>/s.toml`, where `<tmp>/s.toml` holds `listen = "flight=0.0.0.0:0"` and `allow_plaintext = true`
- **THEN** both start and write `listening on 0.0.0.0:<f> (Arrow Flight SQL)`

#### Scenario: The variable wins over the config file
- **WHEN** `scratchdb serve --memory --config <tmp>/s.toml` is run with `SCRATCHDB_ALLOW_PLAINTEXT=0`, where `<tmp>/s.toml` holds `listen = "flight=0.0.0.0:0"` and `allow_plaintext = true`
- **THEN** the exit code is 2 and stderr contains `--allow-plaintext`

#### Scenario: A bad variable or key
- **WHEN** `scratchdb serve --memory --listen flight=0` is run with `SCRATCHDB_ALLOW_PLAINTEXT=yes`, and then `scratchdb serve --memory --config <tmp>/s.toml`, where `<tmp>/s.toml` holds `allow_plaintext = "yes"`
- **THEN** the first exits with code 2 and stderr contains `SCRATCHDB_ALLOW_PLAINTEXT`; the second exits with code 1 and stderr contains `s.toml:1:` and `allow_plaintext`

#### Scenario: Local listeners need no permission
- **WHEN** `scratchdb serve --memory --listen flight=0,flight=[::1]:0 --allow-plaintext` is started
- **THEN** it starts, and stderr contains no `warning:` line
