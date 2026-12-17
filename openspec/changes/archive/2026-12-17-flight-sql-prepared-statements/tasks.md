## 1. Tests first

- [x] 1.1 Test client (`src/server/tests.zig`): `grpc.callMessages` for several request messages; helpers for `DoPut` (descriptor, schema and batches from the Arrow writer), `CreatePreparedStatement`, `ClosePreparedStatement`, prepared `GetFlightInfo`
- [x] 1.2 Server test "statement updates" (spec "Statement updates"): update counts, query as an update, a failing update, several statements
- [x] 1.3 Server test "prepared statements: schemas, binding, reuse" (spec "Prepared statements"): query with a parameter, schemas are reported, schemas of SHOW and DESCRIBE, reuse, text values, NULL parameter, question-mark parameters, without parameters, binding errors at prepare, DML through a prepared query
- [x] 1.4 Server test "prepared updates": several parameter rows, a failing row leaves no rows, update without parameters (and a query as an update)
- [x] 1.5 Server test "prepared statement errors": unconvertible value, unsupported Arrow type, wrong number of columns, several rows for a query, missing values (query and update), parameter in SET, closed handle (execute and close again), handle of another session
- [x] 1.6 Update "server information and unsupported commands": `DoPut` with `CommandStatementIngest` is `UNIMPLEMENTED`
- [x] 1.7 Unit tests of `server/params.zig`: every supported Arrow type to its value, unit conversions and rounding, NULLs, malformed buffers (short values, bad offsets) are errors; fuzz test with seed inputs
- [x] 1.8 Unit tests in `session.zig`: `returnsRows`, `Result.count`, `openPrepared`/`executeRows` with typed values (untyped text, NULL, a failing row rolls the batch back), prepared `SHOW`/`DESCRIBE` columns
- [x] 1.9 Compat: `adbc_test.py` calls `parameters` (insert with `?`, query with `?`, `executemany`); `FlightJdbcTest.java` adds `executeUpdate` of a `DELETE` and leaves `metadata` uncalled until step 16.4; `scripts/compat.sh` runs JDBC by default

## 2. Wire

- [x] 2.1 `flight.zig`: `FlightData.encode` with its descriptor; `PutResult`, `DoPutUpdateResult`, `DoPutPreparedStatementResult`, `CommandStatementUpdate`, `CommandPreparedStatementQuery`/`Update`, `ActionCreatePreparedStatementRequest`/`Result`, `ActionClosePreparedStatementRequest` (decode and encode, round-trip tests, fuzz seeds)

## 3. Session and binder

- [x] 3.1 `Result.count` set by `countResult` (D5)
- [x] 3.2 `Env.Parameters.constants` and `Binder.parameter` for typed constants (D2)
- [x] 3.3 `session.ParameterValue`; run mode `prepared`; `Session.openPrepared` and `Session.executeRows` (D2, D7, D8), sharing the combined text with `EXECUTE`
- [x] 3.4 `Session.returnsRows`; prepared columns of `SHOW <setting>`, the `SHOW` lists and `DESCRIBE` (D6)

## 4. Server

- [x] 4.1 `server/params.zig`: Arrow arrays to parameter rows with checks (D3)
- [x] 4.2 `sessions.Entry` handles and bound values (D1)
- [x] 4.3 Actions `CreatePreparedStatement` and `ClosePreparedStatement`
- [x] 4.4 `GetFlightInfo` with `CommandPreparedStatementQuery` (D8), sharing the statement query's reply
- [x] 4.5 `DoPut`: statement updates, binds, prepared updates (D4)
- [x] 4.6 Statement updates answered before the request stream ends (`http2.Handler.early`, `flight_sql.answersEarly`; found with the JDBC driver, D4); test "Answer before the request ends"

## 5. Docs and verification

- [x] 5.1 `zig build compat` passes with JDBC (needs uv, a JDK, network)
- [x] 5.2 `AGENTS.md` engine notes (item 36/38) and client protocol notes, `ARCHITECTURE.md`, `README.md` (Flight SQL section), `ROADMAP.md`
- [x] 5.3 `zig build check` passes and `openspec validate flight-sql-prepared-statements --strict` passes
