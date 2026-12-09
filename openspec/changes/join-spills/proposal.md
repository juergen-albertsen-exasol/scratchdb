## Why

Since step 13.3, sorts, grouped aggregation, `DISTINCT` and set operations
spill to temporary files instead of failing at `memory_limit`, but a hash
join still keeps its whole build side (the right input) in memory: joining
two inputs of a million rows each under 8 MiB fails with `resources`.
Step 13.4 of `ROADMAP.md` lets the hash join spill, as the reference's
"Queries at the limit" wants ("sorting, grouped aggregation, joins").

## What Changes

- A hash join whose build side grows beyond its share of the memory
  partitions both inputs by a hash of their join keys into temporary
  files (a grace hash join) and joins each pair of partitions after the
  inputs have ended, partitioning a pair again when its build side still
  does not fit.
- Every join kind spills: inner, `LEFT`, `RIGHT` and `FULL` joins, with
  residual conditions, `USING`/`NATURAL` merged columns, NULL keys and
  keys of any type. Results equal those without the limit; rows come in a
  different order (none is promised without `ORDER BY`).
- A join key whose rows alone do not fit (one key with millions of build
  rows) still fails with `resources`: partitioning cannot split one key.
- No new setting: spilling uses `temp_directory`, and `''` turns it off
  for joins too.

SQL surface: none new. Joins keep their syntax and results.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `memory-management`: "Queries at the limit" (joins spill; windows not
  yet); new requirement "Hash joins spill to temporary files".

## Non-goals

- Joins without equality keys (nested loop: cross joins, conditions like
  `a.x < b.y` alone), which cannot be partitioned by key.
- LATERAL joins (a build side per left batch) and joins whose build side
  the statement keeps across runs of a correlated subquery (`keep_build`).
- Windows (step 13.5) and a cap on temporary files (decided with this
  step: a step of its own, 13.6).
- Keeping part of the build side in memory while spilling the rest
  (hybrid hash join), compression of spilled rows, several threads.

## Impact

- `src/exec/join.zig`: build size measured, the freeze (rows held written
  to partitions), probe partitions, `finish` joining partition pairs.
- `src/exec/pipeline.zig`: passes `Spilling` to joins that may spill.
- No new dependency.
