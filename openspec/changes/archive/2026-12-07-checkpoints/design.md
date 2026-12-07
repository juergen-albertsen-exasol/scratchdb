## Context

Step 10.2.2.2 of `ROADMAP.md`, the second of three sub-steps of persistent
tables. Step 10.2.2.1 ([archive](../archive/2026-12-07-data-directory/))
built the data directory, its lock, the write-ahead log of catalog
differences and its replay (`src/storage/`). The step 10.1 spike built
Iceberg tables (`src/iceberg/`: Avro, schemas with field ids, manifests,
metadata files created atomically by a hard link, conflict detection) and
the test tool `tests/iceberg/tool.zig` that writes Parquet files with
field ids through `parquet.Writer` and commits them.

Decided before proposing (`ROADMAP.md`, "Decided"): Iceberg as the table
format; checkpoints above a threshold, at clean shutdown and with
`CHECKPOINT`, then the log truncated ("Durability of small writes");
table directories `tables/<schema>/<table>-<id>/`; declared SQL types in a
table property, `INTERVAL` as a `string`; other tools only read
scratchdb's tables; a catalog of our own ("Catalog"). Decided while
proposing (2026-12-07, without the owner, as asked): D2, D5, D7, D8, D10,
D12.

The engine has no `UPDATE` or `DELETE` before step 10.3, so a table's
version only ever extends an older one: a checkpoint only appends.

## Goals / Non-Goals

**Goals:**
- The log stays small: a checkpoint makes everything committed so far
  durable in Iceberg tables and empties the log.
- Startup reads tables from Parquet files and replays only the commits
  after the last checkpoint.
- A crash at any point of a checkpoint loses nothing and leaves a
  directory that opens; a failed checkpoint leaves the database working.
- The tables are valid Iceberg tables that pyiceberg and DuckDB read.

**Non-Goals:**
- Removing unreferenced files and old snapshots (10.2.2.3).
- Reading tables on demand instead of loading them (step 14).
- A configurable threshold (step 12), other codecs (step 18).

## Decisions

### D1. Layout

```
<data-dir>/
  scratchdb.format     "scratchdb data directory\nformat 2\n"
  scratchdb.lock
  scratchdb.wal        commits after the last checkpoint
  scratchdb.catalog    the last checkpoint (D3)
  tables/<schema>/<table>-<id>/
    metadata/v<N>.metadata.json, version-hint.text, snap-*.avro, *-m<k>.avro
    data/<uuid>.parquet
```

`<id>` is the table id (design D5 of data-directory), in decimal; ids are
never reused in a directory, so a table dropped and created again, or
replaced, gets a new directory. `<schema>` and `<table>` are the names
with every byte outside `A-Z a-z 0-9 _ -` written as `%XX` (two upper-case
hex digits), cut to 64 bytes, so any name is a safe file name on every
target (Windows forbids `<>:"/\|?*` and case-insensitive file systems
cannot tell `T` from `t`, which no two tables of one schema can be either;
names differing in case belong to different schemas and so to different
directories). A table renamed later keeps its directory.

### D2. The directory format becomes 2

A format-2 directory has a catalog file once a checkpoint happened.
A binary of step 10.2.2.1 would ignore it and lose the checkpointed
rows, so the format number changes. Opening a format-1 directory
(`scratchdb.wal` only) rewrites the marker to format 2 under the lock
(written atomically by `createFileAtomic` and `replace`, then the
directory synced): a format-1 directory is a format-2 one without a
catalog file. Rejected: keeping format 1 (an older binary would open a
checkpointed directory and miss its tables).

### D3. The catalog file

`scratchdb.catalog` is JSON, written to a temporary file, synced, and
renamed over the old one (`createFileAtomic` with `replace`), then the
directory is synced. It holds:

