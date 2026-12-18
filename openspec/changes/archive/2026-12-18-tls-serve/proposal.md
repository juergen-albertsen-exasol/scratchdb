## Why

`scratchdb serve` speaks Flight SQL in plaintext, so the server password
(sent with Basic authentication at the handshake), bearer tokens and every
result cross the connection unencrypted. Step 18 opens listening beyond
localhost, and only with TLS (ROADMAP.md, "TLS for `scratchdb serve`" under
"Decided"), so the server needs TLS first. This is step 16.7.

## What Changes

- `scratchdb serve` speaks TLS 1.3 when it is given a certificate and a
  private key: `--tls-cert <path>` and `--tls-key <path>`, else the
  variables `SCRATCHDB_TLS_CERT` and `SCRATCHDB_TLS_KEY`, else the config
  file keys `tls_cert` and `tls_key`. Without them it speaks plaintext as
  before (TLS is off by default, decided 2026-12-18). With them the Flight
  SQL listener speaks only TLS, offering ALPN `h2` as gRPC clients require.
  Its lines on stderr say so: `listening on 127.0.0.1:<port> (Arrow Flight
  SQL over TLS)` and `connect: grpc+tls://127.0.0.1:<port> (...)`.
- Certificates and keys are PEM files: a certificate chain of at most
  16,000 bytes, and an RSA, ECDSA (P-256, P-384) or Ed25519 key. A missing or unreadable file,
  a file that is not PEM, a key of another kind, or a key that does not
  belong to the certificate stops `serve` before it listens (`Error
  [io]:`, exit code 1). Giving only one of the two is a usage error (exit
  code 2). An expired certificate starts the server with a warning.
- Two new read-only bootstrap settings, `tls_cert` and `tls_key`: the
  absolute paths `serve` uses, or NULL without TLS or without a server.
  The key itself is never readable through SQL.
- A failed TLS handshake (a plaintext client, a client that rejects the
  certificate) closes that connection only; the server goes on.
- The CLI client connects to `grpc+tls://host:port` (until now a usage
  error) and checks the server's certificate and host name against the
  operating system's trusted roots, or against the PEM roots named by the
  new option `--tls-ca <path>` (or `SCRATCHDB_TLS_CA`), for a server with
  its own or a self-signed certificate.
- `zig build compat` runs ADBC and the Flight SQL JDBC driver over TLS as
  well as over plaintext.
- New dependency `ianic/tls.zig` (MIT, pure Zig over the standard
  library's crypto, no dependencies of its own), pinned by commit hash in
  `build.zig.zon`, imported by the `server` module only. **Confirmed by the
  project owner on 2026-12-18.** Its size cost has not been measured
  (agents do not measure sizes, AGENTS.md); as it builds on std's crypto,
  a small cost is expected and is left to the owner's spot check.

## SQL surface

The settings `tls_cert` and `tls_key` (scope `bootstrap`, read-only),
visible through `SHOW`, `SHOW ALL`, `current_setting` and
`information_schema.settings`. Everything else is process bootstrap
(options, variables, config file keys), which AGENTS.md exempts, readable
through these settings.

## Non-goals

- Listening beyond localhost, and refusing plaintext there (step 18, as
  decided).
- Client certificates (mutual TLS) and signing in by certificate (steps
  18 and 29).
- TLS 1.2 on the server (`tls.zig` serves TLS 1.3 only; every Flight SQL
  client we test supports 1.3).
- Plaintext and TLS on one port, or a second, TLS-only port.
- Reloading certificates while running (restart the server).
- A client option that skips certificate verification.
- Handshake timeouts and limits on handshakes in progress (step 19,
  "Server limits").
- Generating certificates (no X.509 writer; users bring their own or use
  `openssl`/`mkcert`).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `server`: a new requirement "TLS" (options, variables and config keys,
  certificate and key loading, startup errors, the lines on stderr, failed
  handshakes); "Serve command" and "Server password" mention the TLS forms
  of their lines; "Listen on localhost only" stays.
- `flight-sql`: "Flight SQL over gRPC" allows TLS with ALPN `h2`; "Client
  compatibility" adds ADBC and JDBC over TLS.
- `cli-shell`: "Client mode" accepts `grpc+tls://` and adds `--tls-ca`.
- `sql-admin`: the settings `tls_cert` and `tls_key` in the settings list.

## Impact

- `build.zig.zon`, `build.zig`: the `tls` dependency, imported by `server`.
- `src/server.zig`: the listener wraps each accepted stream in a TLS
  connection on the connection's task before HTTP/2; certificate and key
  loading and checks.
- `src/server/client.zig`: `grpc+tls://` addresses, the TLS client.
- `src/cli/serve.zig`, `src/cli/run.zig`: the options and variables.
- `src/session/settings.zig`, `src/session/config.zig`: the settings and
  config keys.
- `scripts/fixtures.py`, `testdata/tls/`: test certificates and keys.
- `scripts/compat.sh`, `tests/compat/`: runs over TLS.
- `tests/serve/check.zig`: process checks of the TLS start.
- Docs: `README.md`, `AGENTS.md` ("Dependencies", notes), `ARCHITECTURE.md`.
