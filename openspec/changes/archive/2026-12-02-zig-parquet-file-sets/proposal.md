## Why

Since Z2a/Z2b, scratchdb reads one Parquet file named in `FROM`, whole, into
memory. Real data comes as sets of files (one per day, per job, per writer
task), often larger than memory and later on S3. This is roadmap step Z2c:
read a set of files as one table through globs and `read_parquet`, read only
the bytes a query needs, and skip row groups whose statistics rule them out.
All decisions were made with the owner in `ROADMAP.md` ("Decided",
2026-12-02).

## What Changes

- **`read_parquet(path)` table function** in `FROM`: one string argument, a
  file path or a glob. The table is named `read_parquet` unless aliased (as
  in DuckDB). Lists of paths wait for Z4c's list values.
- **Globs** in `read_parquet` and in quoted `FROM` paths: `*` and `?` within
  one path segment, `[...]` character classes, `**` for zero or more
  directories; case-sensitive matching; files in order of their full path,
  byte by byte; names starting with `.` or `_` are not matched by wildcards
  and not entered by `**` unless the pattern spells them out; a pattern that
  matches nothing is an `io` error. A quoted glob in `FROM` is named by its
  pattern (`"sales/*.parquet"`), as in DuckDB.
- **Combining schemas**: the table's columns are the union of all files'
  columns, matched by name as the binder matches names (exact spelling,
  else one case-insensitive candidate, else a `binding` error); a file
  without a column gives NULL; types widen only losslessly (`INTEGER` and
  `BIGINT`; decimals to the decimal that holds both); any other mix is a
  `binding` error naming both files and the column, before any row is read.
- **Virtual column `filename`**: the path of the file a row came from, as
  matched; selectable and filterable, not part of `*`; a real column of that
  name wins.
- **Row-group pruning** from Parquet statistics (`min_value`/`max_value`,
  `null_count`; the deprecated `min`/`max` only for `BOOLEAN`, `INT32`,
  `INT64`) for a column compared with a constant (`=`, `<`, `<=`, `>`, `>=`),
  `IS [NOT] NULL`, joined by `AND`/`OR`; and skipping whole files on
  `filename` comparisons. Results never change. `BETWEEN` and `IN` are not
  part of scratchdb's SQL yet; Z3 adds them and extends pruning to them.
- **Byte-range reads**: binding reads only footers; the scan reads the used
  column chunks of the row groups it does not skip. No SQL surface: memory
  and I/O shrink, results stay the same.
- Runner: the `onlyif parquet_files` label becomes supported; the records
  waiting for it run (those also needing aggregates keep `onlyif
  aggregates`).

SQL surface: the table function `read_parquet(path)`, glob patterns in
quoted `FROM` paths, and the virtual column `filename`. No statements,
settings or system tables (`DESCRIBE read_parquet(...)` comes with Z5).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `parquet-reader`: "Query a Parquet file by path" accepts glob patterns and
  names glob tables; "Parquet read failures" gains the `read_parquet` and
  glob failures. Added: "read_parquet table function" (from
  `openspec/reference/parquet-reader`, adapted), "Parquet file sets"
  (globs), "Combining file schemas", "Source file column", "Row-group
  pruning". With this, every reference `parquet-reader` requirement is in
  `openspec/specs/`, so the reference capability is deleted when archiving.

## Non-goals

- Hive partition directories (`year=2024/`): step Z2e.
- Lists of paths (`read_parquet(['a', 'b'])`): Z4c. Named options
  (`filename = true`, `union_by_name`, ...): with the first step that needs
  table-function options.
- `count(*)` from footer row counts without reading columns: with
  aggregates (Z3).
- Page indexes, bloom filters, `file_row_number`, S3 and HTTP (step 8),
  the Parquet byte cache and memory limits (Z8), parallel scans.
- Pruning on expressions over columns, on two columns, or with `NOT`.

## Impact

- Code: a new module `src/fs/` (glob matching and expansion, positional
  reads), imported by `plan` and `exec`; `parquet` gains footer-only opening,
  column-chunk ranges, statistics decoding and widening output kinds;
  `plan` binds `read_parquet`, globs, the combined schema and `filename`;
  `exec` gets file access, reads chunk ranges, maps file columns to table
  columns and prunes; `session` passes `std.Io` to execution.
- Tests: SLT records in `tests/slt/parquet-reader/`, fixtures for glob
  trees, schema evolution and pruning (row groups whose data is garbage),
  unit and fuzz tests for glob matching and statistics.
- Dependencies: none.
- Docs: `AGENTS.md` (layout, engine notes), `README.md`, `testdata/README.md`,
  `ROADMAP.md` (status; captured decisions leave the "Decided" table when
  archiving).
