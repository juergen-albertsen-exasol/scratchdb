## MODIFIED Requirements

### Requirement: Client mode
`scratchdb --connect <uri>` (also `--connect=<uri>`) SHALL run SQL against
a running `scratchdb serve` over Arrow Flight SQL instead of opening a
database of its own: SQL from `-c`, from stdin, or the interactive shell,
with the same `--format` values, as "Non-interactive execution" and
"Interactive shell" specify. `<uri>` SHALL be `grpc://<host>:<port>` or
`grpc+tls://<host>:<port>`, the forms the server prints in its connection
hint; `<host>:<port>` without a
scheme SHALL mean `grpc://<host>:<port>`, and a missing port SHALL mean
50051 (the default listener of `serve`). The host SHALL be an IPv4 or IPv6
address (an IPv6 address in brackets) or a host name. Any other scheme, an empty host, a port outside 1 to 65535, and anything
after the port (a path, a query) SHALL be usage errors naming the URI.
`--connect` together with `--data-dir` or `--config` SHALL be a usage
error; `SCRATCHDB_DATA_DIR` and `SCRATCHDB_CONFIG` SHALL be ignored in
client mode.

With `grpc+tls://` the CLI SHALL connect over TLS (1.2 or 1.3), offer the
ALPN protocol `h2`, send a host name (not an address) as the server name,
and verify the server's certificate before sending anything else: its
chain SHALL lead to a trusted root, it SHALL be valid at the current time,
and it SHALL name the host of the URI (a DNS name, or an IP address for an
address). The trusted roots SHALL be the PEM certificates of the file
named by `--tls-ca <path>` (also `--tls-ca=<path>`), else by the
environment variable `SCRATCHDB_TLS_CA` (an empty variable counts as
unset), else the operating system's trusted roots. There SHALL be no way
to skip verification. A failed verification SHALL be an `io` error whose
message names the URI and contains `certificate`; nothing SHALL run and
the exit code SHALL be 1. A `--tls-ca` file that cannot be read or holds
no PEM certificate SHALL be an `io` error naming the path (exit code 1,
nothing connects). `--tls-ca` without `--connect`, or with a `grpc://`
URI, SHALL be a usage error naming `--tls-ca`; `SCRATCHDB_TLS_CA` SHALL be
ignored for `grpc://`. A `grpc://` URI of a server speaking TLS, and a
`grpc+tls://` URI of a plaintext server, SHALL fail as a connection that
cannot be made (`io`, naming the URI).

The CLI SHALL authenticate as the user `scratchdb` (see "Password in client
mode") before running anything. All statements of one run (a script, `-c`,
or a whole shell session) SHALL run in one server session, so session
settings, an open transaction and prepared statements carry over from one
statement to the next; the session SHALL be closed when the CLI ends,
which rolls back a transaction left open.

Results SHALL be printed exactly as the local CLI prints the same result:
the same column names, value text, alignment, NULL and empty-string
rendering, in every format, for every type the server sends, nested types
included; `TIMESTAMP WITH TIME ZONE` values SHALL be shown in the time zone
of the server session that computed them. A statement without result
columns prints nothing, as locally. A failing statement SHALL print the
server's error as "Error output" specifies, with its category and hint.

Failures of the connection itself SHALL be `io` errors whose message names
the URI: a server that cannot be reached, a refused password, and a
connection lost during a statement. When the server cannot be reached or
refuses the password, nothing SHALL run and the exit code SHALL be 1. A
connection lost while a script runs SHALL fail that statement (exit code
1); in the interactive shell, it and every later statement SHALL fail with
the same error, and the shell SHALL continue.

The interactive shell in client mode SHALL print `scratchdb <version>
(connected to <uri>)` as its first line, `<uri>` in its `grpc://` or `grpc+tls://` form,
followed by the second line and prompt "Interactive shell" specifies.

#### Scenario: A query through the server
- **WHEN** a server runs on port `<p>` with the password `pw` (`SCRATCHDB_PASSWORD=pw scratchdb serve --memory --listen flight=0`), and `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT 10 AS a, 'x' AS name, NULL AS b"` is run
- **THEN** stdout is the same bordered table the local CLI prints for that query (`|  a | name | b    |` and `| 10 | x    | NULL |`), and the exit code is 0

