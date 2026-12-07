## Context

Step 10.3.1 (`delete-and-update`) gave tables `DELETE` and `UPDATE`: a
target scan with row positions, the DML sink (`exec/dml.zig`) that builds
the next version with `table.Rewrite`, keys rebuilt once per statement
(`table.buildKeys`, private keys in mode `full`), rewrites in the log and
in checkpoints. `INSERT` runs its plan into the insert sink
(`exec/insert.zig`), which checks `NOT NULL` and every key per batch
against the committed index and the transaction's private index.

Step 10.3.2 adds upserts on top of both. The decisions below were taken
on 2026-12-07 with the recommended options (the owner asked to apply
step 10.3 "following your recommendations"); each lists how other
databases behave (PostgreSQL and SQLite from documentation unless marked
tested; DuckDB 2.0.1 and SQLite 3.54 tested locally).

## Goals / Non-Goals

**Goals:** `ON CONFLICT ... DO NOTHING`, `ON CONFLICT ... DO UPDATE`,
`INSERT OR IGNORE`, `INSERT OR REPLACE`, an alias for `INSERT`'s target;
the transaction, log and checkpoint behavior of step 10.3.1 for upserts
that update.

**Non-Goals:** see the proposal (`RETURNING`, `ON CONSTRAINT`, partial
targets, several clauses, MySQL's forms, waiting on concurrent inserts).

## Decisions

### D1. Syntax: PostgreSQL's clause, DuckDB's shorthands

```
INSERT [OR IGNORE | OR REPLACE] INTO name [AS alias] [(columns)] source
  [ON CONFLICT [(column, ...)] {DO NOTHING | DO UPDATE SET column = {expr | DEFAULT}, ... [WHERE condition]}]
```

PostgreSQL 9.5+, DuckDB and SQLite 3.24+ write `ON CONFLICT` this way;
`excluded` names the proposed row in all three. `INSERT OR IGNORE` and
`INSERT OR REPLACE` come from SQLite; DuckDB gives them the meaning of
`ON CONFLICT DO NOTHING` and `ON CONFLICT DO UPDATE SET` (every non-key
column) on the only key, which is what we take: SQLite's `OR REPLACE`
deletes every row that conflicts on any key and inserts the new one, a
different result on tables with several keys. The alias requires `AS`
(PostgreSQL's rule; DuckDB accepts it too, tested). `SET` reuses `UPDATE`'s
assignment parser: `DEFAULT` is the column's default, a column is a bare
name. `ON` and `CONFLICT` are read only after the source, so a query
source ends before `ON CONFLICT` (a join's `ON` needs a join before it);
`conflict`, `nothing`, `excluded`, `ignore` and `replace` stay names.

Rejected: MySQL's `ON DUPLICATE KEY UPDATE` (no other database we follow
has it); `MERGE` only (step 10.3.3 adds it as well).

### D2. The conflict target and the arbiter keys

The target lists columns; it matches the key whose column set is the
same (order free), else `binding` ("ON CONFLICT (v) matches no PRIMARY
KEY or UNIQUE key of table t"). Without a target, `DO NOTHING` uses every
key (all three databases), and `DO UPDATE` the table's only key: DuckDB
(tested: "Conflict target has to be provided for a DO UPDATE operation
when the table has multiple UNIQUE/PRIMARY KEY constraints") and SQLite
allow that, PostgreSQL always needs a target for `DO UPDATE`. Ease of
use decides for DuckDB's rule. A table without keys: `DO NOTHING` inserts
everything (nothing can conflict, as in DuckDB); `DO UPDATE` is a
`binding` error (no key to match on).

The keys that decide are the statement's arbiter keys; a conflict on any
other key is a `constraint` error, as in a plain `INSERT` (PostgreSQL,
DuckDB).

### D3. A row hit twice: an error for `DO UPDATE`, the first wins for `DO NOTHING`

`DO UPDATE` that would update one existing row for two new rows, or
insert two new rows with one arbiter key, fails with `execution`:
"ON CONFLICT DO UPDATE cannot change a row a second time" plus a hint to
make the new rows unique per key. PostgreSQL does the same ("command
cannot affect row a second time"); DuckDB keeps the first new row's
value silently (tested), SQLite applies the rows in order (tested: the
last value wins). Silently dropping or overriding data is the worse
surprise, and it matches `UPDATE ... FROM`, which fails when several `FROM` rows
match one row (step 10.3.1).

`DO NOTHING` inserts the first of new rows that share an arbiter key and
skips the rest; all three databases agree.

### D4. `DO NOTHING` in the insert sink

`Insert.begin` takes the arbiter keys (`skip: []const bool` per key). Per
batch, before the usual checks, `Insert.skipConflicts` decides per row,
in order: a row whose values of some arbiter key (all non-NULL) are in
the committed index (when the sink checks it), the target index (private
or the table's own) or a per-batch table of the rows kept so far, is
dropped; a kept row adds its arbiter keys to the per-batch tables. The
kept rows are gathered into a batch of their own, which then goes through
`NOT NULL`, every key's check (so a non-arbiter conflict still fails) and
the copy, unchanged. `count` is the rows inserted.

Rejected: an anti-join in the plan per key (one join per key for the
form without a target; duplicates among the new rows would still need
the sink).

### D5. `DO UPDATE` as a join feeding the DML sink

The binder binds the insert's source as for a plain `INSERT` (columns,
conversions, defaults) into a derived table `excluded` with the table's
columns, and builds, as for `UPDATE ... FROM`:

```
SELECT t.<pos>,                                                   -- position, NULL for a new row
       CASE WHEN t.<pos> IS NULL THEN excluded.c ELSE <SET expr or t.c> END, ...
FROM excluded LEFT JOIN t ON excluded.k1 = t.k1 AND ...            -- the arbiter key
WHERE t.<pos> IS NULL OR (<condition>)
```

The target is scanned with positions (`positions_target`), named by its
alias or name; `excluded` is in scope as a table. `CASE` evaluates the
`SET` expressions only on matched rows, so they never see the NULLs of an
unmatched row. Equality joins never match NULL keys, so a new row with a
NULL in the key is inserted, as `NULL` never conflicts.

The DML sink gets a third kind, `upsert`: a row with a position is an
update (as `UPDATE`), one without a position a new row, kept in its own
segments in arrival order. `finish` fails on a repeated position (D3),
and on two new rows with one arbiter key (a `hash.GroupTable` over the
new rows' key columns, NULL keys skipped). It returns the rewritten
version (or none when nothing matched) and the new rows.

### D6. Running an upsert in the session

- Only new rows (nothing matched, or every match filtered by `WHERE`):
  they go through the insert sink onto the statement's version, exactly
  as a plain `INSERT` (private keys, committed check): the table is only
  appended to, so the transaction rules of inserts apply.
- Some rows updated: the next version is the rewrite followed by the new
  rows (`table.rebase` onto it, so its last segment is refilled); the
  key indexes are rebuilt over it (`table.buildKeys`) and handed to the
  transaction (`setKeys`, mode `full`), as for `UPDATE`; a duplicate is
  a `constraint` error naming the key. `NOT NULL` of updated rows is
  checked by the DML sink, of new rows by the same sink, as both are
  pushed through it.

Rebuilding every key after any update is O(rows of the table) per
statement; it is what `DELETE` and key-changing `UPDATE` already do, and
the simplest correct rule when updated and inserted rows meet. Updates
that touch no key column could keep the indexes and add the new rows'
keys only; left for later, when a benchmark asks.

### D7. `INSERT OR REPLACE`

The binder expands it into `DO UPDATE` on the only key (binding error
naming `OR REPLACE` otherwise) with `SET c = excluded.c` for each column
not in the key; a table whose columns are all key columns gets no `SET`
and acts as `DO NOTHING` (DuckDB: the same row stays). `INSERT OR IGNORE`
is `DO NOTHING` without a target.

### D8. Transactions and persistence

Nothing new: an upsert that updated rows produces a rewritten version
(conflict with other rewrites, merge with others' appends, a `rewrite`
log change, the checkpoint rule of step 10.3.1); one that only inserted
produces an appended version. `DO NOTHING` against the committed index
skips rows that others committed after the transaction began (the same
index a plain insert would fail on), which is the friendlier reading of
"skip what exists"; with `full` private keys (the transaction already
rewrote the table) rows committed meanwhile are not seen and the commit
fails on them with `constraint`, as it would for a plain insert.

## Risks / Trade-offs

- Key indexes rebuilt per updating upsert (D6): a cost on large tables
  with frequent small upserts. Mitigation later: incremental key update
  when no key column changes.
- The join reads the whole target table per `DO UPDATE` statement (a hash
  join with the new rows as the probe side and the table as the build
  side, or the other way round): a point upsert scans the table. Key
  index lookups would avoid it; the indexes do not map keys to positions
  yet.
- `DO NOTHING`'s per-row decision runs one hash lookup per row and key,
  like a plain insert's checks.

## Migration Plan

None: new syntax only.

## Open Questions

None.
