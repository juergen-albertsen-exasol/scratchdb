## Context

Step 16.1 runs every statement of `GetFlightInfo` to its end and holds
the collected `Result` under a ticket; `DoGet` sends it (design D6 of
`flight-sql-server`, which names this step as the one that binds at
`GetFlightInfo` and runs at `DoGet`). Step 16.2.1 (`concurrent-queries`)
lets a query run its pipeline outside the database lock between
`Database.leave` and `Database.enter`, counted in `Database.running`;
`CHECKPOINT` and `DETACH` wait until `running` is 0, and while one waits
no new query leaves the lock (its design D2, D3). `ROADMAP.md` left one
question for this step: a streamed query counts as running until its
stream ends, so a client that stops reading must not hold `CHECKPOINT`
up (D4).

## Goals / Non-Goals

Goals: the first rows of a large result reach the client before the
query ends; memory per stream bounded while the client reads; a slow or
stalled client holds up nothing but its own query; errors after the
first rows reach the client after those rows; the CLI and every other
interface unchanged.

Non-goals: see the proposal (cancellation, ticket expiry, streaming in
the CLI, checkpoints that never wait, spilling a stalled stream).

## Decisions

### D1: Which statements run at `DoGet`

Exactly those that `runInTransaction` runs as a bound query plan into
the result sink: `SELECT`, `VALUES`, `WITH`, set operations and the
`SHOW TABLES`/`SCHEMAS`/`DATABASES`/`ALL` lists (which run fixed queries
over `information_schema`). Everything else runs at `GetFlightInfo` as
before and its collected result is held under the ticket: statements
that write, `COPY ... TO` (its count says what it wrote; a file written
at `DoGet` would surprise a client that never redeems), `SHOW
<setting>` and `DESCRIBE` (their rows come from binding alone, without a
pipeline), `SET`, transaction control, `CHECKPOINT`, `ATTACH`.

The reference lists `SHOW` and `DESCRIBE` among the statements that run
at `DoGet`. The difference is observable only when the session changes
a setting between `GetFlightInfo` and `DoGet` of a `SHOW <setting>`
(the old value is sent); recorded as a deviation in the spec.

### D2: Bound at `GetFlightInfo`, run at `DoGet`

`Session.open(text)` is `Session.execute` with one difference: when the
statement reaches the point where a query's pipeline would run, it
stops and returns a `*Query` instead of running it (`Opened.query`).
Binding errors fail `open` as they fail `execute`. The `Query` (heap
allocated from the database's allocator) owns what the run needs:

- the statement's arena (plan, binder output, the `Held` list's own
  allocations) and its `Diagnostic`;
- the `Held` list: tables and versions retained at bind, the
  `information_schema` versions built for the statement;
- the statement's own transaction when the session had none
  (autocommit): a query changes nothing, so it is never committed, only
  released with the query; inside an explicit transaction the query
  holds no reference to it (its plan reads retained versions only);
- the `exec.pipeline.Env` computed at bind (session zone, threads,
  spill settings, cache), the result's columns and zone.

`Query.run(sink)` takes the lock, calls `leave` (which waits while a
checkpoint waits and counts the query in `running`), runs the pipeline
into `sink` outside the lock, and `enter`s again; a failure becomes a
`Failure` exactly as in `execute` (the memory limit's message when
`AccountingAllocator.refusals` grew). `Query.deinit` releases the held
tables and the own transaction under the lock and frees the arena; it
may run on any thread, without the session.

So a streamed query reads the data as of `GetFlightInfo`, as a
PostgreSQL cursor reads the snapshot of its `DECLARE` (from
documentation). Between `GetFlightInfo` and `DoGet` the query is not
running: it retains versions (memory, as a held result does today) but
counts in no `running`, so checkpoints do not wait for it. A checkpoint
in between may turn held segments the query retains into stored ones;
the query then reads them from their files, as a later statement of an
open transaction does. Bound plans keep no segment state (they keep
versions), so this is safe.

