## Context

Checkpoints (step 10.2.2.2) write a table's new rows with the `COPY TO`
writer (`parquet.Writer`, design D5 of copy-to): every column
`OPTIONAL`, data pages v1 with `PLAIN` values and RLE definition levels,
Snappy, row groups of 122,880 rows, one data file per table and
checkpoint in an `append` snapshot (`storage/tables.zig`, `write`).
`DELETE`/`UPDATE` replace the data files from the first changed one on
with one file (design D10 of delete-and-update). Since step 14.1 queries
read those files (`exec/stored.zig`), since step 14.2 through a cache of
compressed column chunks; step 14.2 measured that a query over cached
chunks is no faster than the first one, because decoding dominates.

Decided before this change (`ROADMAP.md`): "Parquet write settings serve
the step 14 cache: fixed defaults for all columns (dictionary encoding,
page index, row groups sized for pruning, LZ4 or low-level ZSTD);
per-column choice and SQL overrides come with step 19; consider sorting
on load"; the open question on compaction ("merge at checkpoints above a
file count; a `CHECKPOINT`-like statement on request; both"); the zstd
encoder question stays with step 18.

The owner asked for this step to be proposed and implemented on the
recommendations below without further questions (2026-12-10).

## Goals / Non-Goals

**Goals:** table files that decode faster and are smaller; a table
checkpointed often keeps a bounded number of small data files and
manifests; files other tools still read (pyiceberg, DuckDB, pyarrow).

**Non-Goals:** see the proposal (page indexes and bloom filters, ZSTD,
clustering, settings, compaction on request, manifest merging, `COPY
TO`).

## Decisions

### D1: `LZ4_RAW`, our own encoder

Table files are compressed with `LZ4_RAW` (Parquet codec 7: an LZ4 block
without framing). The reader has decoded it since step 5.4.1; the
encoder is new in `parquet/lz4.zig`, about 100 lines in the style of the
Snappy encoder: a hash table of 4-byte sequences (positions, 14 bits),
greedy matches within 64 KiB, and the block format's end rules that
other decoders rely on (the last 5 bytes are literals; no match starts
within the last 12 bytes). LZ4 decodes faster than Snappy in published
measurements and ours is the same simple loop; the gain over Snappy is
measured below.

