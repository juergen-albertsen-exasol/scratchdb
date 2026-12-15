## Context

The only interface today is the CLI (`src/cli/run.zig`), which opens one
`Database` (in memory, or on a data directory) and runs statements through
`Session.execute`. That call holds `Database.lock` for the whole
statement and returns a collected `Result` (columns, batches in their own
arena) or a `Failure` (category, message, hint); sessions on several
threads interleave statement by statement (design D6 of transactions).
Vectors keep Arrow's memory layout where it is cheap (validity bitmaps,
offsets), but differ from it where the engine needs to: booleans are
bytes, strings are views, lists are list views (offsets and sizes),
constants are one value, decimals are `i64` or `i128`, UUIDs are stored
with the top bit flipped.

Flight SQL is gRPC: HTTP/2 with HPACK headers, 5-byte gRPC message
framing, protobuf messages (`Flight.proto`, `FlightSql.proto`), Flight
SQL commands packed as `google.protobuf.Any`, and results as Arrow IPC
messages (flatbuffers metadata plus body buffers) in `FlightData`.
Nothing of that exists in the repository, and the owner decided
(2026-12-14) that HTTP/2 is our own code, as gRPC framing, protobuf and
Arrow IPC are anyway.

Decided before this change (`ROADMAP.md`): step 16 split into 16.1 to
16.7; `--listen` kept from the archive `2026-11-30-flight-sql` (its
design D2); `LOAD` refused on the server; results collected, then sent;
`serve` needs `--data-dir` or `--memory` ("Opening a database"). The
archive `2026-11-30-flight-sql` (the Rust implementation) holds the
behaviour decisions this change keeps: tokens and sessions (its D4),
errors to status codes (D8), `GetSqlInfo` (D9), unsupported calls
(D10), view types never sent (D7), compatibility tests (D11).

## Goals / Non-Goals

Goals: ADBC connects, authenticates and runs any statement the CLI runs;
results reach clients with the Arrow types of the spec; several clients
at once without one slow client holding up the others; the protocol code
reusable by the step 16.6 client; every per-connection resource bounded.

Non-goals: see the proposal. In particular, statements still run one at
a time per database (step 16.2), and only cleartext HTTP/2 (step 16.7).

## Decisions

### D1: Two new directories: `src/wire/` (protocols) and `src/server/` (the server)

- `src/wire/` imports only `std`, like `types` and `extension`:
  - `http2.zig`: frames, the connection state machine for both roles
    (server here, client for tests now and the CLI in step 16.6),
    streams, flow control, SETTINGS, PING, GOAWAY, RST_STREAM;
  - `hpack.zig` and `huffman.zig`: header compression;
  - `grpc.zig`: message framing, request and response headers,
    trailers, status codes, `grpc-message` percent-encoding;
  - `protobuf.zig`: a reader and writer of the wire format (varints,
    length-delimited fields, skipping unknown fields);
  - `flight.zig`: the Flight and Flight SQL messages we use, as Zig
    structs with explicit field numbers, and `Any` packing;
  - `flatbuffers.zig`: a builder (back to front, vtables) and a reader
    (bounds-checked tables);
  - `arrow.zig`: Arrow types, fields and arrays at the Arrow level
    (buffers, children; no SQL types), and the IPC writer and reader of
    schema and record batch messages (metadata version V5,
    little-endian, no dictionaries, no body compression).
- `src/server/` imports `session`, `exec`, `plan`, `types` and `wire`:
  - `server.zig`: listening, the accept loop, connections, shutdown;
  - `sessions.zig`: tokens, sessions, held results (D5);
  - `flight_sql.zig`: dispatch of calls and commands (D6);
  - `results.zig`: `Result` batches to Arrow arrays (D7);
  - `sql_info.zig`: the `GetSqlInfo` result (D9);
  - `tests.zig`: in-process tests over sockets (D12).
- `cli` imports `server` for the `serve` subcommand. Import direction:
  `wire` is a leaf; `session` ← `server` ← `cli`.

Why not one directory: the step 16.6 client needs HTTP/2, gRPC, protobuf
and Arrow IPC without the server's session handling, and the protocol
code depends on nothing of ours, so it stays testable and fuzzable alone.
Why not generated code (protoc, flatc): both are build-time tools that
would need the owner's confirmation, and we use about twenty protobuf
messages and two flatbuffer tables (`Schema`/`Field`/`Message`/
`RecordBatch`); hand-written structs are smaller than a generator's
runtime.

