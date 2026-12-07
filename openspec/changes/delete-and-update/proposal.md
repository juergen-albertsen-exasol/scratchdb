## Why

Tables can only grow: rows are inserted, and the only way to remove or
change any is to replace the whole table. Step 10.3.1 of `ROADMAP.md`
brings `DELETE` and `UPDATE`, on tables in memory and on tables of a
data directory, with transactions, the write-ahead log and checkpoints
into Iceberg. Upserts (step 10.3.2) and `MERGE` (step 10.3.3) build on
what this change adds.

## What Changes

- `DELETE FROM <table> [[AS] alias] [USING <from items>] [WHERE <condition>]`
  removes the rows for which the condition is true (every row without
  `WHERE`); `USING` joins further tables, as in PostgreSQL and DuckDB.
- `UPDATE <table> [[AS] alias] SET <column> = {<expr> | DEFAULT}, ...
  [FROM <from items>] [WHERE <condition>]` changes the rows for which the
  condition is true. Every expression sees the row before the update.
- Both return one row with a `BIGINT` column `count`, as `INSERT` does.
- `NOT NULL` and keys are checked on the updated rows; keys are checked
  once the whole statement has run, so `UPDATE t SET id = id + 1` works on
  a key (as in DuckDB and the SQL standard; PostgreSQL checks each row
  and can fail there).
- A row of the target that more than one row of `FROM` matches makes
  `UPDATE` fail (category `execution`): PostgreSQL, DuckDB and SQLite
  pick one of the matches silently.
- Transactions: deletes and updates are part of a transaction like
  inserts. Two transactions that both delete or update rows of one table
  conflict at `COMMIT` (category `conflict`), whatever rows they touch;
  inserts never conflict with deletes or updates.
- Persistence: deletes and updates are written to the write-ahead log as
  a rewrite of the changed rows; a checkpoint rewrites a table's Iceberg
  data files from the first file holding a changed row on, with an
  `overwrite` (or `delete`) snapshot, so other tools read the result.
- The parser stops reporting `DELETE` and `UPDATE` as "not supported yet".

SQL surface: the statements `DELETE` and `UPDATE`. No functions,
settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `table-storage`: new requirements "Delete rows" and "Update rows";
  "Constraints are enforced", "Atomic statements" and "Snapshot reads"
  cover the new statements.
- `transactions`: "Conflicts" gains the rule for deletes and updates; a
  new requirement "Deletes and updates under concurrency".
- `persistence`: "Durable commits" logs deletes and updates;
  "Tables as Iceberg tables" describes the snapshots of rewritten files.

## Non-goals

- `RETURNING` (for `INSERT`, `UPDATE` and `DELETE` alike; a later step).
- `SET (a, b) = (x, y)` column lists, `WITH` before `DELETE`/`UPDATE`, `WHERE CURRENT OF`, `ORDER BY` and
  `LIMIT` on `DELETE`/`UPDATE` (MySQL, SQLite), `TRUNCATE`.
- Row-level conflict detection: conflicts are per table (design D7).
- Point lookups through key indexes: `DELETE`/`UPDATE` scan the table
  (design D2; the "No secondary indexes" row of `ROADMAP.md` allows it
  later).
- Upserts and `MERGE` (steps 10.3.2 and 10.3.3).
- Rewriting only the files with changed rows when later files are
  unchanged (design D10 says why the files after the first changed one
  are rewritten too).

## Impact

- `src/sql/`: AST and parser for `DELETE` and `UPDATE`.
- `src/plan/`: binding of both into a plan over the target table with a
  hidden row-position column.
- `src/exec/`: row positions from table scans, the sink that collects
  deleted and updated rows, building the new version (`exec/dml.zig`),
  segment lineage in `exec/table.zig`, the merge of rewritten tables in
  `exec/catalog.zig`.
- `src/session/`: running the statements; full private key indexes of a
  transaction (`session/transaction.zig`).
- `src/storage/`: the log change `rewrite`, its replay, checkpoints that
  rewrite data files.
- No new dependency.