Alternatives: keep Snappy (DuckDB's and Spark's default, from
documentation); ZSTD (Iceberg's default since 1.4, Polars' default; from
documentation), which needs an encoder we do not have: the decided row
leaves it to step 18; no compression (largest files, and reading from
disk or, later, object storage costs more than LZ4's decoding).
ClickHouse compresses its own parts with LZ4 by default (from
documentation).

### D2: Dictionary encoding for every column but booleans

Every column chunk of a non-`BOOLEAN` column starts dictionary encoded:
each value's `PLAIN` bytes are looked up in a hash map of the chunk
(keys in an arena of the column, reset per row group), a new value gets
the next index and its bytes are appended to the dictionary. Data pages
hold `RLE_DICTIONARY` values: one byte of bit width (that of the largest
index, at least 1), then the RLE/bit-packed hybrid of the indexes of the
page's non-NULL values. At the end of the row group the dictionary page
(`PLAIN`, compressed like data pages) is written before the data pages;
the chunk's `dictionary_page_offset` points to it and its encodings list
`PLAIN`, `RLE` and `RLE_DICTIONARY`.

Fallback, as parquet-mr and Arrow do: the dictionary of a chunk holds at
most 1 MiB of `PLAIN` bytes (both writers' default dictionary page
limit); when a new value would grow it beyond, the current page is
closed with the dictionary as it is, and the rest of the chunk is
written in `PLAIN` pages. While the first page of a chunk is filled, its
`PLAIN` bytes are kept too; when it closes and the dictionary plus the
encoded indexes are not smaller than those bytes (unique values: keys,
timestamps), the page is written `PLAIN` and the chunk drops its
dictionary. The next row group starts with a dictionary again. Pages
still close at 1 MiB of `PLAIN` bytes in either mode, so page sizes stay
comparable.

The reader already chooses the decoder per page and decodes a
dictionary once per chunk, then indexes it; strings become views into
the dictionary page.

Alternatives: dictionary for strings only (DuckDB before 1.1 wrote
dictionaries for all types; Arrow and parquet-mr for all types but
booleans; from documentation): integers of low cardinality (status
codes, years) gain as much; `DELTA_BINARY_PACKED` for integers and
`DELTA_LENGTH_BYTE_ARRAY` for strings as the fallback (better for sorted
keys, but a choice per column from its data is step 19).

### D3: No page index yet

Parquet page indexes (column and offset indexes) let readers skip pages
within a row group. scratchdb does not read them, and the decided row
"No secondary indexes" schedules reading them (and bloom filters) when
step 18's benchmark shows the need. Writing them now would add metadata
to every file that no scratchdb query uses. They come together with the
reader. parquet-mr writes them by default, pyarrow only with
`write_page_index=True`, DuckDB not (from documentation).

### D4: Row groups stay at 122,880 rows; no clustering yet

122,880 rows (DuckDB's default, 60 batches) already gives row-group
pruning a granularity comparable to DuckDB's; smaller groups prune more
finely but cost a footer entry and a cache entry per column each, and
the decided page index (D3) is the finer tool. Sorting rows on load
needs a table option in SQL (`CLUSTER BY`/`ORDER BY`), which step 19
decides with per-column settings.

### D5: Compaction of the newest small files at checkpoints

A checkpoint that appends rows to a table looks at its current data
files in row order. A file is *small* with fewer than 983,040 rows
(eight row groups). If the newest files form a run of seven or more
small files, the checkpoint does not append: it writes those files' rows
and the new rows as one data file in an `overwrite` snapshot that
removes them (the same path as a rewrite after `DELETE`, design D10 of
delete-and-update, reading the stored rows through `stored.Cursor`). So
a table never has more than seven small files in a row at its end, the
merged file is small again until it reaches eight row groups, and a file
that reached that size is never rewritten by compaction.

Write cost: a row is rewritten each time its file is merged; a merged
file is the oldest of the next run, so a row is rewritten about once per
seven checkpoints of the table until its file reaches 983,040 rows,
which bounds the extra bytes written per checkpoint by that size.
`DELETE`/`UPDATE` rewrites are unchanged (they already merge every file
from the first changed one on).

Alternatives: a statement on request (Iceberg's `rewrite_data_files`
action, Delta Lake's `OPTIMIZE`, DuckLake's
`ducklake_merge_adjacent_files`; from documentation): useful later for
tables written by other means, but checkpoints are ours, so merging
there needs no user action; merging all files on every checkpoint
(quadratic write cost); size-tiered merging of similar files (LSM
style): more state for little gain while appends always go to the end.

### D6: Manifests without live entries are dropped

`iceberg.Table.commit` carries every earlier manifest into the new
manifest list and rewrites those that list a removed file, marking its
entry `deleted`. A manifest whose entries are all deleted was carried
on forever. Iceberg's specification keeps `deleted` entries only for the
snapshot that deleted them; a later commit now leaves such manifests
out of its list (cleanup then deletes them with the older versions).
With D5 the number of manifests stays close to the number of data files.
Merging manifests of live files (Iceberg's `rewrite_manifests`) is left
for later: each manifest is read once when a table is opened.

### D7: Writer options; `COPY TO` unchanged

`parquet.Writer.init` takes `Options` (`codec`: `snappy` or `lz4_raw`;
`dictionary`: bool), defaulting to what `COPY TO` writes (Snappy,
`PLAIN`; the data-export spec says so). Tables pass `lz4_raw` with
dictionaries. Changing `COPY TO` is step 19's, with options in SQL.

### D8: Existing files

Files written before this change (Snappy, `PLAIN`) stay as they are and
are read as before; a table's older files are rewritten only when a
compaction or a `DELETE`/`UPDATE` rewrite includes them.

## Memory

The writer allocates through the `gpa` its caller gives (the
checkpoint's: the database's accounting allocator): per column the
current page (definition levels, `PLAIN` bytes or indexes), the
dictionary (bytes, at most 1 MiB plus one value, and the hash map with
its keys in an arena), and the chunk's compressed pages until the row
group is written. Everything is freed or reset at the end of each row
group and by `deinit`.

## Risks / Trade-offs

- LZ4 compresses somewhat less than Snappy on some data: dictionary
  encoding shrinks the repetitive columns first, so the codec matters
  less.
- Dictionary lookups cost the writer time per value: checkpoints run in
  the background of commits, not in queries.
- Compaction makes some checkpoints write more than their new rows
  (bounded, D5).

## Measurements

Measured at implementation (2026-12-10, Apple Silicon, `-Doptimize=fast`,
local disk, warm page cache): a table of 20,000,000 rows (`id` unique
`BIGINT`, `k` `BIGINT` of 1,000 values, `s` `VARCHAR` of 100 values, `d`
`DECIMAL` of 977 values), checkpointed once; each query run six times in
one process, the time per query after the first:

| | before (Snappy, `PLAIN`) | after (`LZ4_RAW`, dictionaries) |
|---|---|---|
| table files | 179 MB | 80 MB |
| `sum(id)` (no dictionary) | 0.21 s | 0.21 s |
| `sum(k)` | 0.137 s | 0.150 s |
| `count(*) WHERE s = 'category 7'` | 0.33 s | 0.19 s |
| `sum(d)` | 0.25 s | 0.15 s |

Strings and decimals gain most (no per-value length prefixes or 16-byte
values to decode, and the decoded dictionary is shared). A `BIGINT` of
few values is about 10% slower: the reader decodes dictionary indexes
one value at a time, which costs more than reading 8 bytes of `PLAIN`;
unpacking bit-packed groups eight at a time (`levels.Decoder`) took back
part of it. A batch path for dictionary indexes in the column reader is
for the step 18 benchmark to call for; the files' halved size counts
twice under `memory_limit`, as the cache holds compressed chunks.
