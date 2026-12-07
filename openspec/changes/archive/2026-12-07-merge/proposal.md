## Why

Upserts (step 10.3.2) cover "insert, or update the row whose key
exists". Synchronizing a table with a source in general needs more: any
match condition, deletes, several conditional branches, and acting on
target rows that the source no longer has. Step 10.3.3 of `ROADMAP.md`
brings `MERGE`, the SQL standard's statement for it, which PostgreSQL
(15+, `BY SOURCE` since 17), DuckDB, SQL Server, Snowflake, BigQuery,
Spark and Trino have.

## What Changes

- `MERGE INTO <target> [[AS] alias] USING <source> [[AS] alias] ON
  <condition>` followed by one or more `WHEN` clauses:
  - `WHEN MATCHED [AND <condition>] THEN {UPDATE SET ... | DELETE | DO
    NOTHING}`;
  - `WHEN NOT MATCHED [BY TARGET] [AND <condition>] THEN {INSERT
    [(columns)] VALUES (...) | INSERT DEFAULT VALUES | DO NOTHING}`;
  - `WHEN NOT MATCHED BY SOURCE [AND <condition>] THEN {UPDATE SET ... |
    DELETE | DO NOTHING}`.
- Each row takes the first `WHEN` clause whose kind and condition fit; a
  row that fits none stays as it is (or is not inserted).
- The source is a table, view, Parquet file, table function, `VALUES` or
  a subquery, each with an optional alias (no join tree, as in PostgreSQL).
- A target row that more than one source row would update or delete
  makes the statement fail (category `execution`), as in PostgreSQL and
  the SQL standard; DuckDB picks one silently (tested).
- `MERGE` returns `count`: rows inserted, updated and deleted.
- Keys and `NOT NULL` are checked on the statement's result, as for
  `UPDATE` and upserts.
- Transactions and persistence: a `MERGE` that updated or deleted rows is
  a rewrite of the target (conflicts and log as for `UPDATE`); one that
  only inserted is an insert.

SQL surface: the statement `MERGE`. No functions, settings or system
tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `table-storage`: new requirement "Merge rows".
- `transactions`: new requirement "Merges under concurrency".

## Non-goals

- `RETURNING` and `merge_action()`.
- DuckDB's shorthands `UPDATE SET *`, `INSERT *` and `INSERT BY NAME`, and
  its `ERROR` action.
- `WITH` before `MERGE`.
- A join tree as the source (a subquery holds one).

## Impact

- `src/sql/`: `ast.Merge`; the parser reads `MERGE` and its clauses.
- `src/plan/binder.zig`: `bindMerge`: the target with positions joined
  with the source (inner, left, right or full join by the clauses), the
  action and new values per row as `CASE` expressions.
- `src/exec/dml.zig`: a `merge` kind with an action per row.
- `src/session/session.zig`: runs it like an upsert.
- Tests: `tests/slt/table-storage/merge.slt`,
  `tests/slt/transactions/merges.slt`, parser tests.
