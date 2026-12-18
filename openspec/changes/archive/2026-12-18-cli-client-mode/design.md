## Context

`scratchdb serve` (steps 16.1 to 16.5) speaks Arrow Flight SQL over our own
HTTP/2, gRPC, protobuf, flatbuffers and Arrow IPC code in `src/wire/`.
The client end of that code exists already: `wire.http2.Client` (a
connection without tasks), `wire.grpc.call`/`begin`/`end`, the Flight and
Flight SQL messages, and `wire.arrow.readSchema`/`readBatch`, used by the
server's tests (`src/server/tests.zig`). Bulk ingest (step 16.5) added
`server/ingest.zig`: the SQL type of each Arrow field and readers that
check every buffer of a batch before handing out SQL values.

The CLI (`src/cli/run.zig`, `shell.zig`) runs statements through
`session.Session.execute`, which returns a `session.Outcome` (a `Result`
or a `Failure`), and prints a `Result` with `output.write`.

Imports point one way (AGENTS.md): `wire` is imported only by `server`;
`cli` imports `session`, `types` and `server`.

Decided with the owner on 2026-12-18 (ROADMAP.md, "Decided"): the server
is named by `--connect <uri>` (`grpc://host:port`; a bare `host:port`
means `grpc://`); the password comes from `--password`, else
`SCRATCHDB_PASSWORD`, else a prompt without echo on a terminal, else a
usage error. The other choices below were made by the agent, as the
owner asked to propose and implement without further questions.

## Goals / Non-Goals

**Goals:**
- The CLI's `-c`, stdin and shell against a running server, printing
  exactly what the local CLI prints for the same statements.
- One server session per CLI run.
- No new dependency, no new module directory.

**Non-Goals:**
- TLS (step 16.7), streamed printing, cancelling a running statement,
  reconnecting, users other than `scratchdb` (proposal, "Non-goals").

## Decisions

### D1. The client lives in `server`, the options in `cli`

`src/server/client.zig` holds `Client`: connect, handshake, execute a
statement, close. It imports `wire`, `session` and `types`, and the
`server` module exports it, so `cli` reaches it as `server.Client`
without importing `wire` (the import rule stays as it is). The URI
(`client.Address.parse`) lives there too, so the tests of the client
module cover it. `cli/run.zig` parses `--connect` and `--password`,
finds the password and hands both to the client.

Alternatives: `src/cli/client.zig` importing `wire` (breaks "only
`server` imports `wire`"); a new module `src/client/` (a directory for one
file, and the client shares `ingest.zig` with the server).

### D2. Every statement is `GetFlightInfo` of `CommandStatementQuery`, then `DoGet`