```json
{
  "format": 1,
  "commit": 42,
  "next_id": 17,
  "schemas": [
    {"id": 0, "name": "public", "entries": [
      {"kind": "table", "id": 7, "name": "items",
       "location": "tables/public/items-7", "version": 3, "rows": 2,
       "columns": [{"name": "id", "type": "INTEGER", "not_null": true, "default": null}],
       "keys": [{"primary": true, "columns": [0]}]},
      {"kind": "view", "name": "v", "query": "SELECT ...", "columns": ["a"]}
    ]}
  ]
}
```

- `commit`: the number of the last commit the checkpoint holds. Replay
  skips log records up to it (D6).
- A table's `location` is relative to the data directory; `version` is
  the Iceberg metadata version (`v<N>.metadata.json`) the checkpoint
  wrote; `rows` its row count, checked when loading.
- Types are written as `SqlType.format` writes them (`DECIMAL(10,2)`,
  `TIMESTAMP WITH TIME ZONE`, `INTEGER[]`) and parsed back by
  `catalog_file.parseType`.

The definition of each table (columns, SQL types, `NOT NULL`, defaults,
keys) is read from here. JSON because the file is small and humans and
other tools may read it; std has a parser and a writer. Rejected: the log
encoding (opaque); keeping table definitions only in Iceberg metadata
(defaults and keys have no place there, and a second source of truth
needs reconciling).

### D4. Iceberg tables

Created by `iceberg.Table.create` with:
- columns with field ids `1..n` in the table's column order, `required`
  for `NOT NULL`, and the Iceberg type of D5;
- table properties `scratchdb.sql-types` (a JSON array of the declared
  types' names, as decided 2026-12-07) and `scratchdb.table-id`.

scratchdb reads types from its catalog file; the property states them
for anyone holding only the table directory (and for `ATTACH` in step
10.2.3).

Each checkpoint of a table that gained rows writes one Parquet data file
with the rows from the last checkpoint's row count on (row groups of
122,880 rows, as `COPY ... TO`; Snappy, D10) and commits an `append`
snapshot whose summary carries `scratchdb.commit` = the checkpoint's
commit number. The commit uses a new option of `Table.commit`,
`retry = false`: it creates exactly version `N + 1` or fails (D8).

### D5. Types

| SQL type | Iceberg type | Parquet |
|---|---|---|
| `BOOLEAN` | `boolean` | `BOOLEAN` |
| `TINYINT`, `SMALLINT`, `INTEGER` | `int` | `INT32` |
| `BIGINT` | `long` | `INT64` |
| `REAL`, `DOUBLE` | `float`, `double` | `FLOAT`, `DOUBLE` |
| `DECIMAL(p,s)` | `decimal(p, s)` | as `COPY` writes it |
| `VARCHAR`, `BYTEA` | `string`, `binary` | `BYTE_ARRAY` |
| `DATE`, `TIME`, `TIMESTAMP`, `TIMESTAMPTZ` | `date`, `time`, `timestamp`, `timestamptz` | as `COPY` |
| `UUID` | `uuid` | `FIXED_LEN_BYTE_ARRAY(16)` |
| `INTERVAL` | `string` | scratchdb's interval text (`1 month 2 days 00:00:03`) |
| lists | `binary` | the value in the log's row encoding (one-row chunk) |

Loading reads each column as the SQL type of its Iceberg type and
converts where the declared type differs: small integers narrow
(always in range, since they were written from those types), interval
text is cast back with the `VARCHAR` → `INTERVAL` cast, list bytes are
decoded with `encoding.Decoder`. Lists as `binary` is a stopgap until
step 11 writes Iceberg lists: exact for scratchdb, opaque to other
readers, like the rejected `fixed[16]` intervals but for a type that has
no Iceberg form in the spike. Rejected for lists: refusing list columns
in data directories (step 10.2.2.1 stores them; that would be a
regression); list text in a `string` (needs a list parser, which step 11
brings).

### D6. Checkpoint

`storage.Directory.checkpoint(snapshot)` under the database's lock (every
caller holds it):

