## Context

Z2a (`2026-12-01-zig-parquet-one-file`) built `src/parquet/`: a Thrift
compact reader, footer metadata and schema mapping, a Snappy decoder, an
`RLE`/bit-packed hybrid decoder (`levels.zig`) and `ColumnReader`
(`file.zig`), which walks one column chunk's pages and decodes `PLAIN` values
of data page v1 into a caller's `Output` (validity bitmap + typed arrays).
Every other page type, encoding and codec fails with `io` ("uses <feature>,
which is not supported yet"). The scan (`exec/scan.zig`) creates one
`ColumnReader` per referenced column and row group, reads batches of at most
2,048 rows, and calls `releaseRetired` after each push; string views point
into the file buffer or into a reader-owned decompressed page.

Decisions already made for this step (`ROADMAP.md`, "Decided"):
- every current (non-deprecated) value encoding: dictionary, `RLE`
  (booleans), `DELTA_BINARY_PACKED`, `DELTA_LENGTH_BYTE_ARRAY`,
  `DELTA_BYTE_ARRAY`, `BYTE_STREAM_SPLIT`; data page v2;
- zstd through `std.compress.zstd`, gzip through `std.compress.flate`;
- page CRC32 checksums ignored (as DuckDB 2.0.1, tested; Arrow C++, Spark,
  arrow-rs by default, from documentation);
- a curated set of `apache/parquet-testing` files checked into
  `testdata/parquet-testing/`, compared with their `*_expect.csv`.

Facts checked while proposing: pyarrow 26.0.0 writes every encoding above
through `column_encoding` (including `BYTE_STREAM_SPLIT` and
`DELTA_BYTE_ARRAY` for `FIXED_LEN_BYTE_ARRAY` decimals) with page v1 or v2
and zstd or gzip; DuckDB 2.0.1 reads all of these files except
`BYTE_STREAM_SPLIT` on `FIXED_LEN_BYTE_ARRAY` ("only supported for FLOAT,
DOUBLE, INT32 or INT64 data"), which the Parquet format allows since 2.11;
DuckDB reads the `parquet-testing` files listed in the spec with the values
the scenarios pin; `concatenated_gzip_members` is `UINT_64` and
`datapage_v2_empty_datapage.snappy` is `FLOAT`, so both are SQL-readable only
after Z4.

## Goals / Non-Goals

**Goals:**
- Read the files pyarrow, DuckDB (V1 and V2 writer), Spark/parquet-mr,
  Impala and arrow-rs write with any current encoding, page v1 or v2, and
  uncompressed, Snappy, gzip or zstd pages, for the column types Z2a maps.
- Keep the reader's shape: decoders that fill caller buffers, no allocation
  per value, hostile input never panics; every new decoder fuzz-tested.
- Decode dictionaries once per column chunk, so dictionary-encoded strings
  are validated and decimals checked once per distinct value.

**Non-Goals:**
- Everything under the proposal's non-goals (other codecs, `ALP`, new column
  types, checksums, pruning, writing).
- SIMD-tuned unpacking; the step 5 benchmark decides whether it is needed.

## Decisions

### D1. Module layout inside `src/parquet/`

| File | Contents |
|---|---|
| `codec.zig` (new) | `decompress(codec, src, dst)`: Snappy (existing `snappy.zig`), gzip, zstd; exact output length |
| `levels.zig` | gains a bulk `readBatch` used for dictionary indices and `RLE` booleans; bit widths 0–32 as before |
| `delta.zig` (new) | `DELTA_BINARY_PACKED` decoder (bit widths 0–64), and on top of it `DELTA_LENGTH_BYTE_ARRAY` and `DELTA_BYTE_ARRAY` |
| `dictionary.zig` (new) | a decoded dictionary: typed values of one column chunk, filled from a dictionary page with the `PLAIN` decoder |
| `metadata.zig` | `DictionaryPageHeader`, `DataPageHeaderV2`; encoding names gain `ALP` (10); unknown ids print as `encoding <n>` |
| `file.zig` | `ColumnReader`: page v1/v2 framing, codec call, per-page value decoder (D6); `PLAIN` and `BYTE_STREAM_SPLIT` stay here (both are a few lines over the page bytes) |

No change outside `src/parquet/`: `Output`, `ColumnReader.init/read/
releaseRetired/deinit` keep their signatures, so `exec/scan.zig` is
untouched. Alternative rejected: one file per encoding for `PLAIN` and
`BYTE_STREAM_SPLIT` as well — they share the fixed-width read loop.

### D2. Codecs through `std.compress`, behind one function

`codec.decompress(codec, src, dst) !void` fills `dst` (allocated by the
reader with the page's uncompressed size) exactly; fewer or more bytes is a
corrupt page.

- **gzip**: `std.compress.flate.Decompress` with the `.gzip` container over
  `std.Io.Reader.fixed(src)`, writing into `std.Io.Writer.fixed(dst)`, in
  a loop while input remains, because a page may hold several gzip members
  (`concatenated_gzip_members`; Arrow C++ and DuckDB read it). The trailer's
  CRC32 and length are checked by std.
- **zstd**: `std.compress.zstd.Decompress` likewise, in a loop over frames
  (skippable frames included, as std handles them). std's direct mode needs
  the output writer to hold the frame's window plus one block
  (`zstd.block_size_max`, 128 KiB); the window option is set from the
  page's uncompressed size (a frame cannot need a larger window than its
  content), and the reader's page buffer gets the extra headroom when the
  frame header asks for more than the page size, capped at std's default
  window (8 MiB); larger windows fail as corrupt. The exact buffer handling
  is settled by task 3.1 against std's API.
- **Snappy**: the existing decoder.
- Others: `io` error with the codec name, as in Z2a.

std's decoders are general-purpose code, not written against hostile Parquet
pages: before building on them, task 3.1 fuzzes `codec.decompress` with
random and mutated input (std uses `assert` in a few places on buffer
sizes). If std can be made to panic by input, work stops and the finding goes
to the owner (options then: guard the call, patch upstream, own decoder).

Alternatives rejected: C zlib/zstd (dependencies needing approval, size);
own decoders (std's exist and are maintained; decided in `ROADMAP.md`).

### D3. Data page v1 and v2 framing

A page yields: number of values (NULLs included), the definition levels
(decoder over their bytes, or none for `REQUIRED` columns), the value
encoding, and the value bytes.

- **v1** (`DATA_PAGE`): the whole body is compressed. After decompression:
  for an `OPTIONAL` column a 4-byte length and `RLE`-hybrid definition
  levels, then the values. Repetition levels never occur (max level 0), so
  `repetition_level_encoding` is ignored — Impala and parquet-mr files say
  `BIT_PACKED` there (seen in `nation.dict-malformed`), which must not fail.
  `definition_level_encoding` must be `RLE` for an `OPTIONAL` column;
  `BIT_PACKED` is the deprecated encoding → `io` (unsupported), and it is
  ignored for `REQUIRED` columns.
- **v2** (`DATA_PAGE_V2`): repetition levels, then definition levels, both
  uncompressed and without length prefix (their byte lengths are in the
  header), then the values section, compressed only if `is_compressed`
  (default true) and the codec is not `UNCOMPRESSED`. The values section's
  uncompressed size is `uncompressed_page_size` minus both level lengths. An
  empty compressed section is not decompressed (it is not a valid Snappy
  stream: `datapage_v2_empty_datapage`); a zstd stream that decodes to zero
  bytes is fine (`page_v2_empty_compressed`). `repetition_levels_byte_length`
  must be 0; `num_nulls` must equal the levels below the maximum, checked
  once the page's levels are consumed; `num_rows` equals `num_values` for
  flat columns.
- Pages with `num_values` 0 are skipped (v1 and v2; `empty_data_pages_v*`).
- Uncompressed values are used in place in the file buffer, as in Z2a; a
  decompressed page is owned by the reader and retired after the batch.

### D4. Dictionary pages and indices

A `DICTIONARY_PAGE` may appear only as the chunk's first page; a second one,
or one after a data page, is a corrupt file. Its encoding must be `PLAIN` or
`PLAIN_DICTIONARY`, its `num_values` ≥ 0. The reader decompresses it and
decodes all values once with the `PLAIN` decoder into a `Dictionary`
(typed slice in the column's output layout: `u8` for booleans, `i32`,
`i64`, `i128`, `f64`, `StringView`); strings are validated as UTF-8 and decimals checked against
their precision there, once per entry. The dictionary and its page buffer
live until the reader's `deinit` (a chunk is one row group, and batches do
not span row groups), so string views into it stay valid for every batch.

Data pages with `PLAIN_DICTIONARY` or `RLE_DICTIONARY` start with a 1-byte
bit width (≤ 32), then `RLE`-hybrid indices. Each index must be below the
dictionary's length (else corrupt); the value is copied from the dictionary.
A dictionary-encoded data page without a dictionary page is corrupt. A chunk
may switch to `PLAIN` (or another encoding) after some dictionary pages:
each page chooses its own decoder (D6), the dictionary stays available
(`dictionary_fallback.parquet`). `dictionary_page_offset` of 0 means "no
dictionary offset given" (`dict-page-offset-zero`, written by old
parquet-mr); the page header's type decides, as in Z2a's `chunkStart`.
Dictionaries of every physical type are read, `BOOLEAN` included: the
format does not forbid them and the decoder is the same (Impala's files list
`PLAIN_DICTIONARY` for every column, but their boolean pages are `PLAIN`,
checked while proposing).

