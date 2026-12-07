## Why

Loading data into a table whose rows may already exist is one of the most
common writes: insert a row, or change the row with its key if there is
one. With step 10.3.1 that takes two statements (`UPDATE ... FROM`, then
`INSERT ... WHERE NOT EXISTS`). Step 10.3.2 of `ROADMAP.md` brings upserts:
`INSERT ... ON CONFLICT`, as PostgreSQL, DuckDB and SQLite write them,
before the general `MERGE` of step 10.3.3 (decided 2026-12-07: the short
form for the common case first).

## What Changes

- `INSERT INTO <table> [AS <alias>] ... ON CONFLICT [(<key columns>)] DO
  NOTHING` inserts the rows whose key is not in the table yet and skips
  the others.
- `INSERT ... ON CONFLICT [(<key columns>)] DO UPDATE SET <column> =
  {<expr> | DEFAULT}, ... [WHERE <condition>]` changes the existing row
  instead; `excluded.<column>` names the value the row would have been
  inserted with, the table's name (or alias) the existing row.
- The conflict target names the columns of a `PRIMARY KEY` or `UNIQUE`
  key. Without it, `DO NOTHING` skips a row that conflicts on any key, and
  `DO UPDATE` uses the table's only key (DuckDB's rule; PostgreSQL needs a
  target for `DO UPDATE`).
- `INSERT OR IGNORE INTO ...` is `ON CONFLICT DO NOTHING`, and `INSERT OR
  REPLACE INTO ...` is `ON CONFLICT DO UPDATE` setting every column that
  is not part of the key from `excluded` (DuckDB's shorthands; SQLite has
  both words with its own semantics).
- A row that `DO UPDATE` would change twice in one statement, or two new
  rows with one key, make the statement fail (category `execution`), as in
  PostgreSQL; DuckDB keeps the first value, SQLite applies both. With `DO
  NOTHING`, the first of such rows is inserted and the others skipped.
- `count` is the number of rows inserted plus the rows updated.
- Transactions and persistence: an upsert that changed rows is a rewrite
  of the table (conflicts and log as for `UPDATE`); one that only
  inserted is an insert.

SQL surface: the `ON CONFLICT` clause of `INSERT`, `INSERT OR IGNORE`,
`INSERT OR REPLACE`, an alias for the target of `INSERT`. No functions,
settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `table-storage`: new requirements "Insert or skip on conflict",
  "Insert or update on conflict" and "INSERT OR IGNORE and INSERT OR
  REPLACE".
- `transactions`: new requirement "Upserts under concurrency".

## Non-goals

- `RETURNING`.
- `ON CONFLICT ON CONSTRAINT <name>` (keys have no names) and conflict
  targets with a `WHERE` (partial indexes; scratchdb has none).
- Several `ON CONFLICT` clauses in one statement (SQLite 3.35+).
- MySQL's `ON DUPLICATE KEY UPDATE` and `REPLACE INTO`.
- Waiting for a concurrent transaction that inserts the same key, as
  PostgreSQL does: under snapshot isolation the later `COMMIT` fails
  (category `constraint`), as for plain inserts.

## Impact

- `src/sql/`: `ast.Insert` gains `alias` and `on_conflict`; the parser
  reads `ON CONFLICT`, `INSERT OR IGNORE`/`OR REPLACE` and `AS alias`.
- `src/plan/binder.zig`: the conflict target is matched to a key; `DO
  UPDATE` binds as the incoming rows left-joined with the target table
  (with row positions) on the key.
- `src/exec/insert.zig`: a mode that skips rows conflicting on given keys.
- `src/exec/dml.zig`: an upsert kind whose rows are updates (with a
  position) or new rows (without one).
- `src/session/session.zig`: runs both forms, rebuilds keys after updates.
- Tests: `tests/slt/table-storage/upsert.slt`, transactions and
  persistence `.slt` files, parser tests.