#### Scenario: A bare host and port
- **WHEN** `scratchdb --connect 127.0.0.1:<p> --password pw -c "SELECT 1 AS a" --format csv` is run against that server
- **THEN** stdout is `a\n1\n` and the exit code is 0

#### Scenario: Statements share one server session
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw --format csv -c "SET TimeZone = 'Asia/Tokyo'; CREATE TABLE t (x INTEGER); BEGIN; INSERT INTO t VALUES (1), (NULL); SELECT current_setting('TimeZone') AS z, count(*) AS n, count(x) AS nx FROM t; COMMIT"` is run
- **THEN** stdout is `count\n2\n\nz,n,nx\nAsia/Tokyo,2,1\n` and the exit code is 0

#### Scenario: Changes are the server's
- **WHEN** after the previous scenario `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT count(*) AS n FROM t" --format csv` is run
- **THEN** stdout is `n\n2\n`: the table and its rows live in the server's database

#### Scenario: A transaction left open is rolled back
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "BEGIN; INSERT INTO t VALUES (3)"` ends, and then `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT count(*) AS n FROM t" --format csv` is run
- **THEN** the second prints `n\n2\n`

#### Scenario: Every format and nested types
- **WHEN** `SELECT [1, NULL, 3] AS l, {'a': 1, 'b': 'x'} AS s, MAP {'k': 2} AS m, X'AB01' AS b, '' AS e, CAST('1.50' AS DECIMAL(5,2)) AS d, DATE '2024-01-05' AS dt, INTERVAL '1 day' AS i, CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) AS u, CAST(1.5 AS REAL) AS r, true AS t, TIMESTAMPTZ '2024-07-01 12:00:00+00' AS tz, [] AS el, NULL AS n` is run through the server with `--format table`, `--format csv` and `--format json`
- **THEN** each output equals what `scratchdb -c` prints for the same query and format locally

#### Scenario: Time zones of the server session
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw --format csv -c "SET TimeZone = 'Asia/Kolkata'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t"` is run
- **THEN** stdout is `t\n2024-07-01 17:30:00+05:30\n`

#### Scenario: An empty result and a statement without columns
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw --format json -c "SET TimeZone = 'UTC'; SELECT 1 AS x WHERE false"` is run
- **THEN** stdout is `[]\n` and the exit code is 0

#### Scenario: A failing statement
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw --format csv -c "SELECT 1 AS a; SELECT 1 / 0; SELECT 3 AS c"` is run
- **THEN** stdout is `a\n1\n`, stderr contains `Error [execution]:`, `division by zero` and a line starting with `Hint:`, and the exit code is 1

#### Scenario: Statements from stdin
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw --format csv` is run with `SELECT 1 AS a; SELECT 2 AS b;` on stdin (not a terminal)
- **THEN** stdout is `a\n1\n\nb\n2\n` and the exit code is 0

#### Scenario: The interactive shell
- **WHEN** the CLI is started with `--connect grpc://127.0.0.1:<p> --password pw --format csv` on a terminal, and the lines `SET TimeZone = 'UTC';`, `SELECT 1`, `AS a;`, `SELEC 2;` and `.quit` are entered
- **THEN** stdout begins with `scratchdb <version> (connected to grpc://127.0.0.1:<p>)`, then the line with `.help`; the second statement prints `a\n1\n` after a continuation prompt, the third prints an error containing `Error [syntax]:` to stderr, and the exit code is 0

#### Scenario: No server
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<q> --password pw -c "SELECT 1"` is run, where nothing listens on port `<q>`
- **THEN** stderr contains `Error [io]:` and `grpc://127.0.0.1:<q>`, stdout is empty, and the exit code is 1

#### Scenario: A lost connection in the shell
- **WHEN** a shell connected to a server enters `SELECT 1 AS a;`, the server is stopped, and the shell enters `SELECT 2 AS b;` and `SELECT 3 AS c;`
- **THEN** the first prints `a` and `1`, each later statement prints an error containing `Error [io]:` and `grpc://127.0.0.1:<p>` to stderr, and the shell exits with code 0 at `.quit`

