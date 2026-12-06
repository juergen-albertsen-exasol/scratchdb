## 1. Test tooling: named sessions (design D9)

- [x] 1.1 `src/slt/parser.zig`: a `session <name>` line before a record (in any order with `onlyif`/`skipif`) sets `Record.session`; a second `session` line before one record, or one before a control record, is an `InvalidFile` error naming the line. Unit tests in the parser.
- [x] 1.2 `Engine.VTable.execute` takes the session name; `SessionEngine` in `src/slt.zig` keeps named sessions of the file's database, created on first use and ended by `reset` (after task 4.1 adds `Session.deinit`; until then dropped). The fake engine in `runner.zig` records the name, and a runner unit test checks that records reach the named session in order.
- [x] 1.3 Document the `session` prefix under "SQL logic tests" in `AGENTS.md` and in the parser's `//!` comment.

## 2. Tests from the spec scenarios

Every file starts with `# spec: openspec/specs/<capability>/spec.md — <Requirement>`. Records carry no `onlyif` label: they fail until the feature exists.

- [x] 2.1 `git mv tests/slt/query-execution/transaction_statements.slt tests/slt/transactions/transaction_statements.slt` and rewrite it ("Transaction statements"): "Statements are accepted", "Autocommit outside a transaction". Also cover: lower-case and mixed-case keywords; `END WORK`, `ABORT TRANSACTION`; `end` and `abort` as column aliases and table names (`SELECT 1 AS end`, `CREATE TABLE abort (a INTEGER)`) still work.
- [x] 2.2 `tests/slt/transactions/commit_and_rollback.slt` ("Commit and rollback"): "ROLLBACK undoes inserts", "COMMIT keeps inserts", "Changes appear at once", "Empty transactions". Also cover: a rolled-back insert of more than 2,048 rows into a table whose last segment is partly filled, then a committed one (row counts and contents).
- [x] 2.3 `tests/slt/transactions/snapshot_isolation.slt` ("Snapshot isolation"): "Own inserts are visible", "Later commits of others are invisible", "Tables created by others after BEGIN are invisible", "Tables dropped by others stay readable", "The snapshot is taken at BEGIN". Also cover: a view created by another session after `BEGIN` is invisible; a view in the snapshot reads the transaction's own inserts into its table; a correlated subquery and a self-join over a table with the transaction's own rows.
- [x] 2.4 `tests/slt/transactions/keys.slt` ("Inserts and keys under concurrency"): "Concurrent inserts into one table", "Same key in two open transactions", "Key committed before the insert", "Own duplicate within a transaction", "A rolled-back key is free again", "NULL keys never clash". Also cover: a composite `UNIQUE` key clashing at commit, with the message naming both columns; two keys on one table where only the second clashes at commit.
- [x] 2.5 `tests/slt/transactions/ddl.slt` ("Transactional DDL"): "ROLLBACK undoes CREATE", "ROLLBACK undoes DROP and REPLACE", "Uncommitted DDL is invisible to others", "Name checks see the transaction's own catalog". Also cover: `CREATE TABLE ... AS` and `DROP SCHEMA ... CASCADE` rolled back; `DROP VIEW` rolled back; inserting into a table created in the same transaction, then into it from another session after commit.
- [x] 2.6 `tests/slt/transactions/conflicts.slt` ("Conflicts"): "Two transactions create the same table", "Insert into a table dropped meanwhile", "Insert into a table replaced meanwhile", "Drop a table others inserted into meanwhile", "Create in a schema dropped meanwhile", "Drop a schema others created in meanwhile", "Unrelated changes do not conflict". Also cover: a table and a view of the same name created by two transactions (shared namespace); two transactions dropping the same view; after a conflict, `COMMIT` fails with `no transaction` and a new `BEGIN` works.
- [x] 2.7 `tests/slt/transactions/failed_statements.slt` ("Failed statements in a transaction"): "Earlier changes survive a failed statement", "Failed CREATE TABLE AS inside a transaction". Also cover: a failed `CREATE OR REPLACE TABLE ... AS` inside a transaction keeps the transaction's earlier version of the table; a failed insert whose key was free leaves that key insertable by a later statement of the same transaction.
- [x] 2.8 `tests/slt/transactions/state_errors.slt` ("Transaction state errors"): "BEGIN twice", "COMMIT and ROLLBACK without a transaction".
- [x] 2.9 `tests/slt/transactions/options.slt` ("Transaction options are rejected"): "Options and savepoints". Also cover: `BEGIN READ WRITE`, `START TRANSACTION ISOLATION LEVEL REPEATABLE READ`, `BEGIN DEFERRABLE`, `RELEASE s`, `ROLLBACK TO s` inside an open transaction (it stays open: a later `COMMIT` succeeds).
- [x] 2.10 `tests/slt/transactions/settings.slt` ("Settings and extensions are not transactional"): "SET survives ROLLBACK". Also cover: `LOAD '__EXTENSION_DIR__/hello.sdbx'` inside a rolled-back transaction leaves its function callable.
- [x] 2.11 `tests/slt/query-execution/` (the files of "Categorized errors" and "Clock functions"): add the scenarios "Conflict" and "One instant per transaction"; also `SET TimeZone` inside a transaction changes `localtimestamp` but not `now()`.
- [x] 2.12 `tests/slt/table-storage/` (the file of "Snapshot reads"): add "Insert during a scan"; `tests/slt/catalog/` ("Shared database"): a table created inside session A's transaction is invisible to session B until `COMMIT`.
- [x] 2.13 Unit tests in `src/session/session.zig`: "Concurrent inserts lose nothing" (10 threads × 100 single-row inserts, count 1,000), "Concurrent transactions lose nothing" (8 threads × 50 transactions of two inserts, `(800, 800)`), "Ending a session discards its transaction"; each runs under `std.testing.allocator`, so a leak fails it.
- [x] 2.14 CLI check in `build.zig` ("A CLI script without COMMIT"): `scratchdb -c "BEGIN; CREATE TABLE t (a INTEGER); SELECT 1 AS one" --format csv` prints `one\n1\n` and exits with 0.

