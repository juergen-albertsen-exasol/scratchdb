## Why

Z2a reads only `PLAIN` values in data page v1, uncompressed or Snappy. Most
Parquet files in the wild use more than that: pyarrow writes `RLE_DICTIONARY`
by default, DuckDB's V2 writer uses delta encodings and `BYTE_STREAM_SPLIT`,
Spark's v2 writer delta encodings, and Polars and many pipelines compress with
zstd. Today all of these fail with an `io` error. This is roadmap step Z2b:
read every current Parquet value encoding, data page v2, and zstd and gzip,
so that files from common writers can be queried.

## What Changes

- **Value encodings** (decided in `ROADMAP.md`): dictionary encoding
  (`PLAIN_DICTIONARY`, `RLE_DICTIONARY`, with a dictionary page per column
  chunk, including chunks that switch from dictionary to plain pages
  partway), `RLE` for booleans, `DELTA_BINARY_PACKED` (`INT32`, `INT64`),
  `DELTA_LENGTH_BYTE_ARRAY`, `DELTA_BYTE_ARRAY` (strings, fixed-length
  decimals), `BYTE_STREAM_SPLIT` (`INT32`, `INT64`, `DOUBLE`,
  `FIXED_LEN_BYTE_ARRAY` decimals), each for every column type that Z2a
  reads and that the encoding allows.
- **Data page v2**: levels stored outside the compressed section,
  `is_compressed`, empty pages, pages whose compressed section is empty.
- **Codecs**: zstd and gzip through Zig's standard library
  (`std.compress.zstd`, `std.compress.flate`), including several zstd frames
  or gzip members in one page. Brotli, LZ4, LZ4_RAW and LZO stay unsupported
  and keep failing with `io` and the codec's name.
- What stays unsupported fails as before (`io`, naming the file and the
  feature): the deprecated `BIT_PACKED` level encoding, `ALP` and encodings
  newer than this reader, and the codecs above.
- **External conformance material** (decided in `ROADMAP.md`): about 35
  files of `apache/parquet-testing` (Apache-2.0, ~570 KB, plus the top-level
  files of `bad_data/`, ~180 KB) are checked into `testdata/parquet-testing/`
  with origin and commit in `testdata/README.md`. Unit tests compare
  every readable column with the files' `*_expect.csv` or with values checked
  in DuckDB, and every file either reads or fails with an error, never
  crashes. Columns of types Z4 adds (`FLOAT`, `INT96`, unsigned, binary) are
  covered when Z4 makes them readable.
- Page CRC32 checksums are ignored (decided in `ROADMAP.md`), as in DuckDB,
  Arrow C++, Spark and arrow-rs by default.
- New pyarrow fixtures: one table written with every encoding, once with page
  v1 and Snappy and once with page v2 and zstd; small files for gzip and zstd;
  a dictionary chunk that falls back to plain pages; and a file with an
  encoding the reader does not know (`ALP`).

SQL surface: none added. Quoted Parquet paths in `FROM` (Z2a) read more
files; the observable change is that files which failed with an `io` error
now return their rows. No statements, functions, settings or system tables;
an opt-in checksum setting can come with Z5.

## Capabilities

### New Capabilities
None.

### Modified Capabilities
- `parquet-reader`: "Parquet encodings and codecs" now requires the
  encodings, page v2 and codecs above, and names what stays unsupported; its
  fixture list grows. A new requirement "Parquet files from other writers"
  covers the `parquet-testing` files.

## Non-goals

- Brotli, LZ4 (Hadoop framing), LZ4_RAW, LZO codecs; `ALP` encoding;
  encrypted files.
- Column types Z2a does not read (`FLOAT`, dates, timestamps incl. `INT96`,
  small and unsigned integers, binary, lists, structs, maps): Z4 or later.
  `parquet-testing` records that need them wait under `onlyif types`.
- Verifying page checksums (an opt-in setting may come with Z5).
- Globs, `read_parquet`, range reads, projection from disk, statistics,
  pruning, page indexes, bloom filters (Z2c and later).
- Writing any of these encodings or codecs (Z7, step 6).
- Speed beyond the right shape (typed loops, no per-value allocation); the
  step 5 benchmark measures it.

## Impact

- Code: `src/parquet/` gains decoders for dictionary, delta and
  byte-stream-split values, a page-v2 path, and a codec layer over
  `std.compress`; `ColumnReader` keeps a column chunk's dictionary.
  No change outside `src/parquet/` other than tests; no change to
  `plan`, `exec` or the library API.
- Tests: SLT records in `tests/slt/parquet-reader/`, unit tests per decoder
  and over the `parquet-testing` files, fuzz tests for every new decoder and
  for the codec layer (the std decompressors are fed hostile input too).
- Fixtures: `scripts/fixtures.py` writes the new pyarrow fixtures; the
  `parquet-testing` files are copied from a pinned commit and committed.
- Dependencies: none. zstd and gzip come from Zig's standard library (already
  decided in `ROADMAP.md`); `parquet-testing` is test data only (confirmed by
  the owner as a test-only suite).
- Docs: `testdata/README.md` (new fixtures, `parquet-testing` origin and
  licence), `AGENTS.md` (engine notes and pitfalls found), `README.md` (what
  the reader reads), `ROADMAP.md` (Z2b status; remove captured decisions when
  archiving).
