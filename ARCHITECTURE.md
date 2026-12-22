# Architecture

How scratchdb is built today, and where the planned parts attach. The
goals behind it are in [`AGENTS.md`](AGENTS.md#goals) ("Architecture in one
page" lists the principles), the order of the work in
[`ROADMAP.md`](ROADMAP.md). This document is the map; the details live next
to the code (each file's `//!` comment), in the step-by-step walkthrough
under "Engine notes" in `AGENTS.md`, and in the `design.md` of each archived
change.

Diagrams are [Mermaid](https://mermaid.js.org/) and render on GitHub. In
them, solid boxes exist today; dashed boxes and arrows are planned, with
the roadmap step that brings them.

## System context

```mermaid
flowchart LR
    user([Human at a terminal])
    script([Script or pipe])
    client([ADBC client,<br/>scratchdb --connect])
    agent([Agent over MCP]):::planned

    subgraph proc [scratchdb process: one binary]
        cli[CLI<br/>src/cli]
        flight[Flight SQL server<br/>src/server, src/wire]
        mcp[MCP server<br/>extension, later]:::planned
        session[Session layer<br/>src/session]
        engine[Engine<br/>sql → plan → exec]
        tables[(Catalog in memory<br/>schemas, tables, views)]
        ext[Loaded extensions<br/>.sdbx via dlopen]
    end

    files[(Parquet files<br/>local disk)]
    datadir[(Data directory<br/>write-ahead log, lock<br/>src/storage)]
    checkpoints[(Iceberg tables, catalog file<br/>checkpoints<br/>src/storage)]
    s3[(Object storage<br/>later)]:::planned

    user --> cli
    script --> cli
    client -->|gRPC over HTTP/2,<br/>127.0.0.1 only| flight
    agent -.-> mcp
    cli --> session
    flight --> session
    mcp -.-> session
    session --> engine
    engine <--> tables
    engine --> files
    engine <--> ext
    session --> datadir
    datadir --> checkpoints
    engine -.-> s3

    classDef planned stroke-dasharray: 5 5,color:#888
```

One process holds one `Database`, which is shared by every session.
Interfaces are thin: they turn their input into SQL text, call
`Session.execute`, and present the `Result` or `Failure`. Everything a user
can do goes through SQL (principle 7 in `AGENTS.md`); interfaces only add
presentation. The single exception is process bootstrap (data directory,
ports, config file), decided for steps 10.2.2.1, 12 and 16.

`scratchdb serve` (step 16.1) runs the Flight SQL server in the
foreground: one task accepts connections on 127.0.0.1, one task per
connection reads its HTTP/2 frames, and one task per call runs it. A
call finds its session by its bearer token (a `Handshake` creates both,
after checking the user's password against the database's users),
opens its one statement with `Session.open`: a query is only bound and
kept as a `Query` under the ticket, any other statement runs and its
collected `Result` is kept. `DoGet` of a query starts it on a task of its
own (outside the database lock, so clients' queries run at the same
time), which puts batches into the query's bounded buffer
(`session/stream.zig`, 4 MiB) while the call's task takes them and sends
them as Arrow batches; a slow client makes only its own query wait.
`DoPut` runs statement updates (answered as soon as their first message
is in) and binds parameter values: Arrow batches converted into typed
values (`server/params.zig`) for a prepared statement the actions
`CreatePreparedStatement`/`ClosePreparedStatement` keep under a handle
in the token's entry; a prepared query runs through `GetFlightInfo`
like a statement query, a prepared update once per parameter row in one
transaction. Bulk ingest (`CommandStatementIngest`) maps the stream's
Arrow fields to SQL types and checks every array (`server/ingest.zig`),
then `Session.ingest` copies the batches into a table version of its
own and runs `DROP TABLE`/`CREATE TABLE`/`INSERT INTO ... SELECT * FROM
"ingest stream"` as one statement, the name resolving to that version. The metadata calls (`GetCatalogs`, `GetDbSchemas`,
`GetTables`, `GetPrimaryKeys`, ...; `server/metadata.zig`) are queries
over `information_schema` run in the token's session at `DoGet` (their
ticket is the command), their rows copied into the Arrow schemas the
protocol fixes; `GetTables` with `include_schema` binds `SELECT * FROM`
each object for its schema, and the type info is a constant table.
SIGINT or SIGTERM stop the server: no new connections,
`GOAWAY` to every client, a second's grace for running calls, then the
database closes as at the CLI's end.

The server's limits (step 19.3): a task of the server runs
`Registry.expire` four times a second, which drops tickets older than
`ticket_timeout`, ends sessions without a call for
`idle_session_timeout` and forgets sign-in failures older than 10
minutes; the settings reach it as atomics in `Database.limits`, so it
never waits for the database lock. Each call's stream carries
`stream_timeout` as the longest wait for HTTP/2 window (`http2.Stream.stall_ns`)
and the `grpc-timeout` deadline, which `sendData` gives up at with a
`RST_STREAM`; the deadline also goes into the statement's `Cancel`
token through `Session.call_deadline` (or `Query.limitTo` for a stream).
`CancelFlightInfo` drops a held ticket or requests `client` on the
token of a query being streamed (`Entry.streaming`). A `Handshake`
checks `max_sessions` first, waits when its address failed three times
lately (`Registry.attempts`), and checks the password under a
semaphore of four permits.

With `--tls-cert` and `--tls-key` (step 16.7) the server speaks TLS 1.3
on its port: `server/tls.zig` loads and checks the certificate chain and
key at startup (any fault stops the start), and each connection task
runs the handshake (the library `tls.zig`, ALPN `h2`) before HTTP/2,
which then reads and writes the connection's cleartext. HTTP/2, gRPC and
Flight SQL do not change:

```
socket ─► TLS record layer (tls.zig, per connection) ─► http2.Connection ─► calls
```

```mermaid
flowchart LR
    client([Flight SQL client])
    subgraph serve [scratchdb serve]
        accept[accept loop<br/>Server.run]
        conn[connection task<br/>http2.Connection]
        call[call task<br/>flight_sql.Service.handle]
        reg[sessions.Registry<br/>token → Session,<br/>held results and queries,<br/>prepared handles]
        params[params.zig<br/>Arrow values → parameters]
        res[results.zig<br/>Result → Arrow arrays]
    end
    db[(Database)]
    client --> accept --> conn --> call
    call --> reg --> db
    call --> res
    call --> params
```

The CLI's client mode (`scratchdb --connect`, step 16.6) is a Flight SQL
client of such a server: `server/client.zig`'s `Client` (in `server`,
the only module that imports `wire`) connects, signs in with the
`Handshake` and keeps the bearer token, so one CLI run is one server
session, and runs each statement the CLI splits off as `GetFlightInfo`
of a `CommandStatementQuery`, then `DoGet` of its ticket. The reply's
schema and batches go through bulk ingest's checked readers
(`server/ingest.zig`, with the Arrow `Null` type allowed) into a
`session.Result` (`session.ingest.resultOf`), and a failure's status
text is parsed back into category, message and hint, so `cli/output.zig`
and the error output print both as they print local ones. The shell and
the script runner take a `shell.Runner` (a local `Session` or the
client), so everything else is the same code. With `grpc+tls://` the
client runs the library's TLS client over its socket first, checking the
server's certificate against `--tls-ca` or the system's roots.

## Modules

Each directory `src/<name>/` is one module with a root file
`src/<name>.zig` that carries its `//!` doc comment and its exports. Imports
point one way, from the interfaces down to `types`:

```mermaid
flowchart TD
    main[main.zig<br/>the binary]
    slt[slt<br/>SQL logic test runner,<br/>own executable]
    cli[cli<br/>arguments, output formats,<br/>shell, line editor, terminal,<br/>serve]
    server[server<br/>listener, connections, calls,<br/>sessions by token, results<br/>as Arrow arrays, TLS]
    tlslib([tls.zig<br/>dependency: TLS 1.3/1.2])
    wire[wire<br/>protobuf, HTTP/2, HPACK,<br/>gRPC, flatbuffers, Arrow IPC]
    session[session<br/>Database, Session, Result,<br/>accounting allocator with the memory limit, LOAD,<br/>settings, config file, OS time zone]
    storage[storage<br/>data directory, lock,<br/>write-ahead log, replay,<br/>checkpoints, catalog file]
    exec[exec<br/>vectors, eval, pipelines,<br/>parallel regions,<br/>operators, Parquet scan,<br/>tables, insert and COPY sinks]
    plan[plan<br/>binder, bound plans, joins,<br/>partitions, function registry]
    sqlm[sql<br/>tokenizer, splitter,<br/>AST, parser]
    parquet[parquet<br/>Thrift, metadata,<br/>codecs, decoders, writer]
    fs[fs<br/>byte-range reads, globs,<br/>atomic writes]
    iceberg[iceberg<br/>Avro, table metadata,<br/>manifests, commits]
    icetool[scratchdb-iceberg<br/>spike tool, tests/iceberg]
    types[types<br/>SQL types, decimals, casts,<br/>time zones, value text, diagnostics,<br/>case table, LIKE, regex, string functions, TOML]
    extension[extension<br/>C ABI + Zig wrapper,<br/>package for extension authors]
    ext_lib([an extension .sdbx])

    main --> cli
    slt -->|scratchdb module| session
    cli --> session
    cli --> server
    server --> session
    server --> wire
    server --> tlslib
    session --> exec
    session --> storage
    storage --> exec
    storage --> iceberg
    storage --> parquet
    storage --> fs
    storage --> plan
    storage --> types
    session --> plan
    session --> sqlm
    exec --> plan
    exec --> parquet
    exec --> fs
    plan --> sqlm
    plan --> parquet
    plan --> fs
    parquet --> types
    fs --> types
    exec --> types
    plan --> types
    plan --> extension
    exec --> extension
    ext_lib --> extension
    iceberg --> parquet
    iceberg --> types
    icetool -->|scratchdb module| session
    icetool --> iceberg
```

| Module | Owns | Knows nothing of |
|---|---|---|
| `types` | SQL types and their physical layout, the type registry (names, aliases, types added at runtime; owned by the `Database`), interned list types (`ListTypes`, owned by the `Database`), decimal arithmetic, calendar math and date/time text (`datetime.zig`), intervals (`interval.zig`), time zones (`timezone.zig`: the TZif reader, POSIX footer rules, local ↔ UTC conversion, the zone cache a `Database` owns), Unicode simple case mapping (`case.zig` over the generated `unicode_case.zig`), display width of text on a terminal (`width.zig` over the generated `unicode_width.zig`, used by the line editor and table output), tolerant UTF-8 stepping (`utf8.zig`), the `LIKE` matcher (`like.zig`), regular expressions (`regex.zig`: parser, compiler, Pike VM, `SIMILAR TO` translation) and the string functions (`strings.zig`), casts, value text, CSV fields and JSON strings (`text_formats.zig`), the TOML of config files (`toml.zig`), `Diagnostic` and error categories | everything else (imports `std` only; it reads zone files through `std.Io`) |
| `sql` | Tokens with byte spans, splitting scripts at `;`, the AST, the recursive-descent parser (Pratt for expressions), the completion context of the shell's Tab (`complete.zig`: the word, its kind by the tokens before it, its qualifier, the statement's relations, keyword lists), the spans the shell's syntax highlighting colors (`highlight.zig`: keywords of completion's lists, strings, numbers, comments, over the tokenizer with comment tokens on; unclosed tokens color the rest) | types, files, execution (imports `std` only) |
| `parquet` | Reading Parquet: Thrift compact protocol, footer and schema mapping (list columns included), codecs (own LZ4 block and Brotli decoders among them; Brotli's static dictionary embedded compressed, unpacked once per `Database`), level and value decoders, column readers that fill arrays (for list columns: per-level offsets, sizes and validity plus the leaf values); writing Parquet (`writer.zig`: row groups encoded by an `Encoder` into a `Group` that the file's `Writer` appends, so row groups can be encoded on several threads; `PLAIN` pages, or dictionary pages and `RLE_DICTIONARY` pages with a fallback to `PLAIN`, definition levels and the RLE/bit-packed hybrid, statistics, footer through a Thrift compact writer, our own Snappy and LZ4 block encoders) | vectors, plans, SQL |
| `fs` | Opening files, reading byte ranges, expanding glob patterns, writing a file atomically (`output.zig`: checks, a temporary file, moved into place), the free disk space of a file system (`disk_space.zig`: `fstatfs` on Linux and macOS, the only platform code there) | Parquet, SQL; the seam for object storage (`roadmap/object-storage.md`) and the byte cache (step 14) |
| `iceberg` | Iceberg tables in a directory (step 10.1, table format spike; since step 10.2.2.2 the tables of checkpoints, through `storage`): Avro object container files (`avro.zig`: schemas, a decoder bounded by its input, a writer), the table schema with field ids and bounds in Iceberg's binary form (`schema.zig`), manifests and manifest lists of format version 2 and 3 (`manifest.zig`), deletion vectors (`dv.zig`: Roaring bitmaps in the portable 64-bit format, Puffin files), and opening and committing a table (`table.zig`: the newest `v<N>.metadata.json`, copy-on-write removal of data files, deletion vectors attached to their data files, commits of format version 3 with row lineage, the next metadata file created only if absent, retried on the newest version when it still applies, else a `conflict`; checkpoints commit without retry, with table properties and extra summary fields; paths under the location the metadata names are relocated to where the table was opened, so a moved directory still reads). Also driven by the test tool `tests/iceberg/tool.zig` in `zig build conformance -- iceberg` | SQL, plans, vectors (data files are written by the caller with the Parquet writer) |
| `plan` | Binding an AST into a typed `bound.Plan`: names, types, coercion, output names, Parquet file sets and Hive partitions, join pushdown, the registry of extension functions | how plans run |
| `exec` | Columnar vectors and batches, expression evaluation, push pipelines, parallel regions (morsels on several threads, a gate that keeps their order, partial aggregations, join builds and probes, per-thread `DISTINCT`, set operation operands and `DISTINCT` aggregate pairs, per-thread sorts) and tasks on several threads (`workers.zig`: a parallel sort) and their operators (sort with its spilled runs and their merge, distinct, hash aggregation (both spilling to hash partitions), window functions (spilling by hash partitions of their `PARTITION BY` values), hash joins (a grace hash join when the build side does not fit), `INTERSECT`/`EXCEPT`, table functions and the select-list `unnest` expansion), subqueries and CTE buffers, the Parquet scan and pruning, calls into extensions; tables held in memory (`table.zig`: versions, segments, key indexes) or stored in their data files (`stored.zig`: a data file's footer and column mapping, reading runs of stored rows with pruning, a cursor that loads stored segments) and the byte cache of their column chunks (`cache.zig`: segmented LRU, pinning, reclaim at the limit), the catalog of schemas, tables and views as immutable snapshots, and the merge of a commit (`catalog.zig`), the insert sink (`insert.zig`), the checks of keys against stored rows (`keycheck.zig`), the sink of `DELETE`, `UPDATE`, `ON CONFLICT DO UPDATE` and `MERGE` (`dml.zig`: row positions, new rows, the next version), and the sink of `COPY ... TO` (`copy.zig`: CSV and JSON lines, Parquet row groups), blocks of a file encoded on several threads and written in order (`writes.zig`); temporary files (`spill.zig`) and the encoding of types and row chunks shared by spilled runs and the write-ahead log (`encoding.zig`); `EXPLAIN`'s plan rows (`explain.zig`) and `EXPLAIN ANALYZE`'s counters (`profile.zig`) | SQL text, sessions |
| `storage` | The data directory (`directory.zig`: setting it up in a safe order, the `flock` on `scratchdb.lock`, the format marker), the write-ahead log (`log.zig`: framing, appending with `fsync`, cutting back a failed write, reading records and telling a torn tail from damage), the difference between two snapshots (`changes.zig`) and the encoding of definitions (rows through `exec`'s `encoding.zig`), replay into a snapshot at startup (`replay.zig`), checkpoints (`checkpoint.zig`: writing and restoring the catalog), the catalog file (`catalog_file.zig`) and tables as Iceberg tables (`tables.zig`: writing new rows as a data file and a version, loading them back, settling interrupted checkpoints) | SQL, sessions, plans (snapshots and tables come from `exec`, Iceberg tables from `iceberg`) |
| `session` | `Database` (allocator, I/O, extensions, zones, default settings, the main and the attached catalogs, the lock) and `Session` (its settings, its open transaction, `execute`, `open` with its `Query`); the buffer between a streamed query and its consumer (`stream.zig`); catalogs (`catalogs.zig`: snapshot, identities and data directory of each); transactions (`transaction.zig`: a part per catalog used); `SET`/`SHOW`/`RESET` and the setting values a session uses (`settings.zig`); the accounting allocator and its limit (`accounting.zig`) with the total memory it defaults from (`system_memory.zig`); the config file (`config.zig`); the tables of `information_schema`, built per statement (`introspection.zig`); `ALTER TABLE`'s working definition, its rebuild query and `SHOW CREATE`'s text (`alter.zig`); the operating system's zone for the binary (`local_zone.zig`); users and their password hashes, the credential check of sign-in (`users.zig`); roles, owners, grants and the rights of a statement (`access.zig`); the file-access policy of users who are not admins (`files.zig`); turning `error.Sql` into a `Failure` | presentation |
| `wire` | The protocols of the server, our own: protobuf and the Flight and Flight SQL messages (`protobuf.zig`, `flight.zig`), HTTP/2 with HPACK and Huffman, connections of both roles, flow control and limits (`http2.zig`, `hpack.zig`, `huffman.zig`), gRPC framing, status and trailers (`grpc.zig`), flatbuffers and Arrow IPC messages, writer and reader (`flatbuffers.zig`, `arrow.zig`) | SQL, sessions (imports `std` only) |
| `server` | The Flight SQL server: the listener, connection and call tasks, stop with a grace (`server.zig`); tokens, a `Session` per token, held results, queries, tickets and prepared statement handles, their expiry and the sign-in limits (`sessions.zig`); results as Arrow arrays cut into batches (`results.zig`); parameter values from Arrow arrays (`params.zig`); bulk ingest's Arrow fields and arrays (`ingest.zig`); the Flight SQL calls, server information and metadata (`flight_sql.zig`, `sql_info.zig`, `metadata.zig`: queries over `information_schema`); the client of `--connect` (`client.zig`); TLS certificates, keys and handshakes over the dependency `tls.zig` (`tls.zig`) | the command line, signals |
| `cli` | Command line, `-c`/stdin/interactive shell, table/CSV/JSON output, line editor (`editor.zig`: one buffer per statement over its lines, wrapped rows, redrawn whole after every key with syntax highlighting unless `NO_COLOR`, reverse search with Ctrl-R, Tab completion through a `Completer`: common prefix, then a list), Tab completion's candidates (`complete.zig`: one query over `information_schema` per Tab through the shell's `Runner`, so it works over `--connect` too; keyword case, quoting, suffixes), the history file (`history.zig`: `~/.scratchdb/history`, loaded at the first edited line, one line appended per entry under a lock, trimmed by an atomic rewrite), terminal raw mode and signal handlers of `serve` (the only platform code there), `serve` (`serve.zig`: options, data directory rule, listener list, password, startup lines) | engine internals |
| `extension` | The C boundary to extensions (`abi`: function table, Arrow C Data Interface) and the Zig wrapper extension authors use | the engine (a leaf like `types`) |
| `slt` | The `.slt` parser, a small regex matcher for error expectations, the runner | engine internals (uses the public `scratchdb` module) |

There is no separate optimizer module yet: the binder makes conversions
explicit and `plan/joins.zig` distributes filters over joins (taking
apart `OR`s whose branches share a condition or filter each input).
Rewrites that need statistics or cost come when a step needs them.

## How a statement runs

```mermaid
sequenceDiagram
    autonumber
    participant I as Interface (CLI)
    participant S as Session.execute
    participant P as sql.parser
    participant B as plan.binder
    participant F as fs + parquet
    participant X as exec.pipeline
    participant R as Result sink

    I->>I: session.splitScript (split at semicolons)
    loop each statement
        I->>S: execute(text)
        S->>S: take the database's lock (statements that write: one at a time)
        S->>P: parse into AST (statement arena)
        alt BEGIN / COMMIT / ROLLBACK
            S->>S: session/transaction: open, commit (validate, merge, publish) or discard
        else LOAD 'path'
            S->>S: session/extensions: dlopen, build id, init
        else SET / SHOW / RESET
            S->>S: session/settings: the session's settings
        else any other statement
            S->>S: in the open transaction, or one of its own (autocommit)
        end
        alt DROP TABLE / DROP VIEW / CREATE SCHEMA / DROP SCHEMA
            S->>S: a new working snapshot of the catalog
        else CREATE VIEW
            S->>B: bind the query once (errors, column names)
            S->>S: store the query's text in a new working snapshot
        else COPY ... TO
            S->>B: bind options, format and the query
            S->>S: leave the lock (as a query)
            S->>F: check the target, create a temporary file
            S->>X: pipeline.run into the COPY sink (CSV, JSON or Parquet writer)
            S->>F: flush, sync, move into place (on failure: delete)
            S->>S: take the lock again
        else CREATE TABLE / INSERT
            S->>B: bind the definition, the rows' query
            B-->>S: table definition, insert plan
            S->>X: pipeline.run into the insert sink
            X-->>S: new segments: the table's next version, in a new working snapshot
        else INSERT ... ON CONFLICT DO UPDATE
            S->>B: bind excluded (the insert's rows) LEFT JOIN target ON key
            S->>X: pipeline.run into the DML sink (updates, new rows)
            X-->>S: rewrite + new rows appended, keys rebuilt (or a plain insert)
        else MERGE
            S->>B: bind target (with positions) JOIN source ON condition, action and values as CASE
            S->>X: pipeline.run into the DML sink (updates, deletes, new rows)
            X-->>S: as for ON CONFLICT DO UPDATE
        else DELETE / UPDATE
            S->>B: bind the target with row positions, USING/FROM, WHERE, SET
            B-->>S: plan: positions (and new rows)
            S->>X: pipeline.run into the DML sink
            X-->>S: the next version (untouched segments shared); keys rebuilt if needed
        else query
            S->>S: the transaction's clock; the session's zone
            S->>B: bind(AST, function registry, zone, start)
            B->>F: glob paths, read footers only
            F-->>B: schemas, statistics
            B-->>S: bound.Plan (typed, names resolved)
            S->>S: leave the lock (after any waiting checkpoint)
            S->>X: pipeline.run(plan)
            X->>F: read column chunks (byte ranges)
            X->>R: push batches (≤ 2,048 rows)
            R-->>X: Flow (more | stop)
            S->>S: take the lock again
        end
        S->>S: failed: back to the statement's starting snapshot; autocommit: commit
        S-->>I: Outcome: Result or Failure
    end
```

- **Parse** (`src/sql/`): one statement into an AST. Every node keeps the
  byte span of its text, so column names and error messages quote the SQL
  as written. The statement kinds are queries, `CREATE TABLE`, `INSERT`,
  `DELETE`, `UPDATE`, `DROP TABLE`, `ALTER TABLE`, `CREATE VIEW`, `DROP VIEW`, `CREATE SCHEMA`, `DROP
  SCHEMA`, `COPY ... TO`, `LOAD`, `SET`, `SHOW` and `RESET` of a setting,
  `CREATE USER`, `ALTER USER`, `DROP USER`,
  `SHOW TABLES`/`SCHEMAS`/`DATABASES`/`USERS`, `SHOW CREATE TABLE`/`VIEW`, `DESCRIBE`,
  `EXPLAIN [ANALYZE]` around another statement, the
  transaction statements (`BEGIN`, `COMMIT`, `ROLLBACK` and their
  synonyms), and `PREPARE`, `EXECUTE` and `DEALLOCATE`. Parameters
  (`$1`, `?`) parse only inside a prepared statement; `EXECUTE` parses
  the kept text again and runs it in its own place, with the values
  bound as the parameters (the binder's `Env.parameters`), so every
  statement kind runs as if written directly. Preparing binds the
  statement to fix its parameters' types from their context. Table and
  view names take up to three parts (`catalog.schema.name`), column
  references up to four.
- **Settings** (`src/session/settings.zig`): one table describes every
  setting (scope, parsing, display). A `Session` keeps its own values
  between statements, the `Database` the values `SET GLOBAL` set and the
  defaults; a session's value is its own, else the database's, else the
  default. `SET`, `SHOW` and `RESET` (also `GLOBAL`) are run by the
  session without binding, outside transactions; with a data directory,
  `SET GLOBAL` is first saved through the write-ahead log (and later the
  catalog file) of the main catalog. A config file (`--config`,
  `SCRATCHDB_CONFIG` or `<data-dir>/scratchdb.toml`, read by
  `Database.loadConfig` before the data directory is opened) adds a level
  between `SET GLOBAL` and the defaults, and may name the data directory. A query takes
  its transaction's clock (read at `BEGIN`, or when an autocommit
  statement starts) and the session's zone; both travel with it (binder `Env`, pipeline
  `Env`, `eval.Context`, the `Result`), so every part of a statement sees
  one instant and one zone, and clock functions are folded at bind time.
