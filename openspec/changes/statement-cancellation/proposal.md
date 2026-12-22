## Why

Once a statement starts, nothing can stop it: a query over a billion
rows, a runaway recursive CTE or a cross join holds its threads, its
memory and (for a Flight SQL client that went away) its tables' versions
until it ends by itself. A server that listens beyond localhost (step
18.5) needs a way to bound what one client's statement may cost. Step 19
(server limits) was split into 19.1 to 19.3 on 2026-12-22; this change
is 19.1, the mechanism the others build on (`KILL QUERY` in 19.2,
`grpc-timeout` and `CancelFlightInfo` in 19.3), with its first user, a
statement timeout ("Server limits" under "Decided" in `ROADMAP.md`,
decisions 1 to 5).

## What Changes

- A statement can be cancelled while it runs. Execution checks for a
  cancellation between batches: in every query level's stage, before
  each batch reaches the statement's sink, before each run of a recursive
  CTE's recursive part, and while a streamed query waits for its
  consumer. A cancelled statement fails with the new error category
  `cancelled`; its message says why.
- The session setting `statement_timeout` (as PostgreSQL's): `SET`,
  `SET GLOBAL`, the config file key. An integer is milliseconds; text is
  a number with an optional unit `ms`, `s`, `min`, `h` or `d`; `0`, the
  default, turns it off. `SHOW` gives the value in the largest unit that
  divides it (`30s`, `5min`, `0`); `current_setting` gives `BIGINT`
  milliseconds. A statement that runs longer fails with `cancelled` and
  a message naming the timeout.
- The time counts from the moment the session starts the statement,
  waiting for the database lock included. A statement is never stopped
  once its commit has begun. A cancelled statement inside a transaction
  is undone like any failed statement; the transaction stays open.
- Flight SQL answers `cancelled` with the gRPC status `CANCELLED`.

How other databases do it (from documentation unless tested):
PostgreSQL has `statement_timeout` (milliseconds, units `ms` to `d`, `0`
off) and fails with SQLSTATE 57014 `canceling statement due to statement
timeout`; MySQL has `max_execution_time` (milliseconds, `SELECT` only);
ClickHouse `max_execution_time` (seconds) with `TIMEOUT_EXCEEDED`;
DuckDB has no timeout setting (tested, 2.0.1; its C API can interrupt a
connection).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: "Categorized errors" gains `cancelled`; a new
  requirement "Cancelling statements" says when a statement is checked
  and what a cancellation undoes.
- `sql-admin`: a new requirement "Statement timeout setting"; "Listing
  settings" and "Typed setting values" list `statement_timeout`.
- `flight-sql`: "Errors as gRPC status" maps `cancelled` to `CANCELLED`.

## SQL surface

- Setting `statement_timeout` (session scope): `SET statement_timeout =
  '30s'`, `SET GLOBAL statement_timeout = 60000`, `RESET
  statement_timeout`, `SHOW statement_timeout`,
  `current_setting('statement_timeout')`, the config key
  `statement_timeout`.
- Error category `cancelled`.

## Non-goals

- `KILL QUERY`, `KILL SESSION` and the system tables of sessions and
  running statements (step 19.2).
- `grpc-timeout`, `CancelFlightInfo`, a client that closes its stream,
  idle and stalled limits (step 19.3).
- Interrupting work that does not pass batches: one sort of many rows in
  memory, building a window's results, the key checks and index rebuilds
  of a write, a checkpoint. They end before the next check.
- A timeout for `CHECKPOINT`, `ATTACH`, `LOAD` and the statements that run
  outside transactions (`SET`, user and role statements, `GRANT`).

## Impact

- `src/exec/cancel.zig` (new), `src/exec/pipeline.zig` (checks),
  `src/types/diagnostic.zig` (the category), `src/session/session.zig`,
  `src/session/settings.zig`, `src/session/config.zig`,
  `src/session/stream.zig` (a waiting producer wakes at the deadline),
  `src/server/flight_sql.zig` (the status), `src/plan/binder.zig`
  (nothing new: `BIGINT` settings exist).
- No new dependency.
