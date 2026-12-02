## Context

Z2a/Z2b read one Parquet file named by a quoted path in `FROM`. The binder
(`Binder.openParquet` in `src/plan/binder.zig`) reads the whole file into
the statement arena with `readFileAlloc` and opens it with
`parquet.File.open(bytes)`; the bound plan's source is
`.parquet = { file, read }`; the scan (`src/exec/scan.zig`) walks row groups
and creates a `ColumnReader` per used column over `file.bytes`. Only the
binder has `std.Io`; `exec.pipeline.run` has none. The parser already
accepts `name(args)` in `FROM` (`ast.TableRef.kind.function`), which the
binder rejects today. The SQL has comparisons, `AND`/`OR`/`NOT` and
`IS [NOT] NULL`, but not `BETWEEN` or `IN`.

Decisions already made with the owner (`ROADMAP.md`, "Decided",
2026-12-02): schemas combined by name with lossless widening; glob rules
(segments, `**`, case-sensitive, full-path byte order, `.`/`_` names
skipped unless spelled out); footer at bind, byte ranges in the scan;
conservative pruning (comparisons, `IS [NOT] NULL`, `AND`/`OR`; `BETWEEN`
and `IN` with Z3); name matching like the binder; `read_parquet` with one
path or glob; virtual `filename`; hive partitions in Z2e.

## Goals / Non-Goals

**Goals:**
- `read_parquet(path)` and globs in quoted paths, read as one table with a
  combined schema, in a deterministic order.
- Memory proportional to footers plus one row group's used column chunks,
  not to file sizes; I/O only for column chunks the query needs.
- Row groups and files skipped by statistics and `filename`, never changing
  results.
- An I/O boundary (`src/fs/`) that S3 (step 8) and the byte cache (Z8) can
  extend without touching the binder or the scan's logic.

**Non-Goals:**
- See the proposal (hive partitions, path lists, options, `count(*)` from
  footers, page indexes, bloom filters, S3, cache, parallelism).
- Merging adjacent ranges into one read, read-ahead: one read per column
  chunk is enough on local disks; coalescing comes with S3, where requests
  are expensive.

## Decisions

### D1. Module layout: `src/fs/` for file access

| File | Contents |
|---|---|
| `src/fs.zig`, `src/fs/glob.zig` (new) | pattern parsing (segments, literal prefix), segment matching, expansion over `std.Io.Dir`, sorting |
| `src/fs/file.zig` (new) | open a file, its size, positional reads of byte ranges (`readAt`) |
| `src/parquet/metadata.zig` | `Statistics` of a column chunk |
| `src/parquet/file.zig` | `File.open` from footer bytes and the file size; `ColumnReader` over one chunk's bytes; output conversion to a wider table type |
| `src/plan/binder.zig` | `read_parquet`, glob expansion, footers, combined schema, `filename` |
| `src/exec/scan.zig` | files in order, range reads, column mapping, pruning calls |
| `src/exec/prune.zig` (new) | "can this row group or file be skipped?" over the bound filter and statistics |

`fs` imports only `std` and `types` (for `Diagnostic`); `plan` and `exec`
import it. Import order becomes `types` ← `sql`, `parquet`, `fs` ← `plan` ←
`exec` ← `session`. `parquet` stays free of I/O: it decodes bytes it is
given, so fuzz and unit tests keep working on embedded bytes.
Alternatives rejected: glob code in `plan` (S3 listing and `COPY` need it
too); I/O inside `parquet` (mixes decoding with file access, harder to test,
and S3 would land in the format reader).

### D2. Binding a file set

1. `read_parquet` (name compared case-insensitively, like functions) takes
   one argument that must be a string literal in the AST; anything else is
   a `binding` error naming `read_parquet`. A quoted path keeps the
   `.parquet` extension check, on the pattern text.
2. A path containing `*`, `?` or `[` is expanded by
   `fs.glob.expand` into sorted paths; otherwise it is one path, and a
   missing file keeps Z2a's messages.
3. For each file: open, stat, read the footer (D3), `parquet.File.open`,
   close. Footers (metadata, schema, statistics) live in the statement
   arena. Files are reopened by the scan; a file that changed in between
   fails the structural checks with `io` (offsets beyond the file).
4. The combined schema (D5) gives the table's columns; each file gets a
   map `table column → file column or none` and per-column conversions.
5. `filename` (D6) is added as a virtual scope column unless a real column
   matches it case-insensitively.

`bound.Source.parquet` becomes `{ files: []const FileSource, read: []const
bool, filename: ?u32 }` with `FileSource = { path, file: *const
parquet.File, columns: []const ?u32 (per table column), widen: []const
Widen }`.

