## 1. Tests from spec scenarios (expected to fail first)

- [x] 1.1 `tests/slt/query-execution/result_column_names.slt`: expression names, whitespace collapsing, aliases/column refs, duplicate suffixes, inner-name reference, GROUP BY/ORDER BY (column names asserted in `crates/core/tests/session.rs` where SLT cannot see them)
- [x] 1.2 `tests/slt/sql-types/type_names.slt`: numeric, other scalar, list, Parquet string types via `typeof()`; `typeof` wrong argument count
- [x] 1.3 Update `tests/slt/sql-admin/introspection.slt`: DESCRIBE file/glob with SQL type names (no more `<slt:ignore>`), DESCRIBE `information_schema.tables`, unknown table
- [x] 1.4 Run the full suite; record which existing tests change because of new names and update their expectations

## 2. Type names

- [x] 2.1 `crates/core/src/types.rs`: `sql_type_name(&DataType)` per design D2, with unit tests for every mapping row and the fallback
- [x] 2.2 `typeof` scalar UDF (D3), registered in `Session::new`; 1.2 passes
- [x] 2.3 DESCRIBE uses `sql_type_name`; DESCRIBE accepts table names (D4); 1.3 passes

## 3. Column naming

- [x] 3.1 Execute statements through `DFParser` + `statement_to_plan` instead of `SessionContext::sql`, with no behavior change; full suite still passes
- [x] 3.2 AST rewrite naming unaliased select items from spans with re-parse check and `Display` fallback (D1), including duplicate suffixes; 1.1 passes
- [x] 3.3 Unit tests for span slicing: multi-line expressions, nested function calls, string literals containing whitespace, fallback path

## 4. Docs and verification

- [x] 4.1 `ROADMAP.md`: step 2a in progress with link to this change; add "SQL type names in `information_schema.columns`" to the 2b decisions
- [x] 4.2 Every scenario in the three delta specs maps to at least one test
- [x] 4.3 `just check` passes and `openspec validate naming-and-types --strict` passes
