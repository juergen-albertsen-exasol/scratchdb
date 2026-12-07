## Why

Everything scratchdb holds is lost when the process ends: tables, views and
schemas exist only in memory. Step 10.2.2 makes them survive restarts
(decided 2026-12-02: "Opening a database", "Durability of small writes"),
split on 2026-12-07 into three sub-steps. This first one, step 10.2.2.1,
makes every commit durable through a write-ahead log in a data directory,
and replays the log at startup. Step 10.2.2.2 then writes checkpoints as
Parquet files and Iceberg snapshots, and step 10.2.2.3 cleans up their
files. Durable commits come first because they decide what a commit
means. Checkpoints are an optimization of how a commit is stored.

## What Changes

- **`--data-dir <dir>`** for the CLI (`-c`, stdin and the interactive
  shell), and the environment variable `SCRATCHDB_DATA_DIR`. The flag wins
  over the variable, and an empty variable counts as unset. Without either,
  the CLI runs in memory as before.
- **Setting up and recognizing a directory:** a missing directory is
  created (with its parents), and an empty one is set up. The marker file
  `scratchdb.format` records the format version. An existing directory
  without the marker that is not empty is refused with category `io`
  (decided 2026-12-07, as PostgreSQL and DuckDB refuse what is not
  theirs). A marker naming a newer format than the binary knows is refused
  too.
- **One process per directory:** a lock file `scratchdb.lock`, held for
  as long as the database is open. A second database, in this process or
  another, fails with category `io` and a message naming the directory and
  the holder's process id, as DuckDB names it (tested). The lock is a
  `flock`, so a crashed process leaves no stale lock.
- **Durable commits:** every commit that changes the catalog is appended to
  the write-ahead log `scratchdb.wal` and synced (plain `fsync`, decided
  2026-12-07, as DuckDB and SQLite do, tested) before the commit returns.
  That covers `CREATE`/`DROP` of schemas, tables and views, `INSERT`, and
  `CREATE TABLE ... AS`, whether autocommitted or committed with `COMMIT`.
  A transaction's changes form one record, so it survives a crash whole or
  not at all. A commit whose log write fails fails with category `io`, and
  nothing of it becomes visible.
- **Recovery at startup:** the log is replayed into memory. This restores
  schemas, tables (rows, defaults, keys), views and identities. A record
  cut off by a crash at the end of the log was never acknowledged, so it is
  dropped and the log truncated. A damaged record before the end stops the
  open with category `io`, so data is never skipped silently.
- **`data_dir` is readable through SQL** as a read-only setting: `SHOW
  data_dir` and `current_setting('data_dir')` return the absolute path,
  or NULL in memory. `SET data_dir = ...` fails with category `binding` and
  a message containing `read-only` and `--data-dir`. This is the bootstrap
  settings pattern of the reference `sql-admin` spec.
- **SQL logic tests can restart a database:** `load <dir>` opens the
  file's database with a data directory, and `restart` closes every session
  and opens it again. Both commands are as in DuckDB's sqllogictest runner,
  with `$__TEST_DIR__` as the per-file directory.
- The log grows until step 10.2.2.2 brings checkpoints. Startup time is the
  time to replay it. Settings, `LOAD`ed extensions and results of `COPY ...
  TO` are not logged.

**BREAKING:** none. Without `--data-dir` nothing changes.

SQL surface: the read-only setting `data_dir` (`SHOW`, `current_setting`).
The data directory itself is process bootstrap, the one exception to
"everything through SQL". `CHECKPOINT` comes with step 10.2.2.2.

Non-goals:
- Checkpoints, Parquet and Iceberg files, truncating the log (10.2.2.2), and
  cleanup of table files (10.2.2.3).
- `serve` and its `--memory` rule (step 16); the TOML config file and
  persisted `SET GLOBAL` (step 12); `ATTACH` (step 10.2.3).
- Surviving power loss on macOS: plain `fsync` there does not flush the
  drive's cache (decided 2026-12-07). On Linux `fsync` does.
- Group commit, or concurrent commits writing the log in parallel: commits
  already run one at a time under the database's lock.
- Path resolution in stored text: a view over `'data.parquet'` reads the
  file relative to the working directory at query time, as today.
- Remembering `LOAD`: a view or default that calls an extension's function
  fails to bind after a restart until the extension is loaded again
  (`startup_extensions` comes with step 23).

## Capabilities

### New Capabilities
- `persistence`: opening a data directory (creating, recognizing, refusing
  foreign or newer ones), one process per directory, durable commits through
  the write-ahead log, recovery at startup, and what survives a restart.

### Modified Capabilities
- `cli-shell`: the `--data-dir` option and `SCRATCHDB_DATA_DIR`. A failure
  to open the data directory prints the error and exits with code 1.
- `sql-admin`: the read-only setting `data_dir`.
- `transactions`: "Commit and rollback" adds that a commit with a data
  directory is durable when it returns, and that a commit whose log write
  fails is rolled back with category `io`.

## Impact

- New module directory `src/storage/`: data directory, lock, log writer
  and reader, and the encoding of catalog changes and rows. It imports
  `types`, `exec` (tables, segments, catalog snapshots) and `fs`, and is
  imported by `session`.
- `session`: `Database.open` (fallible, with a data directory) next to
  `Database.init`. The commit computes the change between the current and
  the next snapshot, logs it, then publishes it. Startup replays the log.
- `exec/catalog.zig` and `exec/table.zig`: table identities, and building
  a snapshot from replayed changes (keys indexed as rows are restored).
- `openspec/specs/table-storage` and `transactions` Purposes: tables and
  commits survive restarts with a data directory (updated when archiving;
  no requirement of `table-storage` changes).
- `cli`: option parsing, the environment variable, open failures.
- `slt`: `load` and `restart` records; `SessionEngine` opens databases
  with a data directory.
- `root.zig`: the public API gains `Database.open` and its options.
- Docs: `AGENTS.md` (layout, engine notes, SQL logic test commands, the
  capability list), `ARCHITECTURE.md` (modules, the commit path, the
  data directory node), `README.md` (`--data-dir`), `openspec/config.yaml`
  (capability names).
- No new dependency: `std.Io` gives `flock`, `fsync` and file access, and
  `std.hash.Crc32` gives checksums.