### D2: Connections as `std.Io` tasks; calls on tasks of their own

`serve` binds `127.0.0.1:<port>` with `std.Io.net.IpAddress.listen`
(`reuse_address` on, so a restart does not wait for `TIME_WAIT`), then
accepts in a loop on the main task. Each accepted connection runs on a
task of `std.Io.Group` (`concurrent`; with `std.Io.Threaded` a thread
each), so a connection that waits on the database lock or a slow client
blocks nobody else.

A connection's task reads frames and drives `http2.Connection`. When a
request stream has its headers and its whole message (`END_STREAM`),
the call runs on a task of its own, so a long `DoGet` on one stream does
not stop a `Handshake` on another stream of the same connection (gRPC
clients multiplex calls). Frames are written under a per-connection
write mutex; a sender waiting for flow-control window waits on a
`std.Io.Condition` that `WINDOW_UPDATE` frames signal.

Bounds per connection, advertised in our SETTINGS where HTTP/2 has a
setting:
- `MAX_CONCURRENT_STREAMS` 64; more streams are refused with
  `RST_STREAM(REFUSED_STREAM)`;
- `MAX_HEADER_LIST_SIZE` 16 KiB, HPACK dynamic table 4 KiB;
- `MAX_FRAME_SIZE` 16 KiB for frames we receive (we send up to the
  peer's);
- a request message of at most 256 MiB (client notes in `AGENTS.md`:
  ADBC sends a whole ingest batch as one message), checked against the
  gRPC length prefix before anything is allocated (`RESOURCE_EXHAUSTED`,
  then the stream is reset; the connection stays);
- an initial stream window of 1 MiB and a connection window of 16 MiB,
  replenished with `WINDOW_UPDATE` as message bytes are consumed;
- abuse limits: more than 1,000 `RST_STREAM`s, `PING`s or `SETTINGS`
  frames received in 10 seconds (the 2023 "rapid reset" pattern) end the
  connection with `GOAWAY(ENHANCE_YOUR_CALM)`.

A protocol error (no client preface, a malformed frame, an HPACK error,
a frame on a closed stream where RFC 9113 calls it a connection error)
ends the connection with `GOAWAY(PROTOCOL_ERROR or COMPRESSION_ERROR)`
and closes the socket; other connections are untouched. Only HTTP/2 with
prior knowledge is accepted: an HTTP/1.1 request is answered by closing
the connection (no `h2c` upgrade, no server push, priorities ignored).

Alternatives: one thread per connection handling its calls in order.
Rejected: gRPC clients send concurrent calls on one connection, and a
`DoGet` waiting for window would hold up everything else on it. An
event loop of our own over `poll`/`kqueue`: rejected, since `std.Io`
already gives tasks, and the engine uses `std.Io` for its parallel
regions.

### D3: HPACK and gRPC framing

The HPACK decoder implements RFC 7541 completely: the static table, the
dynamic table (bounded by our 4 KiB setting; a size update above it is
a `COMPRESSION_ERROR`), integer and string literals, and Huffman
decoding (a decode table generated at comptime from the code table of
RFC 7541 Appendix B; a padding of more than 7 bits or an EOS symbol is
an error). The encoder writes literal fields without indexing, with a
static-table name index where one exists, and no Huffman coding: our
response headers are few and short, and a decoder must accept that.

gRPC (`grpc.zig`): requests must be `POST` with `content-type:
application/grpc` (with or without `+proto`) and `te: trailers`; the
path names the method (`/arrow.flight.protocol.FlightService/<Method>`).
A message is a compressed flag (only 0 accepted; 1 is `UNIMPLEMENTED`,
since we advertise no `grpc-accept-encoding`) and a big-endian length.
Responses are headers (`:status 200`, `content-type:
application/grpc`), messages, and trailers with `grpc-status` and, for
errors, `grpc-message` (percent-encoded as gRPC specifies). A call that
fails before any message is a trailers-only response. `grpc-timeout`
is ignored (no cancellation in this step).

### D4: Protobuf, flatbuffers and Arrow IPC

Protobuf: `protobuf.Reader` yields (field number, wire type, value) and
skips unknown fields; `protobuf.Writer` appends to a byte list. Each
message in `flight.zig` has `decode` and `encode` written against them
(`HandshakeRequest`/`Response`, `FlightDescriptor`, `FlightInfo`,
`FlightEndpoint`, `Ticket`, `FlightData`, `Action`, `Result`,
`CloseSessionRequest`/`Result`, `Any`, and the Flight SQL commands
`CommandStatementQuery`, `TicketStatementQuery`, `CommandGetSqlInfo`).
Decoding never trusts a length: every length is checked against the
remaining bytes (fuzzed).

Arrow IPC (`arrow.zig`): a schema message (fields with names,
nullability, types, children, custom metadata for
`ARROW:extension:name`) and record batch messages (field nodes with
length and null count, buffers with offsets into the body, 8-byte
aligned). `FlightInfo.schema` holds the encapsulated schema message
(continuation marker `0xFFFFFFFF`, length, flatbuffer, padding); each
`FlightData` carries one message's flatbuffer in `data_header` and its
body in `data_body`, the first one the schema. The reader decodes the
same messages back into arrays (bounds-checked; tests now, the 16.6
client and 16.5 ingest later). Only the types of the spec's table are
written and read (plus `UInt32` and dense unions for `GetSqlInfo`, D9).

### D5: Tokens, sessions and held results

`sessions.Registry` (in the server; guarded by a `std.Io.Mutex`) maps a
token to an `Entry`: a `Session` of the database, a mutex that calls of
the token take for the whole call (a `Session` is used by one call at a
time; ADBC may issue two calls of one token on two streams), held
results, and a reference count (the registry holds one, each running
call one).

- `Handshake`: reads `authorization: Basic <b64>` (base64 with or
  without padding, client notes in `AGENTS.md`), splits at the first
  `:`, checks the user (`scratchdb`) and compares the password in
  constant time (`std.crypto.timing_safe.eql` over equal-length
  digests: both passwords are hashed with SHA-256 first, so their
  lengths do not leak). A new token is 32 bytes from
  `std.crypto.random`, hex-encoded (64 characters); it is returned in
  the response header `authorization: Bearer <token>` and in the
  `HandshakeResponse` payload.
- Other calls: `authorization: Bearer <token>` is looked up; a missing
  header, Basic credentials or an unknown token give `UNAUTHENTICATED`.
- `CloseSession` removes the token from the registry; the entry's last
  reference runs `Session.deinit` (which rolls back an open transaction)
  and frees the held results.
- Held results: a ticket is `t` followed by 16 hex digits of a per-entry
  counter, valid only in the entry that issued it, so a ticket with
  another token is `NOT_FOUND`. `DoGet` removes the result from the
  entry before sending (single use).

A result is a `session.Result`, whose arena comes from the database's
accounting allocator, so held results count against `memory_limit` as
CLI results do. Sessions and their results live until `CloseSession` or
shutdown (no expiry in this step; a client that never redeems its
tickets holds their memory, which `scratchdb_memory()` shows as used
memory). The server password is held by the server only, never by the
`Database`, so no setting or SQL can read it.

Alternatives: stateless tickets carrying the SQL text (archive D4:
rejected, since statements without rows must run at `GetFlightInfo`
anyway); Basic credentials on every call (rejected: `SET` and
transactions need a stable session).

### D6: Statements run at `GetFlightInfo`

`GetFlightInfo(CommandStatementQuery)`: the text is split with
`session.splitScript`; none or several statements fail with `syntax`
("expected one statement"). The statement runs with `Session.execute`
(under the database lock, exactly as on the CLI), and the `Result`
becomes a held result. `FlightInfo` carries the schema from
`Result.columns` (D7), one endpoint with the ticket and no locations,
`total_records` = `Result.row_count`, `total_bytes` = -1.
`DoGet(TicketStatementQuery)` (the ticket wraps the statement handle,
as Flight SQL clients send it back) takes the held result and sends it
(D7), outside every lock but the connection's write mutex.

Why at `GetFlightInfo` and not at `DoGet` as the reference says: with
collected results the statement has to run before its schema is known
exactly (a `SELECT *` over a table that changes between the two calls,
`SHOW`, `DESCRIBE`), binding twice would double the work and could
disagree, and statements without rows must take effect at
`GetFlightInfo` anyway (archive D5). The observable difference is only
when a query's error arrives (at `GetFlightInfo`), which the spec
states. Step 16.2, which streams while the query runs, binds at
`GetFlightInfo` and runs at `DoGet`.

### D7: Results to Arrow

`results.zig` turns a `Result`'s batches into `wire.arrow` arrays, per
column by type (the spec's table):

- validity: our bitmaps are 64-bit words with bit = present, the same
  bit order as Arrow's bytes on little-endian targets (every release
  target), so they are copied, or omitted with null count 0; a constant
  vector is expanded;
- `BOOLEAN`: bytes packed into bits;
- integers, floats, `DATE` (`i32` days), `TIME`, `TIMESTAMP`,
  `TIMESTAMPTZ` (`i64` microseconds): copied;
- `DECIMAL`: widened to `i128` little-endian (`Decimal128` needs 16
  bytes);
- `VARCHAR`, `BYTEA`: string views to `i32` offsets and one data buffer;
- `UUID`: the stored `i128` back to its 16 bytes (`uuid.toBytes`);
- `INTERVAL`: months (`i32`), days (`i32`), microseconds × 1000 (`i64`,
  checked: an overflow fails with `execution` "INTERVAL ... too large
  for Arrow's month_day_nano"); this check runs at `GetFlightInfo`, over
  the whole result, before a ticket is returned, so the failure is a
  failure of the statement;
- lists: list views to `i32` offsets, gathering the child's elements in
  row order; arrays (`T[n]`): their child; structs: one child per field;
  maps: a list of entry structs with the key not nullable;
- `TIMESTAMPTZ`'s zone: `Result.time_zone`'s name.

Batches: a `Result` batch has at most 2,048 rows. Before encoding a
batch, `results.zig` estimates its body size (fixed widths times rows,
plus string bytes, recursively); a batch over 4 MiB is cut into row
ranges that fit (at least one row each), so a `FlightData` message stays
under gRPC's default 4 MiB receive limit of Go and Java clients. Each
message's arrays are built in an arena of the call, reset after the
message is written; the arena allocates from the database's allocator.

Alternatives: sending view types and list views (the engine's layout,
no conversion). Rejected: the Flight SQL JDBC driver and older pyarrow
cannot read them (archive D7, client notes); conversion is linear and
small next to the network.

### D8: Errors to status

`Failure` → status with the message `Error [<category>]: <message>` and
`\nHint: <hint>`, as the CLI renders it (`Failure.format`). Codes as the
spec's list; `conflict` → `ABORTED`, which gRPC defines for "concurrency
issues such as a transaction abort" and which clients may retry, while
`execution` and `io` stay `INVALID_ARGUMENT` so that they are not
retried (archive D8). Protocol-level errors: an unknown ticket
`NOT_FOUND`; a call without valid credentials `UNAUTHENTICATED`; an
oversize message `RESOURCE_EXHAUSTED`; unsupported calls `UNIMPLEMENTED`
"<command> is not supported"; a malformed protobuf message
`INVALID_ARGUMENT`. Failures of the server itself (out of memory while
sending) end the call with `INTERNAL` or `RESOURCE_EXHAUSTED`; the
connection stays.

### D9: `GetSqlInfo`

The result has the schema Flight SQL fixes: `info_name: uint32 not
null`, `value: dense_union<string_value: utf8, bool_value: bool,
bigint_value: int64, int32_bitmask: int32, string_list: list<utf8>,
int32_to_int32_list_map: map<int32, list<int32>>>`. `sql_info.zig`
builds it directly as `wire.arrow` arrays (it is no SQL result) with the
seven values, filtered by the requested ids, in the order requested (all
in id order without ids). Strings go in `string_value`, booleans in
`bool_value`, and `FLIGHT_SQL_SERVER_TRANSACTION` (an `int32` enum,
`SqlSupportedTransaction`, 0 = `NONE`) in `int32_bitmask`, as Arrow's Go
and C++ servers encode `int32` values (from their sources; the spike,
task 1.1, confirms it against what ADBC reads). `FLIGHT_SQL_SERVER_ARROW_VERSION`
is `1.0.0`: the columnar format version whose features we write (no
views, no run-end encoding, no list views); `FLIGHT_SQL_SERVER_VERSION`
is `root.version`. ADBC's Go driver asks for
`FLIGHT_SQL_SERVER_TRANSACTION` when it connects (archive D9), which is
why this is in 16.1.

### D10: `serve` on the command line and in `Database`

`cli/run.zig` recognizes `serve` as the first argument; after it, the
options of the CLI that apply (`--data-dir`, `--config`) and `--listen`,
`--memory`, `--help`; `-c`, `--format`, a non-option argument are usage
errors, as are `--listen` and `--memory` before or without `serve`.

Order of startup (`server.run`):
1. Parse options (usage errors, exit 2), including the `--listen` list
   with `session/listen.zig`'s `parse` (shared by the CLI, the config
   key and the setting; `session` cannot import `server`).
2. The data directory rule (spec "Database of the server"): `--memory`
   with `--data-dir` is a usage error; without `--memory`, the data
   directory comes from the flag, the variable or the config file's
   `data_dir`, and none of them is a usage error. With `--memory` the
   variable and the file's `data_dir` are ignored.
3. `loadConfig` and `openDirectory` as in `run.zig`'s `openDatabase`
   (exit 1 on failure). The list comes from the flag, else
   `SCRATCHDB_LISTEN`, else the config key `listen` (a bootstrap setting
   whose `parseText` is `listen.parse`, so a fault is reported with the
   file's `<path>:<line>:`).
4. Bind. Failure: `Error [io]: cannot listen on 127.0.0.1:<p>: <cause>;
   choose another port with --listen`, close the database, exit 1.
5. `Database.serving` is set with the normal-form list and the bound
   port (read by the settings `listen` and `flight_port`, and by the
   `LOAD` check, D11).
6. The password (`SCRATCHDB_PASSWORD`, else 24 characters from
   `[A-Za-z0-9]` by rejection sampling over `std.crypto.random` bytes).
7. Signal handlers are installed (pitfall in `AGENTS.md`: before the
   announcement), then the two lines are written and flushed:
   `listening on 127.0.0.1:<p> (Arrow Flight SQL)` and the hint.
8. Accept until stopped.

`main.zig` passes `SCRATCHDB_PASSWORD` and `SCRATCHDB_LISTEN` like
`SCRATCHDB_DATA_DIR`, and `std.process.Init`'s `io` (threaded).

Shutdown: SIGINT and SIGTERM handlers (`std.posix.sigaction`) only write
one byte to a pipe (async-signal-safe). A watcher task reads the pipe
and calls `Server.stop`: close the listening socket (the accept fails
and the loop ends), send `GOAWAY(NO_ERROR)` on every connection, wait
up to one second for running calls (the archive's tonic needed the same
grace), then cancel the connection tasks and close their sockets; then
`Database.deinit` (checkpoint and release of a data directory) and exit
code 0. A client's next call finds the connection closed, which gRPC
clients report as `UNAVAILABLE`. `Server.stop` is also what in-process
tests call, so they need no signals.

### D11: `LOAD` refused, and the extension registry

`Session.execute`'s `LOAD` path checks `Database.serving` first and
fails with `binding` "LOAD is not allowed on the server (scratchdb
serve); extensions can be loaded only in the CLI until
allow_extension_loading exists", before the file is touched. With
`LOAD` refused on the server and statements running one at a time, the
extension registry needs no further synchronization in this step; step
16.2, which runs queries at the same time, makes it (and the zone cache,
list interning and type registry) safe for threads.

### D12: Tests

- Unit tests next to the code in `src/wire/`: frames, HPACK (the RFC
  7541 Appendix C examples, with and without Huffman), Huffman over all
  256 byte values, gRPC framing and percent-encoding, protobuf (known
  encodings of Flight messages, checked against bytes from pyarrow's
  Flight in task 1.2), flatbuffers, Arrow IPC (round trips writer →
  reader of every type, and decoding files pyarrow wrote, checked in as
  fixtures under `testdata/arrow/`, made by `scripts/fixtures.py`).
- Fuzz tests with seed inputs: frame parser, HPACK decoder, protobuf
  reader, `flight.zig` decoders, flatbuffer/IPC reader.
- `src/server/tests.zig`: in-process tests that start `Server` on port 0
  over an in-memory database (and a data directory where needed), and
  drive it with a test client made from `wire` (HTTP/2 client role, a
  gRPC call helper, the IPC reader), on real localhost sockets. Every
  `flight-sql` scenario and the `server` scenarios that do not need a
  process are tests here; `LOAD` uses `zig build test-extensions`'
  `hello.sdbx` (the unit step already builds the test extensions).
- `tests/serve/check.zig`, an executable run by `zig build unit`
  against the built binary (like the extension scope test): starting
  and stopping with SIGTERM and SIGINT, the startup lines, the password
  scenarios, `--listen` and `--memory` errors and exit codes, the data
  directory held by another process, the port already taken, the
  socket's local address, the data directory closed at the end.
- `cli.run` tests for the usage errors that need no server (`--help`,
  options without `serve`).
- `tests/slt/sql-admin/bootstrap_settings.slt`: `server` becomes a
  supported label; the "No listener" and "Read-only" scenarios run
  there; "Ports of the running server" and "The default port" are
  server tests.
- `zig build compat`: the ADBC part of `tests/compat/adbc_test.py`
  that this step supports (spec "Client compatibility"); the JDBC part
  of `scripts/compat.sh` is switched off until step 16.3, with a note.

## Risks / Trade-offs

- **Our HTTP/2 against real clients** (Go gRPC in ADBC, later Java
  Netty in JDBC): edge cases of flow control, SETTINGS ordering,
  trailers. → Task 1 is a spike: a minimal server logs what ADBC sends
  at connect and for one query before the rest is built; `zig build
  compat` runs the real client; fuzz tests cover malformed input.
- **Hardening of new protocol code**: → the bounds of D2, fuzz tests in
  nightly CI, and localhost only until step 20.
- **Unredeemed results hold memory**: a client that calls
  `GetFlightInfo` without `DoGet` keeps results until it closes its
  session. → Counted against `memory_limit`, visible in
  `scratchdb_memory()`; expiry comes with session listing later.
- **Statements still run one at a time**: a long query delays other
  clients' statements (not their sending). → Step 16.2.
- **No TLS**: credentials and data travel in cleartext on localhost. →
  Listening is limited to 127.0.0.1 until step 20; TLS is step 16.7.
- **Error timing differs from the reference**: errors of queries arrive
  at `GetFlightInfo`. ADBC and JDBC surface either the same way
  (`execute` raises). → Recorded in the spec; step 16.2 moves it.
- **Signals and `std.Io` cancellation**: closing the listening socket
  from another task must end a blocked `accept`. → Covered by the
  SIGTERM and SIGINT checks on Linux (CI) and macOS (local).

## Found during implementation

- **What ADBC sends (spike, task 1.1; `adbc-driver-flightsql` 1.x, grpc-go
  1.84, logged through pyarrow's Flight server behind a frame-logging
  proxy).** `connect` sends `Handshake` with `authorization: Basic ...`
  and *no request message* (HEADERS, then an empty DATA frame with
  `END_STREAM`), so the handshake must not wait for a
  `HandshakeRequest`; it reads the response header `authorization:
  Bearer ...`. Then `GetFlightInfo(CommandGetSqlInfo)` for the single id
  8 (`FLIGHT_SQL_SERVER_TRANSACTION`) and `DoGet` of its ticket.
  `cursor.execute("SELECT 1")` first calls the action
  `CreatePreparedStatement`; on `UNIMPLEMENTED` it falls back to
  `GetFlightInfo(CommandStatementQuery)` and `DoGet`, so this step's
  scope holds (step 16.3 then serves the prepared path). `close()`
  calls the action `CloseSession` (empty body), then sends `GOAWAY`.
- **`FLIGHT_SQL_SERVER_TRANSACTION`** is read from the union member
  `int32_bitmask`: answering 1 (`TRANSACTION`) made ADBC call
  `BeginTransaction`; with 0 (`NONE`) it warns "Cannot disable
  autocommit" and goes on.
- **Frames**: grpc-go's first SETTINGS frame is empty (defaults: 64 KiB
  windows, 16 KiB frames); it sends connection-level `WINDOW_UPDATE`s
  after each response and a `PING` (bandwidth estimation) around each
  call, so the `PING` abuse limit of D2 must stay far above that rate.
  Every request is HEADERS then one DATA frame with `END_STREAM`.
