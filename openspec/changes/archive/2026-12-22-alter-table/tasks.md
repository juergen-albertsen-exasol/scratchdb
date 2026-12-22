## 1. Tests first

- [x] 1.1 `tests/slt/table-storage/alter_table.slt` (table-storage "Alter a table": several actions, all or nothing, unknown table, IF EXISTS, a view, a schema, a transaction)
- [x] 1.2 `tests/slt/table-storage/alter_table_columns.slt` ("Add a column", "Drop a column", "Rename a column or the table", "Change a column's type", "Change a default or NOT NULL")
- [x] 1.3 `tests/slt/table-storage/alter_table_keys.slt` ("Add and drop keys")
- [x] 1.4 `tests/slt/privileges/alter_table.slt` (table-storage "Who may alter a table": `session @alice`, `@bob`)
- [x] 1.5 `tests/slt/catalog/views_alter_table.slt` (catalog "Views under ALTER TABLE")
- [x] 1.6 `tests/slt/transactions/alter_table.slt` (transactions "Conflicts of ALTER TABLE", with `session` lines)
- [x] 1.7 `tests/slt/persistence/alter_table.slt` (persistence "Altered tables are durable": `load`/`restart` with and without `CHECKPOINT`, large tables that stream into load files)
- [x] 1.8 `src/session/session.zig` tests: field ids and `last-column-id` of the Iceberg schema, the directory kept after `RENAME TO`, renames commit no new snapshot (persistence "Field ids after a checkpoint", "Renames keep the data files")
- [x] 1.9 `DESCRIBE` records updated (they live in `tests/slt/sql-admin/introspection.slt` and five other files; there is no `describe.slt`) to five columns, keys and defaults; `tests/slt/sql-admin/show_create.slt` (sql-admin "Describe", "Show a definition as SQL")
- [x] 1.10 `src/storage/changes.zig` and `replay.zig` unit tests: `alter_table` written and replayed with and without `keep_rows`, a rename cycle, a table created and altered in one commit (replay through the session test "An altered table after a restart without a checkpoint", which `storage` tests cannot reach)
- [x] 1.11 `src/sql/parser.zig` unit tests: every action form, lists, `SHOW CREATE`; syntax errors (qualified `RENAME TO`, `CASCADE`, empty list)
- [x] 1.12 `scripts/conformance.py` `iceberg` suite: pyiceberg and DuckDB read an altered table (persistence "Other tools read an altered table")

## 2. Parser and AST

- [x] 2.1 `ast.AlterTable` (name, `if_exists`, actions) and `ast.ShowCreate`; `Parser.alterTable`, `SHOW CREATE TABLE|VIEW`; `alter` and `show create` leave the "not supported yet" lists

## 3. Table definitions with field ids

- [x] 3.1 `exec.table.Column.field_id`, `Table.next_field_id`, `Definition` fields (D2); `CREATE TABLE` numbers `1..n`
- [x] 3.2 Field ids in `stored.File.open`, `tables.columnSpecs`, data file statistics, the Iceberg schema of new tables, `tables.open`'s check, load files

## 4. Binding

- [x] 4.1 The working definition (D5), in `session/alter.zig` rather than the binder (see D5): working definition, checks without data, defaults checked as in `CREATE TABLE`
- [x] 4.2 The rebuild query (D3) and the check queries (D4), generated and bound
- [x] 4.3 `Binder.watch` (D6): spans of table and column references of a watched view; `bound.TableScan` defaults and key marks (D10)

## 5. Session

- [x] 5.1 `alterTable` in `session.zig`: owner check, `writable`, the plan run (rebuild through `insertRows`, or checks then `buildKeys`), the new `Table` with the old id, old name removed (D1, D3, D4)
- [x] 5.2 Views: rewrite on rename, rebind the catalog's views, refuse with the view's name (D6)
- [x] 5.3 `access.commitPairs`: owner and grants follow a rename (D9)
- [x] 5.4 `DESCRIBE` with `key` and `default`; `SHOW CREATE TABLE|VIEW` (D10)

## 6. Storage

- [x] 6.1 `changes.alter_table` (tag 12) in `compute` and `write`; replay keeps dropped tables of a record and applies `alter_table` (D7)
- [x] 6.2 Catalog file: `field_id` per column, `next_field_id` (D8)
- [x] 6.3 `tables.write`: schema evolution and `scratchdb.sql-types` in the commit; `iceberg.Table.commit` with given ids, `properties`, a schema-only commit (D8)

## 7. Docs and gate

- [x] 7.1 `README.md`: `ALTER TABLE`, `SHOW CREATE`
- [x] 7.2 `AGENTS.md` engine notes: item for `ALTER TABLE`; `ARCHITECTURE.md`: statement kinds, step 20 out of "Where the planned parts attach"
- [x] 7.3 `ROADMAP.md`: step 20 in progress, then done; decisions out of the "Decided" table once captured; the later improvement (metadata-only add/drop over stored files) recorded
- [x] 7.4 `zig build fmt`, then `zig build check` once; `openspec validate alter-table --strict`
