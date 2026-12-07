## Context

Step 9 of `ROADMAP.md`: `COPY ... TO` writes a table or query result to one
local file, as Parquet, CSV or JSON. The reference capability
`openspec/reference/data-export/` specifies the statement, its options,
overwrite protection and atomicity; `tests/slt/data-export/` holds its SQL
logic tests behind `onlyif copy`.

What exists: the session runs every statement but `SET`/`SHOW`/`RESET`/
`LOAD` inside a transaction (`runInTransaction`), binds queries with
`plan.binder.bind` and runs them into a `Sink` (`exec/pipeline.zig`). The
CLI's `--format csv|json` already writes value text as CSV fields and JSON
values (`cli/output.zig`). The Parquet module reads Thrift compact
metadata and Snappy pages, but writes nothing.

Decided before (`ROADMAP.md`): Snappy is written by our own encoder in
core (2026-12-02); a zstd encoder waits for step 18; per-column encodings
and codecs are step 19; files we write are read back by DuckDB and pyarrow
(conformance row for step 9).

## Goals / Non-Goals

**Goals:** the reference requirements, adapted as below; a Parquet writer
that step 10.2 can reuse for table storage (no dependency on vectors or
plans); no temporary file left behind and no partly written target, ever.

**Non-Goals:** see the proposal (`COPY FROM`, several files, encoding
options, list columns in Parquet, remote targets, path restrictions).

## Decisions

### D1 Statement and parsing

`COPY` is read only as a statement's first word (removed from the parser's
`later_statements`); no word of it is reserved. Grammar:

```
COPY { qualified_name | ( query ) } TO 'path' [ [WITH] ( option [, ...] ) ]
option := name [ value ]
value  := word | 'string' | number
```