- **Users** (`src/session/users.zig`, step 18.1): `CREATE USER`, `ALTER
  USER` and `DROP USER` run outside transactions, as `SET GLOBAL` does.
  Users belong to the main catalog's data directory (in memory without
  one): a map of name to Argon2id hash in PHC form, saved through the
  write-ahead log (change `user`) and the catalog file (`users`), like
  saved settings. The server's `Handshake` checks a name and password
  with `users.Credentials` (an unknown user costs a hash of a dummy, so
  it takes as long as a wrong password) and opens the session with
  `Database.sessionAs`; `current_user` folds the session's user at bind
  time.
- **Privileges** (`src/session/access.zig`, step 18.2): roles, admins,
  memberships, owners and grants are entries of one access store per
  catalog (a `Saved` map, logged as change `access` and checkpointed in
  the catalog file under `access`), so grants live and die with the
  catalog of their object. A statement first gets its `Rights` (the
  local CLI and admins: everything; else the user, `PUBLIC` and every
  role reached through memberships). Admin-only statements are refused
  in `runParsed`; DDL checks ownership and `CREATE` in `session.zig`;
  reads and writes are checked in the binder through `Env.access`, as
  each table, view or file is bound, and a view's query is checked with
  its owner's rights. A commit records the owners of the objects it
  creates and drops the entries of the objects it drops in its own log
  record. `information_schema` lists only what the rights can use.
