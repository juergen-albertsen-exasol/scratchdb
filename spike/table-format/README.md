# Step 4a: table format spike

Tests whether Iceberg works for scratchdb, on local disk under our pinned
DataFusion (56, arrow 60), against the pass criteria in `ROADMAP.md`. This
branch is never merged. Main gets only the findings, in `ROADMAP.md`.

```sh
cargo test        # the pass criteria (tests/criteria.rs)
./interop.sh      # pyiceberg and DuckDB read a table written here (needs uv, duckdb)
```

## Versions

- `iceberg` at git rev `90e454aa` (iceberg-rust main, 2026-11-23, arrow 60)
- `iceberg-datafusion` at git rev `ef8b51f` (apache/datafusion-iceberg main,
  2026-11-30, DataFusion 56). The DataFusion integration moved out of
  iceberg-rust in September 2026 (#3228).

## Result: all criteria pass with Iceberg

| Criterion | Test | Result |
|---|---|---|
| Create a table | `create_table` | pass |
| Append | `append_with_insert` (DataFusion `INSERT`, iceberg `fast_append` through our catalog) | pass |
| Delete rows (copy-on-write) | `delete_rows_copy_on_write` | pass; only files with matching rows are rewritten; rows where the predicate is NULL are kept |
| Replace a table | `replace_table` | pass, in one commit |
| Atomic commit, concurrent commit detected | `stale_commit_is_rejected`, `concurrent_commits_race` (16 tasks, 1 winner), `concurrent_commits_with_retry_lose_nothing` | pass, 15 of 15 repeated runs |
| Read back with file and row-group pruning | `file_pruning`, `row_group_pruning` | pass on both read paths |
| Reopen after a restart | `reopen_after_restart` | pass, with history |
| Other readers can read it | `interop.sh` | pyiceberg 0.12.0 and DuckDB 2.0.1 read 289 rows and `sum(id) = 43445`, matching ours |

Delta Lake was not tested, because Iceberg passed.

## Findings

1. **Copy-on-write is split in two.** Upstream `iceberg::cow_rewrite` (merged
   in #2752) plans the candidate files from a predicate, reads them, applies our
   batch rewriter and writes replacement files. Committing the result is not
   upstream yet: overwrite and RewriteFiles are open pull requests (#3564,
   #3585, #3300), on arrow 59 and conflicting with `90e454aa`. So the commit
   is ours: `src/replace_files.rs`, about 200 lines, using public API only. It
   rewrites the manifests that hold removed files, adds one manifest for the
   new files, writes a manifest list, and commits `AddSnapshot` +
   `SetSnapshotRef` under `UuidMatch` + `RefSnapshotIdMatch`. Replace it with
   upstream once those pull requests merge.
2. **Two things the commit needs are crate-private in iceberg-rust:**
   - snapshot totals (`update_snapshot_summaries`), which we compute by hand;
   - the `main` branch's retention (`TableMetadata.refs`), which we reset to
     the default. scratchdb never sets one.

   `TableCommit` cannot be built outside the crate, so our copy-on-write commit
   calls the catalog's commit function directly, the same one `update_table`
   uses.
3. **Catalog.** `src/catalog.rs` is a file-based `Catalog`. A table's current
   metadata is the highest `v<N>.metadata.json`. A commit checks the
   requirements against the latest metadata. It then writes and syncs the new
   metadata under a temporary name and hard-links it to `v<N+1>`; the link
   fails if another commit got there first. On S3 the same rule is a
   conditional put (`If-None-Match: *`). Tables need an iceberg `Runtime` (its
   handle to the tokio runtimes); the catalog captures the current one.
4. **Two read paths, both prune.**
   - **(a)** `datafusion-iceberg`'s provider reads through iceberg's own
     `ArrowReader` and `FileIO`/`Storage`, not DataFusion's Parquet reader or
     `ObjectStore`. It prunes files (manifest statistics) and row groups.
     Every file open prefetches a fixed 512 KiB for the footer. On a 1 MB
     file, a point query read 526 KB, of which 1.7 KB was data.
   - **(b)** `src/scan_b.rs`: iceberg plans the files (`plan_files`), and
     DataFusion's own Parquet reader scans them through `ObjectStore`. It
     prunes files (manifests), row groups (`459 total → 1 matched`) and pages,
     and reports DataFusion's scan metrics. Point query: 1,668 bytes scanned.
     This only works for tables without delete files and without column
     renames, which is true of scratchdb's tables (copy-on-write).

   The 4c cache decision assumes path (b): a byte cache under `ObjectStore`.
   Path (a) would need the cache as an iceberg `Storage` layer instead
   (`src/counting.rs` shows the shape).
5. **DML predicates must be simplified first.** `convert_filters_to_predicate`
   does not convert `BETWEEN`. Planned queries are simplified by DataFusion
   before the filters reach the provider, but a DELETE predicate parsed on its
   own must go through `ExprSimplifier` first. Otherwise every file becomes a
   candidate for rewriting.

## Format v3 (added while deciding 4b)

`SPIKE_FORMAT=3 cargo test` runs every criterion on format v3 tables;
`SPIKE_FORMAT=3 ./interop.sh` writes a v3 table with a nanosecond timestamp
column. All pass:

- `replace_files` supports v3: v3 manifests, and row lineage (`first_row_id`
  from the table's `next-row-id`, and the snapshot's row range).
- `TimestampNs` round-trips nanoseconds on both read paths
  (`v3_nanosecond_timestamps_and_defaults`). DataFusion's `TIMESTAMP` is
  nanoseconds, so no rounding is needed.
- pyiceberg 0.12.0 (`timestamp[ns]`) and DuckDB 2.0.1 (`TIMESTAMP_NS`) read
  the v3 table, including our overwrite snapshot, with nanoseconds intact.
- Column defaults (`initial-default`, `write-default`) are stored, but
  `datafusion-iceberg`'s `INSERT` ignores `write-default`: an omitted column
  becomes NULL. scratchdb applies `DEFAULT` itself (`ddl.rs`), so the v3
  default matters only to other engines that write the table.
- v3 still has no TINYINT, SMALLINT, unsigned integer or INTERVAL type.
