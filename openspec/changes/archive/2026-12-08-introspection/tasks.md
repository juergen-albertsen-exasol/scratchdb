## 1. Tests first

- [x] 1.1 `tests/slt/sql-admin/introspection.slt`: every scenario of "information_schema", "Listing statements", "Describe" and "Version through SQL" (the attached-catalog scenario with `load`/`ATTACH '$__TEST_DIR__/...'`; the transaction scenario with `session` lines)
- [x] 1.2 `tests/slt/catalog/information_schema.slt`: every scenario of "Tables, views and columns in information_schema"
- [x] 1.3 Pending records: drop `onlyif introspection` (`create_table.slt`, `create_table_as.slt`, `names_and_schemas.slt`, `views.slt`, `columns.slt`, `copy_to_file.slt` rewritten to `DESCRIBE` with three columns); add `introspection` to `SessionEngine.supported`
- [x] 1.4 Parser tests: `SHOW TABLES`/`SCHEMAS`/`DATABASES`, trailing words, `DESCRIBE` of a name, a path, a function and a query; `describe` still a name elsewhere
- [x] 1.5 Session test: `version()` equals `"scratchdb " ++ version`; `SHOW TABLES` column names

## 2. Parser

- [x] 2.1 `ast.Statement.show_list` and `ast.Describe`; `DESCRIBE` out of `later_statements`; `tables`, `schemas`, `databases` out of `later_show` (D5, D6)

## 3. Binder

- [x] 3.1 `version()` folded from `Env.version`; added to `scalar_names` (D7)
- [x] 3.2 `TableInfo.system`: writes refused; `bound.TableScan.not_null` (D4, D6)

## 4. Session

- [x] 4.1 `session/introspection.zig`: the six tables built into a `Version` (D1, D2, D3)
- [x] 4.2 `resolveName` `.system`; `Held.find` builds and keeps them; `targetOf`, `CREATE`/`DROP SCHEMA` and `ATTACH` refusals (D4)
- [x] 4.3 `SHOW TABLES`/`SCHEMAS`/`DATABASES` as queries; `DESCRIBE` (D5, D6)

## 5. Docs

- [x] 5.1 `AGENTS.md` (engine notes, labels, layout), `ARCHITECTURE.md`, `README.md`, `ROADMAP.md`; delete `openspec/reference/catalog` and `openspec/reference/table-storage` when archiving

## 6. Verification

- [x] 6.1 `zig build check` passes
- [x] 6.2 `openspec validate introspection --strict` passes