## 3. Catalog snapshots (design D1, D5)

- [x] 3.1 `exec/table.zig`: `Table` loses `current` and gets a reference count; `View` too. A helper builds a version of an old version plus rows taken from another version from a row offset on, refilling a partly filled last segment (D5 step 4). Unit tests: refill across a segment boundary, empty source, an exactly full last segment.
- [x] 3.2 `exec/catalog.zig`: `Snapshot`, `Schema` (with `id`), `Entry`, `TableEntry`; lookups (`resolve`, `find`, `findTable`) on a snapshot; copy-on-write builders that return a new snapshot for: create/replace/drop of a table or view, a new table version, create/drop of a schema. Releasing frees exactly what no snapshot shares. Unit tests with `std.testing.allocator` (no leaks, sharing of unchanged schemas).
- [x] 3.3 `Database`: `current: *Snapshot`, `next_id`, built lazily with `public`; `Database.deinit` releases it. Move every reader of `db.catalog` (session DDL functions, `Held.find`, tests) to snapshots, still in autocommit only. `zig build test` stays green: behavior unchanged.

## 4. Transactions (design D2, D3, D6, D7, D8, D11)

- [x] 4.1 `Session.deinit`; call it from `src/cli/run.zig`, `src/cli/shell.zig`, the SLT engine and every unit test that opens a session.
- [x] 4.2 `types.Category.conflict`; handle it in every switch over `Category`.
- [x] 4.3 Parser and AST: `ast.Transaction` (`begin`, `commit`, `rollback`, `unsupported` with what was named); none of the words reserved. Parser unit tests and fuzz seed inputs (`BEGIN`, `END WORK`, `ROLLBACK TO SAVEPOINT s`, `START TRANSACTION READ ONLY`).
- [x] 4.4 `session/transaction.zig` (a file in `src/session/`): `Transaction` with `base`, `work`, the change log and `now`; begin, statement mark/restore, rollback. `runStatement` runs every statement in the session's transaction or a one-statement one; `Held.find` and the DDL functions use `work`; the clock comes from the transaction.
- [x] 4.5 Inserts against `work` (D2): `exec/insert.zig` builds on the table entry's version in `work` and publishes into a new `work`; private key indexes with marks (D4); committed index checked with `find`.
- [x] 4.6 Commit (D5): fast path, validation of every change with `conflict` messages naming the object and `concurrent`, private key check, rebase, publish. Unit tests in `catalog.zig`/`transaction.zig` for every conflict rule.
- [x] 4.7 `BEGIN`/`COMMIT`/`ROLLBACK` in `runStatement`, the state errors, the `unsupported` forms (`binding`), and statement-level rollback of failed statements.
- [x] 4.8 `Database.lock` around `Session.execute` and `Session.deinit` (D6); document the thread-safe backing allocator in `Database.init`; debug-build session count checked in `Database.deinit`.
- [x] 4.9 Add `transactions` to `SessionEngine.supported` in `src/slt.zig` and remove the `onlyif transactions` lines; run `zig build test` until every test of group 2 passes.

## 5. Conformance and docs

- [x] 5.1 `zig build conformance -- sqlite`: no new failures; lower any known-failure counts that improved.
- [x] 5.2 `AGENTS.md`: capability `transactions` in the "Rules" list; "Engine notes" (snapshots, transactions, the lock, commit) and a pitfall for anything implementation reveals; `transactions` label removed from the pending label list; "SQL logic tests" mentions `session`. `openspec/config.yaml`: capability name. `ARCHITECTURE.md`: memory and lifetimes (snapshots), how a statement runs (transaction, lock), and step 8.3 under "Where the planned parts attach". Module `//!` comments of `table.zig`, `catalog.zig`, `insert.zig`, `session.zig` (they say "step 8.3 changes that").
- [x] 5.3 `README.md`: transactions in the feature list with a short example.

## 6. Verification

- [x] 6.1 `openspec validate transactions --strict` passes.
- [x] 6.2 `zig build check` passes.
