## Why

Step 15.1 made scans, filters, projections and grouped aggregation use
every core, but a join still runs on one thread: its right input is
read in parallel and then copied into the build side and hashed by one
thread, and its left input is read in parallel and then probed by one
thread, behind the gate. Joins dominate TPC-H (step 18's benchmark), so
step 15.2 was split on 2026-12-11 into 15.2.1 (this change: joins) and
15.2.2 (`DISTINCT`, `INTERSECT`/`EXCEPT` and `DISTINCT` aggregates).

## What Changes

- **Parallel probe.** A join's probe becomes part of a parallel chain:
  threads take morsels of the left input's source and run the left
  input's levels, the probe, and what follows the join (the join level's
  filter and projections, or its partial aggregation, and further joins
  of the same chain: `a JOIN b JOIN c` probes both joins on every
  thread). The build side is shared and only read; rows keep the order
  of one thread (the gate of step 15.1), so a join's result without
  `ORDER BY` is the same, row for row, at any number of threads.
- **Parallel build.** When the right input is a source threads can read
  (through levels that only filter and project), each thread copies the
  rows of its morsels and their keys' hashes into its own part of the
  build side; then threads build the hash table, one partition of the
  keys each. Build rows keep their order, so a key's matches come in the
  order of the right input, as with one thread.
- **Right and full joins**: threads mark the build rows they matched;
  the unmatched ones come after every probe row, as with one thread.
- **Spilling per thread.** Under the memory limit a join whose build
  side outgrows its budget spills as before, but each thread writes its
  own partitions to its own temporary file, for the build and the probe
  side; the partition pairs are then joined on several threads, each
  pair by one thread, and what follows the join runs on those threads
  too. As with one thread, the order of a spilled join's rows is
  unspecified.
- Errors stay those of one thread (the first failing row in source
  order); `LIMIT` stops every thread.

Not part of this change (non-goals): `DISTINCT`, `INTERSECT`/`EXCEPT`
and `DISTINCT` aggregates (step 15.2.2); parallel sort and window
(15.3); LATERAL joins and joins whose build side is kept across runs
of a correlated subquery (they run as before, on one thread); joins
with subqueries or extension functions in their keys or condition
(one thread, as for any chain); a join whose left input is not a
chain (an aggregation, `VALUES`, a sort: the probe runs on one thread
behind it, as today); changing which side is built (no join reordering
yet).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: "Parallel execution" covers joins (order, errors,
  outer joins, spilled joins).
- `memory-management`: "Hash joins spill to temporary files" holds on
  several threads.

## SQL surface

None new: the `threads` setting of step 15.1 governs joins too. A
feature without new SQL: it changes how fast existing statements run,
and the specs state that their results do not change.

## Dependencies

None.

## Impact

`src/exec/join.zig` (build side in partitions, per-thread probe state,
per-thread spills), `src/exec/parallel.zig` (chains through joins,
segments, build regions, partition sources), `src/exec/hash.zig`
(lookups by a given hash, rows inserted without copying),
`src/exec/spill.zig` (reads with the caller's buffer),
`src/exec/pipeline.zig` (`runJoin` hands parallel builds to
`parallel.zig`). No changes to the binder, storage or session.
