## Context

After Z1/Z1b the engine evaluates `SELECT`/`VALUES` over literals and derived
tables only; `FROM 'x.parquet'` parses (`ast.TableRef.path`) but the binder
rejects it ("reading files is not supported yet"). Execution is a push
pipeline (`exec/pipeline.zig`): a source pushes batches of at most 2,048 rows
through filter and projection stages; strings in vectors are 16-byte views
whose bytes must outlive the batch while it is pushed (sinks copy what they
keep). `Database` owns the accounting allocator but has no `std.Io`.

Decisions already made for this step (`ROADMAP.md`): our own Snappy decoder;
fixtures from a pinned pyarrow script run with `uv`; Z2 split into Z2a (one
file, `PLAIN`, Snappy), Z2b (encodings, codecs) and Z2c (globs,
`read_parquet`, pruning), with the `parquet` label split accordingly.
Decided by the owner while proposing: a column of an unsupported type fails a
query only when the query uses it; unsupported encodings, codecs and page
types are `io` errors, unsupported column types `binding` errors.

The existing fixtures (`people.parquet`, `empty.parquet`, `sales/`) were
written by an earlier generator with dictionary encoding, uncompressed, so Z2a
could not read them as they are.

## Goals / Non-Goals

**Goals:**
- Read every Parquet file pyarrow, DuckDB or Spark writes with
  `PLAIN`/Snappy/page v1 and the supported types, correctly and with
  categorized errors for everything else; never crash on hostile input.
- A reader shaped for Z2b and Z2c: page decoding per encoding, a level decoder
  that serves dictionary indices too, metadata parsed once per file.
- Fixtures with one reproducible recipe.

**Non-Goals:**
- Speed beyond the right shape (typed copy loops, no per-value allocation);
  benchmarks come with step 5.
- Range reads, projection from disk, statistics, pruning (Z2c); the 4c cache.
- Everything listed under the proposal's non-goals.

## Decisions

### D1. Module `src/parquet/`, between `types` and `plan`

New directory with root `src/parquet.zig`:

| File | Contents |
|---|---|
| `thrift.zig` | Thrift compact protocol reader: varints, zigzag, field headers, lists, binary, skipping unknown fields |
| `metadata.zig` | the parts of `FileMetaData`, `SchemaElement`, `RowGroup`, `ColumnChunk`, `ColumnMetaData`, `PageHeader` the reader needs; schema → columns with SQL type or "unsupported" description |
| `snappy.zig` | Snappy raw-block decoder |
| `levels.zig` | `RLE`/bit-packed hybrid decoder (bit widths 0–32) |
| `file.zig` | `File.open`: read bytes, check magic, parse footer; column chunk page iteration and `PLAIN` value decoding into caller buffers |

`parquet` imports only `std` and `types` (for `SqlType`, `Diagnostic`); it
does not know vectors. `plan` imports it to read schemas at bind time,
`exec` to decode pages. Import order becomes `types` ← `sql`, `parquet` ←
`plan` ← `exec` ← `session` ← `cli`/`slt`. Alternative rejected: the reader
inside `exec/` — the binder needs the schema, and `plan` must not import
`exec`.

### D2. The whole file is read into memory at bind time

