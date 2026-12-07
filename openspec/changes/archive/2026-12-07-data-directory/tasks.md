## 1. Test tooling: `load` and `restart` (design D12)

- [x] 1.1 `src/slt/parser.zig`: records `load <path>` (rest of the line; empty is an `InvalidFile` error naming the line) and `restart`, in the `scratchdb` dialect only; `onlyif`/`skipif` may precede them, `session` may not. Parser unit tests.
- [x] 1.2 `src/slt/runner.zig`: `Engine.VTable.reset` takes `data_dir: ?[]const u8`; `load` substitutes `$__TEST_DIR__` always and calls it with the path, `restart` with the last path (null: in memory); a failed open is a failed record, followed by a fresh in-memory database. The fake engine records the calls; a runner unit test checks `load`/`restart` order and the substitution.
- [x] 1.3 `src/slt.zig` `SessionEngine.reset`: ends every named session, deinits the database, initializes a new one and calls `openDirectory` when a path is given (until task 5.1 exists: a stub that fails with `not supported yet`, so tests fail rather than pass vacuously).
- [x] 1.4 Document `load` and `restart` under "SQL logic tests" in `AGENTS.md` and in the parser's `//!` comment.

## 2. Tests from the spec scenarios

Every file starts with `# spec: openspec/specs/<capability>/spec.md — <Requirement>`. Records carry no `onlyif` label: they fail until the feature exists. Each file uses its own directory under `$__TEST_DIR__`.

