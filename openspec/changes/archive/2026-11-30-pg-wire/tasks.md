## 1. Spike (confirm the APIs the design relies on)

- [x] 1.1 Add `pgwire` (`=0.42.x`, `default-features = false`, `server-api-ring`) and `tokio-postgres` (dev) to `[workspace.dependencies]`; build a throwaway SCRAM + simple-query handler and connect with `tokio-postgres`; confirm SSLRequest → `N`, error responses with custom SQLSTATE, and `DataRowEncoder` binary encoding. Record any deviation from D1/D5/D7 in `design.md`
- [x] 1.2 Confirm DataFusion 56 `LogicalPlan::get_parameter_types` and `with_param_values` on plans produced by `Session::plan` (with the naming rewrite) for `SELECT ... WHERE id = $1` and `INSERT INTO p VALUES ($1, $2)`; record deviations in D2

## 2. Tests from spec scenarios (expected to fail first)

- [x] 2.1 `tests/slt/sql-admin/bootstrap_settings.slt` — Bootstrap settings ("Listed in SHOW ALL" is asserted in 2.3, since `SHOW ALL` cannot be filtered in SQL): no listener (`NULL`), read-only (`SET` and `SET GLOBAL`, value unchanged)
- [x] 2.2 `tests/slt/query-execution/transaction_statements.slt` — Transaction statements: accepted, ROLLBACK undoes nothing, options rejected
- [x] 2.3 `crates/core/tests/session.rs` — `SHOW ALL` contains `pg_port`; `Database::with_bootstrap` with `pg_port: Some(5433)` → `SHOW pg_port` = `'5433'`; `Session::prepare` reports parameter types and result schema for a query, `SHOW`, `DESCRIBE`, `SET`, `COPY`, `BEGIN`; `$1` in `SET` fails with `syntax`; several statements fail with `syntax`; `execute_prepared` equals executing the literal text
- [x] 2.4 `crates/pgwire/tests/protocol.rs` (tokio-postgres, in-process server on port 0) — Connection is a session (tables shared, settings per connection, global settings reach open connections); Simple query protocol (several statements, error stops the message, empty query, empty result); Command tags
- [x] 2.5 `crates/pgwire/tests/extended.rs` — Extended query protocol: query with a parameter, parameter types reported, statement reused, NULL parameter, insert with parameters (tag `INSERT 0 1`), unconvertible parameter (`22P02`), describe a SHOW statement, several statements in one prepare (`42601`)
- [x] 2.6 `crates/pgwire/tests/types.rs` — Result types: scalar types in text format (`simple_query`), binary round trip, NULLs, arrays (`int4[]`, `{1,2,NULL}`), unmapped type falls back to text (`{x: 1}`, the CLI table rendering)
- [x] 2.7 `crates/pgwire/tests/errors.rs` — Errors with SQLSTATE (all eight categories reachable in the two scenarios; connection stays usable)
- [x] 2.8 `crates/pgwire/tests/auth.rs` — Wrong password (`28P01`), unknown user (`28000`, message names `scratchdb`), any database name, password not in settings, no TLS (`sslmode=require` fails, `prefer` connects), reported server parameters, unsupported client encoding (`22023`), application name ignored
- [x] 2.9 `crates/scratchdb/tests/serve.rs` (spawned binary) — start on a free port (stderr `listening on`, query works, `SHOW pg_port` matches), start on the default port (fails with a clear message if 5433 is taken on the test machine), stop with SIGTERM (exit 0, client connection closed), port option without serve (exit 2), command option with serve (exit 2), port already taken (exit 1, message names port and `--pg-port`), listening address is `127.0.0.1`, generated password (24 alnum, connect works), password from environment (not on stderr, connect works), empty password variable

## 3. Core: transaction statements and bootstrap settings

- [x] 3.1 Accept transaction statements in `execute_statement` (D9); 2.2 passes
- [x] 3.2 `Bootstrap` and `Database::with_bootstrap`; `settings.rs`: `SHOW pg_port`, `pg_port` in `SHOW ALL`, read-only errors for `SET`/`SET GLOBAL` (D4); 2.1 passes