Complexity: O(dictionary size) once per chunk, then one bounds check and a
copy per value; strings are 16-byte view copies.

### D5. Value encodings

- **`RLE` (booleans)**: a 4-byte length, then the `RLE`-hybrid run with bit
  width 1, in v1 and v2 pages alike; decoded with `levels.zig`.
- **`DELTA_BINARY_PACKED`** (`INT32`, `INT64`): header of block size
  (multiple of 128), miniblocks per block (block size / miniblocks a
  multiple of 32), total value count, zigzag first value; each block holds a
  zigzag minimum delta, one bit-width byte per miniblock, then the
  miniblocks bit-packed LSB first. Arithmetic is wrapping in `u64` and the
  result truncated to the column's width, which is what the format means by
  "overflow wraps" for both `INT32` and `INT64` (`i` columns of
  `encodings.parquet` jump from −2³¹ to 2³¹−1). Bit widths up to 64 (the
  `bitwidth64` column of `delta_binary_packed`); a miniblock after the last
  value may carry any width and is not read. Checks: the header's counts fit
  the page (total ≤ the page's `num_values`), widths ≤ 64, packed bytes
  within the page. The decoder is streaming: it unpacks one miniblock (≤ 64
  values per miniblock in practice, at most block size) into a small buffer
  and hands out values, so no allocation proportional to the page.
- **`DELTA_LENGTH_BYTE_ARRAY`** (`BYTE_ARRAY`): a `DELTA_BINARY_PACKED`
  run of lengths, then all bytes back to back. The lengths are decoded first
  (into a per-page `u32` array from the reader's allocator, freed with the
  page), each checked to be ≥ 0 and their sum ≤ the remaining bytes; strings
  become views into the page bytes, validated as UTF-8.
- **`DELTA_BYTE_ARRAY`** (`BYTE_ARRAY`, `FIXED_LEN_BYTE_ARRAY`): a
  `DELTA_BINARY_PACKED` run of prefix lengths, then the suffixes as
  `DELTA_LENGTH_BYTE_ARRAY`. Value k = first `prefix[k]` bytes of value k−1,
  then suffix k; `prefix[k]` ≤ length of value k−1 (else corrupt). Values
  are rebuilt into a buffer owned by the reader per page and retired like a
  decompressed page, since views must outlive the batch; a value's length is
  at most the page's bytes, and buffer growth goes through the accounting
  allocator (a page that expands beyond memory fails with `resources`). For
  `FIXED_LEN_BYTE_ARRAY` every value must have `type_length` bytes, then
  goes through the big-endian decimal path of Z2a.
- **`BYTE_STREAM_SPLIT`** (`INT32`, `INT64`, `DOUBLE`,
  `FIXED_LEN_BYTE_ARRAY`): for width K and N encoded values the bytes are
  K streams of N bytes; byte j of value i is at `j * N + i`. N = value
  bytes / K, which must divide exactly and equal the page's non-null count.
  Decoding gathers K bytes per value into a little-endian integer (or the
  big-endian decimal for `FIXED_LEN_BYTE_ARRAY`). Supported for
  `FIXED_LEN_BYTE_ARRAY` although DuckDB 2.0.1 rejects it, because the
  format allows it and pyarrow writes it (small choice; see Open Questions).

An encoding used for a physical type it does not apply to (for example
`DELTA_BINARY_PACKED` on `DOUBLE`, `BYTE_STREAM_SPLIT` on `BYTE_ARRAY`,
`RLE` on `INT32`) fails with `io`: `uses encoding <E> for <physical type>,
which is not supported`.

### D6. `ColumnReader`: one value decoder per page

The reader keeps its Z2a fields and adds an optional `Dictionary`, and per
page a tagged union `ValueDecoder`:
`plain`, `dictionary` (index decoder), `rle_boolean`, `delta_binary`,
`delta_length` (lengths + byte cursor), `delta_byte_array` (rebuilt
buffer), `byte_stream_split` (N, cursor). `read` keeps walking
definition levels per slot as today and, for present slots, asks the page's
decoder for the next value; the decode loop is `inline`-switched over
`Kind × decoder tag`, so each combination is a typed loop without per-value
dispatch through a function pointer. The current per-slot level walk stays
(a run-based fast path can come with the benchmark).

Memory ownership, all from the pipeline's allocator (the accounting
allocator): decompressed page buffers, rebuilt `DELTA_BYTE_ARRAY` buffers
and per-page length arrays are retired after the batch that used them
(`releaseRetired`), or freed at page end when no view can point into them
(length arrays); the dictionary and its page live until `deinit`.