- **File access** (`src/session/files.zig`, step 18.3): a user who is not
  an admin reads files only under `file_read_directories` and writes
  them only under `file_write_directories` (list settings). The binder
  asks `Env.access` for every path it opens, a glob's fixed directory
  before listing it; the session's `Policy` compares the path as
  written and in its real form (symbolic links followed) with the
  allowed directories by whole components, and refuses the data
  directories and the temporary directory.
- **Activity** (`src/session/activity.zig`, step 19.2): `Database.activity`
  lists every session (a `SessionRecord` the session owns: id, user,
  client address, protocol) and every running statement (a
  `StatementRecord` that owns the statement's `Cancel` token, from before
  the database lock until the statement ends, or until a streamed query's
  `Query.deinit`), under a mutex of its own. `information_schema.sessions`
  and `queries` copy them; `KILL QUERY` requests the token's stop and
  wakes a streamed query's buffer, `KILL SESSION` marks the session
  record, whose next statement rolls back and fails. The token counts the
  rows its `Checked` sink passed and the memory the statement's threads
  allocated: `exec.cancel.current`, a thread-local the session and every
  task a statement starts set, is read by the accounting allocator.
- **Introspection** (`src/session/introspection.zig`): a name in the
  schema `information_schema` resolves to a table built for the
  statement from the snapshots it sees (every catalog's schemas, tables,
  views, columns, and the function names), from the database (users,
  sessions, running statements) and from its session (settings, prepared statements), as a `Version` of fresh
  segments that the binder gets like any table's (`TableInfo.system`
  refuses writes). The columns of views come from binding `SELECT * FROM`
  each view. `SHOW TABLES`, `SHOW SCHEMAS` and `SHOW DATABASES` run fixed
  queries over these tables; `DESCRIBE x` binds `SELECT * FROM x` (or the
  query) and lists the plan's output columns.
