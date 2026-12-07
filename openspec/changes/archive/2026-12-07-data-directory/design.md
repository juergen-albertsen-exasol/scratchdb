## Context

This is step 10.2.2.1 of `ROADMAP.md`, the first of three sub-steps of
persistent tables (split on 2026-12-07). It makes every commit durable
through a write-ahead log in a data directory, and replays the log at
startup. Checkpoints into Iceberg (10.2.2.2) and cleanup of their files
(10.2.2.3) follow.

The code it builds on:

- **Catalog snapshots** (`exec/catalog.zig`, design D1 of transactions):
  the catalog is an immutable, reference-counted `Snapshot` of `Schema`s
  (each with an `id` that copies keep), each holding `Entry`s: a
  `TableEntry` (a `*Table` and its `*Version`) or a `*View`. A change
  builds a new snapshot that shares what it did not change.
  `Database.current` is the last committed snapshot.
- **Tables** (`exec/table.zig`): a `Table` holds columns, defaults as SQL
  text, keys with their committed `hash.GroupTable` index, and `committed`.
  Its rows are an immutable `Version`: a list of `Segment`s of up to
  `batch_size` rows in the executor's vector layout, each with its own
  arena. Within a table, a newer version only ever extends an older one,
  since there is no `UPDATE`/`DELETE` before step 10.3.
- **Commit** (`session/transaction.zig`, design D5 of transactions):
  `Transaction.commit` merges `work` onto the current snapshot (fast path
  when nothing was committed meanwhile), checks and adds private keys
  (`mergeKeys`), marks created tables `committed`, and returns the next
  snapshot. `Database.commit` publishes it. Everything runs under
  `Database.lock`, so commits happen one at a time.
- **Opening** (`session/session.zig`): `Database.init` cannot fail and
  returns the database by value. The pitfall "`Database` is returned by
  value" forbids capturing `&db.accounting` inside it.
- **SQL logic tests** (`src/slt/`): a fresh in-memory database per file,
  named sessions, a per-file directory `$__TEST_DIR__` (substituted after
  `control substitution on`).

Decided before proposing: the data directory and its lock (2026-12-02,
"Opening a database"); a write-ahead log synced per commit, with
checkpoints later (2026-12-02, "Durability of small writes"); the split
(2026-12-07). Decided while proposing (2026-12-07): plain `fsync` (D9),
and refusing a non-empty directory that is not scratchdb's (D2).

## Goals / Non-Goals

**Goals:**
- A commit is durable when it returns, all of it or nothing, and replays
  exactly: the same schemas, tables, rows, keys, views and identities.
- The log records what changed, not the statements that changed it, so
  replay never re-runs a query, reads a file or calls the clock.
- One-row commits cost one small write and one `fsync`. Reads cost
  nothing new.
- The log format and the replay are the base step 10.2.2.2 builds
  checkpoints on: identities that last (table ids), and records that can
  be replayed after a checkpoint.

**Non-Goals:**
- Checkpoints, log truncation and Iceberg files (10.2.2.2); cleanup of
  their files (10.2.2.3).
- Parallel log writes or group commit: commits are serialized by the
  database's lock anyway.
- Power-loss safety on macOS (D9).
- Persisting settings and loaded extensions (steps 12 and 23).

## Decisions

### D1. A module `src/storage/`

The data directory, its lock, the log (writer and reader), the encoding of
changes and rows, and replay go into a new directory `src/storage/`
(root `src/storage.zig`). It imports `types` and `exec`: it reads and
builds snapshots, tables and segments. `session` imports it. The import
order becomes `types` ← … ← `exec` ← `storage` ← `session`.

Step 10.2.2.2's checkpoints join it there, importing `iceberg`.
Alternatives: inside `session/` (it would mix file formats into the
session layer, and `session` is already the largest module); inside `exec/`
(`exec` executes plans; files of the database are not plans).

### D2. The directory: three files, set up in a safe order

```
<data-dir>/
  scratchdb.format   "scratchdb data directory\nformat 1\n"
  scratchdb.lock     the holder's process id, flock'd while open
  scratchdb.wal      write-ahead log (D5)
  (later: tables/ in 10.2.2.2, scratchdb.toml in step 12)
```