The binder resolves a path by reading the whole file
(`std.Io.Dir.cwd()`, the session's `io`) into the statement arena, which
allocates from the database's accounting allocator, so file bytes count as
used memory and are freed when the statement ends. It parses the footer
there, so missing, non-Parquet and corrupt files fail before execution, and
the bound plan points at the parsed `parquet.File` (bytes + metadata). One
read, no seeks, and an uncompressed page's values are used in place.

Alternative rejected for now: reading only the footer at bind time and column
chunks on demand. That is the right design once files exceed memory, and Z2c
(projection) and 4c (cache of Parquet bytes) bring it; in Z2a every table is in
memory anyway. A file larger than available memory fails with `resources`
("out of memory").

### D3. `Database` gets an `std.Io`; the binder gets an environment

`Database.init(backing, io)` stores `io`; `Session.execute` passes a
`binder.Env { io, gpa }` to `binder.bind`. The CLI passes the `io` from
`std.process.Init`, the SLT runner its own, unit tests `std.testing.io`.
This is the library API's breaking change. Alternative rejected: a global
`io` — Zig 0.17 makes I/O explicit, and Flight SQL (Z9) will run sessions on
an `io` of its choosing.

### D4. Binding a Parquet path

1. The path must end in `.parquet`, compared with
   `std.ascii.endsWithIgnoreCase` (DuckDB lower-cases the name before
   checking the extension in its replacement scan, from source). Otherwise `binding`:
   `cannot read "<path>": only .parquet files can be queried`.
2. Default alias: the path's basename without its last extension
   (`people`), as in DuckDB (tested: `SELECT people.id FROM
   'testdata/people.parquet'` works). PostgreSQL has no file table
   references; ClickHouse's `file()` has no implicit alias (from
   documentation).
3. Scope columns are all top-level file columns in schema order. A scope
   column of an unsupported type carries its Parquet type as text
   (`TIMESTAMP(MICROS)`, `LIST`, `FLOAT`, ...) and the placeholder SQL type
   `null`; `resolveColumn` and `*` expansion fail with `binding`:
   `column "ts" has Parquet type TIMESTAMP(MICROS), which is not supported`.
4. The binder records which scope columns a query references. The bound
   source is `.parquet: { file: *const parquet.File, read: []const bool }`;
   the scan decodes only referenced columns and puts a constant NULL vector
   in the place of the others. This is what makes "fail on use" possible and
   costs nothing extra; reading only those columns from disk is Z2c.
5. The "too many column names" message says "table" instead of "derived
   table" now that the reference can be a file.

### D5. Type mapping

Mapping per `parquet-reader` "Parquet type mapping". Logical type wins over
the legacy converted type; a column with neither is mapped by physical type.
`INT32`/`INT64` with an `INT(bitWidth, signed)` annotation map only when the
width matches the physical type and `signed` is true. `DECIMAL` uses the
schema element's `precision`/`scale` (logical or converted); precision ≤ 18
is stored as `i64`, larger as `i128` (`SqlType.physical()`), and a
`FIXED_LEN_BYTE_ARRAY` decimal is big-endian two's complement of
`type_length` ≤ 16 bytes, sign-extended. Precision > 38, a byte length that
cannot hold the precision, or `BYTE_ARRAY` decimals → unsupported column.
Top-level `REPEATED` fields and groups (`num_children` > 0) are unsupported
columns named by the top-level field; their leaves are skipped when mapping
leaf columns to column chunks.

### D6. Thrift compact protocol and metadata