### D7. Leniency towards old writers

Readers in practice accept some files that bend the format; Z2b follows
Arrow C++ and DuckDB where the `parquet-testing` files show it:
- `BIT_PACKED` as repetition-level encoding of flat columns, and as
  definition-level encoding of `REQUIRED` columns, is ignored (D3);
- `dictionary_page_offset` 0 means absent (D4);
- `nation.dict-malformed` (PARQUET-816, old Impala-era writer) reads; its
  integer columns' pages are well formed (checked while proposing: 106-byte
  pages, 25 `PLAIN` values), the string columns are unannotated
  `BYTE_ARRAY` and wait for Z4.

Everything else stays strict: counts, lengths and offsets that disagree are
corrupt files (`io`).

### D8. Fixtures

`scripts/fixtures.py` (pyarrow 26.0.0) writes the spec's new fixtures:
`people_gzip`, `people_zstd`, `encodings` and `encodings_v2` (one table,
written with `use_dictionary=[*_dict columns]`, `column_encoding` per
suffix, `store_decimal_as_integer=True`, `row_group_size=600`,
`data_page_size=4096`, `write_batch_size=128`, `write_statistics=False`; v1
Snappy and v2 zstd; ~130 KB and ~100 KB, tried while proposing),
`dictionary_fallback` (`dictionary_pagesize_limit=2048`; task 1.2 confirms
that the chunk really has `PLAIN` data pages after the dictionary ones, by a
unit test that counts page encodings), and `unknown_encoding` (bytes of
`people_uncompressed` with the `encoding` field of `name`'s data page header
rewritten from `PLAIN` (zigzag 0) to `ALP` (zigzag 20), one byte each, so no
offset moves; the script locates the field by decoding the page header).
Python's `decimal` context precision must be raised above 38 digits, or
negating the 38-digit extremes rounds them (hit while proposing).

