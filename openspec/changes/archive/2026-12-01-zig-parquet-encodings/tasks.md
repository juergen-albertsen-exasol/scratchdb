## 1. Fixtures

- [x] 1.1 Extend `scripts/fixtures.py` (design D8): `people_gzip`, `people_zstd`, `encodings`, `encodings_v2`, `dictionary_fallback` (with its `n` column), `unknown_encoding` (page header field rewritten to `ALP`); raise the `decimal` context precision; run `zig build fixtures` and check encodings, codecs and page versions with DuckDB (`parquet_metadata`) and the pinned values of the spec scenarios with DuckDB (all but `x_bss`)
- [x] 1.2 Copy the `apache/parquet-testing` files listed in the spec (commit `0e00127a431f83388d38eebb22cf644d06e86a15`) into `testdata/parquet-testing/` and `testdata/parquet-testing/bad_data/`, including the four `*_expect.csv` files
- [x] 1.3 `testdata/README.md`: the new pyarrow fixtures (schema, rows, encodings, codecs), and a `parquet-testing` section with origin, commit, licence (Apache-2.0), how the files were copied, and what each file covers

## 2. SQL logic tests (first, failing)

- [x] 2.1 `tests/slt/parquet-reader/encodings_and_codecs.slt`: every scenario of the modified "Parquet encodings and codecs" (the dictionary scenario now expects rows; new records for every encoding, the fallback chunk, agreement with `PLAIN`, the same queries over `encodings_v2.parquet`, gzip and zstd, `unknown_encoding` used and unused, Brotli unchanged)
- [x] 2.2 `tests/slt/parquet-reader/other_writers.slt`: every scenario of "Parquet files from other writers" except "Damaged files never end the process" (unit test 6.3); the full 68 rows of `rle_boolean_encoding` and 39 rows of `dict-page-offset-zero` listed in file order

## 3. Codecs

- [x] 3.1 `codec.zig`: `decompress(codec, src, dst)` over Snappy, `std.compress.flate` (gzip, member loop) and `std.compress.zstd` (frame loop, window and buffer handling of design D2); fuzz it with random and mutated gzip/zstd input first — if std panics, asserts or loops on any input, stop and record the finding under this task for the owner
- [x] 3.2 Unit tests: exact-length output, truncated and trailing input, several gzip members, several zstd frames, a zstd stream that decodes to zero bytes; the page of `concatenated_gzip_members` decompresses to the values 1..513
- [x] 3.3 `ColumnReader` uses `codec.decompress` for every compressed page; gzip and zstd no longer fail as unsupported codecs

## 4. Page framing and metadata

- [x] 4.1 `metadata.zig`: decode `DictionaryPageHeader` and `DataPageHeaderV2`; add `ALP` (10) to the encoding names, print unknown ids as `encoding <n>`; unit tests on page headers from the fixtures
- [x] 4.2 Data page v2 framing (design D3): uncompressed levels, `is_compressed`, empty value sections, values' uncompressed size, `num_nulls` and `repetition_levels_byte_length` checks; v1 ignores repetition-level encoding and the definition-level encoding of `REQUIRED` columns, rejects `BIT_PACKED` definition levels; unit tests with `datapage_v2.snappy`, `empty_data_pages_v1/v2`, `page_v2_empty_compressed`, hand-made pages for each error
- [x] 4.3 Restructure `ColumnReader` around a per-page `ValueDecoder` (design D6) with `PLAIN` as the only variant; existing unit tests and `zig build slt` still pass

## 5. Value decoders

- [x] 5.1 `dictionary.zig` and dictionary pages (design D4): decode once per chunk (UTF-8 and decimal checks per entry), indices with bit width ≤ 32 and bounds checks, chunks that switch encodings, dictionary-page placement checks; unit tests over `people_dictionary`, the `_dict` columns, `dictionary_fallback` (including a check that it contains `PLAIN` data pages after the dictionary), `alltypes_dictionary`, `alltypes_plain`, `dict-page-offset-zero`; fuzz test of index decoding
- [x] 5.2 `RLE` booleans (design D5) with `levels.zig`; unit tests over `b_rle` and `rle_boolean_encoding` (all 68 values)
- [x] 5.3 `delta.zig`: `DELTA_BINARY_PACKED` (bit widths 0–64, wrapping arithmetic, unused trailing miniblocks); unit tests with hand-made blocks (width 0, width 64, wrap from −2³¹ to 2³¹−1, last miniblock partly filled), `delta_binary_packed` against its CSV; fuzz test
- [x] 5.4 `DELTA_LENGTH_BYTE_ARRAY` and `DELTA_BYTE_ARRAY` (strings and `FIXED_LEN_BYTE_ARRAY` decimals; rebuilt buffers retired after the batch); unit tests over `s_dlba`, `s_dba`, `x_dba`, `delta_length_byte_array`, `delta_byte_array` and `delta_encoding_*` against their CSVs, invalid prefix lengths; fuzz tests
- [x] 5.5 `BYTE_STREAM_SPLIT` for `INT32`, `INT64`, `DOUBLE`, `FIXED_LEN_BYTE_ARRAY` decimals; unit tests over the `_bss` columns, `byte_stream_split.zstd` (`f64`), `byte_stream_split_extended` pairs; size-mismatch errors; fuzz test
- [x] 5.6 Encodings on physical types they do not apply to fail with `io` (design D5); unit tests with hand-made pages

## 6. Conformance and robustness

- [x] 6.1 Add the `parquet-testing` files and CSVs used by unit tests to `unit_fixtures` in `build.zig`; a test-only CSV reader (quoted fields, empty field = NULL)
- [x] 6.2 Unit test: every column of a supported type in every `parquet-testing` file with an `*_expect.csv` equals the CSV
- [x] 6.3 Unit test ("Damaged files never end the process"): every `bad_data/` file and every other `parquet-testing` file is opened and each supported column read in steps of 1 and 2,048; each succeeds or fails with `error.Sql`, without leaks
- [x] 6.4 Extend the mutated-file fuzz test with `encodings.parquet` and `encodings_v2.parquet`

## 7. Docs

- [x] 7.1 `AGENTS.md` "Engine notes": what the reader now reads and the pitfalls found (std decompressor buffer requirements, v2 levels outside compression, old writers' `BIT_PACKED` level encodings, empty v2 sections)
- [x] 7.2 `README.md`: encodings, page versions and codecs the Parquet reader reads
- [x] 7.3 `ROADMAP.md` (Z2b `in progress` was set with the proposal): when archiving, mark it done and remove the captured Z2b decisions from the "Decided" table
- [x] 7.4 Record in `design.md` anything implementation changed (spec corrections, std API details)

## 8. Verification

- [x] 8.1 `zig build unit --fuzz=200K` runs without findings
  - Stopped by the owner after about 30 minutes without a finding; fuzzing moves to CI on GitHub (owner, 2026-12-01). Before that: `codec.decompress` survived 3 million mutated gzip/zstd inputs (design.md, implementation notes), and every fuzz test passes its seed corpus in `zig build check`.
- [x] 8.2 `zig build check` passes
- [x] 8.3 `openspec validate zig-parquet-encodings --strict` passes
