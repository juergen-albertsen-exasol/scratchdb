## 1. Tests

- [x] 1.1 Test hook `Database.test_running` and a test helper that runs a statement in a session on a thread of its own, held in the hook until released, with a timeout that records a failure instead of hanging (design D6)
- [x] 1.2 Zig tests in `src/session/session.zig` for the query-execution scenarios "Other sessions' statements do not wait for a running query", "Two queries run together", "A query sees its own transaction's changes", "A failing query", "COPY TO runs at the same time" and "The memory limit with other sessions"
- [x] 1.3 Zig tests in `src/session/session.zig` for the persistence scenarios "CHECKPOINT waits for a running query" and "Automatic checkpoint put off while a query runs"
- [x] 1.4 Test in `src/server/tests.zig` for the flight-sql scenario "A running query does not hold up another client"

## 2. Implementation

- [x] 2.1 `Database.running`, `waiting`, `changed`; `leave` and `enter` (design D2); queries, the `SHOW` lists and `COPY ... TO` run their pipelines between them in `runInTransaction` and `copyTo`
- [x] 2.2 Checkpoints (design D3): the automatic one skipped while `running > 0`; `CHECKPOINT` and `DETACH` wait for `running == 0` with `waiting` counted
- [x] 2.3 `AccountingAllocator.refusals`; `Session.execute` reports the limit when it grew during the statement (design D4)
- [x] 2.4 `File.cache` written and read atomically; `spillOf` copies `temp_directory` into the statement's arena (design D2)

## 3. Docs and verification

- [x] 3.1 AGENTS.md: engine note 12 (transactions: the lock) and a new note on queries outside the lock; the session module's `//!` comment; ARCHITECTURE.md (how a statement runs, the lock; the "Where the planned parts attach" row of 16.2.1); ROADMAP.md: step 16.2.1 done at archive
- [x] 3.2 `zig build check` passes and `openspec validate concurrent-queries --strict` passes
