## Context

Steps 10.3.1 and 10.3.2 built the parts `MERGE` needs: a target scan with
row positions, the DML sink that turns positions and new values into the
next version (`exec/dml.zig`), its `upsert` kind with new rows kept
apart, keys rebuilt per statement, and the session path that inserts new
rows through the insert sink when nothing was rewritten
(`session.upsertRows`). `MERGE` generalizes `ON CONFLICT DO UPDATE`: any
match condition, deletes, several clauses, and target rows without a
source row.

Decisions taken 2026-12-07 with the recommended options (the owner asked
to apply step 10.3 "following your recommendations"). PostgreSQL from
documentation; DuckDB 2.0.1 tested locally.

## Goals / Non-Goals

**Goals:** the SQL standard's `MERGE` with PostgreSQL 17's `BY SOURCE` /
`BY TARGET`, `DO NOTHING` and `INSERT DEFAULT VALUES`.

**Non-Goals:** see the proposal.

## Decisions

### D1. Syntax

```
MERGE INTO name [[AS] alias] USING source [[AS] alias [(columns)]] ON condition
  { WHEN MATCHED [AND condition] THEN { UPDATE SET c = {expr | DEFAULT}, ... | DELETE | DO NOTHING }
  | WHEN NOT MATCHED [BY TARGET] [AND condition] THEN { INSERT [(columns)] VALUES (items) | INSERT DEFAULT VALUES | DO NOTHING }
  | WHEN NOT MATCHED BY SOURCE [AND condition] THEN { UPDATE SET ... | DELETE | DO NOTHING } } ...
```

PostgreSQL 17 and DuckDB accept exactly this (DuckDB tested with every
clause kind); SQL Server has `BY SOURCE`/`BY TARGET` too, the standard and
Snowflake only `MATCHED`/`NOT MATCHED` (from documentation). An action
that does not fit its clause (`INSERT` after `MATCHED`, `UPDATE` after
`NOT MATCHED`) is a `syntax` error, as in PostgreSQL. The source is one
table reference (`Parser.joinTree` read, a join refused), as PostgreSQL
allows a table or a subquery. `merge` and `matched` stay names; `MERGE` is
a statement's first word only.

### D2. Binding: target joined with source, actions as `CASE`

`Binder.bindMerge` binds `target <kind> JOIN source ON condition`, the
target first (so it takes the row positions, `positions_target`, before
any table inside the source can) with its scope as in `UPDATE`:

| clauses present | join |
|---|---|
| `MATCHED` only | inner |
| `NOT MATCHED [BY TARGET]` | right (every source row) |
| `NOT MATCHED BY SOURCE` | left (every target row) |
| both kinds of `NOT MATCHED` | full |

A row's kind comes from two columns: the position (NULL when no target
row) and, for left and full joins, a marker of the source row: the
source is bound as `(SELECT *, TRUE AS "") AS <its name>` (the marker
nameless and `virtual`, so `*` and names never reach it), NULL when no
source row. Matched: both present; not matched: no position; not matched
by source: no marker.

The projections are the position, an action code, then every column's
value:

```
action = CASE WHEN kind1 AND cond1 THEN code1 WHEN kind2 AND cond2 THEN code2 ... END
c      = CASE WHEN kind1 AND cond1 THEN value1(c) ... ELSE t.c END
```

(codes: 1 update, 2 delete, 3 insert, 0 do nothing; `value(c)` is the
`SET` value or `t.c` for an update, the inserted value for an insert,
`t.c` for a delete). The filter keeps rows whose action is 1 to 3.
`CASE` evaluates each branch only on rows that reach it. Insert values
are bound like `INSERT`'s (conversions, defaults through
`insertDefaults`); `SET` like `UPDATE`'s (`assignmentsOf`). `WHERE`-like
pushdown does not apply (conditions are per clause).

Rejected: one plan per clause (several scans, and "first clause wins"
across plans needs anti-joins).

### D3. A target row affected twice: an error

When two source rows would update or delete one target row the statement
fails (`execution`, "MERGE cannot change a row of "t" a second time"),
like PostgreSQL ("MERGE command cannot affect row a second time") and the
standard's cardinality violation; DuckDB keeps the first source row's
update silently (tested). Rows whose clause is `DO NOTHING` (or that fit
no clause) are filtered out first, so they never count, as in PostgreSQL.

### D4. Execution: the DML sink's `merge` kind

The sink reads the action column: an update keeps its position and new
row (as `update`), a delete its position with a flag, an insert a new row
(as `upsert`'s new rows). A repeated position fails (D3). `finish`
rewrites the target: deleted rows dropped, updated rows replaced.
Inserted rows that repeat a key are not this sink's concern: the key
check on the result reports them (`constraint`), as PostgreSQL does.

The session runs it as `upsertRows` does (D6 of upserts): only inserts
go through the insert sink onto the statement's version (an insert for
transactions); otherwise the rewrite plus the new rows, every key
rebuilt (a rewrite for transactions). `count` is rows inserted, updated
and deleted, as in PostgreSQL.

### D5. Found while implementing

- `INSERT` values in a `NOT MATCHED` clause may name the target's columns;
  they are NULL there (PostgreSQL refuses such a reference). Likewise the
  source's columns are NULL in `BY SOURCE` clauses.
- `DELETE ... USING`, `UPDATE ... FROM` and upserts did not set the
  `read` flags of a Parquet source (only `select` did), so a Parquet file
  in `USING`/`FROM` crashed the scan; `Binder.markRead` now does it for
  every DML plan (tests in `delete.slt`, `update.slt`, `merge.slt`).

## Risks / Trade-offs

- Every action column repeats the clause conditions: with many clauses
  and columns the conditions are evaluated once per column. Acceptable
  for the usual two or three clauses; a per-row clause index computed
  once would need a level between the join and the projections.
- A full scan of the target per `MERGE`, as for upserts.

## Migration Plan

None.

## Open Questions

None.