- **`wire` is a folder, not a module**: D1 says `src/wire/` "imports
  only `std`", and it does, but like `types`, `sql` and the rest it is a
  folder of the one library module (`src/root.zig` imports
  `src/wire.zig`); only `extension` is a module of its own in
  `build.zig`, because extension authors import it. Fixtures reach the
  wire tests through `unit_fixtures` as for every other folder.
- **Streams and the call's task**: once a request is handed to its
  call, that call's task may `release` (and free) the stream at any
  moment, so the reader changes a stream's state only under the
  connection's lock and writes frames after unlocking it (a writer holds
  `write_lock` and may take `lock` when the socket fails, so the reader
  never takes them in the other order). A first version that touched the
  stream after unlocking freed memory under the reader.
- **A request too large**: the server reads gRPC length prefixes as DATA
  arrives; a prefix above 256 MiB (or a body past the limit) drops the
  bytes and hands the stream to its call at once, which answers
  `RESOURCE_EXHAUSTED`; `release` then resets the still open request
  stream with `NO_ERROR` (RFC 9113, 8.1), and DATA that was already on
  its way is counted against the connection window and dropped.
- **A header list too large** is decoded to its end anyway, so the HPACK
  dynamic table stays in step with the client's, and the stream is
  refused with `REFUSED_STREAM`; only a malformed block is a connection
  error.
