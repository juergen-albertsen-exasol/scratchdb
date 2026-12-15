## Why

Every statement holds the database's lock from parsing to its last row,
so on `scratchdb serve` a long query of one client delays every other
client's statements, even a `SELECT 1` (step 16.1, design D12 of
`flight-sql-server`: "Statements still run one at a time"). Snapshots are
immutable and every statement already reads the snapshot it bound, so a
query does not need the lock while it runs. This is step 16.2.1 of
`ROADMAP.md` (step 16.2 was split on 2026-12-15 into 16.2.1, concurrent
queries, and 16.2.2, streamed results).

## What Changes

- Queries (`SELECT`, `VALUES`, `WITH`, the `SHOW TABLES`/`SCHEMAS`/
  `DATABASES`/`ALL` lists) and `COPY ... TO` are parsed and bound under
  the database lock as before, then run outside it on the tables they
  bound, and take the lock again only to release them. Queries of several
  sessions run at the same time, and other sessions' statements (writes,
  DDL, `SET`, transaction control) no longer wait for a running query.
- Statements that write (`INSERT`, `UPDATE`, `DELETE`, `MERGE`, DDL) keep
  the lock for their whole run, as do `SET`, `LOAD`, `ATTACH`, `DETACH`
  and `CHECKPOINT` (decided 2026-12-15; writes outside the lock are an
  open question in `ROADMAP.md`).
- A checkpoint turns held rows into stored ones in place, which a running
  query may be reading. So an automatic checkpoint is put off while queries
  run (tried again at a later commit), and `CHECKPOINT` and `DETACH` wait
  until the running queries have ended; queries that start while they
  wait, wait for them.
- A query that runs into the memory limit fails with `memory limit
  exceeded` also when other sessions' statements run at the same time.
- No new SQL surface: behavior is the same for a single session; only
  sessions running together observe the difference.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: new requirement "Queries of several sessions run at
  the same time".
- `persistence`: "Checkpoints" says how checkpoints and running queries
  meet.
- `flight-sql`: "Flight SQL over gRPC" says that queries of several
  clients run at the same time.

## Non-goals

- Streaming results from `DoGet` while the query runs, and binding at
  `GetFlightInfo` but running at `DoGet` (step 16.2.2).
- Writing statements outside the lock (open question in `ROADMAP.md`).
- A task scheduler shared by queries: each query uses its own `threads`
  as before, so several parallel queries share the cores through the
  operating system.
- Sharing memory budgets between queries: each spilling operator still
  takes half of the memory available when it starts.

## Impact

- `src/session/session.zig` (`Session.execute`, `runInTransaction`,
  `copyTo`, `Database.checkpoint`, `detach`, `commit`, `spillOf`).
- `src/session/accounting.zig` (a refusal counter).
- `src/exec/stored.zig` (`File.cache` written atomically).
- No new dependency.
