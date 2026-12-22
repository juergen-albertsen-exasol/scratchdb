## 1. Tests first

- [x] 1.1 `tests/slt/sql-admin/flight_sql_limits.slt` (sql-admin "Flight SQL limit settings": defaults, changed and reset, global only, invalid values, as numbers); `settings.slt` and the other lists of settings get the four rows (sql-admin "Listing settings", "Typed setting values")
- [x] 1.2 `src/session/session.zig` test "the server's limits from the config file" (sql-admin "From the config file")
- [x] 1.3 `src/server/tests.zig`: call deadlines (flight-sql "Call deadlines": its statement, a stream, the earlier wins, generous, malformed); `CancelFlightInfo` (dropping a ticket, stopping a stream, nothing to cancel); expiry (a ticket never redeemed, an idle session, a session in use); sign-in (failures slow an address down, a success clears the count, too many sessions)
- [x] 1.4 `src/wire/http2.zig`: a send that waits for window longer than its stall time resets the stream (flight-sql "A stream nobody reads"); `src/server/tests.zig` the same through `DoGet` and `information_schema.queries`
- [x] 1.5 `src/server/sessions.zig` unit tests: `delayFor` (1 s, doubling, 30 s cap), records forgotten after 10 minutes, host without port, the check gate's 4 permits
- [x] 1.6 `src/exec/cancel.zig` unit tests: the call deadline, its reason and message, `wakeAt`

## 2. Settings and tokens

- [x] 2.1 `src/session/settings.zig`: `ticket_timeout`, `stream_timeout`, `idle_session_timeout`, `max_sessions` (D5)
- [x] 2.2 `src/session/session.zig`: `Database.limits` atomics and `applyServerLimits` (D5); `Session.call_deadline` into the token; `Query.limitTo`, `Query.cancelByClient` (D1, D2)
- [x] 2.3 `src/exec/cancel.zig`: `call_deadline`, reason `deadline`, `wakeAt`; `stream.Buffer.put` waits until `wakeAt` (D1)

## 3. Server

- [x] 3.1 `src/wire/http2.zig`: `Stream.stall_ns` and `Stream.deadline` in `sendData`, reset with `CANCEL` (D3)
- [x] 3.2 `src/wire/flight.zig`: `CancelFlightInfoRequest`, `CancelFlightInfoResult`, `CancelStatus` (D2)
- [x] 3.3 `src/server/flight_sql.zig`: `grpc-timeout` parsed and applied, `DEADLINE_EXCEEDED`; `CancelFlightInfo`; `stall_ns` per call (D1 to D3)
- [x] 3.4 `src/server/sessions.zig`: held results with their time, `Entry.streaming`, `last_active`, `Registry.expire`, attempts and delays, the check gate, `max_sessions` (D2, D4, D6, D7)
- [x] 3.5 `src/server.zig`: the expiry task, ended by `stop` (D4)
- [x] 3.6 `zig build focus`, `zig build slt -- sql-admin`

## 4. Docs and gate

- [x] 4.1 `README.md`: the limits and their settings; the advice to keep a firewall goes
- [x] 4.2 `AGENTS.md`: an engine note on the limits
- [x] 4.3 `ARCHITECTURE.md`: the server's limits; step 19.3 out of "Where the planned parts attach"
- [x] 4.4 `ROADMAP.md`: 19.3 in progress, then done; decisions 12 to 19 removed from the row once captured; the open point on socket writes
- [x] 4.5 `zig build fmt`, then `zig build check` once; `openspec validate flight-sql-limits --strict`
