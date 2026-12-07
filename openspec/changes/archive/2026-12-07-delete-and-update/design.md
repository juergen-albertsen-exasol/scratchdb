## Context

A table's rows are a `Version` (`exec/table.zig`): an immutable list of
reference-counted `Segment`s of up to `batch_size` rows. Versions only
grow today: an insert copies a partly filled last segment and appends new
segments (`Built`), and three places rely on that:

- `catalog.merge` replays a transaction's inserts onto rows committed
  meanwhile by taking its rows after `base.rows` (`table.rebase`);
- `storage/changes.zig` logs the rows after the old version's row count
  (`insert`);
- a checkpoint appends the rows after `Stored.rows` as one data file
  (`storage/tables.zig`).

Keys (`PRIMARY KEY`, `UNIQUE`) have hash indexes (`hash.GroupTable`) of the
newest committed keys; a transaction keeps private indexes of the keys it
inserted and checks them at commit. A `GroupTable` cannot remove a key.

The step 10.1 spike and the "Deletes are copy-on-write" row of
`ROADMAP.md` decided that deletes rewrite whole data files, without
Iceberg delete files.

## Goals / Non-Goals

**Goals:** `DELETE` and `UPDATE` with PostgreSQL's and DuckDB's syntax
(`USING`, `FROM`), on tables in memory and in data directories, inside
transactions, logged, checkpointed into Iceberg, with keys and `NOT NULL`
enforced.

**Non-Goals:** see the proposal.

## Decisions

### D1. Syntax

```
DELETE FROM <table> [[AS] alias] [USING <from item>, ...] [WHERE <cond>]
UPDATE <table> [[AS] alias] SET <column> = {<expr> | DEFAULT} [, ...]
       [FROM <from item>, ...] [WHERE <cond>]
```

This is PostgreSQL's and DuckDB's syntax (tested with DuckDB 2.0.1;
PostgreSQL from documentation). SQLite has `UPDATE ... FROM` but no
`DELETE ... USING` (tested). The target is a table name of one to three
parts; an alias hides the table's name, as in `FROM`. A `SET` column is
an unqualified column name (PostgreSQL refuses `SET t.a = ...`; so do
we, with category `syntax`). Without an alias, `SET`, `USING`, `FROM`
and `WHERE` after the name are clause words, never aliases.

`DELETE` and `UPDATE` stay names everywhere but as a statement's first
word, as `INSERT` does. The parser reads them into `ast.Delete` and
`ast.Update`.

### D2. Binding: a query over the target with row positions

`DELETE` and `UPDATE` bind into one plan each (`binder.bindDelete`,
`bindUpdate`), a query whose `FROM` is the target followed by the
`USING`/`FROM` items, combined as cross joins and filtered by `WHERE` as a
`SELECT` would be (join pushdown included). The target's table source
pushes one more column, the row's position in the version (a `BIGINT`,
0-based): `bound.Source.table` becomes `{ version, positions: bool }`, and
the scan fills a position vector per segment. In the scope that column is
`virtual` (not part of `*`) and nameless (an empty name, which no
identifier can spell), so only the binder refers to it.

The plan's projections are:
- `DELETE`: the position;
- `UPDATE`: the position, then one expression per table column: the
  column itself, or the assigned expression converted to the column's
  type as `INSERT` converts (`assignConversion`), or the column's default
  (bound from its text as `INSERT` does).

