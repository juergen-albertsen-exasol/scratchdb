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
any source column. All behavior decisions are in `ROADMAP.md` ("Decided",
row "Z2e behavior", 2026-12-02), with the comparison against DuckDB 2.0.1
(tested), Spark, pyarrow and Polars (documentation).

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

## Open Questions

- Directory names that are not valid UTF-8 even before decoding (possible on
  Linux, not on macOS): the value would be invalid `VARCHAR` text. The same
  gap exists for `filename` since Z2c. Proposed: replace invalid bytes by
  U+FFFD in both, in a change of its own; until then such paths are
  passed through as bytes.
