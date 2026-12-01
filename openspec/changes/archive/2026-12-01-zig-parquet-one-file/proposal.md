## Why

After Z1 the Zig engine only computes over literals and `VALUES`; it cannot
read data. Reading Parquet files is the first data source the reference
defines (`openspec/reference/parquet-reader`), every later step (relational
operators, tables, export) needs real columns to work on, and the Parquet
reader is one of the database parts we write ourselves. This is roadmap step
Z2a: one file, the simplest encoding, and the codec real writers use by
default.

## What Changes

- A quoted path ending in `.parquet` (case-insensitive) in `FROM` reads that
  file as a table: `SELECT ... FROM 'testdata/people.parquet' [AS] alias[(c1, ...)]`.
  Without an alias the table is named after the file name without its
  extension (`people`), as in DuckDB. Relative paths are resolved against the
  process's working directory.
- Column names and types come from the file's schema. Parquet types that map
  to SQL types the engine has are read: `BOOLEAN` → `BOOLEAN`, `INT32` →
  `INTEGER`, `INT64` → `BIGINT`, `DOUBLE` → `DOUBLE`, `BYTE_ARRAY` annotated
  as string → `VARCHAR`, `DECIMAL(p,s)` (on `INT32`, `INT64`,
  `FIXED_LEN_BYTE_ARRAY`) → `DECIMAL(p,s)`. NULLs come from definition levels.
- Columns of other types (dates, timestamps, `FLOAT`, 8/16-bit and unsigned
  integers, binary, nested) do not make the file unreadable: a query fails
  with category `binding` only when it uses such a column, including through
  `*` (decided by the owner). Z4 adds the SQL types that make most of them
  readable.
- Pages: data page v1, `PLAIN` encoding, uncompressed or Snappy-compressed
  (our own decoder, decided in `ROADMAP.md`); any number of row groups and
  pages.
- Errors with category `io`: missing or unreadable file, a file that is not
  Parquet or is corrupt, invalid UTF-8 in a string column, and an encoding,
  codec or page type this step does not read (dictionary, delta, data page
  v2, zstd, gzip, ...), each naming the file and the feature (decided by the
  owner). A quoted path with another extension fails with category
  `binding`.
- Parquet fixtures are regenerated, and new ones made, by a pyarrow script
  (`scripts/fixtures.py`, run with `uv`; decided in `ROADMAP.md`) behind a new
  `zig build fixtures` step. The existing fixtures were dictionary-encoded
  by an earlier generator; they are rewritten with `PLAIN` and Snappy.
- The `.slt` label `parquet` now means Z2a; records that use `read_parquet`
  move to a new label `parquet_files` (Z2c). Records needing only Z2a run.
- **BREAKING** (library API): `Database.init` takes a `std.Io` for file access.

SQL surface: quoted Parquet paths as table references in `FROM`. No
statements, functions, settings or system tables are added; `read_parquet`
comes with Z2c, `DESCRIBE` with Z5.

## Capabilities

### New Capabilities
- `parquet-reader`: querying one Parquet file by path, from
  `openspec/reference/parquet-reader` ("Query a Parquet file by path",
  "Parquet read failures", without the `read_parquet` scenarios), plus
  "Parquet type mapping" and "Parquet encodings and codecs" for what Z2a
  reads and how it reports what it does not.

### Modified Capabilities
- `query-execution`: "Execute SQL queries without tables" allows a Parquet
  path as the one table reference in `FROM`, besides a derived table.

## Non-goals

- `read_parquet`, globs, several files, projection and row-group pruning
  (Z2c).
- Dictionary, RLE and delta encodings, `BYTE_STREAM_SPLIT`, data page v2,
  zstd, gzip and other codecs (Z2b).
- Dates, timestamps, `FLOAT`, small and unsigned integers, binary, lists
  (Z4); structs and maps (no step planned).
- `DESCRIBE`, nullability visible through SQL (Z5); `ORDER BY`, aggregates
  (Z3).
- Reading only parts of a file: Z2a reads the whole file into memory; range
  reads come with Z2c and the cache with 4c.
- S3 and other non-local paths (step 8).

## Impact

- Code: new `src/parquet/` (Thrift compact protocol, file metadata, Snappy,
  page decoding; imports `types`); the binder resolves Parquet paths; the
  pipeline gains a Parquet scan source; `Database` holds an `std.Io`.
  Imports become `types` ← `sql` ← `parquet` ← `plan` ← `exec` ← `session`.
- Tests: SLT records in `tests/slt/parquet-reader/`, unit and fuzz tests for
  the Thrift decoder, Snappy and page decoding.
- Tooling: `scripts/fixtures.py` and `zig build fixtures` (needs `uv`, already
  a prerequisite of `zig build compat`; pyarrow pinned in the script).
- Dependencies: none added to the binary. pyarrow is a test-only tool,
  approved by the owner (`ROADMAP.md`).
- Docs: `AGENTS.md` (layout, build steps, labels, prerequisites),
  `testdata/README.md`, `ROADMAP.md` (Z2a status, Z4 reads the new Parquet
  types), `README.md` (querying Parquet files).