`COPY name TO ...` is parsed into the query `SELECT * FROM name` (a star
over a table reference with the name's span), so the binder sees one form,
column names are the table's or view's, and an unknown name is the usual
`binding` error naming it. The path must be a string literal; anything
after the closing `)` (or after the path without options) is a syntax
error, which covers DataFusion's `STORED AS`, `PARTITIONED BY` and
`OPTIONS (...)`. `COPY ... FROM` fails with `syntax` and the hint that
only `COPY ... TO` exists, files being read with `FROM '<path>'`.

`ast.Copy { query: *const Query, path: []const u8, path_span, options:
[]const CopyOption, span }`, `CopyOption { name: Name, value: ?OptionValue
}`, `OptionValue { text, kind: word | string | number, span }`.

### D2 Binding: options, format, target path

`plan.binder.bindCopy` checks, in this order, so that no file is touched
before every `binding`/`type` error is known:

1. Options: names case-insensitive; an unknown one fails with `unknown
   COPY option "COMPRESSION"` and the hint `supported options: FORMAT,
   OVERWRITE, HEADER, DELIMITER`; a repeated one fails naming it. `OVERWRITE`
   and `HEADER` take no value (true) or `true`/`false` as a word or string,
   case-insensitive; other values fail naming the value. `FORMAT` takes a
   word or a string; `DELIMITER` a string of exactly one ASCII byte.
2. Path: one ending in `/` fails (`COPY writes one file; "D/out/" names a
   directory`).
3. Format: by `FORMAT`, else by the extension (`.parquet`, `.csv`,
   `.json`, `.jsonl`, `.ndjson`, ASCII case-insensitive). Contradiction,
   unknown `FORMAT` and no format are `binding` errors as specified.
4. `HEADER`/`DELIMITER` with a format other than CSV fail naming the
   option.
5. The query, bound as any query (`Binder.query`); then each output column
   of a list type fails with `type` (`list column "i" cannot be written to
   Parquet yet`), for Parquet only.

The result is `CopyPlan { plan: bound.Plan, path, format, overwrite,
header, delimiter }`.

### D3 Target checks and atomic writes (`fs/output.zig`)

`fs.Output.create(io, path, overwrite, d)` runs before the query:

- `statFile(path)`: a directory fails with `io` (`"D" is a directory`),
  with or without `OVERWRITE`; an existing file without `OVERWRITE` fails
  with `io` (`"D/m.parquet" already exists`, hint `add (OVERWRITE) to
  replace it`).
- It then calls `std.Io.Dir.cwd().createFileAtomic(path, .{ .replace =
  overwrite })`: on Linux without `OVERWRITE` an unnamed `O_TMPFILE` in the
  target's directory, otherwise a file named by 16 random hex digits there.
  A missing parent directory (`FileNotFound`, `NotDir`) fails with `io`
  (`directory of "D/sub/deep/q.csv" does not exist`); no directory is
  created (`make_path = false`).
- Writing goes through a 64 KiB buffered `std.Io.File.Writer`.
- `commit` flushes, syncs the file (so a crash after the rename never
  leaves an empty target), then `File.Atomic.link` (no `OVERWRITE`: fails
  with `PathAlreadyExists` if the target appeared meanwhile, reported as
  "already exists"; race-free) or `File.Atomic.replace` (rename over the
  target).
- `abort` (every failure, also a failed `commit`) is `File.Atomic.deinit`:
  the temporary file is closed and deleted.

So a failing `COPY` leaves no file, an overwritten target keeps its old
contents until the rename, and readers see either the old or the new file.
Writes to the temporary file are reported as `io` errors naming the
target (`could not write "D/x.csv": NoSpaceLeft`).

### D4 Execution (`exec/copy.zig`)

The session runs `COPY` like `INSERT` (inside `runInTransaction`, so it
reads the transaction's snapshot), opens the output, runs the plan with
`pipeline.run` into a `copy.Sink`, finishes the writer, commits the
output, and returns `countResult` with the rows written. The file is not
part of the transaction: `ROLLBACK` cannot unwrite it, as with PostgreSQL's
and DuckDB's `COPY TO` (from documentation). `Sink.push` hands each batch
to one of three writers; CSV and JSON write rows straight into the
buffered writer (memory: the 64 KiB buffer and a per-batch arena for value
text), Parquet buffers one row group (D5). Rows go through `Vector.get`,
so constant vectors and every physical layout are handled once.

### D5 Parquet writer (`parquet/writer.zig`)

Independent of `exec`: `parquet.Writer.init(gpa, out: *std.Io.Writer,
columns: []const ColumnSpec, created_by)`; `ColumnSpec { name, type:
WriteType }`, where `WriteType` is a closed enum (`boolean`, `int8`,
`int16`, `int32`, `int64`, `float`, `double`, `decimal32/64/128` with
precision and scale, `string`, `binary`, `date`, `time_us`,
`timestamp_us`, `timestamptz_us`, `uuid`, `interval`). The caller appends
values per column (`appendNull`, `appendBool`, `appendI32`, `appendI64`,
`appendF32`, `appendF64`, `appendBytes`, `appendFixed`) and calls
`endRows(n)`; `finish` writes the footer.

- **Layout.** Magic `PAR1`; row groups of at most 122,880 rows (DuckDB's
  default; 60 batches of 2,048; the sink splits a batch at the boundary);
  per row group one column chunk per column, in order; footer; length;
  `PAR1`. Every column is `OPTIONAL` (scratchdb does not track whether a
  query's column can be NULL); empty results write zero row groups.
- **Pages.** Data pages v1, encoding `PLAIN`, a new page when the
  current one holds 1 MiB of value bytes. Definition levels (bit width 1)
  use the RLE/bit-packed hybrid: a run of at least 8 equal levels starting
  at a group boundary becomes an RLE run, the rest bit-packed groups of 8.
  Each page (levels with their 4-byte length, then values) is
  Snappy-compressed (D7). Dictionary encoding is left to step 19.
- **Memory.** A column buffers the current page's levels and values
  (accounting allocator), and finished pages, compressed, until the row
  group is written; then everything is cleared. So memory holds about one
  compressed row group plus one page per column.
- **Statistics.** Per column chunk: `null_count`, and `min_value`/
  `max_value` in `PLAIN` form for integers, dates, times, timestamps,
  floats (NaN left out; a chunk of only NaN gets none), decimals (`INT32`/
  `INT64` little-endian, `FIXED_LEN_BYTE_ARRAY` big-endian), booleans,
  and strings and binary strings (byte order) when both bounds are at most
  64 bytes. `UUID` and `INTERVAL` get only `null_count`, as our reader
  never uses their bounds. Our pruning reads exactly these fields.
- **Metadata.** `version` 1, the root schema element `scratchdb_schema`,
  each leaf with physical type, repetition, name, converted type and
  logical type (both written, for older readers), scale/precision and
  `type_length`; `created_by` is `scratchdb version <version>`.

Type mapping (SQL → Parquet physical / annotation): `BOOLEAN` → `BOOLEAN`;
`TINYINT`/`SMALLINT`/`INTEGER` → `INT32` / `INT(8|16|32, signed)`;
`BIGINT` → `INT64` / `INT(64, signed)`; `REAL` → `FLOAT`; `DOUBLE` →
`DOUBLE`; `DECIMAL(p,s)` → `INT32` (p ≤ 9), `INT64` (p ≤ 18),
`FIXED_LEN_BYTE_ARRAY(16)` / `DECIMAL(p,s)`; `VARCHAR` → `BYTE_ARRAY` /
`STRING`; `BYTEA` → `BYTE_ARRAY`; `DATE` → `INT32` / `DATE`; `TIME` →
`INT64` / `TIME(MICROS, false)`; `TIMESTAMP` → `INT64` /
`TIMESTAMP(MICROS, false)`; `TIMESTAMPTZ` → `INT64` / `TIMESTAMP(MICROS,
true)`; `UUID` → `FIXED_LEN_BYTE_ARRAY(16)` / `UUID` (bytes from
`types.uuid.toBytes`); `INTERVAL` → `FIXED_LEN_BYTE_ARRAY(12)` / converted
`INTERVAL` (months, days, milliseconds, unsigned little-endian); `NULL` →
as `VARCHAR`; an added type → its storage type. This matches what DuckDB
2.0.1 writes (tested), except DuckDB marks constant columns `REQUIRED`.

**Intervals.** Parquet's `INTERVAL` holds unsigned months, days and
milliseconds. A negative part or microseconds that are not whole
milliseconds fail with `execution` (`INTERVAL '-1 day' cannot be written
to Parquet: ...`). DuckDB 2.0.1 (tested) fails on negative intervals too,
but truncates sub-millisecond parts silently; we refuse rather than lose
data.

### D6 Thrift compact writer (`parquet/thrift.zig`)

`thrift.Writer` over an `ArrayList(u8)`: `beginStruct`/`endStruct` (a
stack of last field ids for the delta-encoded field headers), `fieldI32`,
`fieldI64`, `fieldBool`, `fieldBinary`, `fieldStruct`, `fieldList`
(element type and count), zigzag varints. Unit tests decode what it
writes with the existing `Reader` and `decodeFileMetaData`/
`decodePageHeader`.

### D7 Snappy encoder (`parquet/snappy.zig`)

The format's reference scheme, written by us: input in blocks of 64 KiB;
per block a hash table of 2^14 entries keyed by 4 input bytes finds
earlier matches; matches become copies (2-byte offsets; lengths split
into copies of at most 64), the bytes between them literals. Output is
preceded by the uncompressed length as a varint; worst case `32 + n + n/6`
bytes. O(n) time. Unit tests and a fuzz test round-trip through our
decoder; DuckDB and pyarrow decode it in the conformance suite.

### D8 CSV and JSON

Shared with the CLI in `types/text_formats.zig`: `writeCsvField(w, text,
delimiter)` (quoted when empty, containing the delimiter, `"`, CR or LF,
or starting or ending with white space; quotes doubled) and
`writeJsonString`. CSV: header line of the column names (unless `HEADER
false`), fields separated by the delimiter, NULL as an empty field, lines
ending in `\n`; values are their value text (`types.value.toText`,
instants in the session's zone), as the CLI's `csv` format writes them.
JSON: one object per line; NULL leaves the key out (reference); numbers
and booleans bare, decimals with their exact digits; non-finite doubles as
the strings `"NaN"`, `"Infinity"`, `"-Infinity"` (as PostgreSQL's
`to_json`; DuckDB 2.0.1 writes bare `NaN`, tested, which is not JSON);
lists as arrays (NULL elements `null`, as the CLI); other values as
strings of their value text. The CLI keeps its own JSON value writer.

### D9 Adaptations of the reference

- `count` is `BIGINT`, not `BIGINT UNSIGNED`: scratchdb has no unsigned
  types (decided 2026-12-03), and `INSERT` returns `BIGINT` too.
- The two `DESCRIBE` scenarios become `SELECT *`/`typeof` checks, since
  `DESCRIBE` is step 12. The SLT file keeps its `DESCRIBE` records behind
  `onlyif introspection`, without the nullability column (all columns are
  `OPTIONAL`, see D5).
- Added: the requirement "Parquet files written" (type mapping, row
  groups, statistics, intervals, lists), a transaction scenario, JSON value
  kinds and CSV white space.
- Exact file contents and "no file remains" are checked by Zig tests in
  `src/session/session.zig` (temporary directories), since SQL cannot read
  CSV or JSON yet.

### D10 Conformance suite `export`

`scripts/conformance.py` gets the suite `export`: scratchdb writes a set
of files (every type with NULLs, NaN, Unicode, 300,000 rows over three
row groups, CSV quoting with `;`, JSON value kinds) into
`zig-out/conformance/export/`, DuckDB reads each (Parquet, CSV, JSON) and
pyarrow each Parquet file, and the values are compared with what
scratchdb returns for the same query (`--format json`). pyarrow joins the
script's pinned dependencies (test-only, like DuckDB; nothing enters the
binary). Each file is a case.

## Risks / Trade-offs

- [`PLAIN` only, no dictionary] → string-heavy files are larger than
  DuckDB's; step 19 picks encodings per column.
- [All columns `OPTIONAL`] → one bit per value more than necessary and
  `DESCRIBE` shows every column as nullable.
- [Row groups buffered in memory] → about one compressed row group per
  `COPY`; fine for 122,880 rows, counted by the accounting allocator.
- [`createFileAtomic` names on macOS] → a crash mid-`COPY` leaves a
  hex-named file in the target directory (Linux without `OVERWRITE` leaves
  nothing). Accepted; the same holds for DuckDB's and pyarrow's writers.

## Alternatives considered

- Writing to the target directly and deleting it on failure: readers
  could see a partial file and an overwritten file would be lost.
- A temporary file under a fixed name (`.x.tmp`): collides between
  concurrent `COPY`s; std's random names do not.
- Truncating sub-millisecond intervals as DuckDB does: silent data loss.
- Writing intervals as strings or as a struct: not what other readers
  expect for an `INTERVAL` column.
- `null` for NULL in JSON (DuckDB): the reference decided to leave the
  key out.

## Implementation notes

- `BY` is reserved, so the spec's all-types scenario names the binary
  column `bt`; scratchdb has no `UUID '...'` literal, so it casts.
- The message of an unknown option and of a missing format carries the
  required fragments (`FORMAT, OVERWRITE, HEADER, DELIMITER`; `FORMAT`)
  itself, not in the hint, because SQL logic tests match the message.
- The reader's test helpers in `parquet/file.zig` (`TestFile`,
  `openFixture`, `columnIndex`) became public so the writer's tests read
  its files back with them.
- DuckDB 2.0.1's `read_csv` reads a quoted empty field (`""`) as NULL
  unless `allow_quoted_nulls=false`; the `export` suite sets it.
- `COPY` writes `TIMESTAMP WITH TIME ZONE` text (CSV, JSON) in the
  session's zone, so the suite sets `TimeZone = 'UTC'` before writing.