- **pyarrow's extension metadata**: pyarrow writes
  `ARROW:extension:metadata` (empty) before `ARROW:extension:name`, so
  readers look keys up (`Field.metaValue`) instead of relying on order.
- **Arrays from values (D7)**: `results.zig` builds each Arrow array
  from the column's values (`Vector.get`), one recursive function per
  SQL type, rather than copying validity words and value buffers as D7
  describes. Constant vectors, lists, fixed-size arrays (a NULL row
  still takes `size` child slots), structs and maps take one path, and
  the output is the same; copying buffers directly is an optimization
  for later (step 16.2 streams results and is the place to measure it).
  A batch's body is estimated per row and cut below 4 MiB less 64 KiB
  for the message's header.
- **`FlightData` without copying bodies**: `flight.FlightData.writeHead`
  writes a message up to its body (the `data_header` field, then the tag
  and length of `data_body`), so the body's buffers are sent as they
  are.
- **Waking `accept` on stop**: `shutdown` of a listening socket does not
  wake a blocked `accept` on macOS (the first server test hung there).
  `Server.stop` sets `stopping` and connects to its own port; `run`
  closes that connection and leaves its loop.
- **A request too large, in tests**: the server checks the declared
  length of a gRPC message against the 256 MiB limit as its prefix
  arrives, so the test sends only a prefix declaring 300 MiB, not the
  bytes themselves.