`WHERE` and `SET` refuse aggregates and window functions (category
`binding`, naming the clause, as `WHERE` does in a query); subqueries are
allowed, correlated ones included. A `SET` that names an unknown column,
or a column twice, fails with `binding`. Every expression reads the rows
as of the statement's start (snapshot reads), the target included: `UPDATE
t SET a = (SELECT max(a) FROM t)` sees the old maximum.

Rejected: a dedicated delete operator that evaluates `WHERE` per segment.
It would not support `USING`/`FROM`, subqueries or join pushdown without
duplicating what the pipeline does; the position column costs one
`BIGINT` vector per batch.

### D3. Execution: collect, then build the next version

`exec/dml.zig` is the sink of these plans (`Dml`). It collects, per
pushed batch:
- the positions (`DELETE`); a position may come several times through a
  join and counts once;
- the positions and the new rows (`UPDATE`), the rows copied into
  segments of its own (`Built`'s segments, unrelated to the table). A
  position that comes twice is an `execution` error: `UPDATE ... FROM`
  matched one row of the target with more than one row of `FROM`.
  PostgreSQL (from documentation), DuckDB and SQLite (both tested) use one
  of the matches, which one is not defined; an error is the predictable
  choice and is what the SQL standard requires of `MERGE` (step 10.3.3).
  `NOT NULL` is checked here, per batch, with the message of inserts.

After the plan has run, positions are sorted (with the index of their
new row) and the next version is built (`table.Rewrite`), walking the old
segments in order:
- a segment without deleted or updated rows is shared (retained);
- otherwise its remaining rows, old or new, are appended to fresh
  segments, which `Rewrite` fills to `batch_size` before starting another,
  so neighboring touched segments are compacted together.

Rows keep their order: `UPDATE` changes rows in place (as DuckDB does;
PostgreSQL moves updated rows), `DELETE` keeps the order of the others.
Costs: the scan reads every row (plus `USING`/`FROM`); building copies
only touched segments, O(rows in touched segments).

A statement that deletes or updates no rows leaves the version as it was
(the same pointer), so nothing is logged or checkpointed. `count` is the
number of distinct rows deleted or updated; an `UPDATE` that writes a
row's old values counts and rewrites it, as in PostgreSQL and DuckDB.

### D4. Segment lineage

Every segment gets a `lineage` (a `u64` from a process-wide atomic
counter). A segment that `Built.room` starts as a copy of a partly filled
last segment inherits its lineage; every other new segment has a new one.
Within committed history a lineage only ever grows at its end: a refilled
copy holds the same first rows. So "the first `n` rows of `old` are the
first `n` rows of `new`" can be decided from pointers and lineages alone.

A segment that `table.Rewrite` fills starting with the first rows of an
old segment (an `UPDATE` or `DELETE` copies a touched segment up to its
first changed row) gets a new lineage but records them as its `prefix`
(the old lineage and the row count); refilled copies inherit it. Found
in implementation: without it, an `UPDATE` of the last row of a table
whose rows all sit in one segment counted as changing every row, and
the checkpoint after it rewrote every data file.

- `table.sharedRows(lineage, len, seg)`: the first rows `seg` shares with
  a committed segment of that lineage and length: as many as both have
  when `seg` is of the lineage, its prefix's rows when the prefix is.
- `table.unchangedPrefix(old, new)`: walking `old`'s segments, the same
  pointer at the same index adds its rows; at the first other segment,
  `sharedRows` adds its rows and the walk stops.
- `table.appended(old, new)`: `unchangedPrefix(old, new) == old.rows`.

These replace the "versions only grow" assumption in the merge (D7), the
log (D8) and checkpoints (D10).

Rejected: row identities (a hidden row id column): memory for every row
of every table, for what segment identity already tells.

### D5. Keys checked once per statement

When a statement removes rows from a table with keys, or assigns a key
column, the key indexes of the next version are rebuilt from its rows
(`table.buildKeys`); a duplicate found while building fails the statement
with `constraint` and the message of inserts. Checking after the whole
statement is what DuckDB does (tested: `UPDATE t SET id = id + 1` over
keys 1, 2, 3 succeeds) and what the SQL standard says for non-deferred
constraints; PostgreSQL checks each row and can fail there (from
documentation), SQLite fails (tested). An `UPDATE` that assigns no key
column and removes no rows leaves the indexes alone.

A rebuild is O(rows of the table). It replaces removing keys from a
`GroupTable`, which has no removal; a table index with removal (or
tombstones) is a later optimization if `DELETE` of few rows from large
keyed tables turns out to matter.

### D6. Keys in a transaction

A transaction's private keys of a committed table (`PrivateKeys`) get a
mode:
- `added` (as before): the keys this transaction inserted; inserts check
  the committed index, then the private one;
- `full`: the keys of every row of the transaction's version, after a
  statement rebuilt them (D5); inserts check only the private index.

A statement that rebuilds keys hands its new indexes to the transaction
only when it succeeds (the old ones are freed); a failed statement leaves
them as they were. A table the transaction created keeps its keys in its
own indexes, which a rebuild replaces in place.

At `COMMIT` a table in `full` mode: the rows other transactions appended
meanwhile (D7) are checked against the private indexes and added to them
(a duplicate fails with `constraint`), then each private index is swapped
with the committed one, which `Commit.undo` swaps back if the log write
fails, and `rollback` frees.

### D7. Conflicts per table

Comparing `base`, the transaction's `work` and the database's `current`
version of a table:
- `work` appended to `base` (inserts only): rebased onto `current` as
  before, whatever others did, unless they dropped or replaced the table;
- `work` rewrote `base` (a delete or update), `current == base`: `work`
  is taken;
- `work` rewrote `base`, `current` appended to `base` (others inserted):
  the rows `current` has after `base.rows` are appended to `work`;
- `work` rewrote `base`, `current` rewrote `base` too: `conflict`, with
  the message of other conflicts (`table "t" was changed by a concurrent
  transaction`).

So two transactions that delete or update the same table conflict even
when their rows differ. PostgreSQL and DuckDB detect conflicts per row
(from documentation; DuckDB: "Conflict on tuple deletion"); Iceberg
writers per data file; Snowflake locks the table for the duration of a
DML statement, so concurrent ones wait (from documentation). Per row
would need row identities (D4); analytical workloads rarely update one
table from two transactions at once. Rejected for now: per segment
(conflicts would depend on where rows happen to lie). A transaction that
dropped or replaced a table conflicts with a concurrent delete or update
as it does with a concurrent insert.

### D8. The log change `rewrite`

`changes.compute` describes a table whose version changed but was not
`appended` as `rewrite` (tag 7): the table's id, then runs that build the
new version from the old one in row order:

```
u64 table id   u32 run count   runs
run: u8 0 (keep)  u64 first row  u64 row count     -- rows of the old version
     u8 1 (rows)  u64 row count  chunks             -- new rows, log encoding
