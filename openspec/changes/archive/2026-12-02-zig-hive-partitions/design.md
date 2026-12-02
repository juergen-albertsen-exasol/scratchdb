## Context

Z2c binds a quoted path or `read_parquet(path)` in `Binder.parquetFiles`
(`src/plan/binder.zig`): it expands a glob into paths, reads each footer and
combines the files' columns in `Schema` (by name, lossless widening). Each
`bound.ParquetFile` maps every source column to a file column or `null`
(all NULL); the virtual `filename` is an extra source column after the
table's columns, unless a table column is named `filename`. The scan
(`src/exec/scan.zig`) produces a constant vector for `filename` and a NULL
vector for columns a file lacks, and `fileStats` describes both to
`prune.canSkip` (min = max = path; `null_count` = rows), which skips whole
files before their row groups are read.

Partition values are exactly that kind of per-file constant, so Z2e mostly
adds a path parser and generalizes "per-file constant" from `filename` to
any source column. All behavior decisions were made on 2026-12-02 and are
recorded under "Behavior decisions" below (moved from `ROADMAP.md` when
archiving), with the comparison against DuckDB 2.0.1 (tested), Spark,
pyarrow and Polars (documentation).

## Behavior decisions

Hive-style partition directories become a step of their own, Z2e, right after Z2c (decided 2026-12-02); until then partition values are not read. DuckDB 2.0.1 (tested) detects `key=value` directories by default and types them (`year=2024` → `BIGINT`, `region=eu` → `VARCHAR`); with `hive_partitioning = false` the values are lost. Spark discovers partitions and infers types, pyarrow's `read_table` uses `hive` partitioning by default, ClickHouse has `use_hive_partitioning` (all from documentation). Rejected: in Z2c (too large next to globs, byte ranges and pruning); with Z7's partitioned writing

Z2e behavior (decided 2026-12-02; DuckDB 2.0.1 tested, others from documentation, PostgreSQL has no Parquet reading). (1) Detection is always on for quoted paths and `read_parquet`, with no switch in Z2e; `hive_partitioning = false` and `hive_types` come with named `read_parquet` arguments in a later step (DuckDB, Spark, pyarrow, Polars and current ClickHouse detect by default; rejected: a switch in Z2e, opt-in). (2) Types inferred from all paths as DuckDB does: `BIGINT` when every value is an integer without leading zeros that fits 64 bits, `DATE`/`TIMESTAMP` once Z4 has them, otherwise `VARCHAR` (`d=1.5` stays text; rejected: always `VARCHAR`, also inferring doubles and booleans as Spark does). (3) `key=__HIVE_DEFAULT_PARTITION__` is NULL and ignored by inference; `key=` is the empty string; `key=NULL` is text (DuckDB; the marker is Spark/Hive's and pyarrow's; rejected: `key=` as NULL). (4) `%XX` is decoded in keys and values before inference; malformed escapes and `+` stay literal; a decoded value that is not UTF-8 keeps its raw text, where DuckDB fails the query (Spark/Hive and pyarrow decode; rejected: DuckDB's error, no decoding). (5) A partition key that is also a file column (case-insensitive): the path wins, the file column is hidden and not read, and the type comes from the path, so pruning by path stays exact (DuckDB, Spark; rejected: file wins as for `filename`, error). Consequently a `filename=` key also hides the virtual `filename`. (6) Files with different key sets: every key of any path is a column, a file lacking a key gets NULL, key order does not matter (pyarrow; rejected: error as Spark and DuckDB with `hive_partitioning=true`, which leaves such globs unreadable without a switch; dropping all partition columns as DuckDB's automatic mode does). (7) Every `key=value` directory of the path as written counts, above the glob and for single files; relative paths are not made absolute; the file name never counts (DuckDB; rejected: only below the glob's fixed part, Spark's `basePath` and pyarrow's base directory, where narrowing a glob removes columns). (8) Partition columns follow the file columns in `SELECT *`, in directory order, by first appearance in file order (Spark, pyarrow; DuckDB sorts them alphabetically). (9) Files are skipped for the same condition forms as `filename` and statistics (`=`, `<`, `<=`, `>`, `>=`, `IS [NOT] NULL`, `AND`/`OR`); Z3's `BETWEEN` and `IN` extend all three. Rejected for now: evaluating any partition-only condition per file (DuckDB, Spark), a later optimisation that must not surface errors for skipped files. Every footer is still read at binding (the combined schema needs it)

## Goals / Non-Goals

**Goals:**
- Partition columns from `key=value` directories with DuckDB's inference,
  NULL marker and decoding, the path winning over file columns, and the
  union of keys across paths.
- Files skipped by partition conditions through the existing pruning code,
  unchanged.
- Path parsing as a pure function, unit- and fuzz-tested.

**Non-Goals:**
- See the proposal (named `read_parquet` arguments, `DATE`/`TIMESTAMP`
  inference, other pruning forms, skipping footer reads, writing).

## Decisions

### D1. `src/plan/partition.zig`: parsing, decoding, inference

A new file in the `plan` module (no new directory), imported by the binder:

- `parse(a, path) ![]const Pair` with `Pair = { key, value: ?[]const u8 }`:
  splits the path as written at `/`, drops the last segment, and keeps
  segments with exactly one `=` and a non-empty key. A key seen already in
  the same path (case-insensitively) is ignored (outermost wins).
  `__HIVE_DEFAULT_PARTITION__` (compared exactly, before decoding) becomes
  `value = null`.
- `decode(a, text) []const u8`: `%` plus two hex digits becomes that byte;
  anything else is copied. If the result is not valid UTF-8, it returns
  `text` unchanged. Keys and values are both decoded.
- `inferType(values) SqlType`: `BIGINT` when every non-null value matches
  `-?(0|[1-9][0-9]*)` and `std.fmt.parseInt(i64, ...)` succeeds, else
  `VARCHAR`; no values at all gives `VARCHAR`.

Strings are slices of the path or arena copies (statement arena; they live
as long as the bound plan). Cost: linear in the total length of all paths;
inference is one pass over files × keys.

Alternatives rejected: parsing inside `fs.glob` (partitions are a table
concept, not file access, and a path without wildcards never goes through
the glob); parsing in the scan (types must be known at bind time).

### D2. Per-file source columns become `file` or `constant`

`bound.ParquetFile.columns: []const ?u32` becomes `[]const Fill`:

```zig
pub const Fill = union(enum) {
    /// The file's column with this index.
    file: u32,
    /// The same value in every row: NULL for a column the file lacks, the
    /// path for `filename`, the partition value for a partition column.
    constant: Value,
};
```

The scan then has one rule instead of three (`Vector.initConstant` for any
constant), and `fileStats` one rule for every constant (`.null` →
`null_count = rows`; otherwise `min = max = value`, `null_count = 0`). The
virtual `filename` keeps its source index in `bound.Parquet.filename` only
for naming (it is not part of `*`); its values move into the per-file
`Fill`. `prune.zig` is unchanged: partition conditions skip files because
partition columns look like columns with exact statistics.

Alternative rejected: a separate `partitions: []const Value` per file plus
a partition index range in `bound.Parquet` (a third special case in the
scan, `fileStats` and the column-use marking).

### D3. Binding order and the combined schema

In `parquetFiles`:

1. Expand the paths (Z2c), then `partition.parse` each path.
2. Collect the keys: files in read order, pairs in directory order; a key
   that equals an earlier one case-insensitively is the same column
   (spelled as first seen). This gives the partition column list before any
   footer is read.
3. Read footers and add each file to `Schema` (Z2c). `Schema.add` first
   checks a file column against the partition keys case-insensitively; a
   match maps to nothing (the column is never read, its type never
   combined, so an unreadable or conflicting type there cannot fail).
4. Table columns are the file columns, then the partition columns (types
   from `inferType`), then `filename` unless any of them equals `filename`
   case-insensitively.
5. Each file's `Fill` per source column: its file column, its partition
   value converted to the column's type (`.null` when its path lacks the
   key or the value is the marker), its path for `filename`, or `.null`.