Opening (`storage.Directory.open`):
1. Create the directory with its parents (`createDirPath`), then open it.
   Resolve the absolute path (`realPath`) for `data_dir` and messages. A
   path that is a file fails here.
2. If `scratchdb.format` is missing, the directory must hold nothing
   except `scratchdb.lock` and `scratchdb.wal` (left by a setup that
   stopped in step 4). Otherwise it fails with `not a scratchdb data
   directory`, before anything is written.
3. Create or open `scratchdb.lock` and `tryLock(.exclusive)` it (D3).
4. Under the lock, check `scratchdb.format` again (another process may
   have set the directory up meanwhile). If it is still missing, write an
   empty `scratchdb.wal` (header only, D5) and sync it. Then create
   `scratchdb.format` through `createFileAtomic` and `link`, and sync the
   directory. The marker comes last, so it means "set up completely".
5. Read the format version. A version above 1 is `newer`; a missing or
   unreadable line is `damaged`.

Each format change bumps the version. Until a migration exists, an older
version fails with a message naming both versions. There is only version 1
today.

Rejected: using any directory as ClickHouse does (decided 2026-12-07);
one file for the whole database, as DuckDB and SQLite do (step 10.2.2.2
needs Iceberg table directories, and `ROADMAP.md` decided a directory).

### D3. The lock: `flock` on `scratchdb.lock`

`std.Io.File.tryLock(.exclusive)` is `flock` on POSIX and `LockFileEx` on
Windows. A `flock` belongs to the open file description, so a second open
in the same process is refused too (checked on macOS). A crashed process
releases it, so a stale lock file means nothing. After locking, the file is
truncated and the process id written to it (`std.c.getpid`: every release
target links libc). A refused open reads the file for the holder's id and
names it. If the file is empty because the holder has only just locked it,
the message says `in use by another process` without an id.

The lock is held by an open file in `Database` and released by
`Database.deinit`, which closes it.

Rejected: an `O_EXCL` lock file (a crash leaves it behind, and then a
liveness check of the PID is needed, as PostgreSQL does); `fcntl` locks
(not exclusive within a process, and released when any descriptor of the
file closes).

### D4. Opening is a second phase of `Database`

`Database.init` stays infallible and in memory. A new
`Database.openDirectory(db: *Database, path, *Diagnostic) error{Sql,
OutOfMemory}!void`, called on the database at its final address before any
session exists, opens the directory, takes the lock, and replays the log
into `db.current`. The snapshot it builds allocates through
`db.allocator()`, the accounting allocator. That is why this is a second
phase: `init` returns by value and must not capture `&db.accounting`. A
failure leaves the database in memory and empty; callers then `deinit` it.
`root.zig` exports nothing new beyond the method. `Database.data_dir: ?[]const u8`
(owned, absolute) is what the `data_dir` setting shows.

Rejected: `Database.open` returning a `*Database` on the heap (changes
every caller and test that holds a `Database` by value, for one option).

### D5. The log records the difference between snapshots

