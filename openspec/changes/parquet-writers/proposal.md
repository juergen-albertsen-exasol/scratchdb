## Why

Step 7 of `ROADMAP.md` asks that scratchdb read the Parquet files real
writers produce, not just pyarrow's and the `parquet-testing` selection. A
probe on 2026-12-05 wrote files with DuckDB 2.0.1, Polars 2.2.0, arrow-rs
(through DataFusion 55.0.0) and Spark 4.3.0: every codec each offers, pages
v1 and v2, small row groups, no statistics, Spark's legacy format and its
default `INT96`. Every column the reader accepts matched DuckDB's reading,
row-group pruning included. The reader refused four things, all of them
written by at least one of these writers: Brotli pages, pages in the
deprecated Hadoop-framed `LZ4` codec, and DuckDB's Parquet `UUID` and
`INTERVAL` columns. The TPC-H part of step 7 is done (`zig build
conformance`, all 22 queries at SF1 since 2026-12-05).

## What Changes

- Brotli-compressed pages are read by scratchdb's own decoder (RFC 7932),
  in core (decided 2026-12-05, see `ROADMAP.md`). Files that failed with
  `io` now read; nothing that worked changes.
- Pages in the deprecated `LZ4` codec are read: Hadoop's framing (as Spark
  and arrow-rs write it) around LZ4 blocks, and, as Arrow C++ and arrow-rs
  do, a single raw LZ4 block where the framing does not fit (files of old
  Arrow C++ versions). LZO stays refused.
- Parquet `INTERVAL` columns (`FIXED_LEN_BYTE_ARRAY(12)`, months, days and
  milliseconds) become `INTERVAL` columns.
- A new SQL type `UUID` (decided 2026-12-05): 128-bit values written and
  read as `a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11`, compared and sorted in
  byte order, usable in `GROUP BY`, `DISTINCT`, joins, `min`/`max`; casts to
  and from `VARCHAR`; quoted literals next to a `UUID` adapt to it. Parquet
  `UUID` columns (`FIXED_LEN_BYTE_ARRAY(16)`) become `UUID` columns.
- Regression fixtures from each writer in `testdata/writers/`, written once
  by `scripts/writers.py` and checked in (it needs a JDK for Spark, so `zig
  build fixtures` does not run it); three more `parquet-testing` files for
  the `LZ4` codec and the `UUID` annotation; a selection of the Brotli
  project's test vectors for the decoder's unit tests.

SQL surface: the type name `UUID` in `CAST`, `::` and `typeof()`. No new
statements, functions or settings; otherwise the change makes more files
readable through the existing `FROM '<file>.parquet'` and `read_parquet`.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `parquet-reader`: "Parquet type mapping" (`UUID`, `INTERVAL`), "Parquet
  encodings and codecs" (Brotli, the `LZ4` codec), "Parquet files from
  other writers" (files from DuckDB, Polars, arrow-rs and Spark; more
  `parquet-testing` files).
- `sql-types`: "SQL type names" (`UUID`); new requirements "UUID type" and
  "UUID text".
- `query-execution`: "Literals and their types", "Literals adapt to their
  context", "Casts" and "Value text" name `UUID` among the types.

## Non-goals

- `gen_random_uuid()`/`uuid()` and other UUID functions: a volatile function
  needs `sameExpr` to change first (see "Engine notes"); they can come later.
- Casts between `UUID` and `BYTEA` (DuckDB allows them, PostgreSQL 18
  refuses them, both tested) and `UUID` as a Hive partition value type.
- Row-group pruning on `UUID` and `INTERVAL` columns: results stay correct
  without it; the Parquet format leaves the order of `INTERVAL` statistics
  undefined.
- Writing Parquet (step 9), LZO, the LZ4 frame format, and Brotli's
  non-standard large-window streams.
- How Flight SQL sends `UUID` (Arrow's `arrow.uuid` extension type over
  `FixedSizeBinary(16)`): step 16 decides.

## Impact

- `src/parquet/`: a Brotli decoder (`brotli.zig`) with the static
  dictionary, the `LZ4` codec in `codec.zig`, type mapping and decoding of
  `UUID` and `INTERVAL` columns.
- `src/types/`: `SqlType.uuid`, its text, casts and type name; `src/plan/`
  and `src/exec/`: the new type family in coercion, comparison, sort, hash,
  aggregation and value conversion, reusing the 128-bit vector layout of
  wide decimals.
- No new dependency. Binary size grows by the Brotli decoder and its
  dictionary, which is stored compressed (see `design.md`); the owner
  checks sizes in spot checks.
- Fixtures: `testdata/writers/` (about 160 KB), three files added to
  `testdata/parquet-testing/`, `testdata/brotli/` (Brotli test vectors, MIT,
  about 70 KB); `scripts/writers.py`.
