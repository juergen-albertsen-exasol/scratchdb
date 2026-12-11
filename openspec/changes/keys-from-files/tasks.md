## 1. Tests first

- [ ] 1.1 SQL logic tests `tests/slt/persistence/stored_keys.slt`: "A checkpointed key is refused", "Keys of checkpointed rows hold no memory", "Deleted and changed stored keys are free", "Upserts and MERGE against stored keys", "NULLs in stored UNIQUE keys", "Loads into a table with a key", "A concurrent commit stored by a checkpoint" (sessions `a` and `b`), each across `restart` where the scenario says so
- [ ] 1.2 Session test in `src/session/session.zig`: "Inserts read only the row groups of their keys" (`exec.stored.test_groups_read`)
- [ ] 1.3 Zig tests in `src/exec/stored.zig` or `keycheck.zig`: a range outside a row group's statistics skips it; `REAL`/`DOUBLE` keys get no range
- [ ] 1.4 Existing tests that rely on opening reading key columns or on indexes over all rows still pass (`tables_from_files.slt`, `streaming_loads.slt`, `deletion_vectors.slt`, transactions)

## 2. Implementation

- [ ] 2.1 `src/exec/stored.zig`: `Reading.ranges` and the row-group skip in `pushRun` (D2)
- [ ] 2.2 `src/exec/keycheck.zig`: `scan` and `checkStored` over a version's stored segments (D2)
- [ ] 2.3 `src/exec/table.zig`: `buildKeys` over held segments only, `indexHeld` (D1)
- [ ] 2.4 `src/exec/insert.zig`: `checkStored` at the end of a statement, stored hits per batch for `ON CONFLICT DO NOTHING` (D3)
- [ ] 2.5 `src/session/session.zig`: inserts call the check; `publishRewrite` probes stored rows when keys may be new; loads recorded in the transaction (D3, D4, D5)
- [ ] 2.6 `src/session/transaction.zig`: the commit checks against stored rows committed since `base`, `addRows` without adding stored keys, rebuild after loads (D5)
- [ ] 2.7 `src/storage/checkpoint.zig`, `tables.zig`, `replay.zig`: indexes over held rows after a checkpoint, at opening and in replay (D1)

## 3. Docs

- [ ] 3.1 `AGENTS.md` (engine notes: keys of stored rows), `ARCHITECTURE.md`, `ROADMAP.md` (14.5.2 done, next step; bloom filters for key checks as an open item)

## 4. Verification

- [ ] 4.1 `zig build check` passes
- [ ] 4.2 `openspec validate keys-from-files --strict` passes