Statements of the session may run between `GetFlightInfo` and `DoGet`
and while the query streams (`DoGet` does not take the entry's
`call_lock`): the query uses nothing of the session after binding. A
`COMMIT` or `ROLLBACK` of the transaction it was bound in does not
affect it; a failure at `DoGet` does not touch the transaction (a query
changed nothing, so there is nothing to restore).

Alternatives: binding again at `DoGet` (rejected in design D6 of
`flight-sql-server`: double work, and the schema could disagree with the
one `GetFlightInfo` sent); running the query at `GetFlightInfo` into a
bounded buffer (it would start reading before the client asked, and
hold a running query for every ticket never redeemed).

### D3: The stream: a bounded buffer between query and client

`session/stream.zig`'s `Buffer` sits between a query's pipeline (the
producer, on a task of its own) and the consumer (the `DoGet` call's
task, which sends):

- The producer's sink copies each pushed batch into a `Chunk` with an
  arena of its own (database allocator, so it counts against
  `memory_limit`), as the result sink copies into a `Result`, and
  appends it; `queued` counts the arenas' capacity.
- While `queued` is at least `limit` (4 MiB, about one maximal
  `FlightData` message) and a chunk is queued, the producer waits on the
  buffer's condition, unless it is draining (D4) or cancelled. A push
  after cancellation returns `stop`, so the pipeline ends at once.
- `next()` (consumer) waits for a chunk, the end, or the failure; the
  failure is returned only after every chunk queued before it, so rows
  produced before an error reach the client first.
- `cancel()` (consumer gives up: the client went away, sending failed)
  sets `cancelled`, wakes the producer and frees the queued chunks.
- `Query.stream()` starts the producer with `io.concurrent`; when no
  task can be had (`ConcurrencyUnavailable`), it runs the query on the
  caller's task first with no bound (the old collected behavior), then
  the consumer reads the chunks. `Query.deinit` cancels and awaits the
  producer before releasing.

The consumer turns each chunk into Arrow record batches (`results.Sender`
over the chunk's batch: at most 2,048 rows and 4 MiB per message, as
before), checking `INTERVAL`s per chunk: a value too long for Arrow
cancels the stream and finishes the call with `INVALID_ARGUMENT`
after the batches already sent.

Parallel regions push into the sink from several threads, one push at a
time under the region's gate; the buffer's mutex orders them anyway. A
push that waits for room holds the gate, which stops the region: that is
the back-pressure.

Costs: one copy of each batch (the collected path made the same copy
into the `Result`), at most `limit` plus one chunk queued per stream, one
task per streaming `DoGet` beside its call task.

Alternatives: the pipeline sending directly from its sink on the call's
task (no copy into a queue, but the query would block on flow control
with no way to let a checkpoint through, D4); a queue of encoded Arrow
messages instead of batches (the encoding would run on the producer's
task, outside the client's pace, but `results.zig` belongs to `server`,
which `session` cannot import).

### D4: Checkpoints and clients that stop reading

The concept: a query counts as running from `leave` to `enter`. With a
stream, that is until its last row is in the buffer. A client that
stops reading after a few batches (a paused notebook, a hung process
with an open connection) fills the buffer, the query waits for room, and
it never reaches `enter`. `CHECKPOINT` and `DETACH` wait until `running`
is 0, and while they wait no new query leaves the lock: so one stalled
client would stop every new query of every session.

