## Context

A table (`exec.table.Table`) is immutable once created: name, columns,
defaults and keys live in its arena, and its rows are the `Version` the
catalog snapshot pairs it with. Snapshots are compared by name and object
identity at commit (`catalog.merge`) and in the log (`changes.compute`).
Views are stored as text and bound again at every use. Checkpointed
tables are Iceberg tables whose columns carry field ids `1..n`, and the
stored rows of a version point into their data files (`stored.File`,
mapped by field id).

Decisions of 2026-12-22 (all as recommended; the comparison is in the
`ROADMAP.md` row of step 20): (1b) renames carry into views, breaking
drops and type changes are refused naming the view; (2) `SELECT *` views
gain added columns; (3) several actions per statement, all or nothing;
(4) explicit-`CAST` conversions plus `USING`; (5a) `ADD PRIMARY KEY`,
`ADD UNIQUE`, `DROP CONSTRAINT` now; (5b) dropping a key column refused;
(6) conflict with concurrent changes; (7) `DESCRIBE` gains `key`,
`default`; (8) `SHOW CREATE TABLE`/`VIEW` as one column `sql`.

## Goals / Non-Goals

Goals: every action of the proposal, in memory and in a data directory,
inside transactions, with views kept working. Non-goals: see the
proposal; above all, `ADD`/`DROP`/`SET DATA TYPE` rebuild rows rather
than keep stored files.

## Decisions

### D1. An altered table is a new `Table` with the same id

`ALTER TABLE` builds a new `Table` (`Table.create` from a `Definition`)
with the old table's `id`, its new name, columns, defaults and keys, and
puts it into the working snapshot under its (new) name, removing the old
name. The new table starts uncommitted (`committed = false`), as a table
the transaction created: inserts later in the transaction go straight
into its own key indexes, and the commit marks it committed. Everything
that compares entries already handles this: `catalog.merge`'s
validation sees the old entry replaced (or dropped and a new name
created) and reports a `conflict` when another transaction changed the
table meanwhile (decision 6); the private keys of the old table are
ignored at commit ("keys of tables the transaction dropped again").

Rejected: changing the `Table` in place. Snapshots, statements and other
transactions hold it; copy-on-write is the catalog's rule.

### D2. Columns keep field ids

