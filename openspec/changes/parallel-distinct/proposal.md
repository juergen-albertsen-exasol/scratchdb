## Why

Steps 15.1 and 15.2.1 made scans, filters, projections, grouped
aggregation and joins use every core, but `DISTINCT`, `INTERSECT` and
`EXCEPT` and `DISTINCT` aggregates still run on one thread behind the
parallel scan: every row goes through one hash table on the statement's
thread. `count(DISTINCT x)` is common in analytical queries (TPC-H Q16;
ClickBench's `COUNT(DISTINCT UserID)` and several more), so step 15.2.2
completes step 15.2 with these operators.

## What Changes

- **`DISTINCT` and `DISTINCT ON`** (without `ORDER BY`): each thread
  drops the rows its own earlier rows already repeat, before the gate of
  step 15.1, so the level's `DISTINCT` on the statement's thread sees
  only a fraction of the rows when values repeat. The first row of each
  group, the order of the rows and `LIMIT` stay as with one thread.
- **Set operations**: each operand of `UNION`, `INTERSECT` and `EXCEPT`
  that threads can read runs on several threads together with the result
  level's projection and the per-thread `DISTINCT` above. The right input
  of `INTERSECT` and `EXCEPT` (with and without `ALL`) is counted into
  per-thread tables that are merged into the operator; the left input of
  `INTERSECT` and `EXCEPT` without `ALL` is looked up by every thread.
  Rows keep the order of one thread.
- **`DISTINCT` aggregates** (`count(DISTINCT x)`, `sum`, `avg`, `min`,
  `max`, `bool_and`, `bool_or` and the variances and standard deviations
  with `DISTINCT`): the per-thread aggregations of step 15.1 keep each
  thread's distinct (group, value) pairs; at the end, the pairs are split
  into hash partitions by group and value, the partitions are merged on
  several threads (a pair lands in one partition only, so no value is
  counted twice), each partition computes its aggregates, and these are
  combined by group (decided 2026-12-11). Groups keep their order of
  first appearance.
- Spilling stays as it is: the level's operators on the statement's
  thread spill as with one thread; per-thread tables are bounded and
  absorbed into them when they grow beyond their share.

Not part of this change (non-goals): `string_agg`, `array_agg`, ordered
and extension aggregates with `DISTINCT` (one thread behind the
parallel scan, as today); `INTERSECT ALL` and `EXCEPT ALL` probes (their
counts decide which repeats pass, in order: one thread); the probe of a
set operation whose build side spilled (one thread); `UNION` of
operands that aggregate, sort or limit (each operand runs as before);
`DISTINCT` after `ORDER BY` (`DISTINCT ON` with `ORDER BY`), a
recursive CTE's `UNION`; parallel sort and window (step 15.3).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: "Parallel execution" covers `DISTINCT`, `DISTINCT
  ON`, set operations and `DISTINCT` aggregates.
- `memory-management`: "Aggregation, DISTINCT and set operations spill
  to temporary files" holds on several threads.

## SQL surface

None new: the `threads` setting of step 15.1 governs these operators
too. The specs state that results, and their order without `ORDER BY`,
do not depend on the number of threads.

## Dependencies

None.

## Impact

`src/exec/parallel.zig` (per-thread `DISTINCT`, set operation steps and
regions, the partitioned merge of `DISTINCT` aggregates),
`src/exec/aggregate.zig` (distinct pairs kept per thread, merged by
partition), `src/exec/setop.zig` (per-thread counting tables merged into
the operator, a probe that only reads), `src/exec/pipeline.zig` (set
operations hand their operands to `parallel.zig`). No changes to the
binder, storage or session.