Cost: one open and one or two reads per file at bind time; with thousands
of local files this is milliseconds. Footer reads for S3 would run in
parallel (step 8).

### D3. Byte-range reads

- **Footer**: read the last `min(size, 64 KiB)` bytes in one read (footers
  are usually smaller); if the footer length in the last 8 bytes says more,
  read the missing front part with a second read. Arrow C++ and DuckDB read
  a speculative tail the same way (from documentation).
- **`parquet.File.open(a, path, tail, size)`** decodes the footer from the
  tail; checks that every chunk range lies within `size` (as Z2a did
  against the buffer length). `File` no longer holds the file's bytes.
- **Column chunks**: the scan computes a chunk's range with
  `File.chunkRange(row_group, leaf)` (Z2a's `chunkStart` plus
  `total_compressed_size`), reads it with `fs.readAt` into a buffer from the
  pipeline allocator, and creates the `ColumnReader` over that buffer.
  Page offsets inside the reader become offsets into the chunk buffer.
- **Ownership**: chunk buffers of a row group are freed after the row
  group's last batch has been pushed and the readers deinit (batches never
  span row groups, so no string view outlives them). Memory: footers plus
  the used chunks of one row group, plus decompressed pages as in Z2b.
- **Unit tests** keep using embedded whole files: a test helper slices the
  tail and the chunk ranges out of the embedded bytes.

### D4. File access in the executor

`exec.pipeline.run` takes an `Env { io: std.Io }` like the binder;
`session.runStatement` passes `Database.io`. The scan opens each file when
it starts on it and closes it after its last row group, so at most one
file handle is open per scan.

### D5. Combining schemas

Files are processed in read order. For each column of a file: an exact name
match in the table columns built so far, else the unique case-insensitive
match, else a new table column (appended); two case-insensitive candidates
is a `binding` error naming the file, the first file of each candidate and
the column. A file may not map two of its columns to one table column (that
happens only through case-insensitive matches) — `binding` error too.

Types combine pairwise: equal → itself; `INTEGER`/`BIGINT` → `BIGINT`;
`DECIMAL(p1,s1)`/`DECIMAL(p2,s2)` → `DECIMAL(max(p1-s1, p2-s2) + max(s1,
s2), max(s1, s2))` if the precision is at most 38; unsupported types are
compared by their description (`TIMESTAMP(MICROS)`), equal ones combine to
an unsupported column, anything else is a `binding` error naming the first
file with the old type, the current file and the column. Errors arise at
bind time even for unused columns (spec: "also when the column is not
used"), since the table's shape must be known.

**Widening at read time**: the column reader gets the table column's type;
`kindOf` adds output conversions: `INT32` into `i64` (for `BIGINT` and for
decimals of more than 9 digits), decimals multiplied by `10^(Δscale)` into
the wider physical layout (`i64` or `i128`). The multiplication cannot
overflow: the combined precision bounds the result. Dictionaries are decoded
into the table type once, so dictionary-encoded widened columns cost
nothing extra per value.

Complexity: O(files × columns × columns) name comparisons; fine for
hundreds of columns and thousands of files; a hash map can replace the
linear search if profiles show it.

### D6. The virtual `filename` column

A scope column with `virtual = true`: `*` skips it; resolution treats it as
an ordinary name. It exists only if no table column equals `filename`
case-insensitively (the real column wins). In the scan it is a constant
`VARCHAR` vector per batch holding the file's path as matched (a string in
the plan arena). The column is never read from a file, so `read` marks for
it are ignored.

### D7. Glob expansion

- **Parsing**: split the pattern at `/` into segments; the leading segments
  without wildcards form the literal prefix (the directory where listing
  starts, kept as written). There is no escape character: `[*]`, `[?]`,
  `[[]` match those characters literally. A segment is `**`, a literal, or
  a wildcard segment.
- **Matching a segment**: `*`, `?`, `[...]`/`[!...]` with the classic
  iterative algorithm (one backtrack point for the last `*`), O(n·m) worst
  case, no recursion, no allocation. A wildcard segment does not match a
  name starting with `.` or `_` unless the segment itself starts with that
  character.
- **Walking**: depth-first over `std.Io.Dir.iterate`; `**` tries the rest
  of the pattern at the current directory and in every subdirectory
  (skipping `.`/`_` names, not following symbolic links to directories, so
  cycles are impossible). Only regular files (and symbolic links to them)
  are results.
- **Order**: all results sorted by path bytes at the end.
- **Errors**: an unreadable directory under the literal prefix is `io`
  naming it; no results is `io` naming the pattern; a missing literal
  prefix directory is "no files" (same message).