- **Signals without a pipe (D10)**: Zig 0.17's `std.posix` has no
  `pipe`, so the SIGINT/SIGTERM handlers set an atomic flag instead
  (also async-signal-safe), and a watcher task (`cli/serve.zig`, `watch`)
  polls it every 50 ms and calls `Server.stop`. In-process tests pass a
  `Control` of their own and set its flag.
- **`listen` shows the list as given**: `startServing` gets the parsed
  list (`flight=127.0.0.1:0` for `--listen flight=0`) and the bound port
  separately, as the sql-admin scenario "Ports of the running server"
  says; only `flight_port` shows the bound port.
- **ADBC against `serve` (task 4.8)**: `zig build compat` passed on the
  first run (`adbc-driver-flightsql` 1.x through its DB-API: DDL and DML
  without parameters, every type of the scenario through `fetchall()`
  and `fetch_arrow_table()`, an error's message); it found nothing
  beyond what the spike (1.1) recorded. The JDBC part prints that it is
  skipped until step 16.3 (`COMPAT_JDBC=1` runs it anyway).
- **Skipping the default port**: a test that writes to stderr fails
  under `zig build`, so the scenarios on port 50051 return
  `error.SkipZigTest` when the port is taken (the runner counts skips)
  instead of printing a message. The library's tests and the process
  checks run in parallel and both use 50051, so a start that finds the
  port taken after the probe is a skip as well.