`exec.table.Column` gains `field_id: u32` and `Table` gains
`next_field_id: u32` (Iceberg's `last-column-id` + 1). `CREATE TABLE`
numbers columns `1..n` (`next_field_id = n + 1`), so nothing changes for
tables never altered. `ADD COLUMN` takes `next_field_id` and increments
it; `DROP COLUMN` leaves it; `RENAME` keeps the id; `SET DATA TYPE`
(a type that differs, or `USING`) gives the column a new id, so a data
file of the old type is never read as the new one (Iceberg allows only a
few promotions under one id; a new id is always valid). Field ids are the
link between table columns and Parquet columns: `stored.File.open`,
`tables.columnSpecs`, statistics of new data files, the Iceberg schema,
and `tables.open`'s schema check all use them instead of positions.

### D3. Metadata-only actions keep the rows; others rebuild them

An action list *keeps the layout* when the new columns are the old
columns in the old order with the same field ids (renames, defaults,
`NOT NULL`, keys). Then the new table gets the old `Version` as it is
(segments shared, stored segments untouched, no row copied).

Otherwise (`ADD COLUMN`, `DROP COLUMN`, `SET DATA TYPE`) the session
(`alter.Working.rebuildQuery`) generates the query that computes the new rows from the old table,

```sql
SELECT "a", CAST(("b") AS INTEGER) AS "b", CAST((<default>) AS T) AS "c"
FROM "catalog"."schema"."t"
```

(an unchanged column as itself; a retyped one as `CAST(<column or USING
expr> AS <type>)`; an added one as `CAST(<default> AS <type>)` or a typed
NULL), binds it, and the session runs it through the insert sink into an
empty version of the new table (`insertRows`, as `CREATE TABLE ... AS`),
so `NOT NULL` and keys are checked per row, large results stream into load
files, and the memory limit and spilling apply. The query text is
generated (no new plan node), the user's `DEFAULT`/`USING` texts copied
into it, so error spans point into it. Implementation: the casts are part
of the text, the type written by `SqlType`'s formatter (`{f}`, the SQL
name `SHOW CREATE` prints too, which the registry parses back, nested
types included); the session checks that every bound column has the new
column's type (`internal` otherwise). A column retyped twice in one
statement nests the casts. A conversion failure keeps the `CAST`'s
failure (category `type`, as `CAST('x' AS INTEGER)` fails), prefixed
`column "<name>": ` (the retyped columns' names).

Rejected for now: keeping stored files for `ADD COLUMN` (Iceberg
`initial-default`) and `DROP COLUMN` (unmapped field ids). It needs
`stored.File` fills per table version and readers that support v3
defaults; recorded as a later improvement in `roadmap/` (persistence
topic of `ROADMAP.md` open questions).

### D4. Checks of the kept layout run as queries

With the layout kept, `SET NOT NULL` and `ADD PRIMARY KEY` (whose columns
become `NOT NULL`, as in `CREATE TABLE`) run `SELECT 1 FROM t WHERE "c"
IS NULL LIMIT 1`, and `ADD PRIMARY KEY`/`ADD UNIQUE` run `SELECT <keys>
FROM t WHERE <keys> IS NOT NULL GROUP BY <keys> HAVING count(*) > 1 LIMIT
1` (`UNIQUE` skips rows with a NULL key, as inserts do). These see stored
and held rows alike. A hit fails with the insert's `constraint` messages
(`NULL value in column ... violates NOT NULL`, `duplicate key (...) =
(...) violates the ... constraint`). Then the new table's indexes are
built over the held rows (`table.buildKeys`), keeping the invariant of
keys-from-files (indexes hold held rows' keys; stored rows are probed).

### D5. The working definition: `session/alter.zig`

Implementation (changed from a planned `Binder.bindAlterTable`: the work
needs the table object, its version and the transaction's snapshot, which
only the session holds, and runs several generated queries, so it lives
in the session; the binder contributes `checkDefault`, `bindTypeName`,
`nameText` and the watch of D6). `session/alter.zig`'s `Working` starts
from the old `exec.table.Table` and applies the actions in order to a
working definition: per new column its name, type, `NOT NULL`, default text,
field id and source (`old` index, `converted` from an expression text, or
`added`); the keys; the new name; the columns tightened to `NOT NULL` and the keys
added (for D4). `keepsLayout` decides between D3 and D4, `definition`
gives the new table's `Definition`, `rebuildQuery` the query of D3. Names in actions resolve against the working
definition (`ADD c ..., ALTER c SET DEFAULT 1` works); `USING` and
`DEFAULT` expressions read the table as it was before the statement.
Defaults are checked as `CREATE TABLE` checks them (bound once, assignment
conversion to the column's type). Every check that needs no data
(unknown and duplicate names, the last column, key columns, two primary
keys, unknown constraint names) fails before anything runs.

### D6. Views: rewrite on rename, rebind after the change

Before the new snapshot is built, when columns or the table were renamed,
every view of the table's catalog is bound against the old snapshot with
a `Binder.watch` set: the table (catalog, schema, name) and per column the
new name, if renamed. `tableRef` records the span of a table name that
resolves to the table, and marks its scope columns; `columnRef`/
`findColumn` record the span of the name part of every reference that
resolves to a marked column. Spans are kept only inside the watched
view's own text (nested views' texts lie beyond it, since `viewQuery`
appends texts to `Binder.text`). The rewrite then replaces, from the end:

- a table name with the new name followed by `AS <old name>` when the
  reference had no alias, so qualified column references (`t.a`) keep
  working;
- a column name with the new name, and a bare column reference that is a
  whole select item without alias with `<new> AS <old>`, so the view's
  output columns keep their names (as PostgreSQL's views do).

Names are written quoted when they need quotes (`complete.needsQuotes`).
Views whose text changed are replaced by new `View`s in the new snapshot.
Then every view of the catalog that bound before the change is bound
again (as `SELECT * FROM <view>`, with access checks off, as
`information_schema.columns` does); the first that fails makes the
`ALTER TABLE` fail with category `binding`, the message `cannot alter
table "<t>": view "<v>" would fail: <inner message without its prefix>`
and the hint
`change or drop the view first`. A view that did not bind before is left
alone. Cost: two bindings of every view of the catalog per `ALTER`, which
catalogs of hundreds of views afford.

Rejected: dependency tracking stored with views (PostgreSQL); views are
text, and binding again finds every dependency, including through other
views.

### D7. Log: change `alter_table` (tag 12)

`changes.compute` finds, per schema, a table of the new snapshot whose
`id` belongs to a table of the old snapshot's schema that is a different
object: an altered table. The old name is dropped as before (`drop_entry`,
whose replay now keeps a dropped table for the rest of its record), and in
the new table's place `alter_table` is written: table id, new name, every
column (name, type, `NOT NULL`, default, field id), `next_field_id`, the
keys, and `keep_rows` (the layout was kept, D3). Then its rows: with
`keep_rows`, the difference between the old and the new version as for a
table that kept its object (appended or rewritten); otherwise all rows of
the new version (`insert`/`load`). Replay takes the table of that id from
the dropped ones of the record, or else from the snapshot (removing its
entry), builds the new table (committed) with the old version or an empty
one, and indexes its held rows (`table.buildKeys`). Pitfall found while
implementing: the replay of `create_table` filled columns field by field
and left `field_id` undefined; every decoder of columns sets it (0 means
"by position"). A renaming cycle in
one transaction (`a` to `b`, `b` to `a`) replays, since both old names are
dropped first.

A table created in the transaction whose field ids are not `1..n` (created
and altered before the commit) is logged as `create_table` followed by
`alter_table` with `keep_rows`, so its load files' field ids match.

### D8. Checkpoints evolve the Iceberg schema

`tables.write` compares the stored Iceberg schema with the table's columns
(field ids, names, types, `required`) and, when they differ, passes the
new schema and the new `scratchdb.sql-types` property in its commit
(`iceberg.Table.commit`'s `schema`, now with ids given rather than
assigned, and a new `properties` field). A change of the schema alone
(renames, defaults are not in Iceberg; `NOT NULL`) commits a new metadata
version without a new snapshot. A rebuilt table (D3) has no row of the
stored files left, so the existing rule replaces all files with one in an
`overwrite`. The table keeps its directory (`<name>-<id>`, named at its
first checkpoint) after `RENAME TO`. The catalog file writes each column's
`field_id` and the table's `next_field_id`; reading a file without them
(written before) takes `1..n` and `n + 1`.

### D9. Owners and grants follow a rename

`access.commitPairs` drops the entries of names that are gone and makes
the committing user the owner of new names. For a table whose id is in
the current snapshot under another name (renamed), it instead copies the
old name's owner and grant entries to the new name, then drops the old
ones. Altering needs ownership (`mustOwn`), as other DDL.

### D10. `DESCRIBE` and `SHOW CREATE`

`bound.TableScan` gains per column the default text and a key mark
(`PRI` when in the primary key, else `UNI` when in a unique key), read by
`describe` as `notNull` reads `not_null`; other sources give NULL.
`SHOW CREATE TABLE|VIEW <name>` is parsed into `ast.ShowCreate` and run by
the session against the transaction's snapshot: a table as `CREATE TABLE
<name> (<col> <type>[ NOT NULL][ DEFAULT <text>], ..., PRIMARY KEY (...),
UNIQUE (...))`, a view as `CREATE VIEW <name>[ (<cols>)] AS <text>`;
the name qualified by its schema unless `public`, names quoted when needed,
types by their SQL names. `SHOW CREATE TABLE` of a view gives the view's
statement; `SHOW CREATE VIEW` of a table fails (`binding`, "is a table").
Reading needs `SELECT` on the object for users who are not admins (as
`DESCRIBE`).

## Risks / Trade-offs

- [Rebuilding a large table holds two copies until commit] → streaming
  loads write the new rows to files beyond 122,880 rows; the old version
  is released at commit. Metadata-only paths stay cheap.
- [A view rewrite may produce text that no longer binds in odd cases,
  e.g. `USING (b)` joins] → the rebind check refuses the `ALTER`, naming
  the view; nothing is changed.
- [Field ids change a stored format] → readers default missing field ids
  to positions; no format version bump is needed, older binaries cannot
  read a catalog file of an altered table correctly only if columns were
  dropped or added, which older binaries never produced.

## Migration Plan

None: data directories without field ids read as before.

## Open Questions

None.
