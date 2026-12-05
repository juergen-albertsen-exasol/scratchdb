## Context

Step 7 (`ROADMAP.md`) is about the Parquet files real writers produce. Its
TPC-H half is done (`zig build conformance`). A probe on 2026-12-05 wrote
files with DuckDB 2.0.1, Polars 2.2.0, arrow-rs (DataFusion 55.0.0) and
Spark 4.3.0, with every codec each offers and the variants that change the
file's structure: pages v1 and v2, small row groups, no statistics, Spark's
legacy format, `INT96`, millisecond and nanosecond timestamps, unsigned
integers. Every column the reader accepts matched DuckDB's reading, and
filters over small row groups returned DuckDB's counts. The gaps found:

| Gap | Written by |
|---|---|
| Brotli pages | DuckDB, Polars, arrow-rs (on request; no writer's default) |
| the deprecated `LZ4` codec (Hadoop framing) | Spark `lz4`, arrow-rs `lz4` |
| Parquet `UUID` columns | DuckDB |
| Parquet `INTERVAL` columns | DuckDB |

The owner decided on 2026-12-05 (moved here from the "Decided" table of
`ROADMAP.md`):

- **Brotli in core with our own decoder.** Brotli is part of the Parquet
  format, which is core, and DuckDB, ClickHouse, Arrow C++, Polars,
  arrow-rs and Spark all build it in (from documentation); RFC 7932's
  122 KB dictionary costs binary size, so it is stored compressed (D2).
  Rejected: a codec extension once step 23 opens codecs (Brotli files
  unreadable until then, and only after `INSTALL`); refusing Brotli for
  good. This revises the 2026-12-02 decision that Brotli would come as an
  extension.
- **Parquet `UUID` columns become a new SQL type `UUID`:** lower-case
  text with hyphens on output, any case accepted from text, compared and
  sorted in byte order, usable as `GROUP BY` and join keys, casts to and
  from `VARCHAR`, on the existing 128-bit layout; `gen_random_uuid()` can
  come later. As PostgreSQL, DuckDB (tested) and ClickHouse (from
  documentation). Rejected: reading them as `VARCHAR` text or as 16-byte
  `BYTEA` (arrow-rs and DataFusion read `FixedSizeBinary(16)`, from
  documentation), both breaking once a `UUID` type came.
- The `LZ4` codec (around the `LZ4_RAW` decoder) and `INTERVAL` (to our
  `INTERVAL`) come along, since each maps onto what exists.

Code today: `src/parquet/codec.zig` decompresses a page into a buffer of
exactly the page header's size (`decompress(gpa, codec, src, len)`), with
our own Snappy and `LZ4_RAW` decoders (`lz4.zig`) and std's gzip and zstd.
`SqlType.physical()` chooses a vector layout; wide decimals use `.i128`
and `Value.decimal: i128`; intervals have their own layout.

## Goals / Non-Goals

**Goals:**
- Read Brotli pages and `LZ4` pages from every writer that produces them.
- Read Parquet `UUID` and `INTERVAL` columns, the former into a new `UUID`
  type that behaves like PostgreSQL's `uuid`.
- Pin the writers' behavior with checked-in files, so a regression in any
  of the four shows up in `zig build check`.

**Non-Goals:** as in `proposal.md`: no UUID functions, no `UUID`↔`BYTEA`
casts, no pruning on `UUID`/`INTERVAL` statistics, no LZO, no LZ4 frame
format, no large-window Brotli, no Parquet writing, no Flight SQL mapping.

## Decisions

### D1. Brotli: our own decoder, whole page at once

`src/parquet/brotli.zig` implements RFC 7932's decoder: the stream header
(window bits 10–24; the large-window extension is `Corrupt`), meta-blocks
(uncompressed, metadata and compressed), simple and complex prefix codes,
block types and counts for the three categories, context modes and context
maps (with the inverse move-to-front transform and run-length codes),
insert-and-copy commands, the distance ring of the last four distances and
the 16 short codes, and static-dictionary references with the 121 word
transforms.

A Parquet page's decompressed size is known (`len`), so the decoder writes
straight into the output buffer, and back-references read the output
itself: no ring buffer and no second copy. The RFC's rule still decides
which distances are back-references: a distance up to `min(pos, window -
16)` is one, a larger one is a dictionary reference, so the window bits
from the header are honored exactly. Decoding fails with `error.Corrupt`
when the stream is malformed, when it would write past `len`, or when it
ends (the `ISLAST` meta-block) short of `len`. Bytes after the last
meta-block fail as well, unless implementation finds a writer that leaves
any; how the reference decoder treats them is not checked yet (the
implementation task checks it with the `brotli` CLI and the probe's files,
and records the finding here).

Prefix codes use two-level lookup tables (an 8-bit root table, as the
reference decoder does), built per meta-block. Their sizes are bounded by
the format's maxima (at most 256 trees per category, alphabets of at most
704 symbols), not by counts read from the stream, so no allocation grows
with a declared count; tables come from `gpa`, the page's allocator, and
are freed after the page. Literal context maps hold at most 64 × 256
bytes. Cost: O(output + input) per page, plus the table builds per
meta-block; expected speed several hundred MB/s in release builds, below
the reference C decoder, which is fine for a codec that writers choose
rarely.

