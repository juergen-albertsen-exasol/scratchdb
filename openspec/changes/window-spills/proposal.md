## Why

Since step 13.4, sorts, grouped aggregation, `DISTINCT`, set operations
and hash joins spill to temporary files instead of failing at
`memory_limit`. A window still keeps every row of its input in memory,
so `row_number() OVER (PARTITION BY customer ORDER BY ts)` over a million
rows fails under 8 MiB, although each partition is small. Step 13.5 of
`ROADMAP.md` lets windows spill.

## What Changes

- A window whose rows grow beyond its share of the memory writes them to
  temporary files, partitioned by a hash of their `PARTITION BY` values,
  and computes the window functions one group of whole partitions at a
  time after its input has ended, partitioning again when such a group
  still does not fit.
- Every window function and frame works over spilled rows (ranks,
  `lag`/`lead`, value functions, aggregates over any frame, `DISTINCT`
  aggregates, `IGNORE NULLS`), also `QUALIFY` and several windows with
  different `PARTITION BY` in one query: the calls whose partitions can
  share a spill are computed first, the others after them, over the
  rows with the first results attached (each spilling again if needed).
- Results equal those without the limit; rows come in a different order
  (none is promised without `ORDER BY`).
- A window without `PARTITION BY`, or one partition whose rows do not
  fit, still fails with `resources`: a window needs every row of a
  partition at once.
- No new setting: spilling uses `temp_directory`, and `''` turns it off
  for windows too.

SQL surface: none new.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `memory-management`: "Queries at the limit" (windows spill too); new
  requirement "Windows spill to temporary files".

## Non-goals

- A single partition larger than the memory (every row of it is needed
  at once for frames, ranks and offsets).
- Sorting partitions externally to stream them in order (design D2:
  hash partitions give the same results with the pieces step 13.3
  built).
- A cap on temporary files (step 13.6), compression, several threads.

## Impact

- `src/exec/window.zig`: held size, the freeze, spilled rows, `finish`
  over partitions through windows one level deeper, the later stage for
  calls of other partitions and the reordering of result columns.
- `src/exec/pipeline.zig`: passes `Spilling` to the window.
- No new dependency.
