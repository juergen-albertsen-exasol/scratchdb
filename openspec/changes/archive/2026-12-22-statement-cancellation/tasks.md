## 1. Tests first

- [x] 1.1 `tests/slt/query-execution/cancelling_statements.slt` (query-execution "Cancelling statements": a query stopped by the timeout, a recursive CTE without end, parallel threads, a write that changes nothing, the transaction stays open; "Categorized errors": "Cancelled")
- [x] 1.2 `tests/slt/sql-admin/statement_timeout.slt` (sql-admin "Statement timeout setting": values and how they are shown, invalid values, session and global values, milliseconds in `current_setting`, a fast statement, setting statements not cancelled); `settings.slt` (sql-admin "Listing settings": `SHOW ALL`, sources and scopes); the typed-values table row is covered by "Milliseconds in `current_setting`" in `statement_timeout.slt`
- [x] 1.3 `src/exec/cancel.zig` unit tests (D1): first reason wins, a passed deadline becomes `timeout` for every later caller, no deadline never times out, `check` fails with `cancelled` and the timeout's message
- [x] 1.4 `src/session/session.zig` tests: waiting for the lock counts (query-execution "Waiting for the lock counts"); a streamed query whose consumer does not read fails with `cancelled` after its batches (D5); the config file key `statement_timeout = "2min"` (sql-admin "From the config file") and a TOML integer
- [x] 1.5 `src/server/tests.zig`: `cancelled` as `CANCELLED` and the session stays usable (flight-sql "Cancelled errors"); a stream read after its timeout ends with `CANCELLED` (flight-sql "A stream its client does not read")
- [x] 1.6 `src/session/settings.zig` unit tests of `parseTimeout` and `formatTimeout`

## 2. Cancellation

- [x] 2.1 `src/types/diagnostic.zig`: category `cancelled`; `src/server/flight_sql.zig` `statusOf` → `CANCELLED`
- [x] 2.2 `src/exec/cancel.zig` (D1, D3), exported from `src/exec.zig` and referenced in its test block
- [x] 2.3 `src/exec/pipeline.zig`: `Env.cancel`, `Exec.check`, checks in `Stage.push`, the `Checked` sink of `run`, `runRecursive` (D2); module doc comment; `src/exec/join.zig`: `Join.cancel` checked per buffer of candidate pairs (found while testing: a nested loop of 2,048 × 1,000,000 pairs per probe batch ran for minutes between stage checks)
- [x] 2.4 `zig build focus`

## 3. Setting and session

- [x] 3.1 `src/session/settings.zig`: `statement_timeout` (session scope, `Value.millis`, `View.statementTimeout`, `parseTimeout`, `formatTimeout`, `canonical`, typed `BIGINT`) (D4); `src/session/config.zig`: integer or string
- [x] 3.2 `src/session/session.zig`: the start time before the lock, the token in the statement arena, `Session.cancel`, `exec_env.cancel`, the check on entry to `runInTransaction`, a streamed query's buffer gets the token (D5, D6)
- [x] 3.3 `src/session/stream.zig`: `put` waits until the deadline and stops when the token says so (D5)
- [x] 3.4 `zig build focus`, `zig build slt -- cancelling`, `zig build slt -- sql-admin`

## 4. Docs and gate

- [x] 4.1 `README.md`: `statement_timeout` among the settings, the category `cancelled`
- [x] 4.2 `AGENTS.md`: Engine notes (a new item on cancellation; item 8 lists the setting), "Repository layout" `src/exec/` mentions the token
- [x] 4.3 `ARCHITECTURE.md`: cancellation in "How a statement runs" / push pipelines
- [x] 4.4 `ROADMAP.md`: step 19.1 in progress with the change's link, then done with the archive link; decisions 1 to 5 removed from the "Server limits" row once captured
- [x] 4.5 `zig build fmt`, then `zig build check` once; `openspec validate statement-cancellation --strict`
