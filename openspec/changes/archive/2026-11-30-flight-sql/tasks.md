## 1. Spike (confirm the APIs the design relies on)

- [x] 1.1 Add `arrow-flight` (`flight-sql`, same version as arrow), `tonic` (arrow-flight's version, server transport), `tokio-stream` (`net`), `base64` to `[workspace.dependencies]`. Build a throwaway `FlightSqlService` with `do_handshake` (Basic in, `authorization: Bearer` out) and `get_flight_info_statement`/`do_get_statement` for `SELECT 1`. Query it with `FlightSqlServiceClient`, and confirm that request headers are reachable in every method and that `serve_with_incoming_shutdown` stops open streams. Record deviations in D1/D4
- [x] 1.2 Confirm `execute_prepared` with typed `ScalarValue`s: Int64 → Int32 parameter, Int64 overflow (→ `type`), Utf8 `abc` → Int32 (→ `type`), NULL. Confirm `DataFrame::execute_stream` errors (division by zero, memory limit) categorize as `collect()` does. Record deviations in D5/D6
- [x] 1.3 Connect `adbc-driver-flightsql` (via `uv`) and the Flight SQL JDBC driver (pin version and SHA-256) to the spike server. List every RPC each one sends to connect, run `SELECT 1`, run a prepared statement and run DDL, and check whether JDBC reads `Utf8View`. If either needs a command this change leaves to 3d, update the spec and design first (D7, D9, Risks)

## 2. Tests from spec scenarios (expected to fail first)

- [x] 2.1 `tests/slt/sql-admin/bootstrap_settings.slt` — no listener (`pg_port` and `flight_port` NULL), read-only (`SET`/`SET GLOBAL` for both, message contains `--listen`); `crates/core/tests/session.rs` — `SHOW ALL` lists both; `with_bootstrap` with `flight_port: Some(50051)` shows `'50051'`
- [x] 2.2 `crates/core/tests/session.rs` — `execute_stream` yields the same rows as `execute_statement` for a query, `SHOW`, `INSERT`, `SET`; a stream that fails mid-way yields batches then an `execution` error; `execute_prepared_stream` with typed parameters
- [x] 2.3 `crates/flight/tests/auth.rs` (in-process server on port 0, `FlightSqlServiceClient`) — Handshake and bearer tokens: successful handshake, wrong password, unknown user, call without a token, unknown token, Basic credentials on a statement call
- [x] 2.4 `crates/flight/tests/session.rs` — Token is a session: settings persist across calls of one token, settings are per token, tables are shared, global settings reach open sessions, close the session
- [x] 2.5 `crates/flight/tests/statements.rs` — Statement queries (query, empty result, DDL through a statement query, insert through a statement query, ticket redeemed twice, ticket of another session, several statements, no statement); Statement updates (update counts, query as an update)
- [x] 2.6 `crates/flight/tests/prepared.rs` — Prepared statements: all fourteen scenarios (query with a parameter … handle of another session, including question-mark parameters, design D12)
- [x] 2.7 `crates/flight/tests/results.rs` — Streamed results (large result, error after the first rows); Arrow result types (scalar types, table column of type VARCHAR, lists)
- [x] 2.8 `crates/flight/tests/errors.rs` — Errors as gRPC status (error categories as status codes, constraint and resources errors); Server information (server name and transactions, all information); Unsupported commands (metadata call, transactions)
- [x] 2.9 `crates/scratchdb/tests/serve.rs` (spawned binary; move from `--pg-port 0` to `--listen pg=0`) — server spec scenarios:
  - Serve command: default listeners (fails clearly if 5433 or 50051 is taken on the test machine), both protocols serve one database, stop with a signal, listen option without serve, command option with serve
  - Listener selection: turn one protocol off, only Postgres wire, unlisted protocols keep their defaults, default port for an entry without a port, every protocol off, unknown protocol name, duplicate protocol, bad port, empty entry, removed pg-port option
  - Listen on localhost only: explicit localhost host, other host rejected, port already taken, same port for both, not reachable on other addresses
  - Server password: generated password, password from the environment, empty password variable, password not in settings
  - sql-admin: ports of the running server
- [x] 2.10 `crates/pgwire/tests/auth.rs` — keep the four remaining Password authentication scenarios green after the move of `USER`/`generate_password` (no new scenarios; pgwire's serve scenarios now live in 2.9)

## 3. Core

- [x] 3.1 `scratchdb_core::auth`: move `USER`, `PASSWORD_LENGTH` and `generate_password` from pgwire; add `check_password` (constant-time compare, messages per D3) with unit tests; pgwire uses it (D3); 2.10 passes
- [x] 3.2 `Bootstrap::flight_port`; `settings.rs`: `SHOW flight_port`, `SHOW ALL`, read-only errors naming `--listen` for both settings; 2.1 passes
- [x] 3.3 `ResultStream`, `Session::execute_stream`, `Session::execute_prepared_stream`; `execute_statement`/`execute_prepared` collect from them (D6); 2.2 passes; `just test` still green

## 4. `scratchdb-flight` crate

- [x] 4.1 Create `crates/flight` (`scratchdb-flight`, crate doc comment stating the boundary); `bind`, `serve(listener, db, password, shutdown)` on tonic (D1)
- [x] 4.2 Error mapping (D8), with a unit test covering every `ErrorCategory`; view-type schema and batch mapping (D7), with unit tests for nested lists and structs
- [x] 4.3 Handshake, token table, `bearer()` lookup, `CloseSession` (D4); 2.3 and 2.4 pass (using statement queries from 4.4 where needed)
- [x] 4.4 Statement query and update: `GetFlightInfo`, single-use tickets, `DoGet` streaming, `DoPut` update counts (D5, D6); 2.5 and 2.7 pass
- [x] 4.5 Prepared statements: create, close, bind via `DoPut`, execute as query and as update (D5); 2.6 passes
- [x] 4.6 `GetSqlInfo` (D9) and `UNIMPLEMENTED` messages for unsupported calls (D10); 2.8 passes

## 5. Binary: `serve` with `--listen`

- [x] 5.1 `--listen` value parser with unit tests (each rule in D2: entries override defaults, `off`), and a hidden `--pg-port` that fails with the hint
- [x] 5.2 Bind all listeners first, set `Bootstrap`, print the startup and hint lines, run both servers with one shared shutdown, propagate server failure (D2); 2.9 passes

## 6. Client compatibility (`just compat`)

- [x] 6.1 `tests/compat/adbc_test.py`, `tests/compat/FlightJdbcTest.java`; `scripts/compat.sh`: existing sections move to `--listen pg=0,flight=off`, add the ADBC and Flight SQL JDBC sections (pinned jar with checksum, `--add-opens`) (D11)
- [x] 6.2 `just compat` passes for all clients (psql, psycopg, pgjdbc, ADBC, Flight SQL JDBC); fix what they reveal (spec first if the spec was wrong)

## 7. Docs and verification

- [x] 7.1 `AGENTS.md`:
  - repository layout (`crates/flight`; `auth` in core's description);
  - capability list (`server`, `flight-sql`);
  - statement flow (streaming execute, Flight transport);
  - pitfalls found;
  - "Upgrades" (arrow-flight pinned with arrow);
  - `just compat` prerequisites.

  Also add `server` and `flight-sql` to the naming rule in `openspec/config.yaml`
- [x] 7.2 `README.md`: `scratchdb serve` and `--listen`, connecting with ADBC (Python) and the Flight SQL JDBC driver, the `--pg-port` removal
- [x] 7.3 `ROADMAP.md`: 3c in progress with a link to this change. Remove the captured 3c rows from "Decided, not yet in a change", and keep the metadata, ingest and compat parts for 3d
- [x] 7.4 Every scenario in the four delta specs maps to at least one test above
- [x] 7.5 `just check` passes and `openspec validate flight-sql --strict` passes
