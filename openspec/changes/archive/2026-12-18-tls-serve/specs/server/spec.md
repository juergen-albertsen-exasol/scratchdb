## ADDED Requirements

### Requirement: TLS
`scratchdb serve` SHALL speak TLS on its Flight SQL listener when it is
given a certificate and a private key, and plaintext otherwise (TLS is off
by default). The certificate SHALL come from the option `--tls-cert
<path>` (also `--tls-cert=<path>`), else the environment variable
`SCRATCHDB_TLS_CERT`, else the config file key `tls_cert`; the key from
`--tls-key <path>`, `SCRATCHDB_TLS_KEY` or `tls_key` in the same order. An
empty variable counts as unset. A relative path SHALL be taken relative to
the working directory for an option or a variable, and relative to the
config file's directory for a config file key.

The certificate file SHALL hold one or more PEM `CERTIFICATE` blocks: the
server's certificate first, then any intermediate certificates, all sent
to clients. The key file SHALL hold one PEM private key: RSA (PKCS #8,
`BEGIN PRIVATE KEY`), ECDSA over P-256 or P-384 (SEC 1 or PKCS #8) or Ed25519
(PKCS #8), unencrypted. The chain SHALL be at most 16,000 bytes of DER in
all, so that it fits in one TLS record.

With TLS, the listener SHALL accept only TLS 1.3 connections, SHALL offer
the ALPN protocol `h2` and select it when the client offers it, and SHALL
accept a client that offers no ALPN; HTTP/2 and gRPC run inside the TLS
connection as `flight-sql` specifies. A connection whose TLS handshake
fails (a plaintext client, a client that refuses the certificate, a
client offering only TLS 1.2 or ALPN protocols other than `h2`) SHALL be
closed without affecting other connections or the server, and SHALL write
nothing to stderr.

These SHALL fail before the listener is bound, writing `Error [io]: `
followed by a message to stderr, closing the database, and exiting with
code 1, without a `listening on` line:
- a certificate or key file that does not exist or cannot be read (the
  message SHALL contain the path);
- a certificate file without a PEM `CERTIFICATE` block, whose first
  certificate cannot be parsed, or whose chain is longer than 16,000
  bytes (the message SHALL contain the path and `certificate`);
- a key file without a PEM private key, or with a key of another kind
  (P-521 included), an encrypted key, or an RSA key in PKCS #1 form
  (`BEGIN RSA PRIVATE KEY`, with a hint naming `openssl pkcs8 -topk8
  -nocrypt`) (the message SHALL contain the path and `key`);
- a key that does not belong to the certificate's public key (the message
  SHALL contain `does not match`).

Exactly one of certificate and key given SHALL be a usage error naming
`--tls-cert` and `--tls-key` (exit code 2, no listener); a fault in the
config file's keys SHALL be reported as other config file errors are
(`<path>:<line>:`, exit code 1).

A certificate whose validity has ended, or not yet begun, SHALL not stop
the server: `serve` SHALL write a line starting with `warning:` that
contains `certificate` and its end (or start) date in the form
`YYYY-MM-DD` to stderr before the `listening on` line.

The private key SHALL NOT be readable through SQL; the settings `tls_cert`
and `tls_key` show the absolute paths only (see the `sql-admin` spec,
"Bootstrap settings").

PostgreSQL (`ssl_cert_file`, `ssl_key_file`, `ssl = off` by default) and
ClickHouse (separate secure ports, configured certificate files) also
terminate TLS in the server, with OpenSSL; MySQL 8 generates a
self-signed certificate when none is configured; DuckDB has no server
(all from documentation).

#### Scenario: A TLS server
- **WHEN** `scratchdb serve --memory --listen flight=0 --tls-cert testdata/tls/server-ec.pem --tls-key testdata/tls/server-ec.key` is started with `SCRATCHDB_PASSWORD=pw`, and a Flight SQL client connects over TLS to `127.0.0.1:<f>`, trusting `testdata/tls/ca.pem`, offering ALPN `h2`, and executes `SELECT 1 AS a`
- **THEN** stderr contains `listening on 127.0.0.1:<f> (Arrow Flight SQL over TLS)` and `grpc+tls://127.0.0.1:<f> (user scratchdb, password from SCRATCHDB_PASSWORD)`, the handshake selects TLS 1.3 and ALPN `h2`, and the client receives the single row `1`

#### Scenario: RSA and Ed25519 keys
- **WHEN** the server is started as in "A TLS server" with `server-rsa.pem` and `server-rsa.key`, and then with `server-ed25519.pem` and `server-ed25519.key`
- **THEN** in both cases the client receives the single row `1`

#### Scenario: A chain with an intermediate certificate
- **WHEN** the server is started with `testdata/tls/server-chain.pem` (a server certificate signed by an intermediate certificate, then the intermediate) and `server-chain.key`, and a client trusting only `ca.pem` connects
- **THEN** the handshake succeeds and the client receives the single row `1`

#### Scenario: From the variables and the config file
- **WHEN** `scratchdb serve --memory --listen flight=0` is started with `SCRATCHDB_TLS_CERT` and `SCRATCHDB_TLS_KEY` naming the files of "A TLS server", and then `scratchdb serve --memory --config <tmp>/s.toml`, where `<tmp>/s.toml` holds `listen = "flight=0"`, `tls_cert = "server-ec.pem"` and `tls_key = "server-ec.key"` with both files copied into `<tmp>`
- **THEN** both write `listening on 127.0.0.1:<f> (Arrow Flight SQL over TLS)`, and a TLS client receives `SELECT 1 AS a`'s row from each

#### Scenario: The option wins
- **WHEN** `scratchdb serve --memory --listen flight=0 --tls-cert testdata/tls/server-ec.pem --tls-key testdata/tls/server-ec.key` is started with `SCRATCHDB_TLS_CERT` and `SCRATCHDB_TLS_KEY` naming files that do not exist
- **THEN** the server starts and speaks TLS

#### Scenario: Plaintext without a certificate
- **WHEN** `scratchdb serve --memory --listen flight=0` is started with `SCRATCHDB_TLS_CERT` and `SCRATCHDB_TLS_KEY` set to the empty string
- **THEN** stderr contains `listening on 127.0.0.1:<f> (Arrow Flight SQL)` and `grpc://127.0.0.1:<f>`, and a plaintext client receives `SELECT 1 AS a`'s row

#### Scenario: A plaintext client of a TLS server
- **WHEN** a TLS server runs as in "A TLS server", a client connects without TLS and sends the HTTP/2 preface, and then a TLS client connects and executes `SELECT 1 AS a`
- **THEN** the server closes the first connection, stderr gains no line, and the TLS client receives the single row `1`

#### Scenario: A client that refuses the certificate
- **WHEN** a TLS client that trusts no certificate authority connects to that server, and then a TLS client trusting `ca.pem` connects and executes `SELECT 1 AS a`
- **THEN** the first handshake fails at the client, the server goes on, and the second client receives the single row `1`

#### Scenario: TLS 1.2 and other ALPN protocols
- **WHEN** a client offering only TLS 1.2 connects to that server, then a TLS 1.3 client offering only the ALPN protocol `http/1.1`, then a TLS 1.3 client offering no ALPN that executes `SELECT 1 AS a`
- **THEN** the first two handshakes fail, and the third client receives the single row `1`

#### Scenario: Only one of certificate and key
- **WHEN** `scratchdb serve --memory --tls-cert testdata/tls/server-ec.pem` is run, and then `scratchdb serve --memory` with only `SCRATCHDB_TLS_KEY` set
- **THEN** both exit with code 2, stderr contains `--tls-cert` and `--tls-key`, and nothing listens

#### Scenario: Missing and unreadable files
- **WHEN** `scratchdb serve --memory --listen flight=0 --tls-cert <tmp>/none.pem --tls-key testdata/tls/server-ec.key` is run, and then with `--tls-key <tmp>/none.key` and the certificate of "A TLS server"
- **THEN** both exit with code 1, stderr contains `Error [io]:` and the missing path, and no `listening on` line

#### Scenario: Files of the wrong kind
- **WHEN** the server is started with `--tls-cert testdata/tls/server-ec.key` (a key as certificate), then with `--tls-key testdata/tls/server-ec.pem` (a certificate as key), then with `--tls-key testdata/tls/encrypted.key` (an encrypted PKCS #8 key), then with `--tls-cert testdata/tls/p521.pem --tls-key testdata/tls/p521.key` (a P-521 pair), then with `--tls-cert testdata/tls/long-chain.pem` (a chain of more than 16,000 bytes) and `server-ec.key`, then with `--tls-cert testdata/tls/server-rsa.pem --tls-key testdata/tls/server-rsa-pkcs1.key` (the RSA key in PKCS #1 form), each other file as in "A TLS server"
- **THEN** each exits with code 1 and stderr contains `Error [io]:` and the path given, the first and fifth also `certificate`, the second, third, fourth and sixth also `key`, the sixth also `openssl pkcs8 -topk8 -nocrypt`

#### Scenario: A key of another certificate
- **WHEN** the server is started with `--tls-cert testdata/tls/server-ec.pem --tls-key testdata/tls/server-rsa.key`, and then with `--tls-cert testdata/tls/server-ec.pem --tls-key testdata/tls/other-ec.key` (another P-256 key)
- **THEN** both exit with code 1 and stderr contains `Error [io]:` and `does not match`

#### Scenario: An expired certificate
- **WHEN** the server is started with `testdata/tls/expired.pem` (valid until 2001-01-01) and `expired.key`
- **THEN** stderr contains a line starting with `warning:` containing `certificate` and `2001-01-01` before the `listening on ... (Arrow Flight SQL over TLS)` line, and the server runs

#### Scenario: A config file fault
- **WHEN** `scratchdb serve --memory --config <tmp>/s.toml` is run, where line 2 of `<tmp>/s.toml` is `tls_cert = 7`
- **THEN** the exit code is 1 and stderr contains `<tmp>/s.toml:2:` and `tls_cert`

## MODIFIED Requirements

### Requirement: Serve command
`scratchdb serve` SHALL start a server in the foreground that holds one
database for the lifetime of the process and serves it over Arrow Flight
SQL (see the `flight-sql` spec) until it receives SIGINT (Ctrl-C) or
SIGTERM. The Postgres wire protocol of the reference does not exist (see
`ROADMAP.md`, "Dropped from the reference").

On startup, after the database is open and the listener is bound, it
SHALL write to stderr a line containing `listening on 127.0.0.1:<port>
(Arrow Flight SQL)` with the port actually bound (`(Arrow Flight SQL over
TLS)` when it speaks TLS, see "TLS"), and the connection hint
of "Server password". Before that line it SHALL accept no connection.

On a signal the server SHALL stop accepting connections, end open
connections (calls in progress fail, later calls of those clients fail
with gRPC status `UNAVAILABLE`), close the database as the CLI does at
its end (a data directory is checkpointed and released), and exit with
code 0.

These SHALL fail with a usage message on stderr and exit code 2, starting
no listener:
- `-c` or `--format` with `serve`;
- `--listen`, `--memory`, `--tls-cert` or `--tls-key` without `serve`;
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
- **WHEN** `scratchdb --listen flight=6000 -c "SELECT 1"` is run, then `scratchdb --memory -c "SELECT 1"`, then `scratchdb --tls-cert c.pem -c "SELECT 1"` and then `scratchdb --tls-key k.pem -c "SELECT 1"`
- **THEN** each writes a usage message to stderr naming the option and exit with code 2

#### Scenario: Stray argument
- **WHEN** `scratchdb serve --memory now` is run
- **THEN** stderr contains `now` and a usage message, and the exit code is 2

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
SCRATCHDB_PASSWORD)`, and stderr SHALL NOT contain the password. When the
server speaks TLS (see "TLS"), both forms SHALL begin with
`grpc+tls://127.0.0.1:<port>` instead. The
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