Our own reader of the compact protocol, decoding only the fields above into
structs and skipping every other field by its wire type (so newer writers'
fields don't break us). Untrusted-input rules: every length and list size is
checked against the remaining bytes before allocating, varints longer than
10 bytes are rejected, and nesting deeper than 32 levels (skipped structs
included) is an error, so malicious footers cannot overflow the stack or
allocate unbounded memory. Required fields missing → corrupt file.
Consistency checks after parsing: footer length within the file, column
chunk offsets and sizes within the file, one column chunk per leaf column in
every row group, row group `num_rows` ≥ 0. All such failures are `io`:
`"<path>" is not a valid Parquet file: <detail>`.

Alternative rejected: generating code from `parquet.thrift` — it needs the
Thrift compiler (a dependency needing approval) and generates every field,
when we need about 40.

### D7. Pages

A column reader walks a column chunk's pages from `dictionary_page_offset`
(if set) or `data_page_offset`, page header by page header, until it has
seen the chunk's `num_values`. For each page:

- `DICTIONARY_PAGE`, or a data page whose encoding is `PLAIN_DICTIONARY` or
  `RLE_DICTIONARY` → `io`: `"<path>": column "name" uses encoding
  RLE_DICTIONARY, which is not supported yet` (the name of the encoding or
  page found; the dictionary page reports `DICTIONARY_PAGE`). `DATA_PAGE_V2`
  and any other value encoding likewise; `INDEX_PAGE` is skipped.
- Codec `UNCOMPRESSED`: the page bytes are used in place in the file buffer.
  `SNAPPY`: decompressed into a buffer of `uncompressed_page_size`; any other
  codec → `io` with the codec's name (`BROTLI`, `ZSTD`, `GZIP`, ...).
- Definition levels (only for `OPTIONAL` columns; max level 1 at top level):
  4-byte length, then `RLE`/bit-packed hybrid, bit width 1. Values present =
  number of levels equal to 1. Repetition levels never occur for supported
  columns.
- `PLAIN` values: fixed width read with `std.mem.readInt(..., .little)` (page
  data has no alignment guarantee); booleans bit-packed LSB first;
  `BYTE_ARRAY` as 4-byte length + bytes, each checked against the page end
  and validated with `std.unicode.utf8ValidateSlice` (`io`, message names
  the column and `UTF-8`; DuckDB also rejects invalid UTF-8 on read, tested:
  "Invalid string encoding found in Parquet file").
- Page counts must agree: levels and values must fill exactly the page's
  `num_values`, and the pages of a chunk exactly its `num_values`; otherwise
  the file is corrupt (`io`).

### D8. Scan source and memory ownership

`exec/scan.zig` adds a pipeline source. Per row group it creates a column
reader per referenced column and pushes batches of
`min(batch_size, rows left in row group)` rows; batches never span row
groups (a short batch at a row group's end costs little and keeps readers
independent). For each batch and column it allocates a vector in the
source's per-batch arena and fills it: validity from the levels, values
copied into the vector's typed array (decimals widened to `i64`/`i128`).

String views point into page bytes, not copies: into the file buffer for
uncompressed pages, into the decompressed page buffer for Snappy pages. A
column reader owns its current decompressed page; a page finished during a
batch is moved to the reader's retired list, which is freed after the batch
has been pushed. So at most the pages a batch touches are alive per column,
plus the file bytes (statement arena). Batch arena and page buffers come
from the pipeline's allocator (the accounting allocator).

Complexity: O(file bytes) to decode; per value a typed copy, per string a
UTF-8 check and a view, no allocation per value.

### D9. Snappy decoder

Parquet uses Snappy's raw block format (no framing): a varint uncompressed
length, then elements: literal (length in tag or 1–4 following bytes) or copy
with 1-, 2- or 4-byte offset. Every element is bounds-checked against input
and output; an offset of 0 or beyond the bytes written so far is an error;
overlapping copies (offset < length) copy forward byte by byte, otherwise
`@memcpy`. The decoded length must equal both the varint and the page's
`uncompressed_page_size`. O(n), no allocation beyond the output buffer;
about 150 lines. Tested with fixtures written by pyarrow (Google's snappy) and
by hand-made blocks for each element kind, plus a fuzz test.

### D10. Error messages

All quote the path as written in SQL: `could not read "<path>": file not
found` (or the OS error name), `"<path>" is not a Parquet file` (magic `PAR1`
missing at start or end, or the file shorter than 12 bytes), `"<path>" is not
a valid Parquet file: <detail>`, and the D7 messages. The scenarios pin only
category and path, plus `Parquet`, `UTF-8` or the feature name where they
name it.

### D11. Fixtures: `scripts/fixtures.py` and `zig build fixtures`

A pyarrow script (PEP 723 header pinning `pyarrow==26.0.0`, run as
`uv run --script scripts/fixtures.py testdata`) writes every fixture the
specs list, plus the `sales/` files Z2c uses (now `PLAIN` + Snappy): defaults
`use_dictionary=False`, `compression="snappy"`, `data_page_version="1.0"`,
`store_decimal_as_integer=True` (so `DECIMAL(5,2)` is `INT32`,
`DECIMAL(18,4)` `INT64`; `DECIMAL(38,10)` is `FIXED_LEN_BYTE_ARRAY(16)`);
`not_parquet.parquet` and `corrupt.parquet` are written as raw bytes; the
invalid-UTF-8 column is built with `pa.Array.from_buffers` (pyarrow writes it
unchecked). All of this was tried with pyarrow 26.0.0 while proposing.
`zig build fixtures` runs the script; it is not part of `zig build check`
(needs `uv` and network on first run); the generated files are committed.
`testdata/README.md` lists each fixture with schema, rows, encoding and codec.

### D12. SLT labels

`parquet` stays the label for Z2a. Records that use `read_parquet` get the
new label `parquet_files` (Z2c) instead; `parquet` is added to
`SessionEngine.supported`, so the records that need nothing else run
(`onlyif parquet` lines are removed from records that carry only it). Z2b
needs no label of its own: no inherited record depends on its encodings; it
flips the unsupported-encoding scenarios instead. Reference scenarios that
need `ORDER BY` keep their `onlyif order_by` record next to the Z2a variant
without `ORDER BY`.

## Implementation notes

What implementing changed or revealed (recorded before archiving):

- **`StringView` moved to `types`** (`types/string_view.zig`, re-exported
  by `exec/vector.zig`), so `parquet` can build string views without
  importing `exec` (D1). `ColumnReader` lives in `parquet/file.zig` and
  fills a `parquet.Output` (validity bitmap + typed arrays mirroring
  `Vector.Data`); `exec/scan.zig` maps vectors onto it.
- **The CLI's stream struct** (`cli.Io`) gained `system: std.Io`, and
  `shell.run` takes it, so both pass it to `Database.init` (D3).
- **Unit tests embed fixtures**: `build.zig` adds the files listed in
  `unit_fixtures` as anonymous imports of the library module
  (`@embedFile("fixtures/people.parquet")`), so parquet unit tests need no
  file access or working directory; only tests reference them, so the
  binary does not contain them (D11).
- **Labels** (D12): records in `data-export/` that read files written by
  `COPY` were gated only by `parquet`; they now carry `onlyif copy` instead,
  since `parquet` alone would run them before `COPY` exists.
- **Spec correction**: the "Several row groups and pages" scenario expected
  `'value 2999 with a long tail'`, but 2999 is not a multiple of 3; the
  scenario now expects `'value 2999'`.
- **Error messages** as implemented (D10): `could not read "<path>": file
  not found`, `"<path>" is not a Parquet file`, `"<path>" is not a valid
  Parquet file: <detail>`, `"<path>": column "<c>" uses <feature>, which is
  not supported yet` (the dictionary fixture reports `a dictionary page
  (DICTIONARY_PAGE)`), `column "<c>" has Parquet type <type>, which is not
  supported yet` (binding), and `cannot read "<path>": only .parquet files
  can be queried` (binding).

## Risks / Trade-offs

- [Hostile files crash the reader] → bounds checks everywhere, no `.?` or
  `unreachable` on file data, fuzz tests for the Thrift reader, Snappy and
  the level decoder, plus a fuzz test that opens and scans mutated fixture
  bytes.
- [Whole-file reads use as much memory as the file] → acceptable while tables
  are in memory; Z2c and 4c replace it. Memory is counted, so Z8's limit will
  apply.
- [Writers we have not tried emit layouts pyarrow doesn't (e.g. pages without
  `num_values` agreement, legacy converted types only)] → the mapping honors
  converted types; differential tests against DuckDB on files from other
  writers can follow; vendoring `apache/parquet-testing` files stays an
  option (`ROADMAP.md`).
- [Fixtures change when pyarrow changes its output] → pyarrow is pinned; data
  equality matters, byte equality does not.

## Open Questions

None. Small choices made here without asking the owner (review them with the
proposal): the default alias is the file name without extension (DuckDB);
the extension is compared case-insensitively (DuckDB); invalid UTF-8 is an
`io` error (DuckDB); a quoted path with another extension is a `binding`
error.
