## Why

Since step 13.1, a query that needs more memory than `memory_limit`
leaves fails with `resources`. Sorting is the most common query part
that holds every row it sees: `ORDER BY` over data larger than the
limit fails today. Step 13.2 of `ROADMAP.md` lets the sort spill: it
writes sorted runs to temporary files and merges them, so `ORDER BY`
works over more rows than fit in memory. It is the first of the
spilling steps (13.2 sorts, 13.3 aggregation, 13.4 joins) and brings
what they share: the temporary directory and the file format of spilled
rows.

## What Changes

- The sort of `ORDER BY` (a full sort, a top-N sort with a large
  `LIMIT`/`OFFSET`, and the sort before `DISTINCT ON`) spills: when its
  rows take more than its share of the memory, it sorts them, writes
  them to a temporary file as a run, and frees them; at the end it
  merges the runs (and the rows still in memory). Results are the same
  as without spilling.
- New global setting `temp_directory`: where temporary files go. Default
  `<data_dir>/tmp` with a data directory, else the operating system's
  temporary directory (`TMPDIR`, else `/tmp`). Created when first
  needed. `''` turns spilling off (a sort at the limit fails as in step
  13.1). `SET GLOBAL`, `RESET GLOBAL`, `SHOW`, the config file, saved in
  a data directory like every global setting.
- Temporary files never outlive their statement: they are removed from
  the directory as soon as they are created, so a crash leaves nothing
  behind either.
- A temporary directory that cannot be created or written fails the
  query with category `io`, naming the directory and `temp_directory`.
- `SHOW ALL` and `information_schema.settings` list `temp_directory`.

SQL surface: the setting `temp_directory`. No new statements or
functions; `ORDER BY` keeps its syntax and results.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `memory-management`: "Queries at the limit" (sorts spill); new
  requirements "Sorts spill to temporary files" and "Temporary
  directory". Taken from the reference's "Sort spills under a small
  limit", adapted (design D9).
- `sql-admin`: "Listing settings" (the `temp_directory` row).

## Non-goals

- Spilling aggregation, `DISTINCT`, set operations (step 13.3) and hash
  joins (step 13.4).
- Spilling windows: a window keeps all its rows for its frames, so its
  sort alone gains nothing; window spills become step 13.5 (design D8).
- Ordered aggregates (`string_agg(... ORDER BY ...)`, `percentile_cont`,
  `median`, `array_agg`, `min`/`max` of lists), which keep rows per
  group: with step 13.3.
- Results: a query's result is still held in memory (step 13.1, design
  D3), so a sort spills, but a `SELECT` returning more rows than fit
  still fails; `COPY ... TO` streams.
- A size cap on temporary files (DuckDB's `max_temp_directory_size`): an
  open question in `ROADMAP.md`.
- Compressing spilled runs, and spilling for several threads (step 15).
- Windows file semantics (an open file cannot be removed): Windows is a
  later release target.

## Impact

- `src/exec/sort.zig`: runs, the threshold, the merge (multi-pass when
  needed).
- `src/exec/spill.zig` (new file in `exec`): temporary files (create,
  remove at once, write and read runs).
- `src/storage/encoding.zig` moves to `src/exec/encoding.zig` (the
  chunk encoding of vectors, now shared by the log and spilled runs);
  `storage` imports it from there.
- `src/exec/pipeline.zig`: `Env.spill` (directory, memory gauge) passed
  to the sort.
- `src/session/settings.zig`, `session.zig`: `temp_directory`, its
  default, the gauge over the accounting allocator.
- No new dependency.
