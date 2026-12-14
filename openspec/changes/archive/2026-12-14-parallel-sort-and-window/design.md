## Context

Parallel regions (`src/exec/parallel.zig`, changes `parallel-scans`,
`parallel-joins`, `parallel-distinct`) run a level's source and the
chain below it on up to `threads` threads. A level with `ORDER BY` runs
its first stage on every thread, and the gate passes the batches in
source order into the level's `Sort` (`exec/sort.zig`) on the
statement's thread: every row is copied there one at a time, a top-N
sort offers every row to one heap, and `finish` sorts all rows with one
`std.sort.pdq`. A level with window functions gates its rows into the
`Window` (`exec/window.zig`), whose `finish` sorts row positions once per
specification and computes every call over every partition on that one
thread.

Both sorts are unstable today: rows equal in every key come in the
order `pdq` leaves them (the spec leaves it unspecified). A parallel sort
that is equally unstable would give tied rows in an order that depends
on which thread read which morsel, so results would change from run to
run, against "Parallel execution": results do not depend on the number
of threads.

## Goals / Non-Goals

**Goals:** sorts and windows use every core; their results, the order
of tied rows included, equal those of one thread; memory stays bounded
by the memory limit; spilling works as before.

**Non-Goals:** see the proposal.

## Decisions

### D1 Stable sorts: the input position as the last key

Every `Sort` orders by its keys and then by each row's *position*. In
memory a chunk keeps its first row's position (`Pos.base`; the others
follow), or one per row after a top-N compaction (`Pos.rows`); a
spilled run holds positions as a hidden `BIGINT` column after the
sort's columns, with an ascending key on it appended after the query's
keys, so the merge of runs compares them like any key. `Sort.init`
builds the column types and keys with the position (allocated; it now
fails with `OutOfMemory`). Implementation showed why positions are not
a column in memory: 8 more bytes per held row made the export of a
spilled 2,000,000-row sort under an 8 MiB limit (`sort_spills.slt`)
fail at the limit. On one thread
the position is a counter of the rows pushed; in a region it is
`(morsel << 40) | (batch << 16) | row`, where `morsel` counts morsels of
the chain's earlier regions too (`Run.base`), `batch` counts the
batches one morsel pushed and `row` is the row in its batch. Both order
rows as their source does, since the gate gives a serial run the same
batches in morsel order; so a sort returns tied rows in source order at
any number of threads. A region declines `sort` mode when its morsels
reach 2^23 (the position must stay positive); a morsel that pushes
2^24 batches fails with `internal`.

The order becomes total, so nothing else needs a tie rule: the top-N
heap, sorted runs, the merge of runs and the parallel sort (D2) all
just compare keys. `finish` emits only the visible columns, as before.
The position costs 8 bytes per row in spilled runs and 16 bytes per
chunk in memory.

The window's sort of row positions (one per specification) breaks ties
by the position itself (its arrival index in `refs`), which costs
nothing; the window's rows reach it through the gate, in source order.

Rejected: tie-breaking by arrival only on one thread (by `Ref` and run
index) and by a position only in regions: two mechanisms, two sets of
tests, and the hidden column is needed for spilled runs of several
threads anyway. Rejected: leaving ties unordered and promising
nothing: `LIMIT` after an `ORDER BY` with ties would return different
rows from run to run. PostgreSQL promises no order for ties (from its
documentation); DuckDB returned tied rows in input order in local tests
at 8 threads (`SELECT x FROM range(10000000) t(x) ORDER BY x % 2 LIMIT
3` gave `0, 2, 4` and the same sort with `OFFSET 5000000` gave `1, 3,
5`, five runs each), which is what D1 gives. The `ORDER BY`
requirement keeps "unspecified order"; "Parallel execution" promises
only that it does not depend on the number of threads.

### D2 `workers.zig`: tasks and a parallel sort

A new file `src/exec/workers.zig` holds `Workers` (the statement's `io`
and thread count) with:

- `forEach(n, ctx, func)`: `parallel.forEach` moved here, so `sort.zig`
  and `window.zig` can use it (they are below `parallel.zig`).
- `sort(T, items, ctx, less)`: below 16,384 items or with one thread,
  `std.sort.pdq`. Otherwise it allocates a buffer of `items.len`, sorts
  `threads` slices with `pdq` on as many threads, then merges adjacent
  sorted runs pairwise in rounds into the other buffer. Each round
  splits its merges into about `threads` pieces of equal output by
  binary search on the merge path (co-ranking), so the last rounds keep
  every thread busy too. Work O(n log n) as `pdq`, the merges O(n log
  t), all of it spread over the threads. The order must be total (D1);
  with a total order the result equals `pdq`'s. When the buffer cannot
  be allocated (the memory limit), it sorts with `pdq` on one thread
  instead, clearing the refusal through the spill gauge.

### D3 Sorts in regions: a sort per thread, adopted by the level's sort

`runQuery` passes the level's `Sort` in `parallel.Top.sort` when the
level's first stage feeds it directly (an `ORDER BY` level without
`DISTINCT`, aggregation, window or `unnest`; also with `DISTINCT ON`,
which follows the sort). `tryRun` then runs the region in a new `sort`
mode: each thread runs the stage, stamps positions (D1, a
`PositionSink`), and pushes into a `Sort` of its own with the level's
columns, keys and `keep`. A top-N sort per thread keeps only its best
`LIMIT + OFFSET` rows, so `ORDER BY ... LIMIT 10` copies few rows. The
mode is not gated: threads take morsels as fast as they can.

When the region has ended, the level's sort `adopt`s every thread's
sort: their storage arenas move into the level's list of adopted arenas
(freed by `deinit`, counted by `held`), their chunks are appended and
their rows' refs too (a heap's entries are just rows). `finish` then
sorts all refs (D2, on several threads) and cuts them to `keep`, as a
full sort does.