- **Bind** (`src/plan/`): resolves names, types every expression, inserts
  explicit `cast` nodes, names the output columns, expands Parquet paths
  and globs into file sets (reading only footers), binds joins, set
  operations, CTEs and subqueries, and pushes join conditions down. It
  expands `GROUP BY` elements (`ROLLUP`, `CUBE`, `GROUPING SETS`) into
  deduplicated keys and grouping sets of key indexes, and `GROUP BY ALL`
  and `ORDER BY ALL` into keys and sort keys. It expands `*` and `t.*`
  with their `EXCLUDE` and `REPLACE` lists, and binds `DISTINCT ON` keys
  as projections (like `ORDER BY` keys) and `QUALIFY` as a condition over
  the window's row. A recursive CTE becomes a level over a recursive
  source (starting part, recursive part, the CTE's slot), whose recursive
  part reads the previous run's rows through a working-table source. The result is a
  `bound.Plan`: a tree of query levels, each with a source and its clauses
  as column indexes and typed expressions.
- **Execute** (`src/exec/`): the plan runs as one push pipeline (next
  section). The session's sink copies each batch into the `Result`'s arena,
  so a result is complete when `execute` returns. `Session.open` (change
  `streamed-results`) stops a query after binding and hands its plan,
  arena, `Held` tables and own transaction to a `Query`, whose pipeline
  later copies each batch into a chunk of a bounded buffer for a
  consumer (the Flight SQL server's `DoGet`).
- **Explain** (`exec/explain.zig`, `exec/profile.zig`, change `explain`):
  `EXPLAIN` binds its statement as it would run and turns the
  `bound.Plan` into a tree of operator rows, in the order `runQuery`
  builds them, expressions shown as their spans. `EXPLAIN ANALYZE` runs
  the statement with a `Profile` in `pipeline.Env.profile`: every
  connection between two operators becomes an `Edge` sink that adds the
  rows and the push's time to the counters of both (keyed by the bound
  object and the operator), so an operator's own time is its inclusive
  time less its downstream's; parallel workers wrap their copies the same
  way, and temporary files count the bytes they write. Without a profile
  no edge is made.
- **The lock** (`Database.lock`, change `concurrent-queries`): a
  statement takes it when it starts. Statements that write (`INSERT`,
  `UPDATE`, `DELETE`, `MERGE`, DDL), settings, `LOAD`, `ATTACH`,
  `DETACH`, `CHECKPOINT` and transaction control keep it to their end, so
  they run one at a time. A query (`SHOW` lists included) and `COPY ...
  TO` keep it only while they parse and bind: then `Database.leave`
  counts them in `running` and unlocks, the pipeline runs on the tables
  `Held` retained (immutable, their reference counts untouched until the
  end), and `Database.enter` locks again to release them. A checkpoint
  turns held segments into stored ones in place, so it runs only with
  `running` at 0: an automatic one after a commit is skipped while
  queries run, and `CHECKPOINT` and `DETACH` wait (`waitForQueries`,
  counted in `waiting`, during which no query leaves the lock). While a
  checkpoint waits, `Database.draining` is above 0 and every registered
  stream buffer is woken, so streamed queries stop waiting for their
  consumers and finish into memory: a client that stops reading holds no
  checkpoint up (design D4 of `streamed-results`). The
  registries a pipeline reaches through its plan (extension functions,
  added types) are read and appended to only under the lock and keep each
  entry where it is; the zone cache, list interning, the byte cache and
  the accounting allocator have locks or atomics of their own.

The full walkthrough, clause by clause, is "How a statement runs" under
"Engine notes" in `AGENTS.md`.

## Push pipelines

A source pushes batches of at most 2,048 rows (`batch_size`, a
compile-time constant) through a chain of operators into a sink. Each push
returns a `Flow`: `stop` from a satisfied `LIMIT` travels upstream and ends
the source early. A query level is one stretch of the chain; a derived
table pushes straight into the level around it, so nesting adds operators,
not pipelines.

```mermaid
flowchart LR
    subgraph sources [Sources]
        values[VALUES]
        one[one empty row]
        scan[Parquet scan]
        tablescan[Table scan:<br/>a version's segments]
        cte[CTE: inline<br/>or buffered rows]
        recursive[Recursive CTE:<br/>starting part, then<br/>recursive part per run]
        working[Working table:<br/>previous run's rows]
        join[Join]
        setop[Set operation:<br/>UNION ALL, INTERSECT,<br/>EXCEPT]
    end

    subgraph level [One query level]
        filter[filter<br/>WHERE → selection]
        project[project<br/>+ hidden sort keys]
        distinct[distinct]
        sort[sort / top-N]:::breaker
        distinct_on[DISTINCT ON<br/>after a full sort]
        limit[offset / limit]
    end

    subgraph grouped [Grouped level: replaces filter → project]
        agg[hash aggregate<br/>WHERE inside]:::breaker
        having[HAVING]
    end

    subgraph windowed [Level with window functions: before project]
        inputs[project<br/>window inputs]
        window[window: sort positions<br/>per specification]:::breaker
        qualify[QUALIFY]
    end

    sink[sink: result, insert sink,<br/>or the level above]

    sources --> filter --> project --> distinct --> sort --> limit --> sink
    sort -.-> distinct_on --> limit
    sources -.-> agg -->|finish: one row per group| having --> project
    filter -.-> inputs
    having -.-> inputs
    inputs --> window -->|finish: rows + one column per call| qualify --> project

    classDef breaker fill:#fde2c8,stroke:#c66
```

**Pipeline breakers** (shaded) are sinks for their input whose `finish`
pushes rows on once the source has ended: the sort (all rows, or the best
`limit + offset` in a heap), hash aggregation (one row per group, set by
set for grouping sets: one group table and set of states per grouping set,
all filled on the same pass over the input), the
window operator (every row with its window results), and the build sides
of a join and of `INTERSECT`/`EXCEPT`.

A level with window functions (`exec/window.zig`) projects its window
inputs (the calls' arguments and keys, and the columns its projections
use) after `WHERE` or `HAVING`, and the window copies those rows. In
`finish`, the frame offsets are evaluated once; then the calls with the
same `PARTITION BY` and `ORDER BY` share one sort of row positions and one
pass that finds partition and peer boundaries. Ranks, `ntile`,
`percent_rank`, `cume_dist` and `lag`/`lead` come from the boundaries.
For the functions over a frame (aggregates, `first_value`, `last_value`,
`nth_value`), every row's frame is computed in sorted positions (`ROWS`
and `GROUPS` by arithmetic, `RANGE` with a forward pointer per bound),
and an exclusion cuts it into at most three pieces. Aggregates use hash
aggregation's per-group states (`aggregate.States`) on one of four paths:
whole partitions; a frame that only grows (rows added as its end moves,
one result per end); other frames through a segment tree over the sorted
rows (fanout 16: `update` for the ragged ends of a frame, `combine` for
whole nodes, batched per output batch of fresh states); and, for
`DISTINCT` over such frames, every row of every frame. The level's
projections then run over the window's rows, behind `QUALIFY`'s filter
when the level has one.

`DISTINCT ON` uses distinct's hash set over its key columns (projections,
visible or hidden) and passes on only the output columns. Without `ORDER
BY` it takes distinct's place; with it, it follows a full sort (no top-N:
`LIMIT` counts rows after it) that passes on every projection, so the
first row per key it sees is the first in `ORDER BY` order.

```mermaid
flowchart LR
    right[right input<br/>pipeline] -->|push| build[build side:<br/>copy rows, GroupTable<br/>on keys]:::breaker
    left[left input<br/>pipeline] -->|push| probe[probe side:<br/>match, residual,<br/>USING columns]
    build -. "ready before probing" .-> probe
    probe --> out[level above]
    build -->|finish: unmatched<br/>right/full rows| out

    classDef breaker fill:#fde2c8,stroke:#c66
```

Joins with key pairs (`=` across the sides) probe a hash table; joins
without keys pair every row (nested loop). Uncorrelated subqueries in
expressions run as pipelines of their own, on first need, through the
statement's `subquery.Runner`, which keeps each result for the rest of the
statement; a materialized CTE fills a row buffer there once and pushes it
to every reference.

Table functions (`unnest`, `generate_series`, `range`) are a source,
`exec/generate.zig`: their arguments are evaluated once, or, when they
reference the `FROM` items before them, once per row of a domain (they
are decorrelated like a LATERAL subquery and joined by its lateral join,
whose hash chains keep build order, so elements stay in order). Output
batches come from an arena reset after each push. A level with `unnest`
in its select list projects the lists and the columns it needs, then
`generate.Expand` repeats each row once per element of its longest list,
then a final stage evaluates the projections; distinct, sort and limit
follow as usual.

A recursive CTE (`runRecursive` in `exec/pipeline.zig`) runs its starting
part once, then its recursive part again and again; each run reads the
rows the previous run added from the runner's working table for the CTE's
slot, and every row goes downstream in the push that made it, through a
`Distinct` for `UNION` and a copy into the next working table. It ends
when a run adds no rows, when the downstream says `stop`, or with an
`execution` error after 1,000,000 runs. Before each run the CTE buffers
and kept build sides bound inside the recursive part are reset, and its
pipelines allocate from an arena that the next run resets.

A set operation is the source of a level of its own, whose projections
are the identity and whose `distinct` removes duplicates for the forms
without `ALL`. `UNION` runs both operand pipelines into that level, one
after the other (no operator, no copies). `INTERSECT` and `EXCEPT`
(`exec/setop.zig`) run the right operand into a build side, a
`GroupTable` over all columns with a count per distinct row, then push the
left operand through a probe that keeps a row by its count (and counts it
down for `ALL`). The level's distinct compares only the output columns, so
hidden `ORDER BY` keys of a set operation travel along.

```mermaid
flowchart LR
    r[right operand<br/>pipeline] -->|push| b[build side:<br/>GroupTable + counts]:::breaker
    l[left operand<br/>pipeline] -->|push| p[probe: keep by count]
    b -. "ready before probing" .-> p
    p --> lvl[level: distinct<br/>unless ALL, sort, limit]
    ul[UNION: left, then right<br/>operand pipeline] --> lvl

    classDef breaker fill:#fde2c8,stroke:#c66
```

The shared hash table is `exec/hash.zig`'s `GroupTable`, used by
`DISTINCT`, hash aggregation, the build sides of joins and of
`INTERSECT`/`EXCEPT`, and subquery sets. It
compares by "not distinct": NULL equals NULL, NaN equals NaN, -0.0 equals
0.0.

### Parallel regions

A level whose source is a Parquet scan or a table, possibly through
derived tables, inlined CTEs and views that only filter and project, and
through the probes of joins (the *chain* of steps), runs as a parallel region (`exec/parallel.zig`) when the
session's `threads` is above 1 and the source has at least two morsels: a
Parquet row group after pruning, a run of held table segments (122,880
rows), or one row group of a table's data file. Threads of the
database's `std.Io` (and the statement's own) take morsels in order and
push each through their own copy of the chain and of the level's first
stage. The gate passes their batches downstream in morsel order, one
push at a time, so every operator after it (distinct, sort, window,
limit, joins, sinks) runs as before and sees the batches of a serial run.
A grouped level instead gets one partial aggregation per thread; at the
end their groups are absorbed by the level's aggregation in order of
first appearance (ordered and extension aggregates stay on one thread
behind the gate). A failure stops handing out later morsels, and the
earliest failing morsel's error is the statement's.

Joins (change `parallel-joins`): before a region whose chain passes
through joins runs, their build sides are made, outermost first. A
right input that is itself a chain is built by a region whose threads
end in a collector each (rows, keys and hashes per thread, numbered in
morsel order afterwards); then threads fill 64 key tables, one each, in
row order, so a key's matches come in the order of the right input. In
the region each thread probes with its own `join.Probe`, the build side
only read (matched flags of right and full joins set atomically);
unmatched build rows follow after the region, through the steps above
the join. A join whose build side spilled cuts the chain into segments:
threads write their probe rows to their own spill files, and the next
segment's morsels are the partition pairs, each joined by one thread.

`DISTINCT`, set operations and `DISTINCT` aggregates (change
`parallel-distinct`): a level's `DISTINCT` (and `DISTINCT ON` without
`ORDER BY`) stays behind the gate, but each thread first drops the rows
its own earlier rows repeat (`distinct.Local`), which never drops a
group's first row. The operands of `UNION`, `INTERSECT` and `EXCEPT` run
as regions that end in the result level's stage; the right input of
`INTERSECT`/`EXCEPT` is counted into per-thread tables absorbed by the
operator (`setop.Local`), and without `ALL` every thread probes it
read-only (`setop.Reader`). Partial aggregations keep their `DISTINCT`
calls' (group, arguments) pairs; at the merge the pairs are split into
64 hash partitions, each deduplicated and aggregated by one thread, and
the partitions' states are combined into the level's
(`aggregate.DistinctMerge`).

Sorts and windows (change `parallel-sort-and-window`): every sort
orders tied rows by their position in the source (a row counter on one
thread; morsel, batch and row in a region), so its result does not
depend on the number of threads. A level whose first stage feeds its
sort runs that stage and a sort per thread (`sort` mode); each keeps its
rows (or its top-N heap) and spills its runs into the level sort's
temporary file under the region's lock, and when the region ends the
level's sort adopts their rows and merges everything. Sorting itself
(`exec/workers.zig`: slices sorted on several threads, then merged in
rounds split by merge path) runs at every sort's `finish` and spilled
run, and per window specification. A window then cuts its sorted rows
into ranges of whole partitions of about 32,768 rows (cuts by the data,
not the thread count) and computes them as tasks, each in a view of the
window that writes its results by sorted index.

