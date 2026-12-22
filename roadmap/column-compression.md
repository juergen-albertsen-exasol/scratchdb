# Column compression

Work after step 26, outside the numbered roadmap in
[`ROADMAP.md`](../ROADMAP.md) (decided 2026-12-22): steps up to 26 give
scratchdb its first viable state, and a topic gets a step number only
when the owner takes it into that table. Decisions and open questions
of this topic live here; references to steps are to `ROADMAP.md`.
Until 2026-12-22 this was step 27.

## What

scratchdb picks each column's Parquet encoding and codec from its data; settings override them per table and per column through SQL; defaults set from the step 26 measurements; `COPY TO`'s `COMPRESSION` option comes earlier, with step 22.3 (2026-12-18), and gains `zstd` here

## Depends on

- Step 26 in the numbered roadmap: its measurements set the defaults and decide the zstd encoder.
- [Extensions](extensions.md), only if step 26 chooses zstd as a codec extension wrapping C `zstd` (the codec registry opens there). With zstd in core, or without zstd, nothing.

## Decided

- Parquet write settings, what follows (step 14.3 set the defaults for table files: `LZ4_RAW`, dictionaries, 122,880-row groups; [archive](../openspec/changes/archive/2026-12-10-table-file-layout/)): per-column encodings and codecs and SQL overrides, sorting (clustering) on load as a table option, and the same options for `COPY TO` come with this topic (its `COMPRESSION` option with step 22.3); page indexes are written together with reading them (see the "No secondary indexes" row in `ROADMAP.md`, item 4); a statement that compacts on request and merging manifests when a need shows

## Related

- The zstd encoder question stays in `ROADMAP.md`'s open questions,
  since step 26's measurements decide it.