- [x] 2.1 `tests/slt/persistence/durable_commits.slt` ("Durable commits"): "Tables survive a restart", "Schemas and views survive a restart", "Drops and replacements survive a restart", "Only committed changes survive" (session `b` left open across `restart`), "A transaction survives as a whole", "Concurrent transactions survive merged", "Large inserts survive a restart". Also cover: two restarts in a row; an insert after a restart into a table whose last segment was partly filled, then another restart (row order and count); `CREATE TABLE IF NOT EXISTS` of an existing table and an empty transaction write nothing visible (the next restart shows the same contents); a table created and dropped in one transaction is gone after a restart.
- [x] 2.2 `tests/slt/persistence/types.slt` ("Durable commits"): "Every type survives a restart" (also `typeof` of every column after the restart), "List columns survive a restart" (and a list column inserted into after the restart).
- [x] 2.3 `tests/slt/persistence/not_restored.slt` ("Durable commits"): "Settings and extensions are not restored" (`LOAD '__EXTENSION_DIR__/hello.sdbx'`); also a view calling `hello` fails to bind after the restart with category `binding`, and works again after `LOAD`.
- [x] 2.4 `tests/slt/persistence/opening.slt` ("Opening a data directory"): "A new directory" (`load $__TEST_DIR__/a/b/db`), "An empty directory" (the database's own directory, set up by a first `load`, used again).
- [x] 2.5 `tests/slt/sql-admin/data_dir.slt` ("Data directory setting"): "In memory", "Read-only", and with `load`, the path ends with the loaded directory's name and starts with `/`. Extend the "Setting errors" file of "Session time zone" with `SHOW data_dir` succeeding where other names fail.
- [x] 2.6 Zig unit tests in `src/storage/` ("Opening a data directory", "One process per data directory", "Recovery after a crash", "Failed log writes"), each in a temporary directory, under `std.testing.allocator`: "A directory that is not scratchdb's" (contents unchanged afterwards), "A newer format", "A file instead of a directory", "A second open fails" (message with the process id), "Open again after closing", "A commit cut off at the end", "A damaged record" (file bytes unchanged afterwards), "A failed write is not committed". Also: a setup interrupted before the marker (only `scratchdb.lock` and `scratchdb.wal` present) opens; a cut inside a record header; a CRC mismatch in the last record (torn) versus in the first of two (damaged); a commit-number gap (damaged); a failed cut-back leaves the log broken (later commits fail with `io`, reads work).
- [x] 2.7 Session unit test in `src/session/session.zig` ("Commit and rollback"): "A failed log write rolls back".
- [x] 2.8 CLI checks in `build.zig` ("Data directory option"): "Tables persist between runs", "Environment variable", "The option wins over the variable", "In memory without either", "A directory that cannot be opened", "Missing value"; and the "Help" scenario now expects `--data-dir` and `SCRATCHDB_DATA_DIR`. Each check works in its own directory under `.zig-cache`, removed before it runs.

## 3. Table identities and commit order (design D5, D7)

- [x] 3.1 `exec/table.zig`: `Table.id: u64`, set by `Table.create` from the definition; `session.zig` assigns it from `Database.next_id` when a table is created (`CREATE TABLE`, `... AS`, `OR REPLACE`). Behavior unchanged; `zig build test` stays green.
- [x] 3.2 `session/transaction.zig`: split `commit` so that it returns the next snapshot plus the key marks, without marking tables `committed`; `Database.commit` finishes (marks, publishes) or undoes the keys (`GroupTable.truncate`) and releases the snapshot. Unit test: an undone commit leaves the committed indexes and `db.current` as before, and a later insert of the same key succeeds.

## 4. The `storage` module (design D1, D2, D3, D5, D6, D8, D9)

- [x] 4.1 `src/storage.zig` with the `//!` doc comment and exports; `build.zig` module wiring (`storage` imports `types`, `exec`; `session` imports `storage`); add `src/storage/` to "Repository layout" in `AGENTS.md` and to "Modules" (diagram and table) in `ARCHITECTURE.md`.
- [x] 4.2 `storage/changes.zig`: the difference between two snapshots (`changes(old, next)`) as a list of changes. Unit tests: schema created with entries, schema dropped, table created/dropped/replaced, view created/dropped, rows appended to an existing table (only the new rows), nothing changed (empty), a table created and filled in one commit.
- [x] 4.3 `storage/encoding.zig`: types, table definitions, views and row chunks (D6), writing through a `std.Io.Writer` and reading through a reader with bounds checks (a length beyond the payload is an error, never a panic). Round-trip unit tests for every type with NULLs, empty strings, lists (empty, NULL, NULL elements, lists of lists), a chunk of exactly `batch_size` rows and one of 0 rows.
- [x] 4.4 `storage/log.zig`: the file header, `append` (stream payload, write header, `fsync`, cut back on failure, broken state) with test-only failure hooks, and the reader (torn tail versus damaged, D8). Unit tests for the framing alone.
- [x] 4.5 `storage/replay.zig`: apply decoded changes to a snapshot (tables with their ids and `committed`, segments refilled, keys added, a duplicate key is damaged, unknown ids are damaged, commit numbers consecutive), and return `next_id`.
- [x] 4.6 `storage/directory.zig`: open or set up the directory in D2's order, the lock with the process id (D3), format version checks, directory sync; owns the lock file and the `Log`.
- [x] 4.7 Fuzz test: replay over mutated logs (seeds: a log of a create, an insert of every type and a drop; an empty log; a log with a torn tail) must return or fail with `io` and leak nothing.

## 5. Session, settings and CLI (design D4, D7, D10, D11)

- [x] 5.1 `Database.openDirectory`, `Database.data_dir`, the directory released in `deinit`; `Database.commit` computes the changes and appends them when there is a log (D7), failing with `io` and ending the transaction on a failed write. Export what `root.zig` needs.
- [x] 5.2 `session/settings.zig`: the read-only `data_dir` (`find`, `value` with SQL NULL, `SHOW` with a NULL value, the `read-only` error for `SET`, `SET GLOBAL` and `RESET`); update the module's `//!` comment.
- [x] 5.3 `src/cli/run.zig` and `src/main.zig`: `--data-dir`/`--data-dir=`, `SCRATCHDB_DATA_DIR` (empty is unset), the option first; `openDatabase` shared by `runScript` and the shell; open failures print as "Error output" does and exit 1; usage text.
- [x] 5.4 `zig build slt`, `zig build unit` and the CLI checks pass: every test of group 2 is green.

## 6. Docs

- [x] 6.1 `AGENTS.md`: "Engine notes" (opening a data directory, the commit path with the log, replay), pitfalls found while implementing; capability `persistence` in the list under "Rules". `openspec/config.yaml`: `persistence` among the capability names.
- [x] 6.2 `ARCHITECTURE.md`: the data directory node (no longer planned for the log), the commit path, where step 10.2.2.2 attaches.
- [x] 6.3 `README.md`: `--data-dir`, `SCRATCHDB_DATA_DIR`, what survives a restart, the macOS power-loss note.
- [x] 6.4 `design.md` of this change: record anything implementation changed.

## 7. Verification

- [x] 7.1 `zig build check` passes.
- [x] 7.2 `openspec validate data-directory --strict` passes.
