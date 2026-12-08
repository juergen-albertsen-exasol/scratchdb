## 1. Tests first

- [ ] 1.1 Fixtures `testdata/maps.parquet`, `maps_long.parquet` and `maps_long_v2.parquet` in `scripts/fixtures.py` and `testdata/README.md`
- [ ] 1.2 `tests/slt/sql-types/map_values.slt`, `map_construction.slt`, `map_functions.slt`, `map_text.slt`, `map_casts.slt`, `map_comparison.slt`: every scenario of the sql-types requirements
- [ ] 1.3 `tests/slt/parquet-reader/map_columns.slt`; the list-columns scenario on `lists_unsupported.parquet` updated
- [ ] 1.4 Persistence records with `load`/`restart`; unit tests: map types (names, interning, common types), map text, catalog type names, Parquet schema mapping

## 2. Types

- [ ] 2.1 `SqlType.map`, `MapType`, interning, `elementType`, `commonType` (D1)
- [ ] 2.2 Order, text write and parse, castability (D2, D5)

## 3. Parser and binder

- [ ] 3.1 `MAP {` literals, `MAP(K, V)` type names (D3)
- [ ] 3.2 Binder: construction, lookup, functions, casts, common types, refusals (D3, D4, D8)

## 4. Execution

- [ ] 4.1 Map functions and the key rules in `eval`; casts (D3, D4, D5)
- [ ] 4.2 Parquet map columns: mapping and scan (D6)
- [ ] 4.3 Log encoding, checkpoint files, catalog type names, `COPY`, CLI JSON (D7)

## 5. Docs

- [ ] 5.1 `AGENTS.md`, `ARCHITECTURE.md`, `README.md`, `ROADMAP.md`

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate maps --strict` passes
