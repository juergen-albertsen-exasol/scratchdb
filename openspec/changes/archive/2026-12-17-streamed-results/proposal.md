## Why

`DoGet` sends a result only after the whole result was collected at
`GetFlightInfo` (step 16.1, design D6 of `flight-sql-server`), so a large
result is held in memory in full before its first row leaves, and a
client waits for the last row before it sees the first. The reference
(`openspec/reference/flight-sql/spec.md`, "Streamed results" and
"Statement queries") runs a query when its ticket is redeemed and sends
batches as the query produces them. Since step 16.2.1 queries run outside
the database lock, so a query can run while its client reads. This is
step 16.2.2 of `ROADMAP.md`.

## What Changes

- `GetFlightInfo` of a query (`SELECT`, `VALUES`, `WITH`, set operations,
  `SHOW TABLES`/`SCHEMAS`/`DATABASES`/`ALL`) parses and binds it (errors
  of binding fail `GetFlightInfo`) and returns its schema with
  `total_records` `-1`; the query runs when `DoGet` redeems the ticket,
  over the data as of `GetFlightInfo`.
- `DoGet` sends record batches as the query produces them. A query that
  fails after rows were sent ends the stream with the error after them.
  An `INTERVAL` too long for Arrow fails the stream at its batch.
- Other statements (writes, DDL, `SET`, `COPY ... TO`, `SHOW <setting>`,
  `DESCRIBE`, transaction control, `CHECKPOINT`) still run at
  `GetFlightInfo`, with their results held as before.
- A slow client holds only its own query: between the query and the
  client sits a bounded buffer (4 MiB) per stream; the query waits while
  it is full.
- A stream whose client stops reading does not hold up checkpoints:
  while `CHECKPOINT` or `DETACH` waits for running queries, the queries
  of streams stop waiting for their clients and buffer the rest of their
  rows in memory (counted against `memory_limit`), so they end and the
  checkpoint proceeds (decided in this change, design D4).
- No new SQL surface: the change is in how the Flight SQL server runs
  and sends queries. The session layer gains an API to bind a query and
  run it later, pushing its batches to a consumer.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `flight-sql`: "Statement queries" (queries run at `DoGet`,
  `total_records` -1), "Sending results" (batches sent as produced, an
  error after rows, the scenario of an error while the query runs), the
  `INTERVAL` scenario of "Arrow result types"; new requirement "Streamed
  results" from the reference, adapted; the memory-limit scenario of
  "Errors as gRPC status" (a streamed result no longer reaches the limit
  by its size alone).
- `persistence`: "Checkpoints" says that a stream whose client does not
  read does not hold up `CHECKPOINT` and `DETACH`.

## Non-goals

- Statement updates, prepared statements and their parameters (step
  16.3).
- Cancelling a running query from the client (`CancelFlightInfo`,
  `grpc-timeout`), and expiring tickets that are never redeemed.
- Streaming results in the CLI (it collects them, as before).
- Checkpoints that never wait for queries (stored segments built
  without changing held ones, design D3 of `concurrent-queries`).
- Buffering the rest of a stalled stream in a temporary file instead of
  memory.

## Impact

- `src/session/session.zig` (`Session.open`, `Query`; `runStatement`
  and `runInTransaction` take a query to defer; `Database.waitForQueries`
  wakes streams), a new file `src/session/stream.zig` (the buffer between
  a query and its consumer).
- `src/server/flight_sql.zig`, `sessions.zig` (held queries beside held
  results), `results.zig` (checks and chunks per batch).
- `src/wire/http2.zig`: the test client sends a request and reads its
  response in two steps (tests of clients that stop reading).
- No new dependency.
