## 1. Spike and fixtures

- [ ] 1.1 Spike (design Risks): a throwaway HTTP/2 + gRPC server that logs every frame, header and method ADBC's Python DB-API sends for `connect`, `execute("SELECT 1")`, `fetchall()` and `close()`; record in `design.md` ("Found during implementation") which calls ADBC makes at connect (expected: `Handshake`, `GetSqlInfo`), its SETTINGS and window sizes, and the `GetSqlInfo` union member it reads for `FLIGHT_SQL_SERVER_TRANSACTION` (design D9); fix the spec first if ADBC needs a call this change leaves out
- [ ] 1.2 `scripts/fixtures.py` writes Arrow IPC streams with pyarrow into `testdata/arrow/` (one per type of the spec's table, with NULLs; nested types; a `GetSqlInfo`-shaped dense union) and the protobuf bytes of Flight messages (`FlightInfo`, `Ticket`, `FlightData`, `HandshakeRequest`, `Any` with `CommandStatementQuery`) from pyarrow's Flight classes; describe them in `testdata/README.md`; add the unit fixtures to `unit_fixtures` in `build.zig`

## 2. Tests first

- [ ] 2.1 Unit tests in `src/wire/`: frames of every type (encode, decode, bad lengths); HPACK with the RFC 7541 Appendix C examples (C.2 to C.6), dynamic table eviction and size updates; Huffman over all 256 byte values, padding errors; gRPC framing, trailers and `grpc-message` percent-encoding; protobuf reader and writer against the fixture bytes of 1.2; flatbuffers builder and reader; Arrow IPC writer → reader round trips of every type, and the reader over the pyarrow fixtures
- [ ] 2.2 Fuzz tests with seed inputs: frame parser, HPACK decoder, protobuf reader and the `flight.zig` decoders, flatbuffer and IPC reader
- [ ] 2.3 Server tests in `src/server/tests.zig` (in-process server on port 0, test client from `wire`), flight-sql: "Two clients at once", "A connection that is no HTTP/2", "A request too large"; "Successful handshake", "Credentials without padding", "Two handshakes, two tokens", "Wrong password", "Unknown user", "Malformed credentials", "Call without a token", "Unknown token", "Basic credentials on a statement call"
- [ ] 2.4 Server tests, flight-sql: "Settings persist across calls of one token", "Settings are per token", "Tables are shared", "Global settings reach open sessions", "A transaction across calls", "Close the session", "Closing rolls back"
- [ ] 2.5 Server tests, flight-sql: "Query", "Empty result", "DDL through a statement query", "Insert through a statement query", "Ticket redeemed twice", "Ticket of another session", "A ticket that was never issued", "Several statements", "No statement"; "Large result", "Long strings", "Error while the query runs", "Another session runs while a result is held"
- [ ] 2.6 Server tests, flight-sql: "Scalar types", "Small integers, floats and bytes", "Dates and times", "An interval too long for nanoseconds", "UUID", "Table column of type VARCHAR", "Nested types", "Column names"; "Error categories as status codes", "Constraint errors", "Conflict errors", "Resources errors"; "Server name and transactions", "All information", "Unknown ids"; "Substrait plan", "Transactions", "A command of a later step", "An unknown command"
- [ ] 2.7 Server tests, server and sql-admin: "Start and query" (on port 0; the default port in 2.9), "Data directory from the variable" and "--memory wins over the variable" (through `server.run`'s options), "LOAD over Flight SQL", "A missing file is not opened", "Password not in settings", "Ports of the running server", "The default port" (skipped when 50051 is taken, with a message)
- [ ] 2.8 `cli.run` tests in `src/cli/run.zig`: cli-shell "Help", "Help of serve", "A missing --listen value"; server "Command option with serve", "Server options without serve", "Stray argument", "Neither a data directory nor --memory", "--memory with --data-dir"; "Every protocol off", "Unknown protocol name", "Duplicate protocol", "Bad port", "Empty entry", "Other host rejected"; a fault in the config key `listen` reported with `<path>:<line>:` (exit 1)
- [ ] 2.9 Process checks `tests/serve/check.zig`, run by `zig build unit` against the built binary: "Start and query" on 50051 (skipped with a message when taken), "Stop with a signal", "Stop with Ctrl-C", "The data directory is closed at the end", "Data directory held by another process", "A chosen port", "Default port for an entry without a port" (skipped when taken), "From the variable and the config file", "Explicit localhost host", "Port already taken", "Not reachable on other addresses", "Generated password", "A new password per start", "Password from the environment", "Empty password variable"
- [ ] 2.10 `tests/slt/sql-admin/bootstrap_settings.slt`: "No listener" (`flight_port`, `listen`, `current_setting`), "Listed in SHOW ALL", "Read-only" (all four statements); remove the `onlyif server` lines; spec comment names the `sql-admin` requirement
- [ ] 2.11 `tests/compat/adbc_test.py` and `scripts/compat.sh`: the "ADBC from Python" scenario of this step (no parameters, metadata or ingest; the rest of the script kept for steps 16.3 to 16.5 behind a note), `serve --memory --listen flight=0`; the JDBC part switched off until step 16.3 with a message saying so

## 3. Protocols (`src/wire/`)

- [ ] 3.1 `src/wire.zig` with its `//!` doc comment; `build.zig`: the module (imports only `std`), `strip` as every module (pitfall)
- [ ] 3.2 `protobuf.zig` and `flight.zig` (design D4)
- [ ] 3.3 `huffman.zig` (comptime decode table) and `hpack.zig` (design D3)
- [ ] 3.4 `http2.zig`: frames, connection state machine for both roles, streams, flow control, SETTINGS/PING/GOAWAY/RST_STREAM, the bounds and abuse limits of design D2
- [ ] 3.5 `grpc.zig`: request validation, message framing with the 256 MiB limit before allocation, responses, trailers-only errors (design D3)
- [ ] 3.6 `flatbuffers.zig` and `arrow.zig`: types, arrays, IPC writer and reader, encapsulated schema for `FlightInfo` (design D4)

## 4. Server (`src/server/`)

- [ ] 4.1 `session/listen.zig`: the `--listen` parser and normal form; settings `flight_port` and `listen` (bootstrap, `--listen` in the read-only message, config key `listen`); `Database.serving`; `LOAD` refused when serving (design D10, D11)
- [ ] 4.2 `src/server.zig` with its `//!` doc comment; `results.zig`: `Result` to Arrow arrays, batch cutting at 4 MiB, the `INTERVAL` check (design D7)
- [ ] 4.3 `sessions.zig`: registry, handshake, tokens, held results, `CloseSession` (design D5)
- [ ] 4.4 `flight_sql.zig`: `GetFlightInfo`/`DoGet` for statement queries, errors to status, unsupported calls (design D6, D8); `sql_info.zig` (design D9)
- [ ] 4.5 `server.zig`: bind, accept loop, connection and call tasks, write mutex and flow-control waits, `stop` with the one-second grace (design D2, D10)
- [ ] 4.6 `cli/run.zig`: the `serve` subcommand, its options and usage; `main.zig`: `SCRATCHDB_PASSWORD`, `SCRATCHDB_LISTEN`, signal handlers through a pipe (design D10)
- [ ] 4.7 `src/slt.zig`: add `server` to `SessionEngine.supported`; `build.zig`: `tests/serve/check.zig` in the unit step
- [ ] 4.8 Run `zig build compat` (ADBC part) and fix what it finds; record findings in `design.md` and, where a client quirk, in "Client protocol notes" of `AGENTS.md`

## 5. Docs

- [ ] 5.1 `AGENTS.md`: repository layout (`src/wire/`, `src/server/`, `tests/serve/`), import direction, the `server` label as supported, engine notes (how a Flight SQL call runs), client protocol notes from 1.1 and 4.8, "Building and testing" (`zig build compat` no longer waits for `serve`)
- [ ] 5.2 `ARCHITECTURE.md`: modules (diagram and table), interfaces (the server and its tasks), "Where the planned parts attach" (16.2 to 16.7)
- [ ] 5.3 `README.md`: `scratchdb serve`, connecting with ADBC
- [ ] 5.4 `ROADMAP.md`: 16.1 stays in progress until archiving, then done with the archive link and 16.2 `next`; remove the "Decided" rows this change captures (`LOAD` on the server, `--listen` stays, HTTP/2)

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate flight-sql-server --strict` passes
- [ ] 6.3 `zig build compat` passes (ADBC)
- [ ] 6.4 `zig build unit --fuzz=5K` runs the new fuzz tests once as a quick look (the long run is nightly CI)