- **Fuzz**: the segment matcher against a slow reference matcher
  (recursive, test-only) on arbitrary patterns and names.

DuckDB, Python and bash use the same segment semantics; the `.`/`_` rule
follows pyarrow (decision in `ROADMAP.md`).

### D8. Statistics and pruning

**Decoding** (`metadata.zig`): `ColumnMetaData.statistics` (field 12) →
`Statistics { min, max (deprecated, fields 2, 1), null_count (3),
min_value, max_value (6, 5) }`, byte slices into the footer. Absent fields
are null. Values are decoded per physical type when used: `INT32`/`INT64`
little-endian, `DOUBLE` as `f64`, `BOOLEAN` one byte, `BYTE_ARRAY` as-is,
`FIXED_LEN_BYTE_ARRAY` decimals big-endian like values. Malformed
statistics (wrong length) are treated as absent, never as an error: they
are an optimization.

**Which bounds**: `min_value`/`max_value` if present; else `min`/`max` only
for `BOOLEAN`, `INT32`, `INT64`. A `DOUBLE` bound that is NaN means "no
bounds"; -0.0 and +0.0 compare equal (bounds of ±0 are widened to cover
both).

**Evaluation** (`exec/prune.zig`): `canSkip(filter, stats_of) → bool` over
the bound filter, conservative by construction — every case not listed
returns false:
- `logic and`: skip if either side skips; `logic or`: if both skip.
- `compare` of a column (optionally under widening `cast`s: integer → wider
  integer, decimal, double; decimal → wider decimal, double) with a
  `constant` of the same type: `=` skips if `k < min or k > max`; `<` if
  `min >= k`; `<=` if `min > k`; `>`/`>=` symmetric; `<>` if
  `min = max = k` (NULL rows do not satisfy `<>` either).
- `is_null`: skips if `null_count = 0`; negated: if `null_count = rows`.
- A constant `NULL` operand: comparisons are never true → skip.
- Bounds are converted to the compared type (`types.value` casts); string
  comparison is byte order, as the engine compares `VARCHAR`.
The scan asks per file (with `filename` treated as a column whose min and
max are the path, and no other statistics) and per row group before reading
any chunk. Cost: one walk of the filter per row group, against reading
megabytes.

**Testing**: the garbage fixtures make skipping observable in SQL (spec);
unit tests cover each rule, NaN and ±0, deprecated statistics on strings
(ignored), missing statistics, and wrong-length statistics.

### D9. Fixtures

