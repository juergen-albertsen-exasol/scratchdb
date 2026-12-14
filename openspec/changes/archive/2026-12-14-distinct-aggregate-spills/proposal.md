## Why

A `DISTINCT` aggregate (`count(DISTINCT x)`, `sum(DISTINCT x)`, ...)
remembers every (group, value) pair it has seen. When a grouped
aggregation reaches its memory budget it freezes: rows of new groups go
to temporary files, but the groups it already holds keep taking rows, and
their `DISTINCT` aggregates keep remembering new pairs in memory. So a
query with few groups and many distinct values per group, and every
`DISTINCT` aggregate without `GROUP BY` (one group, always held), still
fails at the limit:

```sql
SET GLOBAL memory_limit = '8MiB';
SELECT count(DISTINCT generate_series) FROM generate_series(1, 2000000);
-- Error [resources]: memory limit exceeded
```

This was found in step 15.2.2 (`2026-12-11-parallel-distinct/design.md`,
"Found during implementation") and is step 15.5 of `ROADMAP.md`. The
owner chose to spill the pairs (open question of step 15.5, 2026-12-14)
over bounding them in memory, which would only move the failure.

## What Changes

- Once an aggregation has frozen, the `DISTINCT` aggregates of the groups
  it holds write their new (group, value) pairs to the temporary file,
  split into 16 hash partitions of the pair, instead of remembering them.
  Pairs already remembered before the freeze, rows a `FILTER` drops and
  NULL values are not written.
- Before the held groups are returned, each partition is read back,
  deduplicated in a table of its own and added to the groups' states; a
  value lands in one partition only, so none is counted twice. A
  partition larger than the budget is split again by the next bits of the
  hash. The tables remembered before the freeze are freed first.
- The same holds for the passes that aggregate spilled groups (a pass
  that freezes) and for parallel aggregations whose level froze.
- No new SQL surface: the existing `memory_limit`, `temp_directory` and
  `max_temp_directory_size` settings govern it. Results do not change.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `memory-management`: "Aggregation, DISTINCT and set operations spill to
  temporary files" now also covers the distinct values of `DISTINCT`
  aggregates in groups held in memory, aggregates without `GROUP BY`
  included.

## Non-goals

- `DISTINCT` aggregates over window frames (`count(DISTINCT x) OVER
  (...)`): the window keeps its partitions' pairs as before.
- Spilling inside the parallel merge of `DISTINCT` aggregates
  (`DistinctMerge` of step 15.2.2): its per-thread inputs are bounded by
  the absorption of step 15.1; it stays in memory.
- Ordered aggregates (`string_agg ... ORDER BY`, `median`, ...) of a
  single group larger than the limit still fail, as specified.

## Impact

- `src/exec/aggregate.zig` (`Aggregate.addRows`, `feedDistinct`, `finish`,
  `drain`, `SetState`, `State.distinctRows`).
- No new dependency.
