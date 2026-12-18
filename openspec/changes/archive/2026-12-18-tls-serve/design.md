## Context

`scratchdb serve` (steps 16.1 to 16.6) speaks Flight SQL in plaintext.
`src/server.zig` accepts on the caller's task and runs each connection on
a task of its own (`serveConnection`). It wraps the socket in a
`std.Io.net.Stream` reader and writer (32 KiB buffers each, on the task's
stack) and hands their `std.Io.Reader`/`Writer` interfaces to
`wire.http2.Connection`. HTTP/2 reads frames on the connection's task, and
call tasks write frames under `write_lock`. The CLI client
(`src/server/client.zig`) does the same with `wire.http2.Client` over a
`std.Io.net.Stream`.

Decided with the owner on 2026-12-18 (ROADMAP.md, "TLS for `scratchdb
serve`" under "Decided"):
- the library is `ianic/tls.zig`, pinned by commit hash;
- TLS is off by default, on when a certificate and key are given;
- listening beyond localhost will require TLS unless a flag allows
  plaintext, which comes with step 18, not here.

The other choices below are proposed by the agent.

## Goals / Non-Goals

**Goals:**
- TLS 1.3 with ALPN `h2` on the Flight SQL listener, configured as
  bootstrap values (option, variable, config key) and readable through SQL.
- Clear startup errors for bad certificate and key files.
- `grpc+tls://` in the CLI client, with certificate verification.
- ADBC and the Flight SQL JDBC driver pass `zig build compat` over TLS.

**Non-Goals:**
- See the proposal's "Non-goals": beyond localhost, mutual TLS, TLS 1.2 on
  the server, mixed ports, reloading certificates, skipping verification,
  handshake limits, generating certificates.

## Decisions

### D1. The library: `ianic/tls.zig`, pinned, imported by `server` only

`build.zig.zon` declares `.tls = .{ .url =
"git+https://github.com/ianic/tls.zig#<commit>", .hash = ... }` (through
`zig fetch --save`). The commit is `99a8cd402414f3e42759007d121a08b57e563fbb`
(2026-12-09), the head of `main` when the change was applied; its own
tests pass with Zig 0.17.1 (88 passed, 1 skipped; task 1.1). Reading its
code found the P-521, chain size and PKCS #1 limits that D4 handles. In
`build.zig` the module is built from the dependency's `src/root.zig` with
our `strip` setting and imported by the library module (the project is
one module; only files under `src/server/` import `tls`). `cli` reaches
TLS only through `server`, and `wire` stays std-only.

What it gives us: a TLS 1.3 server (handshake, key schedule, record
layer, key updates, alerts) and a TLS 1.2/1.3 client with chain and host
name verification, ALPN on both sides, and RSA-PSS, ECDSA and Ed25519
keys (on the server: RSA-PSS, ECDSA P-256 and P-384, Ed25519; a P-521
key parses, but the server cannot sign with it, so D4 refuses it). Its API runs over a caller's `std.Io.Reader`/`Writer`
(`tls.server(input, output, opt)`, `tls.client(...)`) and returns a
`Connection` with its own `reader()`/`writer()` interfaces, so it fits
between the socket and `wire.http2` without changes to either.

- **Why not our own:** a TLS server is protocol code where mistakes are
  security holes. The owner rejected writing it unless nothing else fits.
- **Size cost:** not measured (agents do not measure sizes, AGENTS.md).
  The library uses std's crypto (AES-GCM, ChaCha20-Poly1305, X25519,
  P-256/P-384, RSA, Ed25519, SHA-2, X.509 parsing), part of which the
  binary does not use yet. It adds about 8,200 lines of Zig, and the
  owner's spot check gives the number.
- **License and maintenance:** MIT. It had about five active authors in
  2026 and its last commit was on 2026-12-09. It follows Zig releases,
  with a `zig-0.16.x` branch and 0.17 support on `main`. It has no
  releases, which is why the dependency is pinned by commit hash.
- **Risks accepted:** no audit and no fuzz tests of its own. D9 adds fuzz
  tests over its handshake. If it falls behind a Zig release, we carry
  patches until upstream catches up.

Alternatives, all rejected with the owner: Mbed TLS 4.x (CMake-only C,
and its TLS maintenance is uncertain after April 2027), BearSSL (TLS 1.2
only), s2n-tls (needs OpenSSL or AWS-LC), OpenSSL, LibreSSL and BoringSSL
(large), and plaintext behind a proxy.

### D2. Where TLS sits in a connection

`serveConnection` runs the handshake on the connection's task, so a slow
or silent client never blocks `accept`:

