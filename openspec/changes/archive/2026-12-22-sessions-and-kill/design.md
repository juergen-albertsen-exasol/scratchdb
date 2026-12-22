## Context

Step 19.1 gave every statement a cancellation token (`exec/cancel.zig`,
made by `Session.run` in the statement's arena) that the pipeline checks
between batches. Nothing outside the statement knows the token, and the
database does not know its sessions: `Database.session()` returns a
`Session` by value and only counts it (`Database.sessions`), and Flight
SQL keeps sessions in `server/sessions.zig`'s registry, by token. This
change lists sessions and running statements and lets `KILL` reach a
statement's token or a session. The decisions are 6 to 11 of the "Server
limits" row in `ROADMAP.md`.

## Goals / Non-Goals

**Goals:** the two `information_schema` tables, `KILL QUERY` and `KILL
SESSION`, the client's address for Flight SQL sessions, rows and memory
per statement.

**Non-Goals:** see the proposal (step 19.3's Flight SQL limits, a
statement history, `KILL ... WHERE`).

## Decisions

### D1. A registry of records, apart from `Session`

`Session` values move (`var s = db.session()`, copied into
`sessions.Entry`), so the database cannot keep pointers to them. A new
file `session/activity.zig` holds:

- `SessionRecord`, allocated through `AccountingAllocator.unlimited`
  (below): id, user (copy), client
  address (copy), protocol, start time (real clock, microseconds),
  `killed` and `in_transaction` (atomic). `Session.record` points to it.
- `StatementRecord`, allocated the same way and owned by the statement
  (or its bound query): id, its session record, a copy of its text,
  start time, the token itself (moved out of the statement's arena),
  and the stream buffer of a streamed query (`buffer`, for `waiting for
  client` and for waking it on `KILL`).

The records must exist before a statement can fail with the memory
limit's message. Step 19.1 made the token with the limit suspended
(`suspendLimit`), which lifts it for the whole database: found while
testing, a statement of another session that ran during the window
passed the limit (`The memory limit with other sessions`). So the
accounting allocator gets a second view, `unlimited()`, that counts
every byte but never refuses; the records and the activity lists use
it, and nothing suspends the limit for them.
- `Activity` in `Database`: a mutex of its own (`std.Io.Mutex`, never
  held while taking the database lock), the two id counters and the two
  lists, in id order (records are appended; removal keeps order).

`Database.session()` stays infallible: it registers a record and, out of
memory, leaves `record` null; `Session.run` registers one then (fallible)
before anything else. A session's record counts in `bytesUsed`, so a new
database with one session no longer uses 0 bytes (the test "statement
memory is released" allows it). `sessionAs` and the new `sessionFor(user, client,
protocol)` (the server's) register at once. `Session.deinit` removes and
frees the record. Statement records are added at the start of
`Session.run` (before the database lock, so a statement waiting for it is
listed; the deadline is set once the lock is held, `Cancel.setTimeout`,
keeping a `KILL` that came first) and ended at its end
(`Database.endStatement`), unless the statement became a bound `Query`:
then `Query` takes the record (`Query.record`) and ends it in `deinit`,
before its buffer is freed.

The text of a statement record: the statement's text for statements;
the prepared statement's text for a Flight SQL prepared statement
(`RunMode.prepared`); `bulk ingest into <table>` for an ingest. A
`Prepared` may be closed while its query streams, so the record keeps a
copy.

### D2. Rows and memory through the token

The token (`Cancel`) gains two atomic counters: `rows` (the `Checked`
sink of `pipeline.run`, which sees every batch the statement's sink gets,
adds the batch's length) and `memory` (bytes, signed). Memory cannot be
counted by wrapping the statement's allocator: segments, results and
arenas made during a statement keep their allocator after it ended, and
would call a counter that is gone. Instead `exec/cancel.zig` has a
thread-local `current: ?*Cancel`; the accounting allocator adds and
subtracts every allocation's size to `current.memory` when set.
`Session.run` sets it for its thread (restoring the previous value),
`Query.produce` for its task, and every task `exec` starts for a
statement takes it from the thread that starts it: `parallel.Region`'s
workers (from `x.env.cancel`), `workers.Workers` tasks and `writes.Ahead`
slots (captured when they are started). Memory freed by a statement that
it did not allocate subtracts, so the column shows `max(0, memory)`. A
counter only read for display needs no exactness: the counters use
monotonic atomics. A chunk a streamed query hands to its consumer leaves
the count (`Buffer.next` subtracts its bytes): the consumer frees it on a
thread that does not count for the query.

### D3. States

A session is `active` while any statement record points to it, `idle in
transaction` when `in_transaction` (stored at the end of each `run`,
under the database lock), else `idle`. A statement is `waiting for
client` when it is a bound query not started yet (`Query.started` false)
or its buffer is waiting for room (`stream.Buffer.waiting`, an atomic set
around the wait in `put`); else `running`.

### D4. The tables

`introspection.Source` gets `sessions` and `queries`: rows copied from
the registry under its mutex by `Held.source` (`activity.snapshot`),
filtered there for users who are not admins (`Held.rights.admin`, the
local CLI's rights are an admin's) by comparing user names ASCII
case-insensitively. Times are `TIMESTAMP WITH TIME ZONE` values (UTC
microseconds).

### D5. `KILL`

The parser reads `KILL QUERY <integer>` and `KILL SESSION <integer>` as
`ast.Kill` (`kill` only as a statement's first word; `query` and
`session` only after it). `runParsed` runs it before any transaction,
as `SET` and the user statements. `activity.kill` finds the record under
the activity mutex, applies visibility (an invisible id is unknown), and:

- for a statement: `token.request(.killed)`, then wakes its buffer
  (`Buffer.wake`: a broadcast under its mutex), whose `put` sees the
  request (`stopRequested`) and stops;
- for a session: refuses the caller's own record, sets `killed`, removes
  the record from the list (it leaves `sessions` at once; the session
  still owns it) and requests `.killed` on each of its statements.

`Session.run` checks `record.killed` first, under the database lock:
the open transaction is rolled back and the statement fails with
`cancelled`, "the session was ended by KILL", as every later one does.
The rollback happens there or at `Session.deinit`, not inside `KILL`:
another session's transaction is only safe to touch from its own
statements, and an idle transaction holds no locks that others wait for
(transactions are optimistic), so the delay is not observable.

### D6. Flight SQL

`server.Connection` formats the accepted stream's peer address
(`socket.address`, `{f}`: `127.0.0.1:52144`, `[::1]:52144`) once;
`flight_sql.Service.handle` takes it and passes it through the handshake
to `Registry.handshake`, which opens the session with
`Database.sessionFor(user, address, .flight)`. `dispatch` checks
`entry.session.killed()` after `acquire`: then it closes the entry (the
token is gone) and answers `UNAUTHENTICATED`, "the session was ended by
KILL: sign in again with a Handshake".

## Risks / Trade-offs

- Memory per statement is approximate (D2): allocations by threads that
  do not run the statement (a cache reclaim on another thread) count
  elsewhere, and memory a statement keeps beyond itself (inserted rows,
  its result) counts while it runs. It answers "which statement holds
  the memory now", which is what an admin needs.
- One more atomic add per allocation and free while a statement runs;
  allocations are per batch or per chunk, not per row.

## Testing

- SQL logic tests: the local session and its statement, ids, unknown
  ids, the own session, syntax, inside a transaction, ending an idle
  session (`session b`), what a user sees (`session @alice`), start
  times. Ids are deterministic: a fresh database per file, the runner's
  default session first.
- Session unit tests (threads): `KILL QUERY` of a running statement, rows
  and memory of a streamed query that waits for its client, a session
  ended while a statement runs.
- Server tests: the session's address, the token of a killed session, a
  killed query not yet read.
