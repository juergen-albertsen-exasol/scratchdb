## Why

Step 10.2.2.1 made every commit durable through a write-ahead log, but the
log only grows: startup replays everything ever committed, and the rows of
dropped tables stay in it forever. Step 10.2.2.2 (`ROADMAP.md`) writes the
log's contents into Iceberg tables in the data directory (Parquet files
and Iceberg metadata, the code of the step 10.1 spike) and then truncates
the log. Startup then loads tables from their Iceberg snapshots and
replays only the commits after the last checkpoint, and other tools
(DuckDB, pyiceberg, Spark) can read the tables as of the last checkpoint.

## What Changes

- **`CHECKPOINT`**: a statement that writes every table changed since the
  last checkpoint as Parquet data files and a new Iceberg snapshot, writes
  the catalog file, and truncates the log. Like `SET` and `LOAD`, it is not
  part of a transaction: it writes what is committed. In memory it does
  nothing, as in DuckDB (tested).
- **Automatic checkpoints**: after a commit that leaves the log at 16 MiB or
  more (DuckDB's default `checkpoint_threshold`, tested), and when a
  database closes cleanly. A failed automatic checkpoint does not fail the
  commit, which is durable in the log already.
- **Layout**: each table is an Iceberg table (format version 2) in
  `tables/<schema>/<table>-<id>/` (decided 2026-12-07), with `metadata/`
  and `data/`; schemas, views and the tables' locations, versions,
  defaults and keys are in the catalog file `scratchdb.catalog` (JSON). The
  directory format becomes 2; a format-1 directory of step 10.2.2.1 is
  upgraded when opened.
- **Types**: columns are stored as the nearest Iceberg type; each column's
  declared SQL type is kept in the table property `scratchdb.sql-types`
  (decided 2026-12-07), so `TINYINT` is `TINYINT` again after a restart.
  `INTERVAL` is stored as an Iceberg `string` holding scratchdb's interval
  text (decided 2026-12-07); list columns, which Iceberg tables get with
  step 11, are stored as `binary` in the log's encoding until then.
- **Parquet files**: written with our writer (Snappy, decided here; LZ4 or
  zstd waits for step 18's measurements), with Iceberg field ids, read
  back by field id.
- **Recovery**: a checkpoint cut off by a crash is rolled back at startup
  (its metadata files are removed; its rows are still in the log), and so
  is a checkpoint that fails while running.
- **Outside writers**: a new table version that scratchdb did not write,
  found at a checkpoint or at startup, is an error naming the table
  (decided 2026-12-07: other tools only read scratchdb's tables). The
  commits stay in the log.

**BREAKING:** none for users. Data directories of format 1 are upgraded
to format 2 when opened; an older binary then refuses them as newer.

SQL surface: the statement `CHECKPOINT`. The threshold is fixed at 16 MiB;
the setting `checkpoint_threshold` comes with step 12, which turns
settings into a table.

Non-goals:
- Removing files no snapshot needs (data files of failed checkpoints,
  directories of dropped tables), snapshot expiry: step 10.2.2.3.
- Tables larger than memory: tables are loaded completely at startup, as
  today; reading on demand comes with step 14's cache.
- Partitioned or sorted tables, Parquet write settings, LZ4/zstd.
- `ATTACH` (step 10.2.3); `UPDATE`/`DELETE` (step 10.3).
- Iceberg list types for list columns (step 11).

## Capabilities

### New Capabilities
None.

### Modified Capabilities
- `persistence`: checkpoints (`CHECKPOINT`, automatic, at close), the
  layout of tables and the catalog file, declared types, loading tables at
  startup, rolling back interrupted checkpoints, outside writers, the
  format upgrade.

## Impact

- `src/iceberg/`: table properties at creation, extra snapshot summary
  fields, a commit that does not retry (a checkpoint must create exactly
  the next version), list of table versions for the rollback.
- `src/parquet/`: the field id of each top-level column in `File.columns`.
- `src/storage/`: new `checkpoint.zig` (writing tables and the catalog
  file), `catalog_file.zig` (its JSON form), `load.zig` (reading tables
  back); `replay.zig` starts from a loaded snapshot and skips commits the
  catalog file holds; `directory.zig` format 2 and the upgrade. `storage`
  now imports `iceberg`, `parquet` and `fs`.
- `src/sql/`: the `CHECKPOINT` statement. `src/session/`: running it,
  automatic checkpoints after commits and at `Database.deinit`.
- `scripts/conformance.py`: the `iceberg` suite reads a checkpointed data
  directory with pyiceberg and DuckDB.
- Docs: `AGENTS.md` (engine notes, layout, imports), `ARCHITECTURE.md`,
  `README.md`, `ROADMAP.md`.
- No new dependency.
