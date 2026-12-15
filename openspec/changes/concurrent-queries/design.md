## Context

`Session.execute` holds `Database.lock` (a `std.Io.Mutex`) for the whole
of every statement (design D6 of transactions), so statements of one
database run one at a time. Since step 16.1 several clients share one
database through `scratchdb serve`, and a long query holds up every other
client. Everything a query reads is already private to it or immutable:
it binds against its transaction's working snapshot, `Held` retains each
table and version it bound until the statement ends, versions and their
segments are never changed once published, and the plan carries
everything execution needs (`pipeline.Env` is filled at bind time).

Step 16.2 of `ROADMAP.md` was split on 2026-12-15 into 16.2.1 (this
change: queries run outside the lock) and 16.2.2 (`DoGet` streams while
the query runs). Streaming pays off only once a query no longer holds the
lock, and each half is as large as earlier split steps (15.2).

## Goals / Non-Goals

**Goals:** queries of several sessions run at the same time; a running
query delays no statement of another session; results do not change; no
statement sees a half-done change of another.

**Non-Goals:** streamed results (16.2.2); writing statements outside the
lock; a scheduler shared by the queries' threads; memory budgets shared
between queries.

## Decisions

### D1: Which statements run outside the lock

Queries (`ast.Statement.query`: `SELECT`, `VALUES`, `WITH`, set
operations), the `SHOW TABLES`/`SCHEMAS`/`DATABASES`/`ALL` lists (which
run a query over `information_schema`) and `COPY ... TO` run their
pipeline outside the lock. Parsing, binding (with the lookups of `Held`,
the building of `information_schema` tables, views bound again), the
transaction's begin, and everything after the pipeline (releasing the
held tables, the autocommit's commit, which has nothing to write, and the
rollback that frees the transaction) stay under it. `DESCRIBE` and `SHOW
<setting>` only bind or read a value: they stay under the lock.

Everything else keeps the lock for its whole run (decided 2026-12-15):
`INSERT`, `UPDATE`, `DELETE`, `MERGE`, `CREATE TABLE ... AS`, DDL, `SET`,
`RESET`, `LOAD`, `ATTACH`, `DETACH`, `CHECKPOINT` and transaction
control. A writing statement changes the transaction's working snapshot,
the key indexes (committed ones are read by inserts and changed by
commits), load files, the log and, through automatic checkpoints, the
stored tables; running its pipeline outside the lock would need all of
these serialized separately. Writes outside the lock are an open question
in `ROADMAP.md`.

How others do it: PostgreSQL runs every statement of every connection at
the same time (one process each, MVCC with row locks); DuckDB runs queries
and writes of several connections at the same time and fails conflicting
writes at commit (optimistic MVCC, from documentation). SQLite (WAL mode)
runs readers at the same time as one writer, and writers one at a time,
which is what this change does.

### D2: Leaving and entering the lock

`Database` gets `running: usize` (queries running outside the lock;
changed under the lock), `waiting: usize` (checkpoints waiting for them,
D4) and `changed: std.Io.Condition` (broadcast when either changes). In
`runInTransaction`, after the plan is bound and the result's columns are
set, `db.leave()` waits while `waiting > 0` (`changed.waitUncancelable`
with the lock), counts the query in `running` and unlocks; the pipeline
runs; `db.enter()` takes the lock again (`lockUncancelable`), counts the
query out and broadcasts. `enter` runs in a `defer`, so the lock is held
again on every path out (errors included) before `Held.release`, the
mark's restore and the transaction's rollback run, all of which change
reference counts shared with other statements.

What runs outside the lock touches only:

