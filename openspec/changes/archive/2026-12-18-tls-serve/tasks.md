## 1. The library

- [x] 1.1 `zig fetch --save git+https://github.com/ianic/tls.zig#<commit>` (head of `main`; 99a8cd4 or newer), read the code at that commit (handshake, record layer, PEM and key parsing), and run its own tests with Zig 0.17.1; note the commit and the results in `design.md` D1
- [x] 1.2 `build.zig`: the `tls` module as an import of `server` only (`strip` as every module); `zig build` and `zig build unit` pass unchanged
- [x] 1.3 The concurrency test of design D2 (`src/server/tests.zig`): over a socket pair, a TLS server connection read on one task and written on another while the client sends `PING`s and window updates and starts a key update mid-stream; a large body arrives intact. If it fails, stop and record the finding under this task

## 2. Test certificates

- [x] 2.1 `scripts/certs.py` (uv script, `cryptography` pinned; confirmed 2026-12-18, design D8): writes every file of design D8 into `testdata/tls/`; run it, commit the files, describe them in `testdata/README.md`
- [x] 2.2 `build.zig`: add the `testdata/tls/` files the unit tests embed to `unit_fixtures` (none needed: the TLS tests read `testdata/tls/` by path, as other unit tests read `testdata/`, since the repository root is their working directory)

## 3. Tests first

- [x] 3.1 `src/server/tls.zig` unit tests: loading EC, RSA and Ed25519 pairs and the chain; errors for a missing file, a key as certificate, a certificate as key, an encrypted key, a key of another certificate (`server-rsa.key`, `other-ec.key`), a P-521 pair, a chain over 16,000 bytes, a PKCS #1 RSA key (hint), with the path, `certificate`, `key` and `does not match` in the messages; the warning text for `expired.pem` (`2001-01-01`)
- [x] 3.2 Server tests (`src/server/tests.zig`, a TLS mode of the test client): server "A TLS server" (TLS 1.3, ALPN `h2`), "RSA and Ed25519 keys", "A chain with an intermediate certificate", "A plaintext client of a TLS server", "A client that refuses the certificate", "TLS 1.2 and other ALPN protocols"; flight-sql "Flight SQL inside TLS"
- [x] 3.3 `src/cli/serve.zig` tests: server "A TLS server" (the lines on stderr), "From the variables and the config file", "The option wins", "Plaintext without a certificate", "Only one of certificate and key", "Missing and unreadable files", "Files of the wrong kind", "A key of another certificate", "An expired certificate", "A config file fault"; "Serve command": "Server options without serve" with `--tls-cert` and `--tls-key`; "Server password": the `grpc+tls://` hint with a generated and an environment password; sql-admin "Paths of a TLS server", "A plaintext server"
- [x] 3.4 SQL logic tests (`tests/slt/sql-admin/`): update the files covering "Listing settings" ("SHOW ALL", "Sources and scopes") and "Bootstrap settings" ("No listener", "Listed in SHOW ALL", "Read-only") with the rows and messages of `tls_cert` and `tls_key`
- [x] 3.5 `src/cli/run.zig` tests: cli-shell "A query over TLS" (`127.0.0.1` and `localhost`), "Trusted roots from the variable", "A certificate the system does not trust", "A certificate for another host", "An expired certificate", "Scheme and server disagree", "A file of trusted roots that is no certificate", "The shell over TLS", "Usage errors" (the `--tls-ca` cases; `grpc+tls://` no longer among them)
- [x] 3.6 `src/server/client.zig` unit tests: `Address.parse` of `grpc+tls://` (with and without port, IPv6 in brackets) and its `format`
- [x] 3.7 Fuzz tests with seed inputs (design D9): the server handshake over fuzz input, and the cleartext reader after a handshake
- [x] 3.8 `tests/serve/check.zig`: the built binary with `--tls-cert`/`--tls-key` prints `(Arrow Flight SQL over TLS)` and `grpc+tls://`; with a missing key file it exits with code 1 and no `listening on` line

## 4. The server

- [x] 4.1 `src/server/tls.zig`: `load` (design D4: read, PEM, X.509, key, the signature check, the validity warning), the `CertKeyPair` kept until `Server.deinit`; exported from `src/server.zig`
- [x] 4.2 `src/server.zig`: `Server.init` takes an optional TLS pair; `serveConnection` runs the handshake on the connection task (design D2, D6: CSPRNG seeded from `randomSecure`, real clock, ALPN `h2`, TLS 1.3 suites) and gives HTTP/2 the TLS reader and writer; a failed handshake closes quietly; `close_notify` at the end, errors ignored
- [x] 4.3 `src/session/settings.zig`: settings `tls_cert` and `tls_key` (bootstrap, read-only naming `--tls-cert`/`--tls-key`, descriptions, values and sources from `Database.serving`); `src/session/config.zig`: the keys `tls_cert` and `tls_key` (strings, resolved against the file's directory)
- [x] 4.4 `src/cli/serve.zig`: options `--tls-cert`/`--tls-key` (and `=` forms), `Io` fields for the variables (`main.zig` reads `SCRATCHDB_TLS_CERT`/`SCRATCHDB_TLS_KEY`), the order of design D5, the lines on stderr; `cli/run.zig`: both options are usage errors without `serve`; help texts

## 5. The client

- [x] 5.1 `src/server/client.zig`: `Address.tls`, `grpc+tls://` parsing and formatting; `Client.connect` over `tls.client` with the roots of design D7 and the failure messages
- [x] 5.2 `src/cli/run.zig`: `--tls-ca` (and `=`), `Io.tls_ca` from `SCRATCHDB_TLS_CA` (`main.zig`), its usage errors, the shell's first line with the `grpc+tls://` form

## 6. Compatibility

- [x] 6.1 `tests/compat/adbc_test.py` and `FlightJdbcTest.java`: a scheme argument and an optional CA path (ADBC `adbc.flight.sql.client_option.tls_root_certs`, JDBC `useEncryption=true&tlsRootCerts=`)
- [x] 6.2 `scripts/compat.sh`: run both clients against a plaintext server and against a TLS server with `testdata/tls/server-ec.pem`; `zig build compat` passes (JDK on `PATH` first, as AGENTS.md says)

## 7. Documentation

- [x] 7.1 `README.md`: TLS for `serve` (options, variables, config keys), `grpc+tls://` and `--tls-ca` for the CLI, a note that clients need the CA of a private certificate
- [x] 7.2 `AGENTS.md`: "Dependencies" row for `tls.zig` (version = commit, used for, size cost left to the owner's spot check); `src/server/` in "Repository layout" (`tls.zig`); prerequisites of `scripts/certs.py`; engine notes item 36 (TLS in a connection); client protocol notes from compat (ADBC and JDBC TLS options, anything found)
- [x] 7.3 `ARCHITECTURE.md`: the server's connection layers with TLS; the module table (`server` imports `tls`); "Where the planned parts attach": step 16.7 done
- [x] 7.4 `testdata/README.md`: the files of `testdata/tls/` (task 2.1)

## 8. Verification

- [x] 8.1 `zig build check` passes
- [x] 8.2 `openspec validate tls-serve --strict` passes
- [ ] 8.3 After archiving: update the Purpose of `openspec/specs/server/spec.md` (TLS is no longer "step 16.7") and of `flight-sql` (steps covered); `ROADMAP.md` step 16.7 done, step 17 next, the "TLS for `scratchdb serve`" row trimmed to what step 18 still needs
