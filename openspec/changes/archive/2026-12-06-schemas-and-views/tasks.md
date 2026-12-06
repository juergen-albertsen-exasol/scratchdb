## 1. Tests from the spec scenarios

Every file starts with `# spec: openspec/specs/<capability>/spec.md — <Requirement>`.
Records of `tests/slt/catalog/` lose their `onlyif schemas`/`onlyif views`
lines; those needing `DESCRIBE` or `information_schema` keep `onlyif
introspection` (step 12).

- [x] 1.1 `tests/slt/catalog/names_and_schemas.slt` ("Default catalog and schema", "Schemas"). Scenarios:
  - "Qualified and unqualified names";
  - "Case-insensitive qualifiers";
  - "Qualified column references";
  - "Qualified column reference under an alias";
  - "Unknown schema or catalog";
  - "Too many parts";
  - "A qualified name skips common table expressions";
  - "Table in a new schema";
  - "Same name in two schemas";
  - "Schema already exists";
  - "Dropping a non-empty schema";
  - "CASCADE drops views too";
  - "Dropping an empty or unknown schema";
  - "The default schema stays";
  - "Schema names keep their spelling".

  Also cover: `INSERT INTO s.t (cols) SELECT ...` and `CREATE TABLE s.t AS SELECT ...`; `public.t.*` and `EXCLUDE` over a qualified star; a qualified table in a correlated subquery referencing `public.t.a` from outside; `CREATE SCHEMA scratchdb.x`; `DROP SCHEMA` of a schema whose table a later `CREATE TABLE` in `public` of the same name does not affect.
- [x] 1.2 `tests/slt/catalog/views.slt` ("Views"). Scenarios:
  - "View reflects later inserts" (the `DESCRIBE` and `information_schema` records of "View metadata" stay `onlyif introspection`);
  - "Column names, types and column list";
  - "Alias, join and filter over a view";
  - "Star expands at each use";
  - "A dropped table breaks the view";
  - "Errors at creation";
  - "Column list and duplicate names";
  - "A view is bound on its own";
  - "A CTE hides a view";
  - "View over a Parquet file";
  - "Views over views";
  - "A view that refers to itself";
  - "OR REPLACE and IF NOT EXISTS";
  - "Both OR REPLACE and IF NOT EXISTS";
  - "Drop a view";
  - "Drop an unknown view";
  - "A view in another schema".

  Also cover: a view with `WITH`, `ORDER BY ... LIMIT`, `GROUP BY`, a window function, a set operation and a subquery in its query; a view read twice in one statement (self join); a view in a scalar, `IN` and correlated subquery and in `LATERAL`; a view whose outer reference to the reading query's columns fails (`binding`); a view using `now()` (folds per reading statement) and one over an empty table (no rows, columns kept).
- [x] 1.3 `tests/slt/catalog/shared_namespace.slt` ("Tables and views share a namespace"). Scenarios:
  - "Dropping the wrong kind";
  - "No inserts into a view";
  - "Creating over the other kind".
- [x] 1.4 `tests/slt/table-storage/create_table.slt`: scenario "Table in a named schema"; `tests/slt/table-storage/drop_table.slt`: scenario "Drop a table in a named schema", plus a view surviving `DROP TABLE` of its table (`table_names.slt` keeps its scenarios unchanged).
- [x] 1.5 Unit test in `src/session/session.zig` ("Shared database"): two `Session`s on one `Database`; scenarios "Table visible in another session", "Schemas and views visible in another session", "Settings stay per session".

## 2. Parser

