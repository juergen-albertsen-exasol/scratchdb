## Context

Every query runs as push pipelines on the thread of the statement
(`exec/pipeline.zig`): a source pushes batches of at most 2,048 rows
through each level's operators into a sink; aggregation, the window, the
sort and the join's build side are breakers. The decisions of step 15
(`ROADMAP.md`, "Parallel execution as step 15" and the execution-model
row): morsel-driven parallelism as in HyPer/Umbra and DuckDB, no exchange
operators; threads take chunks of a source and run the pipeline; per-thread
state merged; a `threads` setting; results independent of the number of
threads, so the SQL logic tests run at 1 and at several threads.

Statements of one database still run one at a time (`Database.lock`), so
the catalog, the registries and the settings are only read while a
statement's threads run. What worker threads touch besides their own
state: the accounting allocator (atomic counters), the byte cache (its
mutex), the zone cache (its mutex), the Brotli dictionary (unpacked on
first use: not safe), the reference counts of `stored.File`s (scans do
not change them), the tables' versions (immutable, retained by the
statement).

## Goals / Non-Goals

**Goals:** scans, filters, projections and grouped aggregation use up to
`threads` cores; results, their order and errors are the same at any
number of threads; spilling and the memory limit keep working.

**Non-Goals:** see the proposal (joins, set operations and `DISTINCT` in
15.2, sort and window in 15.3, writes in 15.4; a parallel merge of
aggregation tables; concurrent statements).

## Decisions

### D1 Threads: `std.Io.Group` on the database's `Io`, the statement's thread works too

A parallel region starts `threads - 1` tasks with
`std.Io.Group.concurrent` on `pipeline.Env.io` (the database's
`std.Io.Threaded`, whose pool reuses idle threads and starts new ones
without a limit) and runs the same worker loop on the statement's thread;
`Group.await` ends the region. When the `Io` cannot run a task
concurrently (`error.ConcurrencyUnavailable`, e.g. a single-threaded
`Io`), the region runs with the workers it got, at least the statement's
thread. No thread pool of our own: the `Io` already is one, and the
server (step 16) will run its sessions on it too. Rejected: `std.Thread.spawn`
per region (a thread start per query and worker, about 10 µs each, and a
second pool beside the `Io`'s).

### D2 The `threads` setting

A session setting (`SET`, `SET GLOBAL`, `RESET`, config file key
`threads`), an integer from 1 to 1024, as an integer literal or a
string of one; its default is `std.Thread.getCpuCount()` (the cores the
process may use: on Linux its affinity mask), 1 if unknown. Shown as the
number. A session scope, because a session that serves a dashboard may
want fewer threads than a batch job; DuckDB's `threads` is global (one value for every connection, from
documentation; its default is the number of cores, and `SET threads = 0`
fails with "Must have at least 1 thread!", tested with DuckDB 2.0.1),
PostgreSQL's `max_parallel_workers_per_gather` is per session (from
documentation), ClickHouse's `max_threads` per query or session (from
documentation). An invalid value fails with `type` naming `threads`.

### D3 Morsels

A morsel is the unit a thread takes: for a Parquet scan, one row group
of one file that pruning keeps (`scan.Morsel`: file and row group; the
file-level and row-group-level pruning run once, on the statement's
thread, before the region starts); for a table, a run of held segments
of up to `Env.morsel_rows` rows (default 122,880, as a row group), or one
row group of a run of stored segments (`stored.Morsel`: held segment
range, or file, first row, row count and the run's deletion bits with
their offset). The serial scans become loops over the same morsels, so
one code path reads a morsel at 1 and at many threads. A region needs at
least two morsels and `threads > 1`; otherwise the level runs as before.
DML scans (with row positions) stay serial. `zig build slt` runs a second
time with `--threads 4 --morsel-rows 2048` (one held segment per morsel),
so tables of more than 2,048 rows take the parallel paths in the tests.

Under a memory limit a region uses at most as many threads as half of
what the limit leaves holds row groups: each thread counts the stored
bytes of the largest morsel's row group plus 2 MiB (pages, batches).
Below two threads the level runs as before. (Found while testing: the
scenarios that scan a checkpointed table under a 2 MiB to 8 MiB limit
failed when four threads each held a row group.)

### D4 The parallel chain

