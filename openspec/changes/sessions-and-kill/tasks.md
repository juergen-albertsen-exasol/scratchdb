## 1. Tests first

- [ ] 1.1 `tests/slt/sql-admin/sessions_and_queries.slt` (sql-admin "Sessions and running statements": the local session and its statement, idle sessions, start times, what a user sees)
- [ ] 1.2 `tests/slt/sql-admin/kill.slt` (sql-admin "Stopping statements and sessions": ending a session, unknown ids, the own session, other users' sessions, syntax, inside a transaction); `information_schema.slt` lists the two tables
- [ ] 1.3 `src/session/session.zig` tests: stopping a running statement (sql-admin "Stopping a running statement"); rows and memory of a streamed query that waits for its client (sql-admin "Rows and memory of a running statement"); a session ended while its statement runs
- [ ] 1.4 `src/server/tests.zig`: listed with its address, the token of a killed session, a stream of a killed statement (flight-sql "Sessions ended by KILL")
- [ ] 1.5 `src/sql/parser.zig` unit tests of `KILL`

## 2. Registry and counters

- [ ] 2.1 `src/exec/cancel.zig`: `rows`, `memory`, the thread-local `current`; `pipeline.Checked` counts rows; `parallel`, `workers`, `writes` tasks inherit `current` (D2)
- [ ] 2.2 `src/session/accounting.zig`: counts into `current.memory` (D2)
- [ ] 2.3 `src/session/activity.zig`: records, `Activity`, `snapshot`, `kill` (D1, D3, D5); exported and its tests referenced
- [ ] 2.4 `src/session/session.zig`: `Session.record`, `sessionFor`, registration in `session()`, `sessionAs`, `run`, `deinit`; statement records in `run` and `Query`; `killed` check in `run`; `in_transaction` (D1, D3, D5); `stream.Buffer.waiting` and `wake`

## 3. SQL

- [ ] 3.1 `src/sql/ast.zig`, `src/sql/parser.zig`: `ast.Kill` (D5)
- [ ] 3.2 `src/session/introspection.zig`: `sessions` and `queries` (D4); `Held.source`
- [ ] 3.3 `src/session/session.zig`: `KILL` in `runParsed` (D5)
- [ ] 3.4 `src/server/`: the client's address into `Registry.handshake`, `sessionFor`; a killed session's token refused (D6)
- [ ] 3.5 `zig build focus`, `zig build slt -- sql-admin`

## 4. Docs and gate

- [ ] 4.1 `README.md`: listing sessions and statements, `KILL`
- [ ] 4.2 `AGENTS.md`: an engine note on the registry and `KILL`; layout line of `src/session/`
- [ ] 4.3 `ARCHITECTURE.md`: sessions and statements in "How a statement runs" or "Errors"; step 19.2 out of "Where the planned parts attach"
- [ ] 4.4 `ROADMAP.md`: 19.2 in progress, then done; decisions 6 to 11 removed from the row once captured
- [ ] 4.5 `zig build fmt`, then `zig build check` once; `openspec validate sessions-and-kill --strict`