- [x] 2.1 `ast.QualifiedName` and `Parser.qualifiedName` (one to three parts; four: `syntax`); use it in `TableRef`, `CreateTable`, `Insert`, `DropTable` (D2). Unit tests.
- [x] 2.2 Column references and qualified stars with up to two extra qualifiers (`schema`, `catalog`); unit tests for `a.b`, `a.b.c`, `a.b.c.d`, `a.b.c.*`, and five parts (`syntax`).
- [x] 2.3 Statements `CREATE SCHEMA [IF NOT EXISTS]`, `DROP SCHEMA [IF EXISTS] ... [CASCADE | RESTRICT]`, `CREATE [OR REPLACE] VIEW [IF NOT EXISTS] name [(cols)] AS query`, `DROP VIEW [IF EXISTS]`; `OR REPLACE` with `IF NOT EXISTS` is `syntax`; none of the new words reserved (`SELECT 1 AS schema, 2 AS view, 3 AS cascade` still parses). Unit tests; fuzz seeds for the new forms.

## 3. Catalog

- [x] 3.1 `src/exec/catalog.zig`: `Catalog` of `Schema`s (starting with `public`), `Schema` with tables and views, `View`, `Object`, lookups, create/drop of schemas, views and tables (D1); `Catalog` leaves `table.zig`; `Database.tables` becomes `Database.catalog`. Unit tests: lookup by kind and case, `CASCADE` frees everything (`std.testing.allocator`), a held version outlives `DROP SCHEMA ... CASCADE`.
- [x] 3.2 `Env.tables.find` with `ObjectName` and the `Lookup` result; `Held.find` resolves catalog and schema, retains table versions, copies view text into the statement arena; `TableInfo` with the schema name (D3).

## 4. Binder

- [x] 4.1 `FROM`: unqualified names try CTEs, then `public`; qualified names skip CTEs; messages for unknown schema and catalog (D3).
- [x] 4.2 `ScopeColumn.schema` and the qualified column and star match in `findColumn`, `outerReference` and `outerStarColumns`, with the alias hint (D3).
- [x] 4.3 View references (D4): parse the text with spaces padding, grow `Binder.text`, bind isolated (CTE and frame stacks emptied), view column list, `.query` source, error prefix (`Diagnostic.prefix`), `expanding` stack.
- [x] 4.4 `bindCreateView` (D5): isolated binding with its own name on `expanding`, column list, duplicate names.
- [x] 4.5 `INSERT INTO` a qualified table; `INSERT INTO` a view fails ("is a view").

## 5. Session

- [x] 5.1 Dispatch `CREATE SCHEMA`, `DROP SCHEMA`, `CREATE VIEW`, `DROP VIEW`; qualified `CREATE TABLE`, `CREATE TABLE AS`, `DROP TABLE`; kind checks and messages of D6.
- [x] 5.2 `SessionEngine.supported` gains `schemas` and `views`; remove the `onlyif schemas`/`onlyif views` lines; `zig build slt` passes; check the SQLite corpus' known failures (`zig build conformance -- sqlite`), which has views (`index/view`), and lower its counts where records now pass.
  - Done: 17 files improved (the `index/view` files from about 5,000 allowed failures each to 11–16, `slt_lang_createview`/`slt_lang_dropview` to 1); what fails there now is only `CREATE INDEX`.

## 6. Docs

- [x] 6.1 `ARCHITECTURE.md`: the catalog (schemas, views), view binding at each use, the new statements; module table entry for `exec/catalog.zig` if the table lists files.
- [x] 6.2 `AGENTS.md`: engine notes for qualified names, the catalog and view binding (text padding as for defaults, isolation, `expanding`); repository layout line of `src/exec/` mentions the catalog of schemas and views; the `onlyif` label list (`schemas`, `views` done).
- [x] 6.3 `ROADMAP.md`: step 8.2 links this change while it is in flight; at archiving, done with the archive link and 8.3 next; record the two decisions of 2026-12-06 in the change only (no "Decided" row needed).
  - In flight: done (step 8.2 links the change). At archiving: 8.2 done with the archive link, 8.3 next.

## 7. Verification

- [x] 7.1 `zig build check` passes.
- [x] 7.2 `openspec validate schemas-and-views --strict` passes.
