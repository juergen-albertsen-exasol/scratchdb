## 1. Fixtures

- [ ] 1.1 `scripts/writers.py` (D6, from the probe's script with exact versions) and `testdata/writers/`: run it once (JDK on `PATH`), check the fifteen files in, document them and how to rewrite them in `testdata/README.md`.
- [ ] 1.2 `scripts/fixtures.py`: `uuid.parquet`, `interval.parquet`, `interval_range.parquet`, `brotli_long.parquet`, `people_lzo.parquet`, `brotli_damaged.parquet`, `lz4_damaged.parquet` (D6); `zig build fixtures`; rows checked with DuckDB; described in `testdata/README.md`.
- [ ] 1.3 Copy `hadoop_lz4_compressed_larger`, `non_hadoop_lz4_compressed`, `int32_with_uuid_logical_type` and `int96_from_spark` from `parquet-testing` at the pinned commit; update the file table in `testdata/README.md`.
- [ ] 1.4 `testdata/brotli/`: the test vectors of D6 and google/brotli's `LICENSE`, origin and commit in `testdata/README.md`; `src/parquet/brotli_dictionary.bin.br` with its origin in the decoder's doc comment.

## 2. Tests from the spec scenarios

- [ ] 2.1 `tests/slt/parquet-reader/parquet_type_mapping_uuid_interval.slt` (parquet-reader "Parquet type mapping"): scenarios "UUID columns", "UUID columns in conditions", "UUID annotation on the wrong physical type", "Interval columns", "Interval parts beyond the range", "UUID and interval columns from DuckDB".
- [ ] 2.2 `tests/slt/parquet-reader/parquet_codecs_brotli_lz4.slt` (parquet-reader "Parquet encodings and codecs"): scenarios "Unsupported codec" (replacing the Brotli record in the existing codec file), "Brotli pages", "The deprecated LZ4 codec" (replacing the old Hadoop record), "Damaged compressed pages".
- [ ] 2.3 `tests/slt/parquet-reader/parquet_writers.slt` (parquet-reader "Parquet files from other writers"): scenarios "The same values from every writer" (one record per file), "Rows from a writer's file", "Spark's timestamps", "Pruning with Polars's statistics", "INT96 timestamps beyond the range from Spark".
- [ ] 2.4 `tests/slt/sql-types/uuid_type.slt` and `uuid_text.slt` (sql-types "UUID type", "UUID text"): all their scenarios; `tests/slt/sql-types/sql_type_names.slt` (or the existing file for "SQL type names"): scenario "UUID type name".
- [ ] 2.5 `tests/slt/query-execution/`: scenarios "Literals adapt to UUIDs", "UUID casts in both directions" and "UUIDs as text" in the files of their requirements.
- [ ] 2.6 Run `zig build slt` and confirm that the new records fail for the expected reasons before implementing.

## 3. Codecs

- [ ] 3.1 Check D2's assumption: decode `brotli_dictionary.bin.br` with the `brotli` CLI under a tool that forbids dictionary references, or with the decoder of 3.2 as soon as it runs; if it needs the dictionary, switch to the zstd copy and record it in `design.md`. Also check how the reference decoder treats bytes after the last meta-block (D1) and Arrow C++'s `Lz4HadoopCodec` (D3); record both.
- [ ] 3.2 `src/parquet/brotli.zig`: bit reader, stream header, meta-block headers, uncompressed and metadata meta-blocks, prefix codes (simple, complex, two-level tables) with unit tests.
- [ ] 3.3 Block types and counts, context modes and maps, insert-and-copy commands, distances; the test vectors without dictionary words pass.
- [ ] 3.4 Static dictionary and transforms (comptime tables from RFC 7932); `parquet.BrotliDictionary` owned by the `Database`, unpacked on first use (D2), passed through the scan's environment; the dictionary's SHA-256 test; all test vectors pass; every error path of D7 has a unit test.
- [ ] 3.5 The `LZ4` codec in `codec.zig` (D3): Hadoop framing, raw fallback, unit tests for several blocks, the fallback and both failing.
- [ ] 3.6 Fuzz tests: the Brotli decoder (seeds: the test vectors) and the codec fuzz test extended to Brotli and `LZ4`; a short `--fuzz=5K` look.

## 4. UUID and INTERVAL

- [ ] 4.1 `src/types/uuid.zig` (D4): `parse`, `write`, `fromBytes`, `toBytes`, with unit tests for every spelling of "UUID text" and the byte order of `00..`, `7f..`, `80..`, `ff..`.
- [ ] 4.2 `SqlType.uuid`, `Family.uuid`, physical `.i128`, type name and registry entry; value text and casts in `types/value.zig`/`cast.zig`.
- [ ] 4.3 Binder: literal adaptation, `unify`/`compare`, refusals (arithmetic, numeric aggregates, string functions), `||` with text, casts only to and from `VARCHAR`.
- [ ] 4.4 Parquet: `Column.Supported.uuid` and `.interval` (D5) in `metadata.zig` and the column readers, the interval range check, statistics never used for either.

## 5. Docs

- [ ] 5.1 AGENTS.md: repository layout (`src/parquet/` line: Brotli, `LZ4`; `src/types/` line: UUID; `scripts/writers.py`), engine notes (the `UUID` encoding, the Brotli dictionary and where it lives, the `LZ4` fallback) and pitfalls found while implementing; "Building and testing" for `scripts/writers.py` and its JDK.
- [ ] 5.2 ARCHITECTURE.md: the Parquet reader's codecs and the new type; README if it lists codecs or types; ROADMAP.md step 7 status and its "Decided" row once captured here.

## 6. Verification

- [ ] 6.1 `zig build check` passes.
- [ ] 6.2 `openspec validate parquet-writers --strict` passes.