```mermaid
flowchart LR
    rm[right input's<br/>morsels] --> c1[thread: stage +<br/>collector]
    rm --> c2[thread: stage +<br/>collector]
    c1 --> kt[64 key tables,<br/>one thread each]:::breaker
    c2 --> kt
    lm[left input's<br/>morsels] --> p1[thread: chain +<br/>probe + steps above]
    lm --> p2[thread: chain +<br/>probe + steps above]
    kt -. "read only" .-> p1
    kt -.-> p2
    p1 --> gate[gate or partial<br/>aggregations]
    p2 --> gate

    classDef breaker fill:#fde2c8,stroke:#c66
```

```mermaid
flowchart LR
    m[morsels:<br/>row groups,<br/>segment runs] --> t1[thread 1:<br/>chain + first stage]
    m --> t2[thread 2:<br/>chain + first stage]
    m --> tn[thread n: ...]
    t1 --> g[gate:<br/>morsel order]
    t2 --> g
    tn --> g
    g --> rest[rest of the level,<br/>one push at a time]
    t1 -. "grouped level" .-> pa[partial<br/>aggregations]
    t2 -.-> pa
    pa -. "merge in order of<br/>first appearance" .-> agg[level's aggregation]:::breaker

    classDef breaker fill:#fde2c8,stroke:#c66
```

## Columnar data

Vectors follow Arrow's memory layout, so batches can cross to extensions
(and later to Flight SQL clients) without conversion.

```mermaid
flowchart LR
    batch[Batch<br/>len ≤ 2,048] --> v1[Vector: column 1]
    batch --> v2[Vector: column 2]
    batch --> vn[...]
    v1 --> validity[validity bitmap<br/>1 bit per row,<br/>64 rows per word]
    v1 --> values[values in the type's<br/>physical layout]
    v2 --> views[string views, 16 bytes:<br/>≤ 12 bytes inline, or<br/>length + prefix + pointer]
    views --> bytes[(bytes: vector arena,<br/>Parquet page, or<br/>dictionary page)]
    vn --> lists[list view: offset + size<br/>per row]
    lists --> child[child vector of the<br/>element type, shared<br/>by gathers; itself a<br/>list for nested lists]
    vn --> fields[struct: one vector<br/>per field, same slots<br/>as the struct]
```

The physical layouts are Arrow's: `boolean` (one byte per value),
`i8`, `i16`, `i32`, `i64` (`TINYINT` to `BIGINT`, and decimals up to 18
digits; `i32` also holds `DATE` as days since 1970-01-01, `i64` `TIME`
and `TIMESTAMP` as microseconds), `i128` (wider decimals, and `UUID`: its
16 bytes big-endian with the top bit flipped, so signed order is byte
order), `f32` (`REAL`),
`f64` (`DOUBLE`), string views (`VARCHAR` and `BYTEA`, which differ only
in their type: `BYTEA` is a family of its own and compares bytes
unsigned), `list` (Arrow's `ListView`: an offset and a size per row into a
child vector, which grows as rows are set; a `Value.list` is a view of
elements in a child, valid as long as that vector, like a string slice),
`struct` (one vector per field, with the struct vector's slots and its
validity; a NULL struct's fields are NULL; a `Value.struct` is a slot of
those field vectors, valid as long as they are), and `interval` (16 bytes: months `i32`,
days `i32`, microseconds `i64`, as Arrow's `month_day_nano` but in
microseconds; Flight SQL will convert). Sort, hash, comparison and
`min`/`max` order intervals by their length, a month counting 30 days. A type added at runtime (`SqlType.added`, a name over a core
type) uses its storage type's layout, so operators never see it. Arithmetic
has kernels for `BIGINT`, `DOUBLE` and decimals only: the binder casts
narrower integers to `BIGINT` and `REAL` to `DOUBLE` first. Lists compare,
sort and hash through one total order on values (`types.value.order`,
recursive through `ListRef`s), which the compare kernels, `orderValue`,
`sort.orderAt`, `hash.equalAt` and `hash.hashValue` call at their `.list`
arm, value by value rather than in typed loops; operators that copy rows
(`Vector.set` of a `get`) copy a list's elements into their own child.
List literals, subscripts and slices are calls (`list_value`,
`list_extract`, `list_slice`) evaluated in `eval.listCall`. The list function
library runs row by row in `eval.listFunction` (results built with
`vector.setListValues`); `list_sum` and the other list aggregates feed
every element into `aggregate.States` with its row as the group
(`eval.listAggregate`), so they share the aggregates' types and rules. List types (`SqlType.list`, a pointer to the element type) are
interned in the `Database`'s `ListTypes`, because Parquet footers are
decoded in the statement's arena while a `Result` keeps its column types;
so are struct types (`SqlType.struct`, a pointer to a `StructType` with
the field names and types, `ListTypes.structOf`). Structs compare, sort
and hash through the same `types.value.order` field by field. Literals
are calls of `struct_pack` (`{...}`, `ROW(...)`), field access
(`s.a`, `s['a']`) a call of `struct_extract` with the field's index as a
constant; a Parquet struct column is read by one column reader per leaf
(`scan.StructLeaves`), its validity taken from the first leaf's
definition levels. Map types (`SqlType.map`, `ListTypes.mapOf`) are
lists of interned entry structs `STRUCT(key K, value V)`:
`SqlType.elementType()` gives the entry type, so the list layout,
`order`, hashing and the log serve maps unchanged; a map compares as its
list of entries, in insertion order. `eval.buildMap` builds every map and
refuses NULL and repeated keys; a Parquet map column is read as two list
leaves (key and value) whose leaf values become the entry struct's
fields (`scan.mapVector`). Fixed-size arrays (`SqlType.array`,
`ListTypes.arrayOf`) are lists too: their element type is the child's,
and casts and the log keep every value at the array's size; Arrow's
`FixedSizeList` is left to the wire (Flight SQL). The distance functions
(`vector_distance`) read the child vector's `f32`/`f64` storage directly
in `@Vector` lanes, and nearest-neighbour search is the sort's top-N.

A constant vector stores one value standing for every row. Filters do not
copy: they produce a selection of row indexes, and expressions are
evaluated on the selected rows only. Arithmetic and comparisons run as
typed loops; casts and functions go row by row through `types`.

## Reading Parquet

```mermaid
flowchart TD
    path["FROM 'sales/**/*.parquet'<br/>or read_parquet(...)"] --> glob[fs.glob: expand,<br/>sorted by path]
    glob --> footer[read footer per file<br/>last 64 KiB]
    footer --> schema[combine schemas by name,<br/>lossless widening;<br/>Hive partition columns,<br/>filename]
    schema --> bound[bound source:<br/>per file, a fill per column]

    bound --> perfile{per file}
    perfile --> prunef[prune: partition values,<br/>filename, statistics]
    prunef -->|may match| rg{per row group}
    rg --> pruner[prune: row group statistics]
    pruner -->|may match| read[read byte ranges of<br/>the used column chunks]
    read --> pages[pages: decompress<br/>Snappy / gzip / zstd / Brotli /<br/>LZ4_RAW / LZ4]
    pages --> decode[decode levels and values:<br/>plain, dictionary, RLE,<br/>delta, byte stream split;<br/>lists: repetition levels,<br/>assembled per level]
    decode --> vec[vectors in the<br/>table's types]
    vec --> push[push batches<br/>never span row groups]
```

Planning reads only footers; execution opens one file at a time and reads
only the column chunks the query uses. A list column (`LIST` groups in the
standard and the legacy forms, nested to any depth) is one leaf column
with repetition and definition levels: the reader decodes the levels of a
batch's rows (a row may continue on the next page; the value that starts
the next batch stays as a lookahead), assembles per nesting level an
offset, a size and a validity bit per list, then decodes the leaf values
of each page segment with the flat decoders; the scan wraps these arrays
as nested list vectors without copying. Statistics of list columns are
never used, nor the bounds of `UUID` and `INTERVAL` columns. Brotli pages
need the static dictionary, which the `Database` owns (`Database.brotli`,
unpacked on first use) and the scan hands to each column reader. Besides comparisons, `IS NULL` and `IN` lists, pruning uses
`c LIKE 'prefix...'` on a `VARCHAR` column: it skips when no value
between the bounds can start with the pattern's literal prefix (`max <
prefix` or `min >= succ(prefix)`). Pruning is conservative: any case it
does not handle keeps the data. Every byte from a file is untrusted input:
decoders are bounds-checked, fail with an `io` error instead of crashing,
and are fuzz-tested.

## Writing files

`COPY ... TO` writes one file. The binder checks options and format before
anything touches the disk; then `fs.Output` checks the target (no
directory; an existing file only with `OVERWRITE`; an existing parent) and
creates a temporary file in the target's directory (on Linux without
`OVERWRITE` an unnamed one). The query runs into `exec/copy.zig`'s sink,
which hands its batches to `exec/writes.zig`'s `Ahead` (change
`parallel-writes`): rows are cut into blocks, a Parquet row group (at
most 122,880 rows) or 32,768 CSV or JSON lines; a full block is encoded
by a task of its own (`std.Io.concurrent`, rows copied into the block)
while the next fills, and blocks are written in order on the sink's
thread, so a file's bytes do not depend on the number of threads. With
one thread blocks are encoded in place, without copies. A Parquet block
is a `parquet.writer.Encoder` that `take`s its row group into a
`Group` (each column chunk's pages, borrowed from the encoder until it
encodes more, and statistics); `parquet.Writer.addGroup` appends it to the file and writes
the row group's metadata, with min/max and null-count statistics that
our own pruning reads. Under a memory limit the first block is encoded in place, and a later
one goes to a task only when the limit leaves room for it beside those
in flight (from the largest block so far); otherwise it is encoded in
place, as with one thread. At the end the writer adds the footer, and the output is flushed,
synced and moved into place by a hard link (no `OVERWRITE`, so a file that
appeared meanwhile is never replaced) or a rename; any failure deletes the
temporary file. Readers see the old file or the new one, never a part.
The file is outside the transaction: `ROLLBACK` does not remove it. The same writer writes the data files of checkpoints and of the Iceberg
spike (`iceberg`): with each column's Iceberg `field_id` in the schema, and its
per-file summary (values, NULLs, bytes, bounds) feeding the manifest.
`writer.Options` choose the codec and dictionaries: `COPY TO` and the
spike write Snappy and `PLAIN`; table files are `LZ4_RAW` and dictionary
encoded (step 14.3). A dictionary chunk keeps a hash map of each value's
`PLAIN` bytes to its index; data pages hold the indexes in the hybrid
encoding, and the dictionary page is written before them when the row
group ends. A chunk falls back to `PLAIN` pages when its dictionary would
pass 1 MiB, and drops the dictionary when its first page shows it saves
nothing (unique values). Load files and the data files of checkpoints
(`storage/tables.zig`, `FileBlock`) go through `Ahead` too: load files
at the session's `threads`, checkpoints at the database-wide value; a
table's held segments are not copied (they stay as they are), rows a
cursor reads from stored segments are.

```mermaid
flowchart LR
    sink[sink:<br/>batches in order] --> fill[block being filled<br/>rows copied]
    fill -- full --> t1[task: encode +<br/>compress block k]
    fill -- full --> t2[task: block k+1]
    t1 --> out[file: blocks<br/>appended in order]
    t2 --> out