A commit's record is the difference between `db.current` and the snapshot
it publishes, after the merge (`storage.changes(old, next)`), computed the
way `catalog.merge` compares snapshots:
- schemas by `id`: created (with all its entries as creates), dropped;
- in a schema present in both and not pointer-equal, entries by name:
  created, dropped, replaced (a different `Table`/`View` object: a drop
  and a create), or the same `Table` with a longer version (rows appended:
  the rows from the old version's count on).

Because the difference is taken after the merge and rebase, it is exactly
what became current, whatever the transaction's base was. A transaction
that creates and drops the same table, or a statement that changed
nothing, gives an empty difference, which is not written.

Change kinds (one tag byte each):

| Change | Body |
|---|---|
| `create_schema` | schema id, name |
| `drop_schema` | schema id |
| `create_table` | schema id, table id, name, columns (name, type, not null), defaults (optional SQL text), keys (primary, column indexes) |
| `create_view` | schema id, name, query text, column names |
| `drop_entry` | schema id, name |
| `insert` | table id, rows (D6) |

**Table ids.** `Table` gets an `id: u64` from `Database.next_id`, the
counter schemas already use, assigned when the table is created. It is
logged with `create_table` and restored by replay, which sets `next_id` to
one more than the largest id it saw. `insert` addresses a table by id, so a
table renamed later (no `ALTER` yet) or replaced keeps an unambiguous
target. Step 10.2.2.2 names table directories `<table>-<id>` with it
(`ROADMAP.md`, "Table directories").

Rejected:
- **Logging SQL statements.** Replay would re-run them: `now()` gives
  another time, Parquet files may have changed or gone, extension
  functions may not be loaded, and a `CREATE TABLE ... AS` over a large
  query would run again at every start.
- **One record per statement with commit markers.** Statements of a
  rolled-back transaction would be written and then ignored, and a
  failed statement inside a transaction would need undo records.
- **Logging the transaction's own change list** (base → work): after a
  merge, the rows that became current are rebased onto other commits'
  rows. The difference after the merge is what replay must rebuild.

### D6. Record and row encoding

The file starts with an 8-byte header, `SDBWAL` and the format version as
`u16` little-endian. A record:

```
u64 length of payload   u32 CRC-32 of payload   payload
payload: u64 commit number (1, 2, ... ), u32 change count, changes
```

Integers are little-endian. Strings are a `u32` length and the bytes. A
type is its tag byte plus parameters: a decimal's precision and scale, a
list's element type (recursively). `SqlType.added` cannot reach a table
yet, because extensions cannot add types before step 23. The encoder
returns `internal` if it sees one.

Rows of an `insert` are column-major, in chunks of at most `batch_size`
rows (so replay decodes chunk by chunk into segments). Each chunk is a
`u32` row count, then per column:
- the validity bitmap (`ceil(n/64)` words);
- fixed-width values (`boolean` as bytes, `i8` … `i128`, `f32`, `f64`) as
  their little-endian bytes. On little-endian hosts (every release
  target) that is a `memcpy`, and a comptime check fails the build
  otherwise;
- strings: `n` `u32` lengths, then the bytes back to back;
- intervals: months `i32`, days `i32`, microseconds `i64`;
- lists: `n` `u32` sizes, then the child column encoded the same way, with
  the sum of the sizes as its row count (NULL rows have size 0).

CRC-32 (`std.hash.Crc32`) detects torn writes and bit flips; the log is
not a defense against tampering.

Rejected: Parquet pages (needs a footer per record and our encoder's
overhead for one-row inserts); Arrow IPC (comes with step 16, and has more
framing than the log needs; it can replace this later if it pays off).

### D7. Writing a commit

`storage.Log.append(changes)` runs under the database's lock:
1. Remember the file length `L`.
2. Stream the payload through a buffered writer at `L + 12`, computing the
   CRC and length as it goes, so a large `CREATE TABLE ... AS` is never
   held twice in memory.
3. Write the 12-byte record header at `L`.
4. `fsync` the file.

On any failure, it cuts the file back to `L` (`setLength`) and syncs it.
If that fails too, the log is marked broken: every later `append` fails
with `io` and `scratchdb.wal` until the database is opened again. Reads
keep working.

The order in `Database.commit` changes, so that nothing that can fail
comes after the log write:
1. `Transaction.commit` merges and checks keys, then adds the private keys
   to the committed indexes. It returns the next snapshot and the marks
   that undo the additions (`GroupTable.truncate`, as `mergeKeys` does on
   its own failure today), but does not yet mark tables `committed`.
2. If the database has a log: compute the difference (D5) and `append`.
   On failure, undo the keys, release the next snapshot, and fail with
   `io`. The transaction is over, as after a `conflict`.
3. Mark created tables `committed`, publish the snapshot (both cannot
   fail).

The difference is computed only when there is a log, so in-memory
databases pay nothing.

### D8. Replay

`Directory.open` calls `storage.replay`, which reads the log front to back
in two passes per record, both through positional reads:
1. Read the header. If the record would extend past the end of the file,
   or its header is cut off, this is a **torn tail**. So is a CRC mismatch
   in a record that reaches exactly the end of the file. Stop.
2. Check the CRC over the payload, streaming. A mismatch in a record
   followed by more bytes is **damaged**: fail the open.
3. Decode the payload, streaming again, and apply each change to the
   snapshot being built:
   - schemas and views through the snapshot builders the DDL uses
     (`Snapshot.with`, `withEntry`);
   - `create_table` through `Table.create`, with the logged id and
     `committed` set;
   - `insert` decodes each chunk into a new `Segment` (the partly filled
     last segment is refilled, as `table.extend` does) and adds the keys
     with `findOrInsert`. A duplicate key means the log is damaged.
   Any decoding error (an unknown tag, a length beyond the payload, an id
   that names nothing) fails the open as damaged.
4. After a torn tail, cut the file back to the last complete record and
   sync it.

Commit numbers must increase by one. A gap is damaged. Replay builds one
snapshot and publishes it as `db.current`. Memory goes through the
accounting allocator, as inserts' does.

### D9. Syncing: plain `fsync`

`std.Io.File.sync` is `fsync` on POSIX (decided 2026-12-07). On macOS,
`fsync` does not flush the drive's cache, so a commit survives a crash
of scratchdb or the OS, but perhaps not a power cut. Measured on an Apple
silicon Mac, one 200-byte append plus sync: `fsync` 27 µs, `F_BARRIERFSYNC`
0.5 ms, `F_FULLFSYNC` 4.3 ms. DuckDB 2.0.1 commits a one-row insert in
about 230 µs and SQLite with `synchronous=FULL` in about 78 µs (both
tested), so neither uses `F_FULLFSYNC`. A setting for full flushes can come
with step 12 if anyone needs it.

New files and the marker also need their directory synced (step 4 of D2).
If `std.Io` offers no directory sync, open the directory as a file and
`fsync` it (POSIX). Only setup needs it: the log file exists from setup on.

### D10. The `data_dir` setting

`settings.Setting` gets `data_dir`, read-only. `find` matches it
case-insensitively, and `value` reads `Database.data_dir`, which is SQL NULL
when the database has none, so `value` gets the database. `SHOW data_dir`
then needs a NULL value column, a first for `SHOW`. `SET`, `SET GLOBAL`
and `RESET` fail with `binding`: `data_dir is read-only: it is set when
scratchdb starts (--data-dir)`.

### D11. The CLI

`src/cli/run.zig` parses `--data-dir <dir>` and `--data-dir=<dir>`. `main`
passes `SCRATCHDB_DATA_DIR` from `init.environ_map` in `run.Io` (an empty
value counts as unset), and the option wins. `runScript` and the shell
open the database through one helper, `openDatabase`, which calls
`openDirectory` when a directory is given. On failure it prints the
failure as "Error output" does and returns exit code 1. The usage text
names `--data-dir` and `SCRATCHDB_DATA_DIR`.

### D12. SQL logic tests: `load` and `restart`

Two new records, named as in DuckDB's sqllogictest runner:
- `load <path>`: ends every session of the file's database, closes it, and
  opens a new one with the data directory `<path>`. `$__TEST_DIR__` in
  the path is always substituted, so a file's directories go under its
  per-file directory and are deleted after it.
- `restart`: ends every session, closes the database, and opens the same
  directory again (or a fresh in-memory database without one). This is a
  clean shutdown, with open transactions rolled back. A crash is tested in
  Zig unit tests (D13).

`Engine.VTable.reset` gets a `data_dir: ?[]const u8`. A failed open fails
the record and the file's remaining records run against a fresh in-memory
database. Opening failures that a scenario expects are unit tests, since
SQL logic tests cannot put files into a directory.

### D13. Tests

- SQL logic tests (`tests/slt/persistence/`) for every scenario that is
  SQL plus restarts: tables, schemas and views, drops and replacements,
  only committed changes (named sessions), whole transactions, merged
  concurrent transactions, every type, list columns, large inserts,
  settings and extensions not restored, a new directory, `data_dir` in
  memory and read-only.
- Zig unit tests in `src/storage/` for what needs files or failures: a
  foreign directory, a newer format, a path that is a file, a setup that
  stopped before the marker, a second open in the same process, open after
  close, a torn tail (cut 5 bytes, cut inside the header, a CRC mismatch
  at the end), a damaged record (byte flipped in the first of two), a
  commit-number gap, and an injected write failure (a test-only hook in
  `Log` that fails the next `append`'s write, and one that fails its
  cut-back too, for the broken state). Every type round-trips through the
  row encoding, including lists of lists and empty chunks. Fuzz tests feed
  mutated logs to replay: it must not panic or leak, only open or fail
  with `io`.
- Session unit test for the `transactions` scenario "A failed log write
  rolls back".
- CLI checks in `build.zig`: persistence between runs, the environment
  variable, the option winning, in memory with an empty variable, a
  foreign directory (exit 1), a missing value (exit 2). Each check works
  in its own directory under `.zig-cache`, removed first.

## Implementation notes

What implementation decided or changed (2026-12-07):

- **Replay inserts through the insert sink.** Step 3 of D8 does not
  build segments and keys by hand: each decoded chunk goes through
  `exec/insert.zig`'s `Insert` (new `Insert.add`) with the table's own
  key indexes (`private = null`), which refills the partly filled last
  segment and finds duplicate keys as a live insert does.
- **Paths in messages and in `data_dir`.** Errors name the path as given
  (`cannot open data directory "<path>": ...`, `scratchdb.wal in
  "<path>" is damaged: the record at byte <n> ...`); `data_dir` shows the
  absolute path (`realPath`).
- **`SET GLOBAL data_dir`.** The parser admitted `SET GLOBAL` only for
  `TimeZone`, so `SET GLOBAL data_dir = ...` was a syntax error; it now
  admits `data_dir` too, which fails as read-only, as the spec says.
- **`--data-dir=` with nothing after `=`** is a usage error like a
  missing value (exit 2); only the variable treats empty as unset.
- **`openDatabase`.** `cli/run.zig` creates and opens the database for
  `-c`, stdin and the shell; `shell.run` now takes the opened
  `*Database` instead of its options.
- **Where the tests live.** `storage` cannot import `session`, so the
  recovery and failed-write scenarios of D13 are Zig tests in
  `src/storage/tests.zig` over snapshots built there (a commit cut off,
  a cut inside a header, a checksum mismatch at the end versus in the
  first record, a commit-number gap, a failed write, a failed
  cut-back), plus `src/storage/log.zig` for the framing alone and
  `src/storage/directory.zig` for opening. Session tests in
  `src/session/session.zig` cover "A failed log write rolls back" (with
  the key index left as before: the same key inserts afterwards) and the
  broken log (reads and empty commits still work). The fuzz test of
  replay is in `src/storage/tests.zig`.
- **The CLI check "The option wins over the variable"** in `build.zig`
  sets the variable to a file (`build.zig`), which would fail the run if
  it were used; that `<tmp>/other` is not created is a unit test in
  `src/cli/run.zig`, which can look at the file system. The checks'
  directory `.zig-cache/cli-data-dir` is removed first by the program
  of `zig build clean` (Zig's build system has no step for it).
- **A known limit of torn-tail detection.** A length field damaged so
  that a record in the middle seems to extend past the end of the file
  looks like a torn tail, and the records after it are cut off. Telling
  the two apart needs a marker per record, which a checkpointed log of
  step 10.2.2.2 can bring if needed.

## Risks / Trade-offs

- [The log only grows until 10.2.2.2] → Startup replays everything ever
  committed, and the file holds every dropped table's rows. Fine for the
  step in between. 10.2.2.2 truncates it at checkpoints, and 10.2.2.1 alone
  is not a release.
- [A large `CREATE TABLE ... AS` is one large record] → Writing and
  replaying both stream, so memory stays at the table's own size plus a
  buffer. The `fsync` takes as long as the data takes to reach the disk.
- [A CRC mismatch in the last record is treated as torn, not damaged] →
  Bit rot in the newest commit would drop it silently. PostgreSQL treats
  an invalid record at the end of its WAL the same way (end of log). A
  fully written last record was acknowledged, so this loses at most that
  commit, and only on corruption.
- [macOS power loss can lose the last commits] → Documented in the spec;
  the same as DuckDB and SQLite defaults.
- [Views and defaults that call extension functions fail after a restart
  until `LOAD`] → As decided for extension persistence: `startup_extensions`
  in step 23.
- [Holding the database's lock during `fsync`] → Every commit waits for
  the one before it, about 30 µs each on a Mac. Reads also wait, since
  statements of a database run one at a time already (design D6 of
  transactions).
- [Little-endian `memcpy` of vectors] → All release targets are
  little-endian, and a comptime check guards the assumption.

## Migration Plan

None: databases without `--data-dir` behave as before, and there are no
data directories yet.

## Open Questions

None.
