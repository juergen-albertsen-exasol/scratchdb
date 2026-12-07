## 1. Tests first

- [x] 1.1 `tests/slt/table-storage/upsert_do_nothing.slt`: every scenario of "Insert or skip on conflict"
- [x] 1.2 `tests/slt/table-storage/upsert_do_update.slt`: every scenario of "Insert or update on conflict"
- [x] 1.3 `tests/slt/table-storage/insert_or.slt`: every scenario of "INSERT OR IGNORE and INSERT OR REPLACE"
- [x] 1.4 `tests/slt/transactions/upserts.slt` (named sessions): every scenario of "Upserts under concurrency"
- [x] 1.5 `tests/slt/persistence/durable_commits.slt`: upserts (updating and inserting) survive a restart, with and without a checkpoint (test only: the log and checkpoint rules are step 10.3.1's)
- [x] 1.6 Parser tests (`src/sql/parser.zig`): `ON CONFLICT` with and without target, `DO NOTHING`, `DO UPDATE SET ... WHERE`, `DEFAULT`, `AS alias`, `INSERT OR IGNORE`/`OR REPLACE`, a query source before `ON CONFLICT`; `OR REPLACE ... ON CONFLICT` and `INSERT INTO t x` are syntax errors; `conflict`, `excluded`, `nothing` stay names
- [x] 1.7 Unit test in `src/exec/insert.zig`: skip mode keeps the first of repeated arbiter keys across batches and rows, skips committed keys, still fails on a non-arbiter key, and leaves no keys of skipped rows in the indexes

## 2. Parser and binder

- [x] 2.1 `ast.Insert`: `alias`, `or_action`, `on_conflict` (target, `nothing` or `update` with assignments and condition); parse them (D1)
- [x] 2.2 `binder.bindInsert`: arbiter keys from the target (D2), `OR IGNORE`/`OR REPLACE` expansion (D7)
- [x] 2.3 `binder` `DO UPDATE` plan: `excluded` derived table, target with positions, left join on the key, `CASE` projections, the filter (D5)

## 3. Execution

- [x] 3.1 `Insert` skip mode (D4)
- [x] 3.2 `Dml` kind `upsert`: new rows, repeated positions and repeated new keys fail (D3, D5)

## 4. Session

- [x] 4.1 Run `DO NOTHING` through the insert sink; `DO UPDATE` through the DML sink, then the insert path or rewrite + appended rows + rebuilt keys (D6)

## 5. Docs

- [x] 5.1 `AGENTS.md` engine notes, `ARCHITECTURE.md`, `README.md`, `ROADMAP.md`; `tests/conformance/sqlite/known-failures.txt` if `INSERT OR REPLACE` files improve

## 6. Verification

- [x] 6.1 `zig build check` passes
- [x] 6.2 `openspec validate upserts --strict` passes