```

## Tables

Tables live in memory; with a data directory every commit is also
written to its write-ahead log and replayed when the database is opened
again, and the rows a checkpoint wrote are read from the table's data
files instead of memory (see "Data directory" below). The catalog
(`exec/catalog.zig`), shared by all sessions of the database, is the
main catalog `scratchdb` or one that `ATTACH` added (see "Catalogs"
below): a list of schemas, starting with `public` (which cannot be
dropped). A schema holds tables and views in one namespace
(names case-insensitive, spelling kept). A `Table` (`exec/table.zig`) has
columns, defaults kept as SQL text, and `PRIMARY KEY`/`UNIQUE` keys with
a hash index each; a `View` has its query's text and its column list.

The catalog is a `Snapshot`: an immutable, reference-counted value of all
schemas, and per schema its entries, each a table with the `Version` of
its rows, or a view. A change builds a new snapshot that shares every
schema it leaves alone (copy-on-write); each catalog's `current` is its
last committed one. A transaction (`session/transaction.zig`) keeps, per
catalog it uses, the snapshot it began on (`base`) and its own working
snapshot (`work`).

```mermaid
flowchart LR
    current[Catalog.current<br/>Snapshot] --> public[Schema<br/>public]
    current --> other[Schema<br/>sales, ...]
    work[a transaction's work<br/>Snapshot] --> public2[Schema<br/>public, copied]
    work --> other
    public --> view[View<br/>query text,<br/>column list]
    public --> e1[Entry: Table + Version]
    public2 --> view
    public2 --> e2[Entry: Table + newer Version]
    e1 --> table[Table<br/>columns, defaults,<br/>committed key indexes]
    e2 --> table
    e1 --> s1[Segment<br/>2,048 rows]
    e1 --> s0[Segment<br/>partly filled]
    e2 --> s1
    e2 --> s3[Segment<br/>refilled copy]
```

- **Versions and segments.** A version is an immutable list of segments;
  a segment holds up to `batch_size` rows in the executor's vector layout,
  with its strings and list elements in its own arena. Both are reference
  counted. A table scan pushes each segment as a batch over its own
  vectors, without copying (operators never write into incoming batches).
- **Stored segments.** With a data directory, a segment whose rows a
  checkpoint wrote is *stored*: it keeps its length and lineage but no
  vectors, and points to a `stored.File` (a data file's footer, the file
  column and read type of each table column) and its first row there. A
  checkpoint changes segments from held to stored in place, so every
  version and transaction that lists them reads them from the file from
  then on. The table scan reads consecutive stored segments of one file
  as a run, row group by row group (`stored.push`: the used columns'
  chunks, row groups skipped by the filter's statistics unless row
  positions are wanted), converting values to the declared types. Code
  that copies rows (`Rewrite`, key merges at commit, the checkpoint
  writer) reads them through a `stored.Cursor`,
  which continues where its last read ended, so a version walked in
  order is read once. An insert never refills a stored last segment: new
  rows start a new segment. A stored segment may be *masked*
  (`stored.Place`: `span` rows of the file from its first row, and a
  bitset of the deleted ones); its length counts the visible rows, the
  scan gathers them out of each batch it reads, and positions count
  visible rows only.
- **Snapshot reads.** Binding a table reference retains the table and
  the version its transaction's working snapshot lists, so a statement
  reads every table as of its start, also one that it inserts into or
  that a later statement drops; a transaction reads the catalog as of
  its `BEGIN` plus its own changes.
- **Inserting.** `INSERT` and `CREATE TABLE ... AS` run their query into
  the insert sink (`exec/insert.zig`): per batch it checks `NOT NULL`, then
  each key (against the committed index, then adding it to the
  transaction's private index; for a table the transaction created, its
  own index), and copies the rows into private segments; the first one
  starts with a copy of the version's partly filled last segment
  (copy-on-write). On success the new version (old full segments shared,
  new ones appended) goes into a new working snapshot; on failure the
  segments are freed and the key indexes truncated to their size before
  the statement, so a statement takes effect completely or not at all.
  `CREATE TABLE ... AS` builds its table privately and puts it into the
  snapshot only when its rows are in.
- **Keys of stored rows.** Key indexes hold only the keys of held rows; a
  checkpoint shrinks them to the rows still held, and opening reads no
  key column. Keys a statement adds are checked against the stored rows
  by `exec/keycheck.zig`: per key, a scan of its columns over the stored
  segments that skips row groups whose statistics lie outside the range
  of the new keys, through the byte cache. Inserts check once at the end
  of the statement (`ON CONFLICT DO NOTHING` per batch), rewrites that may
  add keys after indexing their held rows, and commits against stored
  rows others committed since the transaction began.
- **Streaming loads.** With a data directory, a statement whose new rows
  reach one row group (122,880) gets a `Loader` (`insert.Loader`,
  implemented by `storage/loads.zig`): the held new rows and all later
  ones are written into one Parquet file in `loads/` (the table file
  layout), and `finish` turns them into stored segments over that file
  (`stored.File.load`: the file's column summaries; the file deletes
  itself at its last release). Keys are checked as before. The log
  records a reference to the file (`changes.zig` tag `load`, rewrite run
  kind 2) instead of the rows; the `Directory` holds every logged load
  file until a checkpoint, which hard-links a file that a table's
  appended rows cover whole into the table's `data/` directory as one
  Iceberg data file (statistics from the summaries; rows between such
  files are written as files of their own, in row order). `rebase` shares
  stored segments, so a load committed after others stays on disk.
  Opening deletes files in `loads/` that no log record references.
- **Deleting and updating.** `DELETE` and `UPDATE` bind as a query over
  the target table with a hidden `BIGINT` column of row positions (and,
  for `UPDATE`, the new values of every column, joined with `USING`/`FROM`
  items). The DML sink (`exec/dml.zig`) collects the positions (and new
  rows), sorts them and builds the next version with `table.Rewrite`:
  segments without a changed row are shared, held ones with changed rows
  compacted into fresh segments, rows in their order, and stored ones
  masked (`Rewrite.keepRows`: the kept rows as a masked copy, nothing
  read from the file; a segment left without rows is dropped). The new
  version of a changed stored row goes to the end of the table, a
  changed held row stays in its place. A row matched twice by `UPDATE
  ... FROM` is an error. Keys are checked once per statement: when rows
  go away or a key column is assigned, the indexes are rebuilt over the
  new version, and the transaction keeps the rebuilt ones (`full`
  private keys) until it commits.
- **Upserts.** `INSERT ... ON CONFLICT DO NOTHING` (and `INSERT OR
  IGNORE`) runs the insert sink in skip mode: rows whose arbiter key is
  taken (committed, in the target index, or by an earlier row of the
  statement) are dropped before the usual checks. `DO UPDATE` (and
  `INSERT OR REPLACE`) binds as the insert's rows (`excluded`) left-joined
  with the target (with positions) on the key; the DML sink takes matched
  rows as updates and the others as new rows. Without updates the new rows
  go through the insert sink; otherwise they are appended to the rewrite
  and every key is rebuilt.
- **Merges.** `MERGE` binds as the target (with positions) joined with
  its source: an inner join for `WHEN MATCHED` clauses only, a right join
  when `NOT MATCHED` clauses need every source row, a left join for `NOT
  MATCHED BY SOURCE` (every target row), a full join for both; a hidden
  marker column of the source tells a target row without a source row.
  Per row, `CASE` expressions over the clauses in order give the action
  (update, delete, insert or none: filtered out) and every column's value.
  The DML sink takes the rows as for upserts, deleted ones dropped from
  the rewrite, and the session runs the result the same way.
- **Altered tables.** `ALTER TABLE` applies its actions to a working
  definition (`session/alter.zig`) and builds a new `Table` object with
  the old identity; columns carry Iceberg field ids, which renames keep
  and added or retyped columns take new. When the columns stay as they
  are (renames, defaults, `NOT NULL`, keys) the new table takes the old
  version as it is, after queries check its rows; otherwise a generated
  query over the old table fills an empty version through the insert
  sink. Views of the catalog are bound with a watch that records where
  they name a renamed table or column, rewritten, and bound again after
  the change. The log writes the new definition (`alter_table`) and, for
  a rebuilt table, all its rows; a checkpoint commits the new Iceberg
  schema (a version without a snapshot when no file changed).
- **Lineage.** Every segment has a `lineage`: a refilled copy of a last
  segment keeps it, and a fresh segment that starts with an old one's
  first rows records them as its `prefix`. From pointers, lineages and
  prefixes alone, `table.unchangedPrefix` tells how many first rows of a
  version another one still has: whether a version only gained rows
  (commit merge, log) and where a checkpoint must start writing.
- **Commit.** Under the lock, a transaction whose `base` is still current
  publishes `work` as it is (always so for autocommit). Otherwise the
  changes from `base` to `work` (schemas by identity, entries by name)
  are validated against the current snapshot, where a change that cannot
  be combined is a `conflict`, and replayed onto it; rows inserted into a
  table that others inserted into meanwhile are appended after theirs.
  A table rewritten (`DELETE`, `UPDATE`) by both is a `conflict`; a
  rewrite and rows others appended meanwhile combine (the rewrite, then
  their rows). The private keys are then checked against the committed
  indexes (a duplicate is a `constraint` failure) and added to them, or,
  for a rewritten table, take the rows others appended and replace them.
- **Names.** The session resolves a name through `Env.tables`: an
  unknown catalog or schema, an ambiguous one, a table (its version
  retained) or a view (its text copied into the statement). Unqualified
  names mean `public` of the default catalog (`scratchdb`, or a view's
  own catalog inside its query), after the CTEs in scope; qualified ones
  never mean a CTE.
- **Views are bound at each use.** A view reference parses the view's
  text after the statement's text (padded with spaces, so spans stay
  offsets into the plan's text, which grows by it), binds it as a query of
  its own that sees no CTE or column of the reading statement, applies its
  column list and becomes an ordinary derived table: nothing after
  binding knows views. `*` therefore expands to the columns its tables
  have now, and a view whose table was dropped fails when read, naming
  the view. The views being expanded (and the one `CREATE VIEW` creates)
  are on a stack, so a cycle is refused.
- **Conversions and defaults.** The binder makes the insert's query
  produce exactly the table's columns: listed values converted by the
  assignment rules (as explicit casts), defaults parsed and bound again
  from their text by each `INSERT`, `NULL` for the rest.
- **One statement at a time.** `Session.execute` holds the database's
  lock for the whole statement, so sessions on several threads interleave
  statement by statement, reference counts are plain integers, and the
  committed key indexes sit on the tables, outside versions.

## Data directory

A database opened on a data directory (`--data-dir`,
`SCRATCHDB_DATA_DIR`, `Database.openDirectory`) keeps the catalog in
memory as before and logs every commit (`src/storage/`):

```mermaid
flowchart LR
    tx[Transaction.commit<br/>merge, keys checked] --> c[Commit<br/>next snapshot, key marks]
    c --> diff[changes.compute<br/>current vs next]
    diff --> log[(scratchdb.wal<br/>record: length, CRC,<br/>commit number, changes)]
    log -->|fsync done| finish[Commit.finish<br/>Database.current = next]
    log -->|write failed| undo[Commit.undo<br/>keys truncated, io error]
    open[openDirectory] --> lock[(scratchdb.lock<br/>flock, process id)]
    open --> marker[(scratchdb.format)]
    open --> replay[replay<br/>records in order,<br/>torn tail cut off]
    log --> replay
    replay --> current[Database.current]
```

- **One record per commit.** The record holds what changed between the
  current snapshot and the next: schemas created or dropped, tables and
  views created, dropped or replaced (with their definitions and rows),
  rows appended to existing tables (only the new ones, column by column
  per segment), rows of a streaming load as a reference to its file in
  `loads/` (name and column summaries), and rewrites of tables
  (`DELETE`, `UPDATE`) as runs of rows kept from the old version (by
  position), new rows, and rows of load files. A commit that changes
  nothing writes nothing.
- **Publish after the log.** The next snapshot becomes current only
  after its record is synced; a failed write is cut back and the
  transaction ends with `io`. If cutting back fails too, the log is
  broken: reads go on, commits fail until the database is opened again.
- **Replay.** Opening reads the records in order and applies them to an
  empty catalog, rows through the insert sink with the tables' own key
  indexes. A record cut off at the end (a crash while writing) is
  removed; damage elsewhere refuses the open and leaves the files as
  they were.
- **Identities.** Tables carry an id (`Table.id`) that the log addresses
  rows by; ids continue after the largest replayed one.
- **Checkpoints.** `CHECKPOINT`, a commit that leaves the log at 16 MiB
  or more (`Database.checkpoint_threshold`), and `Database.deinit` call
  `Directory.checkpoint`: every table that gained rows (or is new) since
  the last checkpoint gets its new rows as one Parquet data file (load
  files linked as they are, the rows between them as files of their
  own) and a new Iceberg version in `tables/<schema>/<table>-<id>/`, its snapshot
  summary marked with the commit number (`scratchdb.commit`); a table
  whose version still shows its files' rows in order (some masked),
  followed by other rows, gets *deletion vectors* (Iceberg format
  version 3): a Puffin file in `data/` (`iceberg/dv.zig`: Roaring
  bitmaps) with one blob per file that lost rows, a file without live
  rows removed, the other rows appended; unless, from the first file
  that lost rows on, the deleted rows are at least as many as the live
  ones: then those files are replaced by one new file. Any other change
  keeps the data files up to the first one holding a changed row and
  writes the rest as one new file (an `overwrite` snapshot, or `delete`
  when nothing is left after the kept files). An append to files that
  lost no rows that would leave eight small files (under 983,040 rows)
  at a table's end merges them and the new rows into one file instead
  (compaction, an `overwrite`); commits leave out manifests whose
  entries are all deleted. The log records a masked segment's deletes as
  a bit per row (rewrite run kind 3). Then
  `scratchdb.catalog` (JSON: commit number, next id, schemas, views,
  tables with columns, SQL types, defaults, keys, location, version and
  row count) replaces the old one atomically, and the log is truncated
  to its header. A failed checkpoint removes the versions it wrote.
- **Storing rows.** Once the catalog file is written, the checkpoint
  stores the segments of every table it wrote in their data files
  (`tables.storeSegments`; a segment across two files stays held) and
  keeps each table's files in order (`Stored.files`). A file no stored
  version lists any more goes on the directory's `retired` list while
  segments of open transactions still point to it; each
  `Directory.checkpoint` (even with nothing to write) first releases the
  retired files nothing else holds and cleans up after them.
- **Cleanup.** A checkpoint's commit keeps two snapshots (the new one
  and its parent); afterwards `tables.sweep` deletes every file in a
  written table's `metadata/` and `data/` that its two newest versions
  do not reference and no open transaction reads (retired files), and the
  directories of tables the new catalog file no longer lists are deleted
  once none of their files is in use. A failed checkpoint sweeps the tables it
  rolled back; opening sweeps every table and deletes whatever under
  `tables/` the catalog file does not list.
- **Opening after a checkpoint.** `checkpoint.restore` builds the
  catalog from `scratchdb.catalog` and opens each table's version
  (`tables.open`: data files in sequence order, each footer read and its
  columns mapped by `field_id`, stored segments of 2,048 rows over it,
  masked by the file's deletion vector; no key column is read), first
  removing
  versions an interrupted checkpoint left (marked with a later commit);
  a version without the mark was written by another tool and fails the
  open. Replay then skips log records up to the catalog's commit.

```mermaid
flowchart LR
    cp[CHECKPOINT / threshold / close] --> tw[tables.write<br/>new rows → Parquet file,<br/>Iceberg version + marker]
    tw --> cf[(scratchdb.catalog<br/>written atomically)]
    cf --> tr[log truncated]
    open2[openDirectory] --> rs[checkpoint.restore<br/>settle, open tables:<br/>footers]
    cf --> rs
    rs --> rp[replay<br/>records after the catalog's commit]
```

- **One process.** The `flock` on `scratchdb.lock` keeps a second process
  (or a second database in the same process) out; the lock file names
  the holder's process id for the error message.

## Catalogs

A database has the main catalog `scratchdb` (in memory, or over the data
directory it was opened with) and the data directories `ATTACH` added
(`session/catalogs.zig`):

```mermaid
flowchart LR
    db[Database] --> main[Catalog scratchdb<br/>current, next_id,<br/>directory?]
    db --> att[attached: Catalog o, ...<br/>current, next_id, directory]
    tx[Transaction] --> p0[Part scratchdb<br/>base, work]
    tx --> p1[Part o<br/>base, work]
    p0 --> main
    p1 --> att
```

- **Each catalog is a data directory of its own**: its own snapshot,
  identities, write-ahead log, checkpoints and lock. Commits and
  checkpoints work per catalog; `CHECKPOINT` covers all of them.
- **Parts.** A transaction takes a catalog's snapshot at its first use
  of the catalog (the main one at `BEGIN`), and may change only one
  catalog, so a commit is one log record in one directory.
- **Names.** `c.s.t` names a catalog, `x.t` a schema of the default
  catalog or else catalog `x`'s `public`, `t` the default catalog's
  `public`; a view's query reads its own catalog.
- **`ATTACH` and `DETACH`** act at once, outside transactions. A detached
  catalog stays alive while transactions hold it; one that changed it
  fails at `COMMIT`.

## Memory and lifetimes

| Memory | Allocator | Lives until |
|---|---|---|
| AST, bound plan, per-statement state | statement arena (`Session.execute`) | the statement ends |
| Vectors of one batch | batch arena of the operator that made them | the batch has been pushed |
| Rows held by breakers (sort, distinct, aggregation, join build side, `INTERSECT`/`EXCEPT` build side, subquery results, CTE buffers, a recursive CTE's last two runs) | the database's accounting allocator | the query level or statement ends, also after errors |
| A spilling sort's runs; the partitions of a spilling aggregation, `DISTINCT`, `INTERSECT`/`EXCEPT` or hash join | temporary files in `temp_directory`, their names deleted at creation | the operator ends (the files are closed), also after errors and crashes |
| Parquet chunk buffers, decompressed pages | accounting allocator | the row group, or the batch that references them, is done |
| `Result` columns and batches; `Failure` text | their own arenas | the interface frees the outcome |
| Extension registry, `dlopen` handles | accounting allocator | the `Database` closes |
| Loaded time zones (`types.Zones`) | the backing allocator (the zones are set up before the `Database` has its final address; a zone is a few KiB) | the `Database` closes |
| Interned list types (`types.ListTypes`) | the backing allocator (as the zones) | the `Database` closes |
| Catalog snapshots, schemas, tables, views; table segments (rows, strings, list elements), versions, key indexes, table definitions | the database's accounting allocator (a segment's arena over it) | nothing references them any more: snapshots hold schemas, schemas hold tables, views and versions, versions hold segments; the current snapshot, open transactions (`base`, `work`) and running statements hold snapshots or versions |
| Data files' descriptions (`stored.File`: footer, column mapping) | accounting allocator | no stored segment points to the file and the data directory's lists (`Stored.files`, `retired`) no longer hold it |
| Cached column chunks of data files (`cache.Entry`) | accounting allocator (through `Cache.gpa`) | evicted when an allocation would pass the limit and no scan pins them, or their file is freed, or the `Database` closes |
| A transaction and its private key indexes | accounting allocator | `COMMIT`, `ROLLBACK`, or the end of the session (or of the statement, for autocommit) |

The accounting allocator counts every byte that counts against
`memory_limit` and refuses an allocation that would go beyond it
(`session/accounting.zig`), after asking its `Reclaimer`, the table
byte cache, to free unpinned chunks first: a statement then fails with the static
`resources` failure `memory limit exceeded`, unwinds what it allocated
and leaves the catalog as it was (its transaction's `work` is put back).
Table data is not tracked separately: `used_by_tables` (in
`scratchdb_memory()`, and the floor below which `SET GLOBAL
memory_limit` refuses to go) is the sum over the current snapshots'
segments and key indexes. The limit is lifted while a data directory
is opened and while `SET GLOBAL`/`RESET GLOBAL` run. What is not
counted is the rows marked "backing allocator" above, stacks and code.

```mermaid
flowchart LR
    ops[statement arenas, breakers,<br/>results, transactions] --> acc
    tables[table segments,<br/>key indexes, catalog] --> acc
    cache[cached column chunks] --> acc
    acc[AccountingAllocator<br/>used ≤ limit?] -->|yes| backing[backing allocator]
    acc -->|no| reclaim[reclaim: evict<br/>unpinned chunks]
    reclaim -->|fits now| backing
    reclaim -->|still no: exceeded| fail[resources:<br/>memory limit exceeded]
    settings[memory_limit:<br/>SET GLOBAL, config file,<br/>80% of total memory] --> acc
```

A sort spills instead of failing (`exec/sort.zig`, change
`sort-spills`): when the session has a limit and a `temp_directory`
(`pipeline.Env.spill`), the sort takes a budget of half of what the
limit leaves at its first push. Beyond it, or when copying a batch was
refused, it writes its rows sorted as a run into a temporary file and
frees them; `finish` writes the last rows too and merges the runs
(merge passes into a second file when they are too many for the
budget).

```mermaid
flowchart LR
    rows[pushed batches] --> held[held rows<br/>arena + refs]
    held -->|over budget, or refused| run[sorted run<br/>chunks in a temporary file]
    run --> merge[k-way merge,<br/>one chunk per run]
    held -->|finish| run
    merge --> down[downstream batches]
```

Hash aggregation, `DISTINCT` and `INTERSECT`/`EXCEPT` spill by hash
partitions (`exec/aggregate.zig`, `distinct.zig`, `setop.zig`, the shared
pieces in `exec/spill.zig`; change `aggregation-spills`). Each takes the
same kind of budget at its first push and measures what it holds (the
aggregation through a `spill.Counter` around its allocator). Beyond it
the operator is frozen: rows of groups it holds go on as before, the
others are written, by four bits of their keys' hash, to one of 16
partitions in the operator's temporary file. `finish` pushes the held
groups, frees them, and runs each partition through a fresh operator one
level deeper, which may spill again. Aggregates that keep a value per
row (`string_agg`, `array_agg`, ordered aggregates) spill every row once
frozen, and each partition's pass first merges in the held groups of its
partition (`States.combine`).

```mermaid
flowchart LR
    rows[pushed batches] --> table[hash table<br/>groups + states]
    table -->|over budget: frozen| route{key held?}
    route -->|yes| table
    route -->|no| parts[16 partitions<br/>chunks in a temporary file]
    table -->|finish| down[downstream]
    parts -->|finish: one pass each| pass[fresh table,<br/>may partition again]
    pass --> down
```

A hash join spills as a grace hash join (`exec/join.zig`, change
`join-spills`): its build side takes the same budget at its first push
and measures what it holds (rows, chains, key table). Beyond it the join
freezes: it writes every build row it holds to one of 16 partitions by
the hash of its keys and frees the build side; every later build row,
and then every probe row, goes to the partition of its keys' hash.
`finish` joins each pair of partitions through a fresh join one level
deeper, which may freeze again. When every row held at freezing lands in
one partition (one key), the join stays in memory. Nested-loop and
LATERAL joins and kept build sides do not spill.

```mermaid
flowchart LR
    build[right input] --> held[build side in memory]
    held -->|over budget: freeze| bparts[16 build partitions]
    build -.->|frozen| bparts
    probe[left input] -->|frozen| pparts[16 probe partitions]
    probe -->|not frozen| held
    bparts -->|finish: pair p| sub[fresh join,<br/>may partition again]
    pparts -->|finish: pair p| sub
    sub --> down[downstream]
    held --> down
```

A window spills by hash partitions of its `PARTITION BY` values
(`exec/window.zig`, change `window-spills`): it takes the same budget,
counts the rows it holds plus an estimate of what `finish` allocates per
row, and freezes beyond it like the join, by the partition columns that
serve the most calls. A hash partition holds whole window partitions,
so `finish` runs each through a fresh window one level deeper over the
calls those columns serve; calls they do not serve (other partitions,
none) run in a second window over the first one's output, and a last
sink restores the order of the result columns. A window without
`PARTITION BY` or a single partition that does not fit stays in memory.

```mermaid
flowchart LR
    rows[pushed batches] --> held[rows in memory]
    held -->|over budget: freeze| parts[16 partitions<br/>by PARTITION BY hash]
    rows -.->|frozen| parts
    parts -->|finish: one each| sub[fresh window,<br/>served calls]
    sub -->|other calls| next[second window]
    sub --> down[downstream]
    next --> down
    held --> down
```

Temporary files count against `max_temp_directory_size` (change
`temp-file-cap`): the `Database` keeps one atomic counter of their
bytes, `spill.Spill` carries it with the cap, and a `TempFile` opened
for a `Spill` adds what it grows by (`grow`, called after each write by
the sort and by `Partitions.add`) and fails with `resources` when the
counter passes its limit; `truncate` and `close` give its bytes back. A
percentage is resolved when the file is created, against the free space
of its file system (`fs/disk_space.zig`) plus the counter.

With a data directory, checkpointed rows are not in memory at all (step
14.1): a stored segment counts only its own struct and, once per run, its
file's description (footer); queries read stored rows one row group of
the used columns at a time. Those reads go through the table byte cache
(`exec/cache.zig`, step 14.2): one entry per column chunk of a row
group of a data file (keyed by `stored.File.id`, a process-wide
counter), the bytes as stored. `stored.push` passes `Reading.cache`
(`pipeline.Env.cache`, set by the session when there is a memory limit)
to `Group.open`, which pins a hit's entry or reads a miss into a buffer
from the cache's allocator and hands it over; `Group.deinit` unpins.
`stored.Cursor` (DML rewrites, key builds, checkpoint writes) reads
without the cache. Entries are segmented LRU: new ones probationary, a
hit moves one to the protected segment (at most 80% of what the cache
could hold), eviction takes probationary entries first. The cache has
no size: the accounting allocator's reclaimer frees unpinned entries
when an allocation would pass the limit (with `tryLock`, so not while
the cache itself allocates), `applyMemoryLimit` trims it, and the spill
gauge counts evictable bytes as available. A freed `stored.File` drops
its entries. Out of memory is reported with static strings, since
anything else would allocate.

## Errors

Every layer fills a `types.Diagnostic` (category, message, optional hint)
and returns `error.Sql`; the session turns it into a `Failure`, and
interfaces render `Error [<category>]: <message>`. The categories are
`syntax`, `binding`, `type`, `execution`, `io`, `constraint`, `conflict`
(a concurrent transaction's change: retry), `permission`, `cancelled` (a
statement stopped while it ran), `resources` and `internal`. Input from SQL, files or extensions never reaches a panic:
that is a bug.

A statement can be cancelled (`exec/cancel.zig`): `Session.run` makes one
`Cancel` token per statement in its activity record, with a deadline when
`statement_timeout` is set (counted from before the database lock), and
`pipeline.Env.cancel` hands it to every pipeline of the statement,
subqueries and parallel workers included. Each query level's `Stage`, the
`Checked` sink in front of the statement's sink, each run of a recursive
part, the join's buffers of candidate pairs and a streamed query waiting
for its consumer check it and fail with `cancelled`. Nothing checks it
once the commit begins. Besides the timeout, `KILL QUERY` and `KILL
SESSION` request the stop (see "Activity").

## Extensions

```mermaid
sequenceDiagram
    participant S as Session
    participant L as session/extensions
    participant E as extension (.sdbx)
    participant Reg as plan/functions registry
    participant B as binder
    participant X as exec/external, exec/aggregate

    S->>L: LOAD '/path/hello.sdbx'
    L->>E: dlopen (RTLD_NOW, RTLD_LOCAL)
    L->>E: read scratchdb_extension_build_id
    alt build id differs
        L-->>S: error, no code of the extension ran
    else same build
        L->>E: scratchdb_extension_init(host function table)
        E->>L: register scalar / aggregate functions
        L->>Reg: commit all registrations (or none)
    end
    Note over B,Reg: later queries
    B->>Reg: look up names after built-ins
    X->>E: call per batch (Arrow C Data Interface arrays)
    E-->>X: result array, checked before it is read
```

The boundary is the C ABI, with batches as Arrow C Data Interface structs.
An aggregate's callbacks work on many states at once: `update` per batch,
`finalize` per output batch (it must leave states unchanged: window
aggregates read a growing state again), and the required `combine`,
which merges states without changing its sources (window aggregates over
sliding frames merge the segment tree's nodes into each row's state).
Extensions are built for one exact build id; the `scratchdb-extension` Zig
package (`src/extension/`) wraps the C side for extension authors. `LOAD`
is database-wide and cannot be undone. Which engine registries are open to
extensions, and when the others open, is under "Extension points grow with
the engine" in [`roadmap/extensions.md`](roadmap/extensions.md).

## Where the planned parts attach

| Step | What it adds | Where it attaches |
|---|---|---|
| 18.4 | Typed `current_setting` | `Binder` folds `current_setting` to a constant of the setting's type through `Env.settings`; `session/settings.zig` gives each setting its type |
| 18.5 | Listening beyond localhost | `session/listen.zig` and `Server.init` take other addresses; `cli/serve.zig` refuses plaintext there |
| 22.1, 22.2 | Reading CSV and JSON files | sources next to the Parquet scan, bound like Parquet file sets in `plan` |
| 23 | Join order | a reordering pass over join sources in `plan`, after join pushdown |
| [extensions](roadmap/extensions.md) | Extensions | the registries built so far (table functions, types, codecs, settings, `COPY TO` writers, catalogs, services, authentication) are opened through the host function table |
| [object storage](roadmap/object-storage.md) | Object storage | `fs` gains remote file systems through an extension |
| [scale-out](roadmap/scale-out.md) | Scale-out | shared storage, then distributed plans; nothing may assume one process owns the data |

## Keeping this document current

This file describes what the code does on `main`, not plans. Update it in
the same commit as the change that makes it wrong:

- a module is added, split, removed, or its imports change → "Modules"
  (diagram and table);
- a new statement kind, phase, or interface → "System context" and "How a
  statement runs";
- a new pipeline operator, breaker or source → "Push pipelines";
- a change to vector layout, batch size or ownership rules → "Columnar
  data" and "Memory and lifetimes";
- a new file format reader or a change to the scan → "Reading Parquet" (or
  a section for the new format); a new writer or target → "Writing files";
- a new extension point or a change at the C boundary → "Extensions";
- a roadmap step done → move its row out of "Where the planned parts
  attach" and draw its parts solid.

Keep the level: boxes are modules, operators and phases, not functions.
Details belong in the file's `//!` comment, the "Engine notes" in
`AGENTS.md`, and the change's `design.md`. `scripts/check-docs.sh` fails
when a directory under `src/` is not named here.