Decided: while a checkpoint waits (`Database.waiting > 0`), the queries
of streams stop waiting for room and buffer the rest of their rows in
memory, so they reach `enter`; the checkpoint proceeds, and the client
reads the buffered rows later at its own pace. `waitForQueries` counts
itself in an atomic `Database.draining` and wakes every registered
buffer (`Database.streams`, under `streams_lock`; lock order: database
lock, then `streams_lock`, then a buffer's mutex; a producer waiting for
room holds only its buffer's mutex). The memory buffered counts against
`memory_limit`; under a limit a large stalled result may fail with
`memory limit exceeded`, which the client receives after the rows
buffered before it. An automatic checkpoint is still only put off while
queries run (design D3 of `concurrent-queries`), so a stalled stream
puts automatic checkpoints off until its client reads or goes away; the
log stays durable meanwhile.

How others do it: PostgreSQL (from documentation) never makes a
checkpoint wait for a query; a cursor read slowly holds its snapshot,
which holds back `VACUUM`'s cleanup. DuckDB (from documentation) skips
the automatic checkpoint while other transactions are open, and `FORCE
CHECKPOINT` aborts them; a client that keeps a streaming result open
keeps its transaction open.

Alternatives considered:
- `CHECKPOINT` waits without bound (the state after step 16.2.1).
  Rejected: one stalled client stops every new query once a
  `CHECKPOINT` waits.
- `CHECKPOINT` fails while a stream is stalled (as DuckDB's `CHECKPOINT`
  refuses to run beside other transactions). Rejected: it fails because
  of an unrelated client, and `DETACH` would fail too.
- `CHECKPOINT` cancels stalled streams (as DuckDB's `FORCE
  CHECKPOINT`). Rejected: a client loses its query because someone else
  checkpointed.
- Checkpoints that never wait for queries (new stored segments instead
  of changing held ones in place; rejected in design D3 of
  `concurrent-queries` for its size). The real fix, left for later.
- Buffering in a temporary file instead of memory. Left for later: the
  spill files' writers know vectors, and a stalled client with a result
  larger than memory is rare next to the cost.

### D5: The server

`sessions.Entry` holds `Held` values: a collected `session.Result` or a
`*session.Query`, under the same tickets (`take` returns either;
`destroy` deinits queries before the session). `GetFlightInfo` of a
statement query calls `Session.open` under `call_lock`; for a query it
sends the schema of its columns, `total_records` `-1` (unknown, as
Flight allows) and holds the query. `DoGet` of a query sends the schema,
starts the stream and, per chunk, checks intervals and sends its
batches; then `OK`, or the failure's status and text (`statusOf`, as
before). A send that fails (stream reset, connection closed) cancels the
stream; the call's `defer` deinits the query, so the producer has ended
before the call releases its entry reference. `Server.stop` closes the
sockets after its grace period, so a streaming call blocked on flow
control ends with a failed send and its query is cancelled.

### D6: Tests

- `src/session/stream.zig`: unit tests of the buffer (order of chunks
  and failure, waiting for room, draining, cancellation).
- `src/session/session.zig`: `Session.open` of a query, of a statement
  that is no query, and of a binding error; a query reads the data as
  of `open`; the session's later statements (`INSERT`, `COMMIT`) do not
  change it; a failure after rows; `CHECKPOINT` while a stream's
  consumer does not read.
- `src/server/tests.zig` (over sockets): every scenario of the
  flight-sql delta; the test client gets `request`/`response` in two
  steps and a stream window it chooses, so a test can stop reading.
  "A client that stops reading" runs over a data directory: the client
  asks for a large result with a 64 KiB window and reads nothing; when
  the query waits for room (a test hook, `Database.test_stream_full`),
  a second client executes `INSERT`, a query and `CHECKPOINT`, all of
  which return; then the first client reads every row.

## Found during implementation

- A bound plan points into the statement's text (literals, the spans
  error messages quote), and the server frees the request's text after
  `GetFlightInfo`: a constant `LIKE` pattern then read garbage at
  `DoGet`. `Session.open` copies the text into the query's arena (a
  pitfall in `AGENTS.md`).
- The flight-sql scenario of a query reaching `memory_limit` used a
  5,000,000-row result under 8 MiB, which failed only because the result
  was collected; streamed, it succeeds. The scenario ("Errors as gRPC
  status") now uses a query that needs the memory itself (`string_agg`
  of 5,000,000 numbers into one string).
- The test client of `src/server/tests.zig` decodes a `DoGet`'s messages
  also when the call fails, so tests see the batches sent before an
  error.