Alternatives: the reference C library (MIT, about 50 KB of code plus the
dictionary) needs the owner's confirmation as a dependency and is not
needed: the decoder is a few hundred lines of format code, which is ours
to write by the project's rule. A streaming decoder with a ring buffer
(needed by the reference API) would cost a copy and buys nothing when the
whole output is in memory.

### D2. The static dictionary: embedded compressed, unpacked once per database

RFC 7932's dictionary is 122,784 bytes. The Brotli project ships it
compressed with Brotli itself as `c/common/dictionary.bin.br` (51,687
bytes; zstd at its highest level gives 54,601). We embed that file
(`src/parquet/brotli_dictionary.bin.br`, copied from google/brotli at
commit `717514a67b3f8abf53365d4471a102a60fff8ef5`, MIT, SHA-256 of the
unpacked dictionary
`20e42eb1b511c21806d4d227d07e5dd06877d8ce7b3a817f378f313653f35c70`), and
unpack it with our own decoder, run without a dictionary (a dictionary
reference is `Corrupt` in that mode). A unit test checks the SHA-256 of
the result.

Whether `dictionary.bin.br` refers to the static dictionary is not known
yet (no part of the Brotli build reads it). The first implementation task
checks it; if it does refer to it, we embed the zstd-compressed copy
instead (unpacked by std's zstd decoder), and record that here.

The unpacked dictionary is owned by the `Database`
(`parquet.BrotliDictionary`, filled on the first Brotli page and freed with
the database), allocated through the backing allocator like the zone cache
(see "`Database` is returned by value" in AGENTS.md), and reaches
`codec.decompress` through the scan's environment, as the zone cache
reaches `eval`. It is not counted against `memory_limit`: it is a fixed
part of the engine, like code.

Alternatives: embedding the raw 122 KB (simplest, largest; rejected for
size); a process-wide global unpacked once (hidden state, and a lock once
scans run on several threads); unpacking per column reader (about 1 ms per
chunk, repeated for every chunk of every Brotli file).

The transform table (121 transforms with their prefixes and suffixes) and
the context lookup tables come from RFC 7932's appendices as comptime
tables; the RFC's code components are under the Simplified BSD license.

### D3. The `LZ4` codec: Hadoop framing with a raw fallback

`codec.zig` reads a page of the `LZ4` codec as Arrow C++ does
(`Lz4HadoopCodec::Decompress`; recalled, not yet checked against its
source, which the implementation task does): while input remains,
read a 4-byte big-endian decompressed length and a 4-byte big-endian
compressed length, decode that many bytes as one LZ4 block (the existing
`lz4.decode`) into exactly the declared number of output bytes, and
continue; success requires the blocks to fill `len` exactly and consume
the input exactly. If any of that fails, the whole page is decoded again
as one raw LZ4 block of `len` bytes (old Arrow C++ files,
`non_hadoop_lz4_compressed.parquet`); if that fails too, `Corrupt`.
Trying Hadoop first is safe: a raw block's first eight bytes almost never
form a consistent pair of lengths, and if they did the lengths would also
have to fill the page exactly. The `LZ4` frame format (magic
`04 22 4D 18`) is not read: no writer we know uses it in Parquet.

### D4. `UUID`: the 128-bit layout, stored in byte order

`SqlType.uuid` is a family of its own (`Family.uuid`) with physical layout
`.i128` and values in `Value.decimal`, as `DATE` shares `Value.int`. The
16 bytes are read as a big-endian unsigned number and stored with the top
bit flipped (`@bitCast(u128 ^ (1 << 127))`), so that signed `i128`
comparison is unsigned byte order. Every existing `i128` kernel then does
the right thing unchanged: comparison, sort, hashing and joins, `min` and
`max`, distinct, row-group-free scans. Only text, casts and the Parquet
decoder need to know the encoding (`types/uuid.zig`: `parse`, `write`,
`fromBytes`, `toBytes`).

Binder: `UUID` joins the type registry (one built-in name, no aliases,
as in PostgreSQL and DuckDB); `unify`/`compare` treat `Family.uuid` like
`binary` (no implicit conversion, a quoted literal or `NULL` adapts);
`sum`, `avg` and the other numeric aggregates, arithmetic and string
functions refuse it through their signatures, as for `BYTEA`; `||` with
text uses `value.writeText`; casts exist only to and from `VARCHAR`.
Extension functions take `VARCHAR` arguments, so a `UUID` argument needs a
`CAST`, as a `BYTEA` does.

Alternatives: a new `Value.uuid: u128` and vector data variant (the same
semantics with more switch arms in every kernel); `UUID` in the string
layout like `BYTEA` (16 bytes do not fit a view's 12 inline bytes, so every
value would point into a buffer, and comparisons would go through
`memcmp`).

### D5. Parquet `UUID` and `INTERVAL` columns

`metadata.zig` maps `FIXED_LEN_BYTE_ARRAY(16)` with the `UUID` logical
type to `Column.Supported.uuid`, and `FIXED_LEN_BYTE_ARRAY(12)` with the
converted type `INTERVAL` (21; the format defines no logical type for it)
to `Column.Supported.interval`; any other physical type or length with
these annotations stays unsupported (`binding` on use). Values of both are
decoded by the existing `FIXED_LEN_BYTE_ARRAY` paths (`PLAIN`, dictionary,
`DELTA_BYTE_ARRAY`, `BYTE_STREAM_SPLIT`), then converted: UUIDs by D4's
`fromBytes`; intervals as three unsigned 32-bit little-endian numbers,
months and days checked against `i32` (above it: `execution`, the column
name and `out of range`, as the temporal range check does), milliseconds
times 1,000 into the `i64` microseconds (at most 4.3e12, no overflow).

Statistics of both are never used: `prune.zig` treats such columns like
list columns. Hive partition values of these types are not inferred.

### D6. Fixtures

- `testdata/writers/`: the probe's files, written by `scripts/writers.py`
  (a `uv` script with exact versions: pyarrow 26.0.1, duckdb 2.0.1, polars
  2.2.0, datafusion 55.0.0, pyspark 4.3.0, pandas 2.3.3; Spark needs a
  JDK). It runs by hand and its output is checked in, as the
  `parquet-testing` files are (decided 2026-12-05): `zig build fixtures`
  stays free of a JDK and of four more Python packages. Fifteen files
  of 50 rows (about 160 KB). `testdata/README.md` documents them and how
  to rewrite them.
- `scripts/fixtures.py` adds `uuid.parquet` (pyarrow's `pa.uuid()` type,
  which writes the `UUID` logical type; if pyarrow 26 does not, the
  footer is rewritten as for `lists_legacy`), `interval.parquet` and
  `interval_range.parquet` (`fixed_size_binary(12)` columns whose footer
  gets the converted type `INTERVAL`), `brotli_long.parquet` (pyarrow,
  Brotli level 11), `people_lzo.parquet` (footer codec rewritten),
  `brotli_damaged.parquet` and `lz4_damaged.parquet` (bytes overwritten,
  as `hive/garbage` does).
- `testdata/parquet-testing/`: four more files from the pinned commit
  (`hadoop_lz4_compressed_larger`, `non_hadoop_lz4_compressed`,
  `int32_with_uuid_logical_type`, `int96_from_spark`).
- `testdata/brotli/`: test vectors from google/brotli at the commit of D2
  (MIT, `LICENSE` copied): the `.compressed` files of `empty` (the
  variants `.00` to `.16`), `x` (and `.00` to `.03`), `xyzzy`, `10x10y`,
  `64x`, `zeros`, `backward65536`, `quickfox`, `quickfox_repeated`,
  `ukkonooa`, `zerosukkanooa`, `monkey`, `cp852-utf8`,
  `cp1251-utf16le`, `random_org_10k.bin` and `alice29.txt` (about 70
  KB); the unit test checks each output's length and SHA-256 (listed in
  the test), so the large originals stay out of the repository. The
  vectors cover uncompressed and metadata meta-blocks, all window sizes,
  long back-references, context modeling and dictionary words with
  transforms.

