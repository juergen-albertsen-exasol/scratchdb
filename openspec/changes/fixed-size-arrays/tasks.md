## 1. Tests first

- [ ] 1.1 `tests/slt/sql-types/array_values.slt`, `array_casts.slt`, `array_as_lists.slt`, `vector_distance.slt`, `nearest_neighbours.slt`: every scenario of the sql-types requirements
- [ ] 1.2 Persistence records with `load`/`restart`; unit tests: array types (names, interning, common types), catalog type names, the distance kernel

## 2. Types

- [ ] 2.1 `SqlType.array`, `ArrayType`, interning, `elementType`, `commonType` (D1, D4)
- [ ] 2.2 Text, order, castability (D3)

## 3. Parser and binder

- [ ] 3.1 `[n]` type suffixes, `VECTOR(n)` (D2)
- [ ] 3.2 Binder: casts, assignment, common types, arrays as list arguments, `array_value`, the distance functions (D3–D6)

## 4. Execution

- [ ] 4.1 Casts with the length check, `array_value`, the distance kernel (D3, D5, D6)
- [ ] 4.2 Log encoding, checkpoint files, catalog type names, `COPY`, CLI JSON (D8)

## 5. Docs

- [ ] 5.1 `AGENTS.md`, `ARCHITECTURE.md`, `README.md`, `ROADMAP.md` (the open question settled)

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate fixed-size-arrays --strict` passes