## 4. Core: prepare and execute with parameters

- [x] 4.1 `StatementKind` classifier shared by `execute_statement` and `prepare` (D6), with unit tests for each kind including `CREATE TABLE ... AS`, `END`, `START TRANSACTION`
- [x] 4.2 `Session::prepare`, `Prepared` (parameter types, result schema, kind) and `Session::execute_prepared` (D2); 2.3 passes; `just test` still green

## 5. `scratchdb-pgwire` crate

- [x] 5.1 Create `crates/pgwire` (`scratchdb-pgwire`, crate doc comment stating the boundary); `serve(ServeConfig { port, password }, shutdown)` binding `127.0.0.1` (D10)
- [x] 5.2 SQLSTATE mapping (D8) with a unit test covering every `ErrorCategory`
- [x] 5.3 Authentication: SCRAM-SHA-256 for `scratchdb`, user/password errors, SSLRequest refused, server parameters, `client_encoding` check (D5, D11); 2.8 passes
- [x] 5.4 Type mapping and text/binary encoding (D7) with unit tests per type, including NULLs, nested list → text, dictionary columns; 2.6 passes
- [x] 5.5 Simple query handler: split statements, run each through the session, send rows and command tags, stop at the first error, empty query (D3, D6); 2.4 and 2.7 pass
- [x] 5.6 Extended query handler: parse → `prepare`, describe statement/portal, bind (parameter decoding, `22P02`), execute → `execute_prepared`, close (D2); 2.5 passes

## 6. Binary: `serve` subcommand

- [x] 6.1 clap subcommand `serve --pg-port`, conflicts with `-c`/`--format`; password from `SCRATCHDB_PASSWORD` or generated with `getrandom` (D5); startup lines on stderr; SIGINT/SIGTERM shutdown, exit codes (D10); 2.9 passes

## 7. Client compatibility (`just compat`)

- [x] 7.1 `tests/compat/psycopg_test.py`, `tests/compat/JdbcTest.java`, `scripts/compat.sh` (start server on port 0, psql scenario, psycopg via `uv run --with 'psycopg[binary]'`, pgjdbc jar into `target/compat/`; fail when `psql`, `uv` or `java` is missing) and the `compat` recipe in the `justfile`
- [x] 7.2 `just compat` passes: psql runs a query, psycopg, JDBC scenarios; fix what they reveal (spec first if the spec was wrong)

## 7a. Postgres client settings (design D13, found by 7.2)

- [x] 7a.1 `tests/slt/sql-admin/postgres_client_settings.slt` — set and show the application name, defaults, set extra_float_digits, invalid extra_float_digits, not global; `crates/core/tests/session.rs` — per session, listed in SHOW ALL
- [x] 7a.2 `crates/pgwire/tests/auth.rs` — application name from startup, other startup parameters are ignored, invalid startup `extra_float_digits` (`22P02`)
- [x] 7a.3 Session-held client settings with `SET`/`SHOW`/`SHOW ALL` interception in `settings.rs`; 7a.1 passes
- [x] 7a.4 Wire server applies startup `application_name`/`extra_float_digits` before the first statement; 7a.2 passes; `just compat` passes (7.2)

## 8. Docs and verification

- [x] 8.1 `AGENTS.md`: repository layout (`crates/pgwire`), capability list (`pg-wire` already listed; check), statement flow (prepare path, transaction statements, `pg_port`), "Building and testing" (`just compat` and its prerequisites); `openspec/config.yaml` naming rule
- [x] 8.2 `README.md`: `scratchdb serve`, connecting with psql/psycopg/JDBC, password handling, localhost-only and no-transactions caveats
- [x] 8.3 `ROADMAP.md`: 3a in progress with link to this change; remove the 3a rows from "Decided, not yet in a change" (keep the 3b part of the compatibility row, noting that `datafusion-pg-catalog` 0.19 does not fit DataFusion 56)
- [x] 8.4 Every scenario in the three delta specs maps to at least one test above
- [x] 8.5 `just check` passes and `openspec validate pg-wire --strict` passes