- the plan, the statement's arena, the `Result` arena and the session's
  own state (a session runs one statement at a time: the CLI does, and
  the server serializes a session's calls with `Entry.call_lock`);
- versions, segments, tables and stored files the statement retained:
  read only, their reference counts unchanged until `enter` (nothing in
  `exec` retains or releases them during a run; parallel regions already
  read them from several threads);
- the accounting allocator (atomic), the byte cache (its own lock, built
  for parallel scans), the zone cache (`Zones.mutex`), list interning
  (`ListTypes.mutex`), the Brotli dictionary (published by
  compare-and-swap), the temporary file counter (atomic);
- extension functions and added types through pointers the binder put in
  the plan. `Registry` and the type registry hold each entry in an
  allocation of its own, and both are read (lookups, `information_schema`)
  and appended to (`LOAD`) only under the lock, so a query's pointers stay
  valid and the registries need no lock of their own. That settles the
  "Extension registry under concurrency" row of `ROADMAP.md` (2026-12-02).

Two places did not follow this and are fixed:

- `stored.Group.readChunk` sets `File.cache` when it hands a chunk to the
  cache; parallel scans already wrote it from several threads (the same
  value). It becomes an `@atomicStore`/`@atomicLoad` pair.
- `spillOf` took `temp_directory` as a pointer into `Database.globals`'
  owned copy, which `SET GLOBAL temp_directory` frees. It is copied into
  the statement's arena.

### D3: Checkpoints and running queries

A checkpoint changes data that running queries read: after writing a
table's files, `tables.storeSegments` turns held segments into stored ones
in place (`Segment.store` frees their vectors), so that every version
sharing them, also an open transaction's, gives up the memory. A query
reading such a segment would read freed vectors. Every other part of a
checkpoint is safe: retired files stay while anything retains them
(`settleRetired` looks at the reference counts under the lock), and sweeps
keep the files of retired versions in use.

So a checkpoint runs only when no query runs outside the lock:

- An automatic checkpoint after a commit (log at `checkpoint_threshold`
  or more) is skipped while `running > 0`. The log stays as long as it
  is; the next commit that finds the threshold reached and no query
  running checkpoints. Nothing is lost: commits are durable in the log.
- `CHECKPOINT` and `DETACH` (which checkpoints the catalog) first wait:
  `waiting += 1`, then `changed.waitUncancelable` (which releases the
  lock while it waits) until `running == 0`, then `waiting -= 1` and a
  broadcast. While `waiting > 0`, `leave` lets no new query out (D2), so a
  stream of queries cannot hold a checkpoint off forever; those queries
  have already bound and wait with their snapshot retained.
- Closing the database checkpoints with no session left, so nothing runs.

Other statements, writes included, may take the lock while a checkpoint
waits; the checkpoint reads the catalogs only once it has stopped
waiting.

How others do it: DuckDB (from documentation) checkpoints automatically
only when no other transaction is active, and `FORCE CHECKPOINT` aborts
the running ones; PostgreSQL's checkpoints write dirty buffers in the
background and never wait for queries.

Alternatives considered:

- Reference counts made atomic, and the vectors of a stored segment freed
  only when no query that started before the checkpoint runs any more
  (epoch-based reclamation): `Segment.store` would still change the
  segment's fields while a query reads them, so the fields themselves
  would need atomic publication. More machinery for the same result.
- A checkpoint that builds new stored segments and new versions instead
  of changing segments in place: open transactions keep the old segments
  (so their memory is not given up), and the commit merge compares
  segments by pointer and lineage (`newStored`, `rebase`). Rejected for
  the size of the change.

### D4: Memory-limit failures

`Session.execute` cleared `AccountingAllocator.exceeded` when a statement
started and reported `memory limit exceeded` for an `OutOfMemory` when
it was set. With statements running at the same time, a statement that
starts clears the flag of another that just ran into the limit, which
then reports `out of memory`. `AccountingAllocator` gets `refusals`, an
atomic counter that every refusal increments; a statement reads it when
it starts and reports the limit when it grew. `exceeded` stays for the
spill gauge (`refused`, which swaps it), as parallel regions already
share it.

### D5: Threads and memory budgets stay per query

Each query runs its parallel regions with its session's `threads`, as
before, so two queries with `threads = 8` run up to 16 threads; the
operating system shares the cores. DuckDB has one task scheduler for
every connection (from documentation); a shared scheduler can come with
the stress testing of step 21. Each spilling operator still takes half of
the memory available when it starts (`takeBudget`), so a second query
started while a first holds memory gets a smaller budget and spills
sooner. No budget is reserved for queries that start later.

### D6: Tests

A test hook on `Database`, `test_running: ?Hook` (a context and a
function), runs in `runInTransaction` right after `leave`, outside the
lock. The session tests run a query in session A on a thread of its own;
its hook signals that A runs and waits (with a timeout of 10 s) until the
main thread has finished statements in session B; a flag records whether
B finished before the timeout. If B had to wait for the lock, the hook
times out and the test fails instead of hanging. Two queries whose hooks
each wait for the other to run show that queries run at the same time.
The checkpoint tests hold a query in its hook and check that a
`CHECKPOINT` of another thread returns only after the query has ended,
and that an automatic checkpoint was put off. These are Zig tests in
`src/session/session.zig` (SQL logic tests run one statement at a time).
A Flight SQL test runs a query held in the hook through one client while
another client executes statements.

## Risks / Trade-offs

- **A long write still blocks everything after it**: an `INSERT ...
  SELECT` holds the lock while it runs, and queries that start meanwhile
  wait to bind. → Open question in `ROADMAP.md`.
- **`CHECKPOINT` waits for long queries**, and so do the queries that
  start after it. → Automatic checkpoints never wait; with streamed
  results (step 16.2.2) a client that stops reading must not hold a
  checkpoint forever, which that step decides.
- **More threads than cores** when several parallel queries run (D5).
- **The log can grow beyond `checkpoint_threshold`** while queries keep
  running at every commit.