```

The runs come from segment identity: a new segment that is an old one
keeps its rows; one with an old segment's lineage, or with a prefix of
it, keeps the rows they share (`sharedRows`) and adds the rest as new
rows; any other segment is new rows.
Adjacent runs of one kind are merged. A `DELETE` of one row therefore
logs the rest of its segment (up to 2,047 rows), not the table. Positions,
not segments, address rows, since a version loaded from a checkpoint has
a different segment layout than the one that was logged (D10).

Replay builds the new version with `table.Rewrite` (whole old segments
shared, partial ranges copied), rebuilds the key indexes (a duplicate or a
`NOT NULL` violation is damage), and checks that the runs stay inside the
old version (else damage). The log format version stays 1: older logs
have no tag 7, and an older scratchdb reading a newer log fails on the
unknown tag as damage.

### D9. Row order is kept across restarts

Replay and checkpoints keep each table's row order: the log addresses
rows by position (D8), and checkpoints keep data files in order (D10).
Queries do not depend on it, but `SELECT * FROM t` without `ORDER BY`
returns the same order before and after a restart, which keeps the
persistence tests simple and avoids surprising users.

### D10. Checkpoints rewrite from the first changed file on

`Stored` (per table id, what the last checkpoint wrote) gains the layout
of the version it wrote: per segment its lineage and row count, kept in
memory only (set from the loaded version when the directory is opened).
A checkpoint computes the unchanged prefix `p` of the current version
against that layout (D4: a segment of the layout's lineage and length
keeps all its rows; at the first other one, `sharedRows` counts and the
walk stops):
- `p == Stored.rows`: rows were only appended; one `append` snapshot as
  before;
- otherwise: the data files (in sequence-number order, their row counts
  summed) are kept up to the last one that ends at or before `p`; that
  file's end is `s`. The files after it are removed, and the rows from
  `s` on are written as one new data file, in one snapshot: `overwrite`
  when it adds a file, `delete` when the table has no rows after `s`.

The new file's sequence number is higher than every kept file's, so
loading (files by sequence number) gives the rows in order. Rewriting
every file after the first changed one (instead of only changed ones)
keeps that order with one rule; a delete near the start of a table
rewrites the rest of it. Removed files go when the snapshots that list
them expire (table-file-cleanup).

Rejected: Iceberg position or equality delete files (decided against in
`ROADMAP.md`: readers, the step 14 cache and other tools would have to
merge them).

## Risks / Trade-offs

- [A small `DELETE` on a large keyed table rebuilds its key indexes] →
  O(table) per statement; acceptable for analytical use, revisit with a
  removable index (D5).
- [A delete near the start of a large table rewrites most of it at the
  next checkpoint] → I/O proportional to the table; compaction (an open
  question of `ROADMAP.md`) and smaller files later can bound it.
- [Concurrent updates of one table conflict] → retry; documented in the
  spec (D7).
- [Compacted segments leave partly filled segments in the middle of a
  version] → scans push smaller batches; later inserts do not refill
  them. A rewrite packs neighboring touched segments (D3).