`testdata/parquet-testing/` holds the files listed in the spec, copied from
`apache/parquet-testing` at commit
`0e00127a431f83388d38eebb22cf644d06e86a15` (2026-11-16), with the
`bad_data/` files in `testdata/parquet-testing/bad_data/`; `testdata/README.md`
records origin, commit, licence (Apache-2.0) and what each file covers. They
are copied by hand once (no build step: the set changes rarely, and the
check stays offline); a short script in the README shows how. Left out as
decided: encrypted, nested-only, timestamp/`INT96`-only files, LZ4/Brotli,
the tiny-pages files, and `bad_data/variants/` (a logical type we do not
read).

### D9. Tests

- **SLT**: `tests/slt/parquet-reader/encodings_and_codecs.slt` (the
  modified requirement's scenarios; the dictionary scenario flips from error
  to rows) and `tests/slt/parquet-reader/other_writers.slt` (the added
  requirement). Records that would need Z4 types (`FLOAT` columns of
  `byte_stream_split.zstd` and `byte_stream_split_extended`,
  `datapage_v2_empty_datapage`, `concatenated_gzip_members`) are added by
  Z4, not here.
- **Unit, against the expected values**: for each `parquet-testing` file
  with an `*_expect.csv`, every column of a supported type is read and
  compared with the CSV (embedded with `@embedFile`; the CSV parser is a
  test helper: quoted fields, empty field = NULL); `rle_boolean_encoding`
  is compared with all 68 values.
