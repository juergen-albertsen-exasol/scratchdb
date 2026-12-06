## Context

This is step 8.2 of `ROADMAP.md`: schemas and views on top of step 8.1's
tables. The code it builds on:

- **Catalog.** `exec/table.zig`'s `Catalog` is one flat list of `*Table`
  (names matched ASCII case-insensitively, spelling kept), owned by
  `Database.tables` and allocated through the accounting allocator.
  Statements of one database run one at a time, so it has no lock.
- **Names.** `ast.TableRef.kind.table`, `ast.CreateTable.name`,
  `ast.Insert.table` and `ast.DropTable.name` are single `ast.Name`s; a
  column reference is `column: { qualifier: ?Name, name: Name }`, a
  qualified star `qualified_star: { qualifier, ... }`.
- **Lookups.** The binder resolves a `FROM` name as a CTE first
  (`findCte`), then through `Env.tables.find`, a callback over the
  session's `Held` list, which retains the table's current version until
  the statement ends and returns a `TableInfo`.
- **DDL.** `session.runStatement` runs `DROP TABLE` without the binder and
  `CREATE TABLE` through `plan.binder.bindCreateTable`.
- **Stored SQL.** Defaults are kept as SQL text and parsed again per
  `INSERT` (`Binder.insertDefaults`); because the binder's spans are
  offsets into `Binder.text`, the default is parsed from `<spaces as long
  as the statement> SELECT <default>` and `Binder.text` becomes the
  statement text plus ` SELECT <default>` (pitfall "A default's spans" in
  `AGENTS.md`).

Decided while proposing (2026-12-06):

- **Views bind at each use.** A view keeps its SQL text; every reference
  binds it again (DuckDB 2.0.1 and SQLite tested: `SELECT *` views pick up
  later columns, `DROP TABLE` under a view is allowed and the view fails at
  its next use). PostgreSQL binds at creation, expands `*` then, and
  refuses `DROP TABLE` while a view depends on the table unless `CASCADE`
  (from its documentation). Chosen for simplicity (no dependency graph)
  and because stored text is exactly what step 10.2 persists.
- **`public` cannot be dropped.** DuckDB refuses dropping `main`
  ("internal system entry", tested); PostgreSQL allows dropping `public`.
  Without a search path, unqualified names would have nowhere to go.

## Goals / Non-Goals

**Goals:**
- The `scratchdb` catalog with schemas, each holding tables and views in
  one namespace; qualified names everywhere a table or view is named.
- Views as stored text, bound at every use, with errors that name the view.
- No change to how tables are stored, scanned or inserted into.

**Non-Goals:**
- `information_schema`, `DESCRIBE` (step 12); a search path; persistence
  (step 10.2); dependency tracking; locking (step 8.3).

## Decisions

### D1. Catalog: schemas holding tables and views

`Catalog` moves to a new file `src/exec/catalog.zig` (a file, not a
directory: the module layout does not change) and becomes a list of
`*Schema`, created with `public` in it. A `Schema` has its `name`
(spelling kept), `tables: ArrayList(*Table)` and `views: ArrayList(*View)`.
A `View` owns its `name`, its query text (`text`, the bytes of the query
after `AS`, including a leading `WITH`) and its column list (`columns`,
names, possibly empty). Everything is allocated through the database's
accounting allocator; a `View` is freed by `DROP VIEW`, `OR REPLACE`,
`DROP SCHEMA ... CASCADE` or `Catalog.deinit`. Lookups are linear scans
with `std.ascii.eqlIgnoreCase`, as today: catalogs hold tens or hundreds of
objects, and a hash map would cost more code than it saves.

`Schema.find(name)` returns `?Object`, `union(enum) { table: *Table, view:
*View }`, so the kind checks of "Tables and views share a namespace" are
one lookup. `Table` itself does not change; dropping a table still only
destroys the `Table` struct, while statements holding its version keep
reading it (D2 of in-memory-tables).