The part of a query that threads run is a chain: the source of a level,
then any number of *streaming* levels (a `.query` source or an inlined
`.cte` whose level has no aggregation, window, `ORDER BY`, `DISTINCT`,
`DISTINCT ON`, `LIMIT`, `OFFSET` or `unnest`: only its filter and
projections), up to the level that `runQuery` runs, whose first stage
joins the chain: its filter and projections (or its window's inputs),
or its partial aggregation (D6). Every expression in the chain must be
safe for threads (`parallel.safe`): no subquery node (the
`subquery.Runner` is the statement's) and no extension function (an
extension's code may not be reentrant: allowed with step 23). Each
thread builds its own copy of the chain's stages (`Stage` with its own
arena) per region; the plan is only read.

The recursive part of a recursive CTE allocates from an arena that is not
safe for threads, so `runRecursive` runs it with `threads = 1`.

### D5 Order: the gate

Threads take morsels in source order from a shared counter. What the
chain pushes leaves through a `Gate`, which passes batches downstream in
morsel order, one push at a time: the thread of the oldest unfinished
morsel (`next`) pushes its batches directly (after the ones it buffered
while it was not `next`); the others copy theirs (`subquery.copyBatch`,
from the session's allocator) into their morsel's buffer. When morsel
`next` ends, the gate pushes the buffered batches of the following
finished morsels and moves `next` on. So downstream operators see exactly
the batches of a serial run, in the same order, and need no locks. A
thread does not take a morsel more than `2 × threads` ahead of `next`
(it waits on a condition), which bounds the buffered rows. A `stop` from
downstream ends the region: no morsel is started afterwards.

This keeps the order of rows without `ORDER BY` (the friendlier choice:
`SELECT * FROM t LIMIT 10` returns the first rows, as with one thread).
DuckDB keeps insertion order by default (`preserve_insertion_order`,
which can be turned off for speed; tested with DuckDB 2.0.1: `SELECT *
FROM range(10000000) LIMIT 3` returns 0, 1, 2); PostgreSQL's parallel
gather does not (from documentation); ClickHouse returns blocks in any
order (from documentation). A setting to drop the order can come later
if the gate costs measurable time.

### D6 Parallel aggregation

A grouped level whose source is a chain runs one *partial* `Aggregate`
per thread (the level's `WHERE`, keys and arguments evaluated by the
thread; spilling off), when every call can be merged: no `DISTINCT`
call, no call that keeps its rows (`merge_groups`: `string_agg`,
`array_agg`, percentiles, `min`/`max` of lists and structs), no
extension aggregate. Otherwise the chain stops before the level's
aggregate, which runs on the statement's thread behind the gate.

Order: a partial records for every group of every grouping set where it
first appeared, as a 128-bit position (morsel, batch in the morsel, row in
the batch). When the region ends, the groups of all partials are sorted
by that position and taken over by the level's own `Aggregate` in that
order (`Aggregate.absorb`: keys inserted, `States.combine` per run of
groups of one partial), so its groups are in the order of their first
appearance in the source, as with one thread, and `finish` runs as
before (`HAVING`, projection, spills). A group's states combine in the
order in which the partials first saw it. `min`/`max` keep the earlier
state on ties, `count`, integer and decimal sums are exact; `DOUBLE`
sums, averages and variances may differ in their last digits, as in
DuckDB (from documentation: floating-point aggregation is not
associative). Complexity: per thread as serial aggregation; the merge is
O(G log G) for G groups over all partials, on one thread (a partitioned
parallel merge is left for later).

Memory: with spilling, the region takes the level's budget once (the
aggregate's `takeBudget`), and each partial may hold `budget / (2 ×
threads)`, so the partials together hold at most half the budget. A
partial above its share is absorbed into the level's aggregate under the
region's mutex at once (out of first-appearance order: group order then
follows the merge, as it follows spills already) and starts empty. When
the level's aggregate is above its budget after an absorb it freezes;
from then on threads absorb what they hold and push their batches into
the level's aggregate (under the mutex), which spills rows of groups it
does not hold, as with one thread. Absorbing a partial into a frozen
aggregate inserts its groups anyway, so the aggregate holds at most one
and a half times its budget. (Found while testing: with a share of
`budget / threads` the scenario "Spilling aggregation on several
threads" exceeded a 24 MiB limit.)

### D7 Errors

Every thread has its own `Diagnostic` (an arena over the session's
allocator). A failure in morsel `m` stops the hand-out of morsels after
`m`; morsels before `m` still finish (and push through the gate), since
one of them may fail too. The reported error is the one of the earliest
failing morsel, copied into the statement's diagnostic, so it is the
error a serial run reports. A failure inside the gate (an operator after
the chain) belongs to the morsel whose batch was pushed; every earlier
morsel has already passed. `OutOfMemory` (including the memory limit)
counts as a failure of its morsel. A failure inside the level's
aggregation while it is frozen (rows pushed by threads in any order)
stops the region at once; which morsel's failure that is may depend on
timing, but only under memory pressure.

When downstream answers a batch of morsel m with `stop` (a reached
`LIMIT`), failures of morsels after m are dropped, also one recorded
before the stop: those morsels were read only because threads read
ahead, and one thread would never have read them (spec "LIMIT stops
reading", modified here).

### D8 Safety for threads

- `parquet.brotli.Dictionary.get` publishes the unpacked words with a
  compare-and-swap; a thread that loses frees its copy.
- The accounting allocator (`used`, `limit`, `exceeded` are atomics), the
  byte cache (`get`, `put`, `unpin` under its mutex; `reclaim` with
  `tryLock`), `types.Zones.lookup` (its mutex) and `stored.File` ids (an
  atomic counter) need nothing new; scans do not retain or release files.
- The backing allocator of a database must be safe for threads: the CLI's
  (`std.process.Init.gpa`) is, and so is `std.testing.allocator`.
- Spilling from several threads (D6) goes through the level's aggregate
  under its mutex; the temporary-file counter is atomic already.

### D9 Where it lives

`src/exec/parallel.zig` (new file in `exec`, no new directory): morsel
lists of a source, the chain check (`chainOf`, `safe`), the region
(`run`: workers, gate, errors), and the partial aggregation's merge;
`pipeline.runQuery` asks it before running a level's source.
`pipeline.Env` gets `threads` and `morsel_rows`; the session fills
`threads` from the setting and `morsel_rows` from `Database.morsel_rows`
(tests only).

## Risks / Trade-offs

- [The gate copies batches of morsels that are not `next`] → only a
  thread ahead of the oldest copies; with evenly sized morsels most
  batches pass directly. Measured by the benchmark of step 18.
- [The merge of aggregation tables is serial] → for few groups (TPC-H Q1,
  dashboards) it is negligible; for a group per row it costs about as
  much as a serial aggregation's inserts. A radix-partitioned parallel
  merge belongs with the parallel join build of step 15.2.
- [`DOUBLE` aggregates may differ in the last digits between thread
  counts] → documented in the spec; tests compare such results rounded.
- [Operators after the chain stay serial] → steps 15.2 and 15.3.
