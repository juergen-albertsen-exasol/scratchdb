## 1. Tests first

- [x] 1.1 Fixture `testdata/structs.parquet` in `scripts/fixtures.py` and `testdata/README.md`
- [x] 1.2 `tests/slt/sql-types/struct_values.slt`, `struct_literals.slt`, `struct_field_access.slt`, `struct_text.slt`, `struct_casts.slt`, `struct_comparison.slt`: every scenario of the sql-types requirements
- [x] 1.3 `tests/slt/parquet-reader/struct_columns.slt`; `other_writers.slt` scenario updated
- [x] 1.4 Persistence record in a `load`/`restart` test; unit tests: struct types (names, eql, common types, interning), value order and text, vectors, parser, binder, Parquet schema mapping

## 2. Types

- [x] 2.1 `SqlType.struct`, `StructType`, interning, `commonType` (D1)
- [x] 2.2 `Value.struct`, order, text write and parse, castability (D3, D5)

## 3. Parser and binder

- [x] 3.1 Tokens, literals, `ROW(`, named arguments, `.name` access, `STRUCT(...)` type names (D4)
- [x] 3.2 Binder: literals, field access resolution, casts, common types, refusals (D4, D5, D8)

## 4. Execution

- [x] 4.1 Struct vectors: init, get, set, gather, resize, own (D2)
- [x] 4.2 Hash, sort, compare, casts, `struct_extract`, `struct_pack` (D2, D3, D5)
- [x] 4.3 Parquet struct columns: mapping, leaf readers, scan (D6)
- [x] 4.4 Log encoding, checkpoint files, catalog type names, `COPY`, CLI JSON (D7)

## 5. Docs

- [x] 5.1 `AGENTS.md`, `ARCHITECTURE.md`, `README.md`, `ROADMAP.md`

## 6. Verification

- [x] 6.1 `zig build check` passes
- [x] 6.2 `openspec validate structs --strict` passes