The server answers `CommandStatementQuery` for every statement kind:
queries bind at `GetFlightInfo` and run at `DoGet`; other statements run
at `GetFlightInfo` and their result (none, or `INSERT`'s `count`) is held
for `DoGet` (design D1, D2 of streamed-results). So the client sends each
statement that way and prints what `DoGet` returns, the same `count`
column the local CLI prints for `INSERT`.

Alternatives: `CommandStatementUpdate` for statements that return no rows
(the client would have to know the statement kind, which only the parser
knows, and `INSERT` would print an update count instead of its `count`
result); prepared statements (one more round trip per statement).

The client splits the script with `session.splitScript`, as the local
CLI does, so a statement's text is the same in both modes; the server
takes exactly one statement per command.

### D3. Arrow batches become a `session.Result`

The `FlightInfo` is ignored apart from its ticket; `DoGet`'s first
message gives the schema, the others the batches. The schema goes
through `server/ingest.zig`'s `columns` (the SQL type of each field) and
the batches through its `readers` (every buffer checked first), so a
reply from the network can never be read out of bounds. Two additions
there:

- The Arrow `Null` type, which the server sends for a `NULL` column
  (`SELECT NULL AS b`, also inside lists: `SELECT []`), maps to the SQL
  type `NULL` when the caller asks for it (`Columns.null_type`); ingest
  keeps refusing it.
- The mapping is otherwise exactly the inverse of `server/results.zig`:
  signed integers, `Float32`/`Float64` to `REAL`/`DOUBLE`, `Decimal128`
  with its precision and scale, `Utf8`, `Binary`, `arrow.uuid` to `UUID`,
  `Date32`, `Time64(us)`, `Timestamp(us)` without a zone to `TIMESTAMP`
  and with one to `TIMESTAMP WITH TIME ZONE`, `MonthDayNano` to
  `INTERVAL` (nanoseconds back to microseconds, exact since the server
  multiplied by 1000), `List`, `FixedSizeList`, `Struct` and `Map`. Types
  an extension adds (`SqlType.added`) are sent as their storage type and
  come back as it; the server refuses `LOAD`, so none occurs.

`session.resultOf(gpa, columns, batches, zone)` (in `session/ingest.zig`,
next to `buildStream`, which does the same into segments) copies the
values into vectors of at most `batch_size` rows in the `Result`'s arena;
column names are copied there too. Nested types are interned in the
client's own `types.ListTypes`, which outlives every `Result` it prints.

The zone of `TIMESTAMP WITH TIME ZONE` values: every such field carries
the name of the server session's zone (`results.fields`), so the first
one found (nested fields included) names `Result.time_zone`, resolved by
the client's own `types.Zones` over the operating system's zoneinfo
directory (`Database.Options.zoneinfo_dir`, which `main.zig` already
computes); a name it cannot resolve shows values in UTC. The server
listens on 127.0.0.1 only, so client and server read the same zoneinfo
files.

### D4. Errors

A SQL failure's status message is the CLI's own text, `Error [<category>]:
<message>` and `\nHint: <hint>` (`flight_sql.replyOpened`). The client
parses it back into a `session.Failure` (category by name, message, hint),
so it prints exactly as locally. A status message of another form (the
server's protocol errors: `UNAUTHENTICATED`, `NOT_FOUND`, a reset stream)
becomes an `io` failure `<uri>: <message>`. Connection failures are `io`
failures naming the URI: `cannot connect to <uri>: <reason>`, `<uri>:
password authentication failed for user scratchdb` (the server's
message), `the connection to <uri> was lost`. After a lost connection
(any error of the HTTP/2 layer: closed, `GOAWAY`, a malformed frame) the
client is broken and every later statement fails with that error; it
never panics on what the server sends.

Before anything runs, a connection or handshake failure ends the CLI with
exit code 1, the same code as a database that cannot be opened.

### D5. One session per run

`Client.connect` makes the TCP connection, starts HTTP/2 and sends the
`Handshake` with Basic credentials `scratchdb:<password>`; the bearer
token it gets back names the server session every later call uses. At
the end (`Client.close`) the client sends the action `CloseSession`
(best effort: ignored when it fails), which rolls back an open
transaction and frees the server session, then closes the socket.

### D6. `Runner`: one loop for both modes

`runScript` (in `run.zig`) and the shell (`shell.run`) take a `Runner`
(a context and an `execute(text) !session.Outcome` function) instead of a
`*session.Database`; the local CLI's runner wraps a `Session`, the
client's wraps `server.Client`. The shell's first line comes from the
caller (`Banner`), so client mode prints `scratchdb <version> (connected
to <uri>)`. Everything else (splitting, printing, stopping at the first
failure, meta commands) is the same code.

### D7. The password prompt

`cli.Io` gains `secret: ?SecretSource`: a function that shows a prompt
and reads one line without echo. `main.zig` sets it when stdin is a
terminal (`terminal.Interactive.readSecret`: `ECHO` off, canonical mode
kept, so the terminal edits the line; the line break written after it).
Tests pass a fake. Order: `--password`, `SCRATCHDB_PASSWORD` (empty is
unset), the prompt, else a usage error (exit 2). An empty line typed at
the prompt is sent as the empty password, which the server refuses.

### D8. Memory

`wire.http2.Client` collects a reply's whole body before the client
reads it (as the server tests do); the Arrow arrays point into that body
(no copy), the readers into the arrays, and `resultOf` copies the values
into the `Result`'s arena. Each statement's body and decoding live in an
arena freed when the statement ends, so the peak is about two copies of
a result. The CLI has no database, so nothing counts against a
`memory_limit`; the server counts its own side as before. The server's
`DoGet` batches are at most 2,048 rows and 4 MiB each; the whole reply is
bounded only by the client's memory, as a local result is.

### D9. The URI

`client.Address.parse`: optional scheme `grpc://` (`grpc+tls://` is
refused with "TLS is not supported yet"; any other `<scheme>://` is
refused), then the host (an IPv6 address in brackets, or text up to the
last `:`), then an optional `:<port>` (1 to 65535; missing: 50051).
Anything after the port (`/`, `?`, `#`) or an empty host is refused.
`Address.text` is the `grpc://` form the messages name. Connecting tries
the host as an IP address first, else resolves it as a host name
(`std.Io.net.HostName.connect`).

### D10. The lock error's hint

`storage/directory.zig`'s `inUse` hint becomes "only one process (and
one database) may open a data directory; if it is a running scratchdb
serve, connect to it with scratchdb --connect grpc://127.0.0.1:<port>".
The port is not known to the storage layer (`serve` prints it at start).

## Risks / Trade-offs

- [A large result is held twice in the client before it prints] →
  bounded by the client's memory, as a local result is; streamed
  printing for CSV and JSON is listed as a non-goal for later.
- [A long statement cannot be cancelled with Ctrl-C] → documented as a
  non-goal; Ctrl-C ends the process when the shell is not reading a
  line, as before.
- [Results through the server differ from local ones in a subtle way]
  → a test runs one query with every type in every format both ways and
  compares the outputs byte for byte.
- [The client's zoneinfo differs from the server's] → both run on one
  machine (the server listens on 127.0.0.1 only); a zone the client
  cannot resolve shows UTC instead of failing.

## Testing

In-process tests in `src/cli/run.zig` start a `server.Server` on a free
port of a database in memory (as the server tests do) and run `cli.run`
with `--connect`; a test line source stops the server between two shell
lines for the lost connection. `server/client.zig` has unit tests of
`Address.parse` and of the status-message parsing; `ingest.zig` of the
`Null` type.

## Found during implementation

- A stopped `Server` keeps its listening socket until `Server.deinit`, so
  a client that connects in between is queued and never accepted; with no
  connect or read timeout in the client it waits forever. The "No server"
  test therefore frees the server before connecting (also an `AGENTS.md`
  pitfall). A timeout for the client is left for when a remote server
  makes it matter.
- The scenario "Every format and nested types" first used `DECIMAL
  '1.50'` and `UUID '...'`, which are no literals in scratchdb; it now
  uses casts, and the test compares local and remote output of a wider
  query (every scalar type, nested types, `NULL`, a second row of NULLs)
  in all three formats byte for byte.
- Tried by hand against `scratchdb serve --memory` on a pseudo-terminal
  (`script`): the prompt `Password for scratchdb at grpc://...:` shows,
  the typed password is not echoed, and the shell names the server.