`scripts/fixtures.py` writes the spec's fixtures: `testdata/glob/` (one
`f STRING` column per file, labels as in the spec), `evolve/`, `clash/`,
`ambiguous/`, `wide_decimal/`, `filename_column.parquet`, `pruning.parquet`
(row groups of 1,000, uncompressed, statistics on; then the byte ranges of
the second row group's chunks overwritten with `0xAB`, located with
pyarrow's metadata), and `garbage/good.parquet` and `garbage/broken.parquet`
(its chunks overwritten likewise). Git keeps `.hidden.parquet`, `_tmp/` and
`.dir/` (no `.gitignore` rule matches them; checked when adding).

## Risks / Trade-offs

- [Thousands of files: every footer read at bind time] → milliseconds
  locally; S3 needs parallel footer reads (step 8). Needed anyway for the
  schema and pruning.
- [Files change between bind and scan] → structural checks fail with `io`;
  no snapshot isolation for raw files (tables in Z6 get that).
- [Statistics written wrongly by some writer] → only `min_value`/`max_value`
  and integer `min`/`max` are trusted; a writer bug there gives wrong
  results, as in DuckDB and Arrow; a setting to disable pruning can come
  with Z5 if one appears.
- [Glob over huge directory trees] → depth-first walk without following
  directory links; no limit on results (each needs a footer read anyway).
- [Schema errors on unused columns surprise users] → the error names both
  files and the column; a view or a narrower glob is the workaround.

## Open Questions

None blocking. Reviewed with the owner (2026-12-02):
- Quoted glob tables are named by their pattern as written, `read_parquet`
  tables `read_parquet`. DuckDB 2.0.1 does both (tested); PostgreSQL 18 and
  SQLite name a function in `FROM` after the function (tested:
  `generate_series.generate_series`, `json_each.value`). Rejected: the last
  directory before the wildcards (no database does it, and names could
  collide); no default name.
- `read_parquet` accepts any file name (Hive writes `000000_0`); a quoted
  path still needs `.parquet`, and its error gets a hint naming
  `read_parquet`. DuckDB 2.0.1 (tested): `read_parquet('000000_0')` reads,
  `FROM 'data.bin'` fails and points to `read_parquet`. Rejected: requiring
  `.parquet` in `read_parquet` too.

- Patterns have no escape character; `[!...]` negates a class, and `[*]`,
  `[?]`, `[[]` match those characters literally. DuckDB 2.0.1 and Python's
  `glob` do the same (tested: `a[[]1].parquet` finds `a[1].parquet`,
  `a\[1].parquet` and `x\*.parquet` look for a backslash, `[^ab]` is the
  set of `^`, `a`, `b` in DuckDB). Rejected: `\` escapes (bash); `[^...]`
  as a second negation (means something else in DuckDB).

Implementation choices, accepted by the owner as designed:
- `**` does not follow symbolic links to directories (no cycles, no depth
  limit); links to files, and links written out in the pattern, work.
- One read per column chunk in Z2c; merging nearby ranges comes with S3.
- A column whose type is unsupported in every file (the same type) stays a
  column that fails only when used; mixing it with another type is a bind
  error naming both files.

## Implementation notes

What implementing the change settled or changed against the decisions above:

- **D2, bound source:** `bound.Source.parquet` is `bound.Parquet { files,
  read, filename }` with `bound.ParquetFile { path, file, columns }`. There
  is no `widen` array: the scan passes each table column's type to
  `ColumnReader.init`, which derives the conversion. `columns` has one slot
  per source column, `filename` included (always null), so it lines up with
  `read` and the scan's column types.
- **D2, column lists:** an alias column list renames table columns only;
  the virtual `filename` does not count towards "has N columns".
- **D3, footers:** `parquet.File.footerSize(path, tail, size)` reads the
  footer length from the last 8 bytes; `File.open(a, path, tail, size)`
  checks the leading `PAR1` only when the tail is the whole file (larger
  files: chunk offsets must still lie after byte 4). `File.openWhole`,
  `File.chunkOf` and `ColumnReader.initWhole` serve tests and fuzzing over
  embedded files. A file whose size differs at scan time from bind time
  fails with `io` ("the file changed while the query ran") before reading.
- **D4:** `exec.scan.push` takes a `Reader` (`io`, or for unit tests files
  in memory), the bound source and the query's filter.
- **D5, messages:** both errors name the earlier file first: `column "a"
  has type INTEGER in "…/1.parquet" but VARCHAR in "…/2.parquet"` (the
  earlier file is the one that last widened the type), and `columns
  "Amount" (from …) and "AMOUNT" (from …) both match column "amount" of
  …`; both carry a hint. Matching considers only table columns of earlier
  files, so a file's own case-variant columns stay separate.
- **D7, details:** `?` and classes match one UTF-8 character (an invalid
  byte counts as one); a `]` right after `[` or `[!` is a member; a `[`
  without a closing `]` is an ordinary character; `**` as the last segment
  matches no files (it matches directories); results are de-duplicated
  (`**/**/x`). The expansion unit tests build the fixture tree, plus
  symbolic links and a link cycle, in a temporary directory instead of
  reading `testdata/glob/` (the SLT files cover that tree).
- **D8, additions:** a chunk whose values are all NULL (`null_count` =
  rows) skips every comparison, bounds or not; a column a file lacks counts
  as all NULL, for files and row groups; constants under casts are
  converted before comparing. **`DOUBLE` columns skip only for `=`, `<` and
  `<=`:** writers leave NaN out of `min`/`max` (Arrow C++, parquet-mr), so
  a chunk with bounds 1..5 may hold NaN, which `>`, `>=` and `<>` would
  match once NaN sorts above all numbers (PostgreSQL, DuckDB); the spec's
  scenarios use only `<=` on `d`.
- **Pitfall found and fixed:** the comparison kernel used
  `std.math.order`, which reaches `unreachable` for NaN, so a NaN read
  from a Parquet `DOUBLE` column and compared panicked in safe builds. It
  now orders doubles as PostgreSQL and DuckDB do: NaN equals NaN and sorts
  above every number (also what the pruning rule for `DOUBLE` assumes),
  -0.0 equals +0.0 (`orderDouble` in `exec/eval.zig`; delta spec
  `query-execution`, fixture `nan.parquet`). DuckDB 2.0.1 gets the same
  answers for NaN in `VALUES` or a table, but querying `nan.parquet`
  directly it returns `false` for `NaN > 100` and `NaN <> 1.5`: it folds
  the comparisons with the file's statistics (min = max = 1.5), which leave
  NaN out. Z4 (types) adds NaN literals (`'NaN'::DOUBLE`) and its place in
  `ORDER BY`.