Spilling: before the region the level's sort takes its budget
(`takeBudget`, as at its first push) and each thread's sort gets a
share of it, `budget / threads`. A thread's sort beyond its share sorts
its rows on its thread and writes them as a run into the level's
temporary file (`Sort.host`: the level's sort and the region's mutex),
so all runs are in one file and `mergeRuns` works unchanged; the
position column makes the merge's order total. A thread's top-N sort
collects every row after its first spill, as a serial one does. At
`finish`, a level that has runs writes the adopted rows as one more run
first, as it does with held rows.

Rejected: gating rows into the level's sort and only sorting in
parallel at `finish`: the copy of every row and every heap offer stay
on one thread. Rejected: a k-way merge of the threads' sorted rows on
the statement's thread: D2 merges in parallel.

### D4 Every sort sorts in parallel at `finish`

`Sort.workers` (set by `runQuery` when `threads > 1`) makes `finish` and
`spillRun` sort refs with D2, also for sorts fed on one thread (after an
aggregation, a window, `DISTINCT`, a set operation, or a source threads
cannot read). The sorts of threads in a region have none: they already
run on their own thread.

### D5 Windows: parallel sort, partition ranges on several threads

`Window.finish` per specification:

1. Sorts row positions with D2 by partition columns, order keys and
   position (D1).
2. Cuts the sorted rows into *ranges* of whole partitions: from each
   range's start it goes `range_rows` (32,768) rows ahead and on to the
   next partition start (comparing neighbours' partition columns), so
   the cuts depend on the data only, not on the number of threads.
   Without `PARTITION BY`, one range.
3. Computes the ranges as tasks (`Workers.forEach`; one thread when a
   call is an extension aggregate, whose code may not be safe for
   threads). A task is a *view* of the window: a shallow copy that
   shares its chunks and refs (read only) and has its own storage,
   batch arena and diagnostic. It finds its range's partition and peer
   boundaries and computes the specification's calls over a `Spec`
   whose positions are the range's slice, so every compute function
   works unchanged, except that results are written at the sorted index
   within the range instead of at the row's arrival position: each
   task owns its result vectors, and no two threads write the bits of
   one validity word.
4. Keeps, for the emission, the sorted positions of the last
   specification, and for the others the inverse (arrival position to
   sorted index).

`emit` walks the last specification's order as before; a call's value
for a row is found through the row's sorted index in its
specification and the range that holds it (binary search over the
ranges' starts).

Errors: a task stops at its first failing call and records it with the
call's index in the specification. The statement's error is the one of
the lowest call index, and among those of the lowest range: the call
and partition one thread fails at first, since one thread computes the
calls one after the other over every partition in sorted order.

Results do not depend on the number of threads: the ranges and so the
segment trees (built per range) are the same at any thread count, and
every other path works per partition. A partition is never split, so
one huge partition (or none) computes on one thread; its sort still
runs on several.

Frame offsets are evaluated before the tasks, on the statement's
thread, as before (they may call subqueries). Arguments of window calls
are input columns, evaluated before the window.

Memory: per specification `positions` (n), `group_of` (n per range),
frame bounds, the sort buffer of D2 (n) and the inverse (n) of all but
the last specification; `finish_bytes_per_row` and
`finish_bytes_per_call` grow by 4 each, so the window spills before
`finish` would not fit. The views' storage holds the results until the
emission ends.

Rejected: splitting the rows by a hash of the partition columns into
sub-windows (as the spill does): the emission would need a merge of the
sub-windows' outputs into the serial order, and calls with other
partitions need a second stage. Rejected: cutting ranges by the number
of threads: the segment trees, and so floating-point frame sums, would
change with it.

### D6 `parallel.zig`

`Mode.sort` (D3) with a `PositionSink` per thread; `Region.sorts` keeps
each thread's `Sort` for the adoption after the threads ended (also
after a failure, for cleanup). The mutex of the region guards spilled
runs written into the level's file. `tryRunOperand` (set operations)
keeps `stage` mode: positions of two operand regions would restart at
0. Runs of a chain (spilled joins, unmatched rows) give each region
its `base`, which the positions include.

## Risks / Trade-offs

- [The hidden position column: 8 bytes per sorted row] → small next to
  the rows themselves; it also replaces nothing, but makes spilled runs
  of several threads mergeable without a tie rule.
- [Tied rows of sorts over 24 rows change order on one thread too] →
  their order was unspecified; tests expecting a particular order of
  ties would have been wrong already.
- [Sum overflow in a segment-tree node spanning partitions] → nodes now
  span only partitions of one range, so a range may overflow where the
  whole would not, or the reverse; the same at any thread count.
- [The level's sort adopts many small arenas] → at most one per thread.

## Tests

Spec scenarios as SQL logic tests at 1 and 4 threads
(`tests/slt/query-execution/parallel_sort_window.slt`,
`tests/slt/memory-management/sort_spills.slt` and `window_spills.slt`);
Zig tests in `workers.zig` (the parallel sort equals `pdq` with a total
order for sizes around the thresholds, all-equal keys, already sorted
and reversed input, the fallback), in `sort.zig` (stable order of ties,
also across spilled runs and top-N), in `window.zig` (ranges cut at
partition starts, peers in arrival order) and in `parallel.zig` (at 4
and 12 threads the rows of one thread, in order, for full sorts,
top-N, `DISTINCT ON` after a sort, sorts over joins, windows with
several specifications; with forced small budgets the threads' sorts
spill into the level's file; counters show `sort` mode regions and
parallel sorts ran; no leaks).
