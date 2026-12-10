## Why

Since step 14.1, queries read a table's checkpointed rows from its
Parquet data files, and since step 14.2 the files' column chunks are
cached in memory. Those files are still written as `COPY TO` writes
them: `PLAIN` values, Snappy, one new data file per table and
checkpoint. Measured with step 14.2, decoding dominates a scan over
cached chunks, and a table that is checkpointed often collects many
small files, each read one by one at startup, by queries and by other
tools. Step 14.3 of `ROADMAP.md` gives table files the write settings
decided for them ("Parquet write settings serve the step 14 cache") and
answers the open question on compaction.

## What Changes

- Data files of tables are compressed with `LZ4_RAW` (our own encoder,
  beside the decoder of step 5.4.1) instead of Snappy.
- Every column but `BOOLEAN` is dictionary encoded per column chunk
  (`RLE_DICTIONARY` data pages after a `PLAIN` dictionary page), falling
  back to `PLAIN` pages for the rest of the chunk when the dictionary
  grows beyond 1 MiB, and for the whole chunk when its first page shows
  that the dictionary saves nothing (unique values).
- Compaction at checkpoints: when a checkpoint appends to a table whose
  newest data files are small (fewer than 983,040 rows, eight row
  groups), and with the new file there would be eight of them, the
  checkpoint writes them and the new rows as one file in an `overwrite`
  snapshot instead.
- Iceberg commits no longer carry manifests whose entries are all
  deleted, so a table's manifest count follows its file count.
- Row groups stay at 122,880 rows; `COPY TO` keeps Snappy and `PLAIN`.

SQL surface: none. The change is in the file layout under a data
directory, observable through the files (their Parquet metadata, the
number of data files in a table's Iceberg snapshot) and through other
tools that read them; queries return the same rows. Settings for codecs
and encodings, per table and column, come with step 19.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `persistence`: "Tables as Iceberg tables" (codec and one file per
  append replaced by the new requirements); new requirements "Table
  file encoding" and "Compaction of table files".

## Non-goals

- Writing Parquet page indexes or bloom filters: nothing reads them yet
  (design D3); they come with reading them, when step 18's benchmark
  shows the need.
- ZSTD: Zig's standard library has no encoder; the choice stays with
  step 18 (decided row "zstd encoder").
- Sorting (clustering) rows on load, other row-group sizes, settings per
  table or column (step 19).
- A statement that compacts on request, merging manifests, compacting
  across files changed by `DELETE`/`UPDATE` beyond what their rewrite
  already does (design D5).
- New encodings or codecs for `COPY TO` (step 19).

## Impact

- `src/parquet/lz4.zig`: an LZ4 block encoder.
- `src/parquet/writer.zig`: writer options (codec, dictionary),
  dictionary pages, `RLE_DICTIONARY` data pages, the hybrid encoder for
  any bit width.
- `src/parquet/levels.zig`: bit-packed groups unpacked eight at a time
  (measured in design.md).
- `src/storage/tables.zig`: table files with the new options;
  compaction of the newest small files.
- `src/iceberg/table.zig`: manifests without live entries are dropped.
- `src/exec/copy.zig`: unchanged options (Snappy, `PLAIN`).
- No new dependency.
