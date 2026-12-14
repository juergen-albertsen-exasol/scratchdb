## Why

scratchdb can only be used from its own CLI. Programs (Python, Go, Java,
R, and agents that run code) need a programmatic interface, and the one
the architecture names is Arrow Flight SQL: ADBC drivers and the Flight
SQL JDBC driver speak it, and results arrive as Arrow batches without
conversion. Step 16.1 brings the server: `scratchdb serve`, and enough of
Flight SQL that ADBC connects, authenticates and runs queries.

## What Changes

- **`scratchdb serve`** starts a server in the foreground and serves the
  database until SIGINT or SIGTERM, then closes connections and the
  database and exits 0. It needs a data directory (`--data-dir`,
  `SCRATCHDB_DATA_DIR` or a config file's `data_dir`) unless `--memory`
  is given, so a server never loses data silently.
- **`--listen flight[=[127.0.0.1:]<port>]`** (also `SCRATCHDB_LISTEN` and
  the config key `listen`), default port 50051, `0` for a free port;
  listening on 127.0.0.1 only until users exist (step 20). The bound port
  is readable as the bootstrap setting `flight_port` (`NULL` without a
  server), the given list as `listen`.
- **Server password**: the single user `scratchdb`; the password comes
  from `SCRATCHDB_PASSWORD` or is generated and printed in a connection
  hint at startup, and is never readable through SQL.
- **Flight SQL**, over our own HTTP/2 (frames, flow control, HPACK),
  gRPC framing, protobuf and Arrow IPC:
  - `Handshake` with Basic credentials returns a bearer token; each token
    is a session (`SET` per token, tables and `SET GLOBAL` shared);
    `CloseSession` ends it.
  - Statement queries: `GetFlightInfo` with `CommandStatementQuery`
    returns the schema and a single-use ticket; `DoGet` sends the rows
    as Arrow record batches. Statements without rows (DDL, `INSERT`)
    take effect at `GetFlightInfo`.
  - Arrow result types for every SQL type (`VARCHAR` as `Utf8`, `BYTEA`
    as `Binary`, never view types; `INTERVAL` as `month_day_nano`).
  - Errors as gRPC status codes derived from the error category, with the
    `Error [<category>]:` message.
  - `GetSqlInfo` (server name, version, transactions `NONE`, ...), which
    ADBC asks for when it connects; other commands fail with
    `UNIMPLEMENTED` naming the command.
- **Results are collected, then sent**: a statement runs under the
  database lock as on the CLI, and `DoGet` sends its collected result
  after the lock is released, so a slow client holds up only itself
  (deviation from the reference "Streamed results", decided 2026-12-14;
  step 16.2 streams while the query runs).
- **Sessions of several connections** interleave statement by statement.
- **`LOAD` is refused on the server** (decided 2026-12-14) until step 23
  brings `allow_extension_loading`.
- **CLI**: `serve` as a subcommand; `--listen` and `--memory` without
  `serve`, and `-c`/`--format` with it, are usage errors (exit 2).

Not part of this change (non-goals): streaming results while the query
runs and queries of several sessions at the same time (step 16.2);
statement updates (`DoPut`), prepared statements and parameters (step
16.3; until then the Flight SQL JDBC driver, which prepares every
statement, does not work); metadata calls (`GetCatalogs`, `GetTables`,
..., step 16.4); bulk ingest (step 16.5); the CLI as a Flight SQL
client (step 16.6); TLS (step 16.7); session expiry; query
cancellation; Flight SQL transactions and Substrait; listening beyond
127.0.0.1 (step 20).

## Capabilities

### New Capabilities

- `server`: `scratchdb serve`, `--listen`, listening on localhost only,
  the database it opens (`--data-dir` or `--memory`), the server
  password, startup lines and shutdown, `LOAD` refused.
- `flight-sql`: handshake and bearer tokens, a session per token,
  statement queries, sending results, Arrow result types, errors as gRPC
  status, server information, unsupported commands, ADBC compatibility.

### Modified Capabilities

- `sql-admin`: "Bootstrap settings" (added: `flight_port` and `listen`).
- `cli-shell`: "Single binary" (the usage names `serve`, `--listen` and
  `--memory`; their usage errors).

## SQL surface

The read-only bootstrap settings `flight_port` (the bound port, `NULL`
without a server) and `listen` (the `--listen` value). No new statements
or functions; every statement the CLI accepts runs over Flight SQL except
`LOAD`.

## Dependencies

None. HTTP/2, HPACK, gRPC framing, protobuf, flatbuffers and Arrow IPC
are our own code (HTTP/2 decided 2026-12-14 in `ROADMAP.md`; `nghttp2`
rejected). Zig's standard library provides sockets (`std.Io.net`),
base64 and random bytes.

## Impact

- New directories `src/wire/` (HTTP/2, HPACK, gRPC framing, protobuf,
  flatbuffers, Arrow IPC; imports only `std`, so the step 16.6 client
  reuses it) and `src/server/` (the server, tokens and sessions, Flight
  SQL dispatch, results to Arrow; imports `session`, `exec`, `plan`,
  `types`, `wire`), imported by `cli`.
- `src/cli/run.zig`: the `serve` subcommand and its options;
  `src/main.zig`: signal handling and `SCRATCHDB_PASSWORD`/`SCRATCHDB_LISTEN`.
- `src/session/settings.zig`: `flight_port`, `listen`; `Database` holds
  the bound port and refuses `LOAD` when it serves.
- `scripts/compat.sh` and `tests/compat/adbc_test.py`: the ADBC part this
  step supports (queries, DDL through statement queries, errors); the
  JDBC part waits for step 16.3.
- `tests/slt/sql-admin/bootstrap_settings.slt`: the `server` label
  becomes supported.
- `AGENTS.md` (layout, import direction, engine and client protocol
  notes), `ARCHITECTURE.md` (modules, interfaces), `README.md` (`serve`).