#### Scenario: Usage errors
- **WHEN** each of `scratchdb --connect`, `scratchdb --tls-ca ca.pem -c "SELECT 1"`, `scratchdb --connect grpc://127.0.0.1:50051 --tls-ca ca.pem -c "SELECT 1"`, `scratchdb --connect http://127.0.0.1:50051 -c "SELECT 1"`, `scratchdb --connect grpc://127.0.0.1:70000 -c "SELECT 1"`, `scratchdb --connect grpc:// -c "SELECT 1"`, `scratchdb --connect grpc://127.0.0.1:50051/db -c "SELECT 1"`, `scratchdb --connect 127.0.0.1:50051 --data-dir d -c "SELECT 1"` and `scratchdb --connect 127.0.0.1:50051 --config c.toml -c "SELECT 1"` is run
- **THEN** each writes a usage message to stderr naming the problem (`--connect`, `--tls-ca`, `--tls-ca`, `http://`, `70000`, the URI, `--data-dir`, `--config`), connects to nothing, creates no file, and exits with code 2

#### Scenario: The data directory variable is ignored
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT current_setting('data_dir') IS NULL AS mem" --format csv` is run with `SCRATCHDB_DATA_DIR` set to `<tmp>/other`, against a server started with `--memory`
- **THEN** stdout is `mem\ntrue\n` and `<tmp>/other` does not exist

#### Scenario: A query over TLS
- **WHEN** a server speaks TLS on port `<p>` with the password `pw` and the test certificate (`server` spec, "A TLS server"; issued for `127.0.0.1` and `localhost` by `testdata/tls/ca.pem`), and `scratchdb --connect grpc+tls://127.0.0.1:<p> --tls-ca testdata/tls/ca.pem --password pw -c "SELECT 1 AS a" --format csv` is run, and then the same with `grpc+tls://localhost:<p>`
- **THEN** both print `a\n1\n` and exit with code 0

#### Scenario: Trusted roots from the variable
- **WHEN** `scratchdb --connect grpc+tls://127.0.0.1:<p> --password pw -c "SELECT 1 AS a" --format csv` is run against that server with `SCRATCHDB_TLS_CA=testdata/tls/ca.pem`
- **THEN** stdout is `a\n1\n` and the exit code is 0

#### Scenario: A certificate the system does not trust
- **WHEN** `scratchdb --connect grpc+tls://127.0.0.1:<p> --password pw -c "SELECT 1"` is run against that server without `--tls-ca` and without `SCRATCHDB_TLS_CA` (the operating system's roots do not include the test authority)
- **THEN** stderr contains `Error [io]:`, `grpc+tls://127.0.0.1:<p>` and `certificate`, stdout is empty, and the exit code is 1

#### Scenario: A certificate for another host
- **WHEN** the server speaks TLS with `testdata/tls/wronghost.pem` and `wronghost.key` (issued by `ca.pem` for `db.example` only), and `scratchdb --connect grpc+tls://127.0.0.1:<p> --tls-ca testdata/tls/ca.pem --password pw -c "SELECT 1"` is run
- **THEN** stderr contains `Error [io]:` and `certificate`, and the exit code is 1

#### Scenario: An expired certificate
- **WHEN** the server speaks TLS with `testdata/tls/expired.pem` and `expired.key`, and `scratchdb --connect grpc+tls://127.0.0.1:<p> --tls-ca testdata/tls/ca.pem --password pw -c "SELECT 1"` is run
- **THEN** stderr contains `Error [io]:` and `certificate`, and the exit code is 1

#### Scenario: Scheme and server disagree
- **WHEN** `scratchdb --connect grpc://127.0.0.1:<p> --password pw -c "SELECT 1"` is run against the TLS server, and `scratchdb --connect grpc+tls://127.0.0.1:<q> --tls-ca testdata/tls/ca.pem --password pw -c "SELECT 1"` against a plaintext server on port `<q>`
- **THEN** both write `Error [io]:` and their URI to stderr, print nothing to stdout, and exit with code 1

#### Scenario: A file of trusted roots that is no certificate
- **WHEN** `scratchdb --connect grpc+tls://127.0.0.1:<p> --tls-ca <tmp>/none.pem --password pw -c "SELECT 1"` is run, and then with `--tls-ca testdata/tls/server-ec.key`
- **THEN** both write `Error [io]:` and the path given to stderr, and exit with code 1

#### Scenario: The shell over TLS
- **WHEN** the CLI is started with `--connect grpc+tls://127.0.0.1:<p> --tls-ca testdata/tls/ca.pem --password pw` on a terminal and `.quit` is entered
- **THEN** stdout begins with `scratchdb <version> (connected to grpc+tls://127.0.0.1:<p>)`