- **Unit, codec level**: `concatenated_gzip_members`' page decompresses to
  513 little-endian values 1..513 (read as raw `INT64`), so the gzip-member
  loop is tested before Z4 makes the column SQL-readable.
- **Unit, robustness**: every `bad_data/` file and every `parquet-testing`
  file is opened and every supported column read in steps of 1 and 2,048;
  each either succeeds or fails with `error.Sql`, without leaks.
- **Fuzz**: `delta.zig` (all three decoders), dictionary indices,
  `BYTE_STREAM_SPLIT`, page v2 framing, `codec.decompress` (gzip and zstd,
  random and mutated real pages), and the existing mutated-file fuzz test
  extended with `encodings.parquet` and `encodings_v2.parquet`.
- The `parquet-testing` files used by unit tests are added to
  `unit_fixtures` in `build.zig` (paths with a directory component).

## Risks / Trade-offs

- [std's zstd or flate decoder panics or loops on hostile input] → fuzzed
  before anything builds on it (task 3.1); stop and ask the owner if found.
- [zstd frames with a window larger than the page] → headroom up to 8 MiB
  (std's default window), beyond that the page is reported corrupt; real
  writers compress each page with its size known, which keeps the window at
  the content size.
- [`DELTA_BYTE_ARRAY` pages that expand enormously (prefixes reused across
  many values)] → bounded per value by the page size and counted against
  memory; Z8's limit will apply.
- [Per-slot level walking and per-value decoder calls are slower than
  run-based decoding] → right shape now, measured in step 5.
- [`parquet-testing` adds ~750 KB to the repository] → decided by the owner
  (`ROADMAP.md`); small compared with what it tests.
- [Writers we have not tried still emit other quirks] → the robustness test
  over `bad_data/` and the fuzz tests keep them to `io` errors; Z4 adds files
  from more writers.

## Open Questions

None blocking. Small choices made here without asking the owner (review them
with the proposal):
- `BYTE_STREAM_SPLIT` on `FIXED_LEN_BYTE_ARRAY` is read (the format allows
  it; pyarrow writes it), although DuckDB 2.0.1 rejects it.
- Encodings on physical types they do not apply to are `io` errors, not
  attempted.
- `nation.dict-malformed` must read (as in Arrow C++ and DuckDB); old
  writers' `BIT_PACKED` level encodings are ignored where no levels exist.
- The `parquet-testing` files are copied once by hand, not by a build step.
- LZ4_RAW (written by DuckDB and arrow-rs on request) stays unsupported;
  an own decoder would be small (~100 lines, like Snappy), and can be
  proposed as its own step if files need it.

## Implementation notes

What implementation changed or settled (tasks 3.1 to 6.4):

- **Codec API (D2).** `codec.decompress(gpa, codec, src, len)` returns a
  new buffer of exactly `len` bytes instead of filling a caller's `dst`:
  zstd needs headroom past the output. std's zstd in direct mode writes into
  a fixed writer and needs `min(window, zstd.block_size_max)` free bytes
  after the current position for every block, so the buffer is allocated
  with 128 KiB headroom and shrunk (`resize`, or copy) afterwards;
  `window_len` is std's default 8 MiB (larger windows: corrupt);
  `verify_checksum` must stay false (std panics with "TODO" otherwise).
  gzip needs no headroom. Contrary to D2, std's flate does **not** check the
  gzip trailer (it only stores CRC32 and size): `codec.zig` checks both per
  member. Before building on std, `codec.decompress` was run on 3 million
  randomly mutated gzip and zstd inputs in `ReleaseSafe` (asserts on):
  no panic, hang or leak; plus the fuzz test in `codec.zig`.
- **v2 repetition levels (D3).** `rle_boolean_encoding` stores 2 bytes of
  repetition levels (`00 00`, empty runs) for a flat column. They are
  skipped, not rejected, as old writers' `BIT_PACKED` repetition-level
  encodings are ignored in v1 (D7); Arrow C++ and DuckDB read the file.
- **Byte-array decoders (D5, D6).** No per-page length arrays and no
  page-wide rebuilt `DELTA_BYTE_ARRAY` buffer: both let a tiny crafted page
  (bit width 0, a huge declared count, prefixes reusing long values) demand
  allocations far beyond its size. `delta.LengthDecoder` and
  `delta.PrefixDecoder` read the lengths twice instead (once to check and
  find where the bytes start, once to hand out values); the prefix decoder
  rebuilds only the current value in a buffer bounded by the page's suffix
  bytes. Strings longer than a `StringView`'s 12 inline bytes are copied
  into 64 KiB buffers of the reader, retired after the batch like
  decompressed pages; short strings and decimals need no copy.
- **Dictionary (D1, D4).** `dictionary.zig` holds only the index decoder;
  the dictionary is decoded in `file.zig` by the same `PLAIN` path as data
  pages, into `file.Values` (the former anonymous `Output.data` union, now
  named). A dictionary page may declare at most 8 values per byte of page,
  so its allocation stays bounded by the page. `levels.zig` did not need a
  bulk `readBatch`: the per-value decoder serves indices and `RLE` booleans
  (step 5's benchmark decides on run-based decoding).
- **`BYTE_STREAM_SPLIT` count.** The number of encoded values must equal the
  page's non-NULL count; checked when the page's last slot is read, like
  v2's `num_nulls`.
- **Invalid physical type.** `PARQUET-1481` has a schema leaf whose physical
  type id is out of range; Z2a mapped it to an unsupported column
  (`binding`), the spec asks for `io`: `mapSchema` now reports it as a
  corrupt file.
- **Facts about the `parquet-testing` files** (corrections to the proposal):
  `concatenated_gzip_members` is one data page **v2** (its test decompresses
  the values section, after the levels); `page_v2_empty_compressed` was
  written by Arrow C++ 14, `int32_with_null_pages` and
  `datapage_v2_empty_datapage` by parquet-mr (`testdata/README.md` lists
  writers from `created_by`).
- **Tests.** Hand-made one-column files (`handMade` in `file.zig`, a small
  Thrift writer) cover every framing and placement error, wrong encodings
  for a physical type, and `BYTE_STREAM_SPLIT` size mismatches; a fuzz test
  feeds arbitrary bodies through such pages for every encoding and both
  page versions. The `parquet-testing` tests live in
  `src/parquet/conformance.zig`.
