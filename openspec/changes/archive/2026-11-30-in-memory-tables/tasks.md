## 1. Database and sessions

- [x] 1.1 `Database` with shared `scratchdb` catalog and `public` schema; `Database::session()` (D1); remove `Session::new()`, update CLI, tests and the SLT runner to open sessions from a `Database`; full suite passes with catalog renamed
- [x] 1.2 Add `constraint` error category with `ConstraintViolation` mapping (D4); unit test

## 2. Tests from spec scenarios (expected to fail first)

- [x] 2.1 `tests/slt/table-storage/*.slt`: create table, insert, constraints, atomic statements (evaluation error), CTAS, drop table
- [x] 2.2 `tests/slt/catalog/*.slt`: default names, information_schema.tables, schemas, views, information_schema.columns
- [x] 2.3 `tests/slt/query-execution/categorized_errors.slt`: constraint violation scenario
- [x] 2.4 Rust tests in `crates/core/tests/`: table visible in another session, concurrent inserts (10 × 100 rows), snapshot read (plan scan, insert from another session, execute)

## 3. Table storage

- [x] 3.1 `ScratchTable` with copy-on-write `TableData`, `scan` over a snapshot (D2); unit test of snapshot semantics
- [x] 3.2 Insert sink: collect, validate NOT NULL and keys (RowConverter key sets), check-and-publish under write lock; `get_column_default`
- [x] 3.3 Intercept `CreateMemoryTable` for CREATE TABLE / CTAS with IF NOT EXISTS / OR REPLACE (D3); binding category for DDL catalog errors; 2.1 passes

## 4. Catalog

- [x] 4.1 Verify schemas, views and DROP work on the shared catalog; fix gaps; 2.2 (except columns) passes
- [x] 4.2 `information_schema.columns` rewrite to a scratchdb table function with SQL type names (D5); 2.2 passes

## 5. Docs and verification

- [x] 5.1 `ROADMAP.md`: 2b in progress with link; split export into its own step; renumber memory limit; remove decisions captured here
- [x] 5.2 `AGENTS.md` architecture: `Database` → sessions
- [x] 5.3 Every scenario in the delta specs maps to at least one test
- [x] 5.4 `just check` passes and `openspec validate in-memory-tables --strict` passes