1. Nothing to do when the log holds no record since the last checkpoint.
2. For every table of `snapshot` (by id, in `Directory.stored`: location,
   version, rows): a new table gets its Iceberg directory (D4; an existing
   directory of that id was left by an interrupted checkpoint and is
   deleted first); a table with more rows than `stored.rows` gets a data
   file and an `append` snapshot. Tables are written one by one.
3. The catalog file (D3) with `commit` = the last commit written to the
   log.
4. The log truncated to its header and synced. Commit numbers continue.
5. `stored` replaced by what the checkpoint wrote; dropped tables leave
   it.

A failure in 2 or 3 rolls back what 2 wrote (D7) and fails with `io`;
the log is untouched, so nothing is lost. A failure in 4 after 3 is
harmless: the next open skips the records the catalog holds (D8 of
data-directory's replay plus the skip of D9 here); the database marks
the log broken as for a failed cut-back, so further commits fail until
it is opened again.

Callers:
- `CHECKPOINT` (D11).
- After every commit that wrote a record, when the log's length reaches
  `Database.checkpoint_threshold` (16 MiB; tests lower it). A failure is
  ignored: the commit is durable already, and the next commit tries
  again.
- `Database.deinit`, when the log holds records; failures are ignored.

Cost: a checkpoint writes the rows added since the last one, once; each
table's metadata grows by one snapshot and one manifest per checkpoint,
read again by the next checkpoint (finding 4 of the spike; expiry is
10.2.2.3).

### D7. Rolling back a checkpoint

For each table step 2 touched: a table it created loses its directory
(`deleteTree`); a table it appended to loses its metadata files above
`stored.version`, and `version-hint.text` is written back. Data files
and manifests of the rolled-back snapshot stay behind as orphans until
step 10.2.2.3 removes them. Errors while rolling back are ignored:
startup rolls back again (D8).

### D8. Startup

`Directory.open` after the format check:
1. Without `scratchdb.catalog`: the empty catalog, commit 0.
2. With it: parse it (damage is `io` naming `scratchdb.catalog`). For
   each table, find the newest metadata version in its directory. Each
   version above the catalog's must carry `scratchdb.commit` greater
   than the catalog's `commit` in its current snapshot's summary: it was
   written by a checkpoint that never finished, and is removed (D7). Any
   other newer version was written by another tool: the open fails with
   `io` naming the table and the hint to restore the version (other
   tools only read scratchdb's tables). Then load the table (D9).
3. Replay the log onto that snapshot (D10).

### D9. Loading a table

Open version `version` of the Iceberg table. Its row count must equal
`rows`. For each data file: read its footer (`fs.File`, as the binder
does), map each table column to the Parquet column whose field id is the
column's position + 1 (`parquet.Column.field_id`, new), and push the
file's rows through `exec.scan.push` with the SQL types of the Iceberg
types into a sink that converts (D5) and adds each batch to an
`exec.insert.Insert` over the table's own key indexes, as replay does. A
missing field id, a duplicate key or a NULL in a `NOT NULL` column is
damage (`io`, naming the table). Memory: through the database's
accounting allocator, as replay's.

### D10. Replay after a checkpoint

`replay` takes the loaded snapshot, the largest id seen and the
catalog's `commit` `C`. Records numbered up to `C` are skipped without
decoding (a crash between steps 3 and 4 of D6 leaves them); the first
record must be numbered at most `C + 1`, then numbers increase by one,
and the first one applied must be `C + 1`. A gap is damage. `next_id` is
the larger of the catalog's `next_id` and one more than the largest id
replayed.

### D11. `CHECKPOINT`

A statement of one word (not reserved: read only as a statement's first
word, like `LOAD`), not bound and not part of a transaction, like `SET`;
it may run inside an open transaction and checkpoints what is committed
(DuckDB 2.0.1 allows it in a transaction too, tested). It returns no
columns. In memory it does nothing and succeeds (DuckDB, tested).
PostgreSQL's `CHECKPOINT` flushes its buffers to its data files and
needs a privileged role (from documentation); SQLite has `PRAGMA
wal_checkpoint` (from documentation).

### D12. Outside writers

A checkpoint commits with `retry = false`: if version `N + 1` exists, the
checkpoint fails with `io` and `table "<schema>.<name>" was changed by
another tool`, and rolls back. Startup checks as in D8.2. Both leave the
log untouched, so scratchdb's commits are never lost.

### D13. Codec: Snappy

The data files use the writer of `COPY ... TO`, which compresses with our
Snappy encoder (step 9). The open question "zstd encoder" said that this
step either writes LZ4 or brings the zstd decision forward; it does
neither: Snappy needs no new code, and every Iceberg reader reads it
(DuckDB also writes Snappy by default, from documentation). Step 18's
measurements decide LZ4 or zstd for table storage.

### D14. Tests

- SQL logic tests: the persistence files already restart databases;
  `restart` now checkpoints at close, so they cover the checkpoint and
  load paths. New `tests/slt/persistence/checkpoints.slt`: `CHECKPOINT`
  in memory, in a transaction, checkpoints between commits, every type
  (including `TINYINT` read back as `TINYINT`, intervals, lists),
  restart after several checkpoints.
- Storage unit tests (`src/storage/tests.zig`, files needed): the files
  a checkpoint leaves; the log truncated; a crash between checkpoint
  steps (simulated by copying the directory before the catalog file is
  written, or by writing an extra metadata version with the marker);
  an outside version (without the marker) failing the open and a
  checkpoint; a format-1 directory upgraded; the automatic threshold
  (session test with a lowered threshold); replay skipping records up to
  the catalog's commit; a damaged catalog file.
- Conformance: the `iceberg` suite checkpoints a data directory with
  every type through the CLI and reads its table with pyiceberg and
  DuckDB's `iceberg_scan`.

### D15. What implementation revealed

- **Row order across checkpoints.** A new Iceberg version lists its new
  manifest first, so the data files of a table come back newest first.
  Loading sorts them by their sequence number (`DataFile.sequence_number`),
  which keeps the order rows were inserted in (a later `row_number() OVER
  ()` sees the same rows in the same positions).
- **Moved data directories.** Iceberg metadata holds absolute paths.
  `iceberg.Table` remembers where its metadata says it lives
  (`moved_from`) and maps every path under that prefix to where it was
  opened, so a data directory that was moved or copied still loads.
- **A stale version hint.** `version-hint.text` may name a version a
  rollback removed (a crash between deleting it and rewriting the hint);
  `newestVersion` then falls back to listing the metadata directory.
- **Files.** Writing and loading tables share `storage/tables.zig` (no
  separate `load.zig`); the catalog file (`storage/catalog_file.zig`) is
  the source of every column's SQL type, the table properties only a
  copy for other tools.
- **Outside versions.** The error (`io`) names the table and the
  version: `table "public.t" was changed by another tool: its Iceberg
  version N was not written by scratchdb`, with the hint that other
  tools may read scratchdb's tables but not write them.
- **Damaged locations.** The catalog file's table locations must be
  relative paths under `tables/` without `.` or `..` components (else
  the file is damaged), so a rollback never deletes outside the data
  directory. A fuzz test mutates catalog files.

## Risks / Trade-offs

- [Loading everything at startup] → Startup time grows with the data;
  the same as replaying the log today, but reading Parquet is faster
  than decoding the log. Step 14 reads on demand.
- [A checkpoint holds the database's lock while it writes] → Statements
  wait during a checkpoint. With 16 MiB of log a checkpoint writes about
  that much; acceptable until background checkpoints exist.
- [Orphan files after failed or interrupted checkpoints and dropped
  tables] → Disk use grows until 10.2.2.3.
- [Metadata grows by one snapshot per checkpoint] → Expiry in 10.2.2.3.
- [Lists are opaque to other readers] → Until step 11.

## Migration Plan

Format-1 directories are upgraded on open (D2).

## Open Questions

None.
