## Why

Partitioned data sets are laid out as `key=value` directories
(`sales/year=2024/region=eu/part-0.parquet`), as written by Spark, Hive,
pyarrow, Polars and DuckDB. The values exist only in the path, so since Z2c
scratchdb reads such a set but loses its partition columns, and cannot skip
the files of partitions a query rules out. This is roadmap step Z2e; all
behavior decisions were made with the owner on 2026-12-02 (`ROADMAP.md`,
"Decided", row "Z2e behavior").

## What Changes

- **Partition columns**: every `key=value` directory in a quoted path or
  `read_parquet` path, as written (above the glob too, and for a single
  file), becomes a column. Always on; no switch in this step.
- **Columns of a file set**: the union of all paths' keys (matched
  case-insensitively), after the file columns in `SELECT *`, in directory
  order by first appearance; a file whose path lacks a key gives NULL.
- **Name clash**: a file column whose name equals a partition key is hidden
  and not read; the path's value is the column.
- **Types** inferred from all paths: `BIGINT` when every value is an
  integer without leading zeros that fits 64 bits, otherwise `VARCHAR`.
  (`DATE` and `TIMESTAMP` inference comes with Z4, which adds those types.)
- **Value text**: `__HIVE_DEFAULT_PARTITION__` is NULL (and ignored by
  inference); `key=` is the empty string; `%XX` escapes are decoded in keys
  and values, malformed escapes and `+` stay literal, and a decoded value
  that is not UTF-8 keeps its raw text.
- **Skipping files**: conditions of the forms that already prune row groups
  and `filename` (`=`, `<`, `<=`, `>`, `>=` against a constant,
  `IS [NOT] NULL`, `AND`/`OR`) on partition columns skip whole files.

SQL surface: no new statements, functions, settings or system tables;
quoted paths and `read_parquet` gain partition columns. The off switch and
explicit types (`hive_partitioning`, `hive_types` as named `read_parquet`
arguments) come with the first step that adds named table-function
arguments.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `parquet-reader`: "Query a Parquet file by path" — a table's columns are
  the file columns followed by partition columns. Added: "Hive partition
  columns", "Partition value types", "Partition value text", "Skipping
  files by partition value".

## Non-goals

- Named `read_parquet` arguments: `hive_partitioning = false`,
  `hive_types`, `hive_types_autocast` (later step, with table-function
  options).
- `DATE` and `TIMESTAMP` partition types (Z4); doubles, decimals and
  booleans are never inferred.
- Skipping files on other conditions (expressions on partition columns,
  `BETWEEN` and `IN` until Z3 adds them).
- Skipping the footer reads of files whose partitions are ruled out: every
  footer is still read at binding, since the combined schema needs them.
- Writing partitioned data (`COPY ... PARTITION_BY`, Z7).

## Impact

- Code: `src/plan/binder.zig` (path parsing into keys and values, decoding,
  type inference, the combined schema with partition columns, the name
  clash), `src/plan/bound.zig` (per-file constant columns),
  `src/exec/scan.zig` (constant vectors and file statistics for partition
  columns); `src/exec/prune.zig` is unchanged.
- Tests: SLT records in `tests/slt/parquet-reader/hive_partitions.slt`,
  fixtures under `testdata/hive/` (written by `scripts/fixtures.py`),
  unit tests for path parsing, decoding and inference, a fuzz test for
  path parsing.
- Dependencies: none.
- Docs: `README.md`, `testdata/README.md`, `AGENTS.md` engine notes,
  `ROADMAP.md` (status; the "Z2e behavior" row leaves the "Decided" table
  when archiving).