Alternatives: one list of objects with a kind tag (fewer lists, but every
table-only caller would unwrap); keeping `Catalog` in `table.zig` (it now
knows views, which have nothing to do with table storage).

### D2. Qualified names in the AST

`ast.QualifiedName { catalog: ?Name, schema: ?Name, name: Name, span }`
replaces `Name` in `TableRef.kind.table`, `CreateTable.name`,
`Insert.table` and `DropTable.name`, and names the new statements
`ast.CreateSchema { name: QualifiedName (catalog?, schema in name),
if_not_exists }`, `ast.DropSchema { name, if_exists, cascade }`,
`ast.CreateView { name: QualifiedName, columns: []Name, or_replace,
if_not_exists, query: *Query, span }` and `ast.DropView { name, if_exists
}`. `Parser.qualifiedName` reads one to three dot-separated names; a fourth
part is a `syntax` error ("a table name has at most three parts:
catalog.schema.name"). `CREATE SCHEMA` takes at most two parts. None of
`SCHEMA`, `VIEW`, `CASCADE`, `RESTRICT` becomes reserved: they are read
only in their statements' positions.

A column reference gets `schema: ?Name` and `catalog: ?Name` next to
`qualifier` (`a.b.c.d` is catalog, schema, table, column; `a.b.c` schema,
table, column), and `qualified_star` the same. Step 11 brings struct field
access (`s.field`), where DuckDB resolves `a.b.c` as a column first and as
a struct field after; that rule is step 11's to add, noted here so the
parser's choice is revisited then.

### D3. Name resolution

`Env.tables.find` takes a `binder.ObjectName { catalog: ?[]const u8,
schema: ?[]const u8, name: []const u8 }` and returns
`error{OutOfMemory}!Lookup`, `union(enum) { table: TableInfo, view:
ViewInfo, missing, no_schema, no_catalog }`, so the binder words every
message itself. The session's `Held.find` checks the catalog name
(`scratchdb`), picks the schema (`public` when none is given) and returns a
table (retaining its version, as now) or a view (`ViewInfo`: schema and
view name as spelled, the text and the column list, copied into the
statement's arena so a `DROP VIEW` later in the statement cannot free them;
statements run one at a time today, but the copy costs nothing and keeps
step 8.3 simple). `TableInfo` gains the schema's name.

In `FROM`, an unqualified name is a CTE if one is in scope, then a table or
view of `public`; a qualified name skips the CTE stack. `INSERT INTO`,
`DROP TABLE` and `DROP VIEW` resolve the same way minus CTEs, and fail with
the "is a view"/"is a table" messages when the kind is wrong.

A table reference without an alias exposes its unqualified name as the
qualifier, as now, and each of its `ScopeColumn`s also carries the schema's
name (`schema: ?[]const u8`, null for aliased references, CTEs, derived
tables and files). `findColumn` matches a reference with a schema only
against columns whose `schema` equals it (case-insensitively), after
checking a catalog qualifier against `scratchdb`; a miss names the whole
qualified reference (`column "public.t.a" does not exist`, or for an
aliased table the hint that the alias hides the table's name). Outer
references (`outerReference`) and `outerStarColumns` use the same match.

### D4. Binding a view

A view reference binds its stored query as a derived table:

1. **Text and spans.** The binder's spans index `Binder.text`. As for
   defaults, the view's text is parsed from `<spaces as long as
   Binder.text> <view text>` with `parser.parseQuery` (a query alone, no
   statement), and `Binder.text` becomes `Binder.text ++ <view text>` for
   the rest of the statement (the old spans stay valid, since it only
   grows). Column names derived from expressions (`a * 2`) then quote the
   view's own text. A nested view appends again; texts are short, so the
   copies cost nothing that matters.
2. **Isolation.** The query is bound as a query of its own (as
   `subqueryQuery` does: agg, alias, join and window state saved and
   reset), and additionally with the CTE stack (`ctes`, `later_ctes`) and
   the frame stack (`frames`) saved and emptied, so neither the reading
   statement's CTEs nor its columns are visible (no outer references, no
   LATERAL fallback); restored afterwards, also on error.
3. **Columns.** The view's column list renames the leading output columns
   (more names than columns: `binding`), then the reference's own alias
   column list applies on top, as for any derived table. The result is a
   `.query` source, so everything after binding (joins, pushdown,
   decorrelation, execution) sees an ordinary derived table: no executor
   change.
4. **Errors.** A `binding` (or `type`) error raised while binding the
   view's query is rewritten to `view "<schema>.<view>": <message>` (the
   schema only when it is not `public`), keeping the hint, so "table \"t\"
   does not exist" becomes `view "v": table "t" does not exist`.
   `Diagnostic` gets a `prefix(fmt, args)` helper for this.
5. **Cycles.** The binder keeps `expanding: ArrayList(ViewKey)` (schema and
   name, compared case-insensitively). A reference to a view already on it
   fails with `view "v1" refers to itself` (through other views included).
   `CREATE VIEW` pushes its own name before binding its query, so a cycle
   can never be stored: replacing `v1` with a query over `v2`, which reads
   `v1`, reaches `v1` on the stack while binding `v2`'s text. Since every
   stored view was bound with this check, the guard at reading time only
   protects against a cycle created through `DROP` and re-`CREATE` of a
   view in between, which the same check at creation already catches; it
   stays as a cheap safety net.

Each use binds the text again, so a statement reading a view twice parses
and binds it twice; both references are independent derived tables (a
view is not a CTE, and is never materialized). Parquet paths in a view are
expanded and their footers read at each use, so files added to a glob
appear.

Alternatives: keeping the parsed AST (it points into the creating
statement's arena and text and would need a deep copy that knows every
node); a nested `Binder` per view with its own text (subquery and CTE slot
numbering is per plan, so a nested binder's plan could not be embedded);
storing the bound plan (that is binding at creation, which was decided
against).

### D5. CREATE VIEW

`plan.binder.bindCreateView` binds the query as in D4 (isolated, with the
view's name pushed on `expanding`), applies the column list, and checks
duplicate output names (case-insensitively, as `CREATE TABLE AS`). It
returns the names; the session then copies the query's text (the span of
`CreateView.query`) and the column list into a new `View`. The bound plan
is discarded; the table versions it retained are released with the
statement's `Held` list as always. The existence checks (name taken, kind,
`IF NOT EXISTS`, `OR REPLACE`) run in the session before binding, as for
`CREATE TABLE`, so `IF NOT EXISTS` over an existing name binds nothing.

### D6. Schema statements and DROP

`CREATE SCHEMA`, `DROP SCHEMA`, `DROP VIEW` and `DROP TABLE` are not bound;
`session.runStatement` runs them against `Database.catalog` (renamed from
`tables`). `DROP SCHEMA` checks `public` first, then emptiness unless
`CASCADE`; with `CASCADE` it destroys the schema's views and tables (each
table as `DROP TABLE` does today). The messages:

| Case | Category | Message |
|---|---|---|
| unknown schema | binding | `schema "x" does not exist` |
| unknown catalog | binding | `catalog "x" does not exist` (hint: the only catalog is `scratchdb`) |
| schema exists | binding | `schema "x" already exists` |
| non-empty schema | binding | `schema "s" is not empty` (hint: `DROP SCHEMA s CASCADE` drops its tables and views too) |
| `public` | binding | `schema "public" is the default schema and cannot be dropped` |
| wrong kind | binding | `"v" is a view` (hint: use `DROP VIEW`) / `"t" is a table` (hint: use `DROP TABLE`) |
| self reference | binding | `view "v" refers to itself` |

### D7. Tests

SQL logic tests: the records of `tests/slt/catalog/names_and_schemas.slt`
and `views.slt` lose their `onlyif schemas`/`onlyif views` lines (the
`introspection` ones stay), the new scenarios go into the same files plus
`tests/slt/catalog/shared_namespace.slt` for "Tables and views share a
namespace"; the two new `table-storage` scenarios go into
`create_table.slt` and `drop_table.slt`. "Shared database" needs two
sessions of one database, which the runner gets in step 8.3, so it is a
unit test in `src/session/session.zig` opening two `Session`s on one
`Database`. Parser unit tests cover qualified names and the new statements,
and the parser's fuzz seeds gain them.

## Implementation notes

What implementation settled or revealed:

- **`public` is a field.** `Catalog.public` is a `Schema` held by value,
  the other schemas a list of pointers: `Database.init` cannot fail, so
  creating `public` must not allocate. Dropped tables, views and schemas
  leave their lists' capacity allocated until `Catalog.deinit`.
- **`CreateSchema` and `DropSchema`** carry `catalog: ?Name` and `name:
  Name` instead of a `QualifiedName` (a schema name has at most two
  parts; a third is `syntax`: "a schema name has at most two parts").
- **Messages.** A missing qualified table is `table "s.t" does not exist`
  (the name as written). "Already exists" names the existing object's
  kind: `table "t" already exists` for `CREATE VIEW t`, `view "v" already
  exists` for `CREATE TABLE v`. Names in messages are the spelling as
  created and carry their schema unless it is `public` (`"s.t" is a
  view`). An unknown catalog gets the hint "the only catalog is
  scratchdb". `INSERT` into a view: `"v" is a view` with the hint "INSERT
  writes into tables only".
- **`IF EXISTS` and unknown schemas.** `DROP TABLE IF EXISTS nowhere.t`,
  `DROP VIEW IF EXISTS nowhere.v` and `DROP SCHEMA IF EXISTS other.s` do
  nothing, as PostgreSQL only notices; without `IF EXISTS` they fail with
  the schema's (or catalog's) message.
- **Duplicate names in `FROM`.** Each item exposes its alias, or for a
  table or view without an alias its name and its schema as written
  (`public` when unqualified). Two items clash when the names match and
  their schemas match or one has none, so `FROM t, s.t` is allowed (as in
  PostgreSQL and DuckDB) and `FROM t, public.t` is not; `t.a` then means
  the table whose columns have `a`, as for any qualifier.
- **The plan's text.** `bind` used to return the statement's text as the
  plan's text; with views the text grows, so it returns `Binder.text`
  (execution errors such as `division by zero in 6 / (a - 2)` quote the
  view's text).
- **Self references are checked before the lookup**, so `CREATE VIEW v3 AS
  SELECT * FROM v3` fails with `view "v3" refers to itself` rather than
  with "does not exist". Errors from inside nested views get one prefix
  per view: `view "v2": view "v1": table "tv" does not exist`.
- **The view's column list** is checked at every use too: a list longer
  than the columns the query has now fails with `view "vc" has 1 column
  but 2 names were given`, without the error prefix.

## Risks / Trade-offs

- [A view breaks silently when a table it reads changes] → the error names
  the view and what is missing; `information_schema` (step 12) will list
  views with their text so users can find them.
- [Rebinding per use costs time] → binding a view's text is microseconds
  next to running it; the plan cache question belongs to Flight SQL's
  prepared statements (step 16), not here.
- [`Binder.text` grows with each view expansion] → bounded by the views a
  statement reads; each text is copied once per reference.
- [`a.b.c` as schema.table.column may collide with struct fields in step
  11] → recorded in D2 for step 11.
- [Statements still run one at a time] → nothing in the catalog is locked;
  step 8.3 adds the locking for concurrent sessions, and `ViewInfo` copies
  its text already (D3).

## Open Questions

None. A search path (`SET search_path`, `USE`) is a later dialect decision
with no step yet; it would change only D3's choice of `public`.