```
socket ─► net.Stream.Reader (ciphertext, 32 KiB)  ─┐
                                                    ├─ tls.server(...) ─► tls.Connection
socket ◄─ net.Stream.Writer (ciphertext, 32 KiB)  ─┘        │ reader(32 KiB) / writer(32 KiB)
                                                             ▼
                                                  wire.http2.Connection (unchanged)
```

The ciphertext reader's buffer must hold one TLS record (the library
asserts `input_buffer_len`, about 16.6 KiB), and 32 KiB does. The
cleartext reader and writer get 32 KiB each, as today's buffers do. All
four live on the connection task's stack. They are not counted against
`memory_limit`, which today's buffers are not either. A failed handshake
returns from `serveConnection` before HTTP/2 starts: the stream closes and
nothing is logged. Before the handshake the server peeks at the first
three bytes and closes unless they start a handshake record (content type
22, version 3.x): the library would read a plaintext client's `PRI *
HTTP/2.0` as a record header announcing 8,264 bytes and wait for them,
while the client waits for an answer (found by the test "failed
handshakes"). A connection is in the server's `open` list from its start
(`ready` set once HTTP/2 runs), so `stop` shuts down one still in its
handshake; `GOAWAY` goes to ready connections only.

**Reading and writing from different tasks.** HTTP/2 reads on the
connection's task while call tasks write under `write_lock`.
`tls.Connection` keeps one record cipher per direction, and its shared
`state` field is atomic. The library's commit "harden shutdown, EOF, and
concurrent I/O handling" and its tests of a reader and writer on
different threads say this is supported. Task 1 checks it with a test of
our own: concurrent reads and writes of large bodies, and a key update
the peer starts mid-stream. If that test fails, the fallback is a patch
to the library that we offer upstream. A lock around reads and writes
together does not work, because a read blocks while it waits for the
peer.

**Stopping.** `Server.stop` sends `GOAWAY` through `http2.Connection` (now
encrypted) and shuts the sockets down as before. Sending TLS
`close_notify` is best effort: `tls.Connection.close` runs at the end of
`serveConnection` and its errors are ignored.

### D3. Options, variables, config keys and settings

| | certificate | key |
|---|---|---|
| option of `serve` | `--tls-cert <path>` | `--tls-key <path>` |
| variable | `SCRATCHDB_TLS_CERT` | `SCRATCHDB_TLS_KEY` |
| config file key | `tls_cert` | `tls_key` |
| setting (bootstrap, read-only) | `tls_cert` | `tls_key` |

These names follow `--listen`/`SCRATCHDB_LISTEN`/`listen`.
PostgreSQL names its settings `ssl_cert_file`/`ssl_key_file`, and
ClickHouse `certificateFile`/`privateKeyFile` (from documentation). `tls`
is the current name of the protocol; `ssl` is its old one. Each value is
taken from the highest source that has one, independently of the other,
as `data_dir` is. Only the pair being complete is checked (D5).
`cli/serve.zig` resolves the paths to absolute ones: a relative config
file value against the file's directory (`config.zig`, as `data_dir`), an
option or variable value against the working directory. It stores them in
`Database.serving`, which `settings.View` reads, as it does for `listen`.
The `Source` is per value.

**One port, TLS only.** With TLS, the `flight` listener speaks only TLS.
There is no second port and no sniffing of plaintext versus TLS on one
port. PostgreSQL negotiates TLS on one port through `SSLRequest`, a
Postgres wire feature that gRPC has no counterpart for. ClickHouse uses
separate ports (from documentation). A separate port can be added later
as a second `--listen` entry name (`flight_tls=...`) without breaking
anything.

### D4. Loading the certificate and key

At startup, before `Server.init` binds, `server.tls.load(gpa, io, cert,
key)`:
1. Reads both files whole. A file over 1 MiB is refused as "not a
   certificate/key".
2. Parses the PEM `CERTIFICATE` blocks (DER) and checks that the first
   parses as X.509 (`std.crypto.Certificate.parse`) and that the chain is
   at most 16,000 bytes: the library sends the Certificate message as one
   record of at most 16 KiB, so a longer chain would fail every handshake
   (found reading the code, task 1.1). It parses the key
   with the library's `PrivateKey` parser (PEM `PRIVATE KEY`, PKCS #8:
   RSA, EC, Ed25519; PEM `EC PRIVATE KEY`, SEC 1). The parser has no PKCS
   #1 RSA (`RSA PRIVATE KEY`, found in task 2.1); such a key is refused
   with a hint to convert it (`openssl pkcs8 -topk8 -nocrypt`) rather than
   converted by us. An encrypted PKCS #8 key (`ENCRYPTED PRIVATE
   KEY`) is refused by name, and so is a P-521 key (the library's
   CertificateVerify signs with P-256, P-384, RSA-PSS and Ed25519 only).
3. Checks that the key belongs to the certificate by comparing public
   keys: the EC point derived from the secret with the certificate's
   (both as uncompressed SEC 1), the Ed25519 public key with the
   certificate's 32 bytes, the RSA modulus with the certificate's.
   (Planned as signing and verifying a message; comparing is simpler and
   says the same.) Before the library's key parser runs, `load` walks the
   key's DER itself and checks an EC secret has its curve's length,
   because the parser copies it into a fixed array unchecked. It builds
   the certificate bundle with `Bundle.parseCert` and no clock, because
   std's `addCerts*` drop expired certificates, and the expired-certificate
   warning needs the certificate kept.
4. Compares the certificate's validity with the clock. Outside it, `serve`
   prints the warning line (`warning: the TLS certificate expired on
   YYYY-MM-DD; clients will refuse it`, or `is not valid before ...`).

Errors become `Error [io]: <path>: ...` lines (D5). The parsed chain and
key live in the server's allocator until `Server.deinit`. The library's
`CertKeyPair` holds them, and they are passed to every handshake by
pointer (read only; handshakes on several tasks at once only read them).

### D5. Startup errors and their order

`cli/serve.zig` checks, in this order: usage (exactly one of the pair:
exit 2, naming `--tls-cert` and `--tls-key`), config file faults (exit 1,
`<path>:<line>:`), then the files (exit 1, `Error [io]:`), then binding.
A file error therefore never leaves a listener open, and with a fault in
both files the certificate is reported first. The database is opened
before the files are read, as today, and closed on failure.

### D6. Randomness and time in handshakes

The library takes a `std.Random` and a timestamp per handshake. Each
connection seeds a `std.Random.DefaultCsprng` with 32 bytes from
`io.randomSecure` (the source of the password and tokens) and takes `now`
from `std.Io.Clock.real`. A failed `randomSecure` closes the connection
without a handshake.

### D7. The CLI client

`client.Address` gains `tls: bool`, and `parse` accepts `grpc+tls://`
(port default 50051 as for `grpc://`). `format` writes the scheme back.
`Client.connect` with `tls`:
1. Gets the roots: `--tls-ca`/`SCRATCHDB_TLS_CA` read into a
   `std.crypto.Certificate.Bundle` (`addCertsFromFilePath`; a file with no
   certificate is an error naming the path), else `Bundle.rescan` (the
   system's roots on macOS and Linux).
2. Runs `tls.client` over the stream with `.host` set to the URI's host,
   `.root_ca` the bundle, `.alpn_protocols = &.{"h2"}`, the library's
   default cipher suites (TLS 1.2 and 1.3), and `now` from the real
   clock. Host name checking covers DNS names and IP addresses
   (`Certificate.verifyHostName` matches IP address entries). The library
   sends no server name for an IP host.
3. Builds `http2.Client` over the TLS connection's reader and writer.

Verification failures (`error.TlsCertificate*`, an unknown issuer, a host
mismatch, an expired certificate) become `io` failures `cannot connect to
<uri>: the server's certificate ... (<detail>)`, which contain
`certificate`. Other handshake failures read `cannot connect to <uri>:
TLS handshake failed (<error>)`. A plaintext server answering a ClientHello
closes the connection (HTTP/2 refuses the bytes), which is such a failure.
A TLS server answering the HTTP/2 preface fails the client's first frame
read, the existing "lost connection" failure, which names the URI. No
option skips verification. ADBC has `tls_skip_verify` and JDBC
`disableCertificateVerification`, but for our CLI `--tls-ca` covers
self-signed certificates without teaching users to switch checks off.

`cli/run.zig` reads `--tls-ca` (usage error without `--connect` or with a
`grpc://` URI) and `Io.tls_ca` from `SCRATCHDB_TLS_CA`, which `main.zig`
passes as it passes `SCRATCHDB_PASSWORD`.

As built: the roots are loaded before the socket is opened, so a bad
`--tls-ca` connects to nothing. A `grpc://` client of a TLS server gets
the existing lost-connection failure (`the connection to <uri> was
lost`), since the server closes on the HTTP/2 preface; a `grpc+tls://`
client of a plaintext server gets `TLS handshake failed (the server
closed the connection; does it speak TLS?)`. Both name the URI and are
`io`, as the spec asks.

### D8. Test certificates

`testdata/tls/` holds PEM files written by a new script
`scripts/certs.py` (a `uv` script run by hand, as `scripts/writers.py` is,
and committed; not part of `zig build fixtures`, because new random keys
would change every file on each run). They are:
- `ca.pem`/`ca.key`: a test root;
- `intermediate.pem`, signed by the root;
- `server-ec.pem`/`.key` (P-256), `server-rsa.pem`/`.key` (RSA 2048) and
  `server-ed25519.pem`/`.key`: issued by the root for DNS `localhost` and
  IP `127.0.0.1`, valid 2026-01-01 to 2126-01-01;
- `server-chain.pem`/`.key`: the server certificate signed by the
  intermediate, followed by the intermediate;
- `wronghost.pem`/`.key`: issued for `db.example` only;
- `expired.pem`/`.key`: valid 2000-01-01 to 2001-01-01;
- `other-ec.key`: a second P-256 key;
- `p521.pem`/`.key`: a P-521 pair (refused);
- `server-rsa-pkcs1.key`: `server-rsa.key` in PKCS #1 form (refused);
- `long-chain.pem`: `server-ec.pem` followed by enough intermediates to
  pass 16,000 bytes;
- `encrypted.key`: `server-ec.key` as encrypted PKCS #8.

The script uses the Python package `cryptography` (PyCA; Apache-2.0 or
BSD; the standard X.509 library in Python), pinned. **Confirmed by the
owner as a build-time tool on 2026-12-18.** The alternative is the
`openssl` command line, which macOS ships as LibreSSL with options that
differ from OpenSSL's, so the script would not run the same everywhere.
`testdata/README.md` describes the files. Unit tests embed them through
`unit_fixtures` in `build.zig`.

### D9. Tests

- Unit tests in `src/server/tls.zig` (loading: every key type, chain, each
  error of D4 and the warning) and `src/server/client.zig` (addresses).
- Server tests (`src/server/tests.zig`): a server with TLS on a free port
  and a test client built from `tls.client` + `http2.Client` (the existing
  test client gains a TLS mode). They cover the handshake (TLS 1.3, ALPN
  `h2`), every key type, the chain, plaintext and refusing clients, TLS
  1.2-only and `http/1.1`-only clients, no ALPN, and two clients at once
  (flight-sql "Flight SQL inside TLS").
- The concurrency test of D2: a call that sends a large result while its
  client keeps sending `PING`s and window updates, and a key update from
  the client mid-stream.
- `cli/serve.zig` tests (options, variables, config file, errors,
  settings) and `cli/run.zig` tests (client mode over TLS), as for
  steps 16.1 and 16.6.
- `tests/serve/check.zig`: the built binary starts with `--tls-cert`/
  `--tls-key` and its lines are checked; one bad file exits with code 1.
- Fuzz tests (AGENTS.md: decoders of untrusted input), because the
  library has none: the server handshake (`tls.server` over a fixed reader
  of the fuzz input and a discarding writer, with the test certificate)
  and the cleartext reader after a handshake, with seed inputs captured
  from a real ClientHello. A crash there is a library bug we patch and
  report. As built, one fuzz test covers both: the seeds are the
  library client's ClientHello (captured at test time by running the
  client against an empty reader), that hello followed by records, a cut
  hello and plaintext HTTP/2, and after a handshake that succeeds the
  cleartext reader reads the rest. A real handshake from fuzz bytes is
  out of reach (the client's key share and Finished depend on the
  server's random), so the records after it reach the record header and
  the authentication check, which is all an attacker without the keys
  reaches too.
- `zig build compat`: `scripts/compat.sh` runs both clients twice, once
  plaintext and once against a TLS server (the label `Arrow Flight SQL
  over TLS`). `adbc_test.py` and `FlightJdbcTest.java` take a scheme and
  an optional CA path.

## Risks / Trade-offs

- **Unaudited TLS code** → the library is small and in Zig over std's
  crypto, which the Zig project reviews; we add fuzz tests and pin a
  commit. Step 25 (testing toolkit) can add an external TLS scanner
  (`testssl.sh`) run against `serve`.
- **The library falls behind a Zig release** → it is Zig without
  dependencies, so we can carry patches. The pinned hash makes upgrades
  deliberate.
- **Concurrent read and write** (D2) → tested first (task 1). The fallback
  is a patch.
- **No handshake timeout** → a client that connects and sends nothing
  holds one task and 128 KiB of stack buffers until it disconnects. That
  is acceptable on localhost, and step 19 adds limits.
- **TLS 1.3 only** → old clients with only TLS 1.2 cannot connect. ADBC
  (grpc-go) and JDBC (Netty on JDK 11+) speak 1.3.

## Migration Plan

Nothing changes without the new options: plaintext servers and
`grpc://` clients behave as before. The usage error for `grpc+tls://`
becomes the feature.

## Open Questions

None.
