## Why

Since step 13.2, `ORDER BY` spills to temporary files instead of failing
at `memory_limit`, but every operator that keeps a hash table of what it
has seen still fails: a `GROUP BY` with more groups than fit, `SELECT
DISTINCT`, `UNION`, `INTERSECT` and `EXCEPT` over large inputs end with
`resources`. Step 13.3 of `ROADMAP.md` lets them spill. Grouped
aggregation over many groups is the most common way an analytical query
runs out of memory, and the reference's "Queries at the limit" wants it
to spill.

## What Changes

- Grouped aggregation spills: when its groups take more than its share
  of the memory, it keeps the groups it has, writes the rows of all other
  groups to temporary files, partitioned by a hash of their keys, and
  aggregates each partition after the input has ended (again
  partitioning a partition that does not fit). Every aggregate function
  works over spilled groups, `GROUPING SETS`/`ROLLUP`/`CUBE`, `FILTER`
  and `DISTINCT` aggregates included. Aggregates that keep a value per
  row (`string_agg`, `array_agg`, `median`, the percentiles, `min`/`max`
  of lists) spill every row once the limit is near, also rows of groups
  already held, so that those groups do not keep growing.
- `SELECT DISTINCT` (also the distinct of `UNION` and `DISTINCT ON`
  without `ORDER BY`) spills the same way; the row kept for each group is
  still its first.
- `INTERSECT` and `EXCEPT` (with and without `ALL`) spill: rows of the
  right input that do not fit and the left rows that could match them go
  to partitions of the same number, which are compared after the inputs
  have ended.
- Results are the same as without the limit; groups come out in a
  different order (none is promised without `ORDER BY`).
- No new setting: spilling uses `temp_directory` (step 13.2), and `''`
  turns it off for these operators too.

SQL surface: none new. `GROUP BY`, `DISTINCT`, `UNION`, `INTERSECT`,
`EXCEPT` keep their syntax and results.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `memory-management`: "Queries at the limit" (aggregation, `DISTINCT`
  and set operations spill; the reference's "Grouped aggregation spills
  under a small limit", adapted in design D8); new requirement
  "Aggregation, DISTINCT and set operations spill to temporary files".

## Non-goals

- Hash joins (step 13.4) and windows, whose `DISTINCT` aggregates keep
  their tables (step 13.5).
- A single group larger than the memory (`array_agg` over every row
  without `GROUP BY`) still fails: spilling splits groups, not a group.
- The `DISTINCT` after `ORDER BY` (`DISTINCT ON` with `ORDER BY`), whose
  output must stay in sort order, and the `UNION` of a recursive CTE,
  which must pass on each run's new rows in that run.
- The sets of `IN (subquery)` and the per-tuple entries of correlated
  subqueries, which live for the statement.
- Memory that extension aggregates allocate through the host table is
  not measured by the aggregation (it still counts against the limit).
- A size cap on temporary files (open question in `ROADMAP.md`, step
  13.4), compression of spilled rows, and spilling for several threads
  (step 15).

## Impact

- `src/exec/spill.zig`: hash partitions (`Partitions`, `partitionOf`),
  the operator's file of chunks (`SpillFile`), `Spilling` with the budget,
  and `Counter`, an allocator that counts what an operator holds.
- `src/exec/aggregate.zig`: the frozen table, spilled rows per grouping
  set, the passes over partitions, merge mode; `Ordered` states combine.
- `src/exec/distinct.zig`, `src/exec/setop.zig`: frozen tables,
  partitions, `finish`.
- `src/exec/pipeline.zig`: passes `Spilling` to the three operators and
  calls their `finish`.
- No new dependency.
