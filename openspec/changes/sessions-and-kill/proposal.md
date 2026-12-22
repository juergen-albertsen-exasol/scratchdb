## Why

Step 19.1 made statements stoppable, but only by their own timeout. An
admin of a server that listens beyond localhost cannot see who is
signed in or what runs, and cannot stop a statement or end a session
that holds the database's threads, memory or a transaction. This change
is step 19.2 ("Server limits" under "Decided" in `ROADMAP.md`,
decisions 6 to 11): listing sessions and running statements, and `KILL`.
It also settles the open question "Introspection surface": activity is
listed in `information_schema` tables, beside `users` and `settings`.

## What Changes

- `information_schema.sessions`: one row per open session of the
  database (the local CLI's, protocol `local`, and every Flight SQL
  session, protocol `flight`): `session_id`, `user_name`,
  `client_address`, `protocol`, `started_at`, `state` (`active`, `idle`,
  `idle in transaction`).
- `information_schema.queries`: one row per running statement, a
  streamed Flight SQL result that its client has not finished reading
  included: `query_id`, `session_id`, `user_name`, `started_at`, `state`
  (`running`, `waiting for client`), `statement` (its text), `rows` (rows
  it has produced so far), `memory` (bytes it holds now).
- Ids are `BIGINT` numbers counted up per database from 1, one sequence
  for sessions and one for statements.
- Users who are not admins see only their own sessions and statements;
  admins and the local CLI see all.
- `KILL QUERY <id>` stops a running statement: it fails with
  `cancelled` and "the statement was cancelled by KILL". `KILL SESSION
  <id>` ends a session: its running statements stop, its open
  transaction is rolled back, and its next statement fails with
  `cancelled` (Flight SQL: the token is refused with `UNAUTHENTICATED`
  and the message "the session was ended by KILL"). Admins may stop any
  statement and session, other users only their own; an id they may not
  see is reported as unknown. A session cannot end itself.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `sql-admin`: the requirement "information_schema" lists the two new
  tables; new requirements "Sessions and running statements" and
  "Stopping statements and sessions".
- `flight-sql`: new requirement "Sessions ended by KILL".

## SQL surface

- Tables: `information_schema.sessions`, `information_schema.queries`.
- Statements: `KILL QUERY <integer>`, `KILL SESSION <integer>` (`KILL`
  only as a statement's first word; `query` and `session` stay names).

## Non-goals

- Flight SQL's `CancelFlightInfo`, `grpc-timeout`, expiry of tickets and
  sessions, sign-in limits and `max_sessions` (step 19.3).
- A history of finished statements, or statistics per statement beyond
  rows and memory (`EXPLAIN ANALYZE` is step 21).
- `KILL` by condition (`KILL QUERY WHERE user = ...`, as ClickHouse).
- A function that returns the current session's id (PostgreSQL's
  `pg_backend_pid()`): the session's own statement is listed in
  `queries`, so `SELECT session_id FROM information_schema.queries WHERE
  statement LIKE '%information_schema.queries%'` finds it.

## Impact

- `src/session/`: a registry of sessions and running statements in
  `Database` (`activity.zig`), registration in `Session` and `Session.run`,
  the two tables in `introspection.zig`, `KILL` in `session.zig`.
- `src/exec/cancel.zig`: the token counts rows and memory; a thread-local
  pointer to the running statement's token, which the accounting
  allocator reads and parallel tasks inherit.
- `src/sql/`: `KILL` in the AST and parser.
- `src/server/`: the client's address passed to the handshake; a killed
  session's token refused.
