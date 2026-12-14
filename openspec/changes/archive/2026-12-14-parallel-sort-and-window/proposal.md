## Why

Steps 15.1 to 15.2.2 made scans, filters, projections, aggregation,
joins, `DISTINCT` and set operations use every core, but `ORDER BY` and
window functions still run on one thread: every row of a sort is copied
into one sort and sorted on the statement's thread, and a window sorts
and computes every partition there. Sorts are in most analytical
queries (TPC-H Q1, Q3, Q10, Q18; ClickBench's `ORDER BY ... LIMIT 10`
queries), and window functions over many partitions are common in
reporting queries. Step 15.3 parallelizes both.

## What Changes

- **`ORDER BY`** fed straight by a level that threads read (filter and
  projections over a scan, through derived tables, views and joins):
  every thread copies its rows into a sort of its own; with `LIMIT`
  (top-N) each thread keeps only the best `LIMIT + OFFSET` rows. When
  the source has ended, the level's sort takes the threads' rows and
  sorts them on several threads (sorted slices merged pairwise in
  parallel). Spilling works as before: a thread's sort beyond its share
  of the budget writes a sorted run to the level's temporary file, and
  the runs are merged at the end.
- **Every sort** (also one fed on one thread, after an aggregation or a
  window, or over a set operation) sorts its rows on several threads at
  `finish` when there are enough of them.
- **Window functions**: the window still takes its rows through the
  level's first stage as today; at `finish`, each specification's sort
  runs on several threads, the sorted rows are cut into ranges of whole
  partitions, and the ranges are computed on several threads. A window
  without `PARTITION BY` (one partition) sorts on several threads and
  computes on one.
- **Deterministic order of ties**: rows equal in every `ORDER BY` key,
  and window rows equal in every partition and order key, come in the
  order in which they reached the sort or the window (both sorts become
  stable), so results and their order do not depend on the number of
  threads. With one thread this changes only the order of tied rows in
  sorts of more than a handful of rows (the order was unspecified, and
  stays so in the `ORDER BY` requirement).

Not part of this change (non-goals): parallel copying of a window's
input rows (they pass the gate of step 15.1 as today); computing one
huge partition on several threads (its segment tree and frames stay on
one thread); a parallel merge of spilled runs (one thread, as today);
`ORDER BY` after `DISTINCT` in the same level and over set operations
(their rows reach the sort on one thread, its `finish` still sorts in
parallel); the open question on `DISTINCT` aggregates of held groups
(decided 2026-12-14: a change of its own, ROADMAP step 15.5); parallel
writes (step 15.4).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: "Parallel execution" covers sorts and window
  functions, and states that tied rows come in the same order at any
  number of threads.
- `memory-management`: "Sorts spill to temporary files" and "Windows
  spill to temporary files" hold on several threads.

## SQL surface

None new: the `threads` setting of step 15.1 governs sorts and windows
too. The specs state that results, and the order of tied rows, do not
depend on the number of threads.

## Dependencies

None.

## Impact

`src/exec/workers.zig` (new: running tasks on several threads, moved
from `parallel.forEach`, and a parallel stable sort), `src/exec/sort.zig`
(input positions as a hidden key, per-thread sorts adopted by the
level's sort, runs written into the level's file, parallel sort at
`finish`), `src/exec/window.zig` (stable sort, parallel sort per
specification, partition ranges computed on several threads, results
kept per range), `src/exec/parallel.zig` (a `sort` mode for regions),
`src/exec/pipeline.zig` (the level's sort handed to regions, thread
count given to sorts and windows). No changes to the binder, storage or
session.