A value converted to `BIGINT` is `std.fmt.parseInt`, which inference has
already shown to succeed; the conversion still returns an error rather than
asserting (no panics on paths), reported as `internal`.

### D4. Fixtures

`scripts/fixtures.py` writes `testdata/hive/` (the trees in the spec) with
pyarrow's `write_table` into explicit paths: directory names are written as
given, never by pyarrow's partitioned writer, so escapes and odd names are
exact. `hive/garbage/` reuses Z2c's `damage_row_group`. All files are a few
hundred bytes.

## Risks / Trade-offs

- [A new directory changes a column's type: one `year=abc` makes `year`
  `VARCHAR`, and `year > 2020` then fails with a type error] → as in
  DuckDB; `hive_types` comes with named arguments.
- [Z4 changes `c=2024-01-15` from `VARCHAR` to `DATE`] → recorded in the
  spec ("Dates stay text until Z4"); Z4's change modifies that requirement.
- [Every footer is still read, also of files a partition condition skips;
  with thousands of files bind time grows] → milliseconds locally; skipping
  footers needs the schema without them (as DuckDB's first-file schema
  does) and is a later decision.
- [A directory named like `run=3` on the path becomes a column] → accepted
  with detection always on; the off switch comes later.

## Implementation notes

- `partition.parse` decodes keys and values itself (with `decode`, still a
  function of its own), so the outermost-wins check compares decoded keys
  case-insensitively. `partition.parseInteger` converts a value with the
  same rule `inferType` uses; the binder fails with `internal` if it does
  not (`Binder.partitionValue`).
- `Schema.maps` became `[]const ?u32`: a hidden file column maps to null.
  `Binder.partitionKeys` collects keys and per-file values before any
  footer is read; a path lacking a key and the NULL marker are both a null
  value, which inference skips and the binder turns into `.null`.
- The `Fill` refactor (D2) was committed on its own (`refactor:`); the scan
  produces a constant vector for every `Fill.constant`, whether or not the
  query uses the column.
- Fixture check against DuckDB 2.0.1 (task 1.1): values agree for `sales`,
  `types/int`, `types/zero`, `types/big`, `types/dec`, `types/date` (with
  `hive_types_autocast = false`), `text` (except `%FF`) and `clash`.
  Differences, all decided: DuckDB sorts partition columns alphabetically
  (`region` before `year`, decision 8), keeps the file column's spelling
  in a clash (`YEAR`, decision 5), and does not decode keys (`my%20key`;
  decision 4 decodes keys too, as Spark/Hive and pyarrow do).

## Open Questions

- Directory names that are not valid UTF-8 even before decoding: moved to
  `ROADMAP.md` ("Open questions", "Paths that are not valid UTF-8"),
  together with the same gap in `filename`; such paths are passed through
  as bytes until then.
