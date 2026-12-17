## 1. Tests first

- [ ] 1.1 Test client (`src/server/tests.zig`): `grpc.callMessages` for several request messages; helpers for `DoPut` (descriptor, schema and batches from the Arrow writer), `CreatePreparedStatement`, `ClosePreparedStatement`, prepared `GetFlightInfo`
- [ ] 1.2 Server test "statement updates" (spec "Statement updates"): update counts, query as an update, a failing update, several statements
- [ ] 1.3 Server test "prepared statements: schemas, binding, reuse" (spec "Prepared statements"): query with a parameter, schemas are reported, schemas of SHOW and DESCRIBE, reuse, text values, NULL parameter, question-mark parameters, without parameters, binding errors at prepare, DML through a prepared query
- [ ] 1.4 Server test "prepared updates": several parameter rows, a failing row leaves no rows, update without parameters (and a query as an update)
- [ ] 1.5 Server test "prepared statement errors": unconvertible value, unsupported Arrow type, wrong number of columns, several rows for a query, missing values (query and update), parameter in SET, closed handle (execute and close again), handle of another session
- [ ] 1.6 Update "server information and unsupported commands": `DoPut` with `CommandStatementIngest` is `UNIMPLEMENTED`
- [ ] 1.7 Unit tests of `server/params.zig`: every supported Arrow type to its value, unit conversions and rounding, NULLs, malformed buffers (short values, bad offsets) are errors; fuzz test with seed inputs
- [ ] 1.8 Unit tests in `session.zig`: `returnsRows`, `Result.count`, `openPrepared`/`executeRows` with typed values (untyped text, NULL, a failing row rolls the batch back), prepared `SHOW`/`DESCRIBE` columns
- [ ] 1.9 Compat: `adbc_test.py` calls `parameters` (insert with `?`, query with `?`, `executemany`); `FlightJdbcTest.java` adds `executeUpdate` of a `DELETE` and leaves `metadata` uncalled until step 16.4; `scripts/compat.sh` runs JDBC by default

## 2. Wire

- [ ] 2.1 `flight.zig`: `FlightData.encode` with its descriptor; `PutResult`, `DoPutUpdateResult`, `DoPutPreparedStatementResult`, `CommandStatementUpdate`, `CommandPreparedStatementQuery`/`Update`, `ActionCreatePreparedStatementRequest`/`Result`, `ActionClosePreparedStatementRequest` (decode and encode, round-trip tests, fuzz seeds)

## 3. Session and binder

- [ ] 3.1 `Result.count` set by `countResult` (D5)
- [ ] 3.2 `Env.Parameters.constants` and `Binder.parameter` for typed constants (D2)
- [ ] 3.3 `session.ParameterValue`; run mode `prepared`; `Session.openPrepared` and `Session.executeRows` (D2, D7, D8), sharing the combined text with `EXECUTE`
- [ ] 3.4 `Session.returnsRows`; prepared columns of `SHOW <setting>`, the `SHOW` lists and `DESCRIBE` (D6)

## 4. Server

- [ ] 4.1 `server/params.zig`: Arrow arrays to parameter rows with checks (D3)
- [ ] 4.2 `sessions.Entry` handles and bound values (D1)
- [ ] 4.3 Actions `CreatePreparedStatement` and `ClosePreparedStatement`
- [ ] 4.4 `GetFlightInfo` with `CommandPreparedStatementQuery` (D8), sharing the statement query's reply
- [ ] 4.5 `DoPut`: statement updates, binds, prepared updates (D4)

## 5. Docs and verification

- [ ] 5.1 `zig build compat` passes with JDBC (needs uv, a JDK, network)
- [ ] 5.2 `AGENTS.md` engine notes (item 36/38) and client protocol notes, `ARCHITECTURE.md`, `README.md` (Flight SQL section), `ROADMAP.md`
- [ ] 5.3 `zig build check` passes and `openspec validate flight-sql-prepared-statements --strict` passes