### D7. Tests

SQL logic tests for every scenario under `tests/slt/parquet-reader/` and
`tests/slt/sql-types/` (and `query-execution/` for the literal and cast
scenarios). Unit tests: the Brotli decoder (test vectors, dictionary
hash, every error path: bad window bits, bad prefix codes, distance before
the start, output too long and too short, trailing bytes), the `LZ4`
framing (several blocks, fallback, both failing), UUID text and
encoding (order of `00..`, `7f..`, `80..`, `ff..`), interval conversion.
Fuzz tests: the Brotli decoder on its own (seeds: the test vectors), and
the existing codec fuzz test extended to the two codecs.

### Found while implementing

- **D2's assumption holds:** our decoder unpacks
  `src/parquet/brotli_dictionary.bin.br` with no dictionary at all (the
  stream makes no dictionary reference), so the zstd fallback is not
  needed. The dictionary type is `parquet.brotli.Dictionary` (in the
  decoder's own file), not `parquet.BrotliDictionary`; `Database.brotli`
  owns it and `pipeline.Env.brotli` passes it to every `ColumnReader`.
  Without it (unit tests that read no Brotli page), a Brotli page fails
  with `internal`.
- **Bytes after the last meta-block (D1):** the reference `brotli` CLI
  refuses them ("corrupt input"); the one-shot `BrotliDecoderDecompress`,
  which Arrow C++ calls, ignores them. We refuse them, as the CLI does.
  None of the Brotli pages of the writer fixtures (DuckDB, Polars,
  arrow-rs, parquet-java) carries any, so this costs no file we know.
  A metadata meta-block is accepted with ISLAST set, as the reference
  decoder does.
- **Arrow C++'s `Lz4HadoopCodec::TryDecompressHadoop` (D3)** matches D3:
  8-byte big-endian length pairs, every block decompressed on its own
  subslice (so a match never reaches into an earlier block), the frames
  must fill the output exactly, else the raw LZ4 block format is tried.
- **Test vectors:** `empty.compressed.17` and `.18` of google/brotli are
  left out: 260 KB of padding meta-blocks that test nothing the others
  do not.
- **Statistics of `UUID` and `INTERVAL` columns (D5):** their bounds are
  never read (`metadata.boundValue` returns none for both types), so
  comparisons never prune; their null counts still prune `IS NULL` and
  all-NULL row groups, as for every flat column, since a flat column's
  null count is exact whatever its type. The binder needed nothing new
  for `UUID`: `Family.uuid` falls under the rules `binary` already had
  (no implicit conversion, quoted literals adapt, signatures refuse it),
  and `greatest`/`least` and `string_agg` take it as they take `DATE`
  (DuckDB 2.0.1 does the same, tested).
- **Zig pitfall:** assigning an array literal that reads the array being
  assigned (`d.last = .{ x, d.last[0], d.last[1], d.last[2] }`) writes
  slots before it reads them (result location semantics); the distance
  ring buffer copies `d.last` first. Recorded under "Pitfalls" in
  `AGENTS.md`.

## Risks / Trade-offs

- [The Brotli decoder is the largest new piece of format code, and a bug
  can return wrong bytes rather than fail] → test vectors with checked
  hashes, pages from three writers checked against DuckDB, and the fuzz
  tests (the nightly CI run counts).
- [Binary size grows by the decoder and the 51.7 KB dictionary] → decided
  by the owner; the compressed copy halves the dictionary's cost.
- [`dictionary.bin.br` may need the dictionary to decode] → checked first;
  the zstd copy (54.6 KB) is the fallback.
- [A raw LZ4 page whose first bytes happen to look like a Hadoop frame] →
  the frame must also fill the page exactly; otherwise the raw fallback
  runs.
- [`UUID` values in `Value.decimal` could be handled as decimals by code
  that looks at the value without its type] → `UUID` is its own family, so
  the binder never lets it reach numeric code; text and casts switch on
  the type, as for `DATE`.
- [The writer fixtures cannot be regenerated without a JDK and network]
  → they are checked in; `scripts/writers.py` pins exact versions, so a
  later rewrite is deliberate.

## Migration Plan

None: files that failed now read, and `UUID` is a new type name. No
behavior that worked changes.

## Open Questions

None.
