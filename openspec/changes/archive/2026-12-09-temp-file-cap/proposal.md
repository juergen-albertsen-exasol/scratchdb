## Why

Since steps 13.2–13.5, sorts, aggregation, `DISTINCT`, set operations,
joins and windows spill to temporary files in `temp_directory` instead
of failing at `memory_limit`. Nothing limits how much they write: a
query over a large input can fill the disk that also holds the data
directory's log and checkpoints. Step 13.6 of `ROADMAP.md` (decided when
step 13.4 was proposed) adds a cap.

## What Changes

- New global setting `max_temp_directory_size`: the most bytes the
  temporary files of all statements hold together. A size (`'10GiB'`, a
  number of bytes, `0` for none at all) or a percentage of the disk
  space available to temporary files (`'50%'`: the free space of the
  file system of `temp_directory` plus what scratchdb's temporary files
  already take). Default `90%`, shown as `90% of available disk space`,
  as DuckDB does.
- A statement whose spill would grow the temporary files beyond the cap
  fails with category `resources` and a message naming
  `max_temp_directory_size`; its temporary files are gone as for any
  failure, so the space is free again.
- Set with `SET GLOBAL`/`RESET GLOBAL`, in the config file, and saved in
  a data directory like every global setting.

SQL surface: the setting `max_temp_directory_size` (`SET GLOBAL`,
`RESET GLOBAL`, `SHOW`, `current_setting`, `information_schema.settings`).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `memory-management`: new requirement "Cap on temporary files".
- `sql-admin`: "Listing settings" (the new setting's row in `SHOW ALL`
  and `information_schema.settings`).

## Non-goals

- A limit per statement or per user (PostgreSQL's `temp_file_limit`,
  ClickHouse's per-query and per-user settings).
- Showing the bytes temporary files hold through SQL (a later
  introspection step; DuckDB has `duckdb_temporary_files()`).
- Windows: free disk space is read on Linux and macOS; elsewhere a
  percentage caps nothing until that platform's step.

## Impact

- `src/fs/disk_space.zig` (new file in `fs`): the free space of the file
  system holding an open file (`fstatfs` on Linux and macOS).
- `src/exec/spill.zig`: `Spill` carries the cap and the database's byte
  counter; `TempFile` counts what it grows by and fails beyond the cap.
- `src/exec/sort.zig`: counts written runs.
- `src/session/settings.zig`, `session.zig`, `database.zig`: the setting
  and the counter.
- No new dependency.
