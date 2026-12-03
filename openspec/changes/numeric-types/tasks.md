## 1. Fixtures

- [ ] 1.1 `scripts/fixtures.py`: `numeric.parquet`, `widen/1..3.parquet`, `float_int/1..2.parquet`, and the columns `t INT16`, `u UINT32`, `ul UINT64`, `f FLOAT` in `pruning.parquet` (second row group still overwritten); `zig build fixtures`; check the annotations with DuckDB (`DESCRIBE`) and the bytes of `pruning.parquet`'s footer statistics; describe them in `testdata/README.md` (and replace its two "step 5" mentions with "step 5.1")

## 2. SQL logic tests (first, failing)

- [ ] 2.1 `tests/slt/sql-types/type_names.slt`: the scenarios of "SQL type names" and "typeof function"; the numeric record without `onlyif types` and with `DECIMAL(2,1)` for `typeof(1.5)`; the date and list records keep `onlyif types`
- [ ] 2.2 `tests/slt/sql-types/numeric_types.slt`: every scenario of "Numeric types"
- [ ] 2.3 `tests/slt/query-execution/`: the new scenarios in `literals_and_types.slt` (and the "typeof needs one argument" record moves to `type_names.slt`), `arithmetic.slt` ("Small integers and REAL widen", "REAL division by zero"), `literals_adapt.slt`, `casts.slt` ("Casts between numeric types", "Narrowing out of range"), `value_text.slt` ("REAL values as text"), `aggregate_functions.slt` ("Result types of the small types")
- [ ] 2.4 `tests/slt/parquet-reader/`: "Small, unsigned and float columns", "Types of ...", "Unsigned values compute exactly" (type mapping file); "Small, unsigned and float columns widen", "Floats and integers do not combine" (schema combining file); "Small, unsigned and float columns skip a row group" (pruning file); "Float columns from Impala and Arrow C++", "Unsigned 64-bit column in concatenated gzip members" (other writers file)
- [ ] 2.5 Run every new scenario in PostgreSQL 18.7 or DuckDB 2.0.1 where the dialect allows and note in the `.slt` comment where scratchdb deliberately differs

## 3. Types (`src/types/`)

- [ ] 3.1 `SqlType`: `tinyint`, `smallint`, `real`, `added`; `Physical`: `i8`, `i16`, `f32`; `family`, `isInteger`, `eql`, `asDecimal` (`DECIMAL(3,0)`, `DECIMAL(5,0)`), `format`, `physical`; `commonType` by design D2/D7 and the added-type rule of D3; unit tests (names, physical layouts, a table of common types including every new pair)
- [ ] 3.2 `registry.zig` (design D3): the built-in name table with aliases and parameter rules (`DECIMAL(p[,s])`, `FLOAT[(p)]`, `VARCHAR[(n)]`), `lookup` with today's error categories, `add` with its refusals; unit tests for every name and alias, `FLOAT(p)` limits, unknown names, and added types
- [ ] 3.3 Casts (design D5): narrowing range checks for `TINYINT`/`SMALLINT`, every conversion to `REAL` rounding once (text, decimal through text, integer, double), out-of-range `REAL` errors, `REAL` to integers half to even, booleans; casts of added types (only NULL and identity); unit tests including the double-rounding case and `16777217`
- [ ] 3.4 Value text (design D6): `writeFloat` for `f32` and `f64`, `value.writeText` by type; unit tests (`1.1`, `16777216.0`, `1e-05`, `1e+16`, `-3.4028235e+38`, `0.0`, NaN and infinities)

## 4. Parsing and binding (`src/sql/`, `src/plan/`, `src/session/`)

- [ ] 4.1 The `Database` owns the type registry; the binder resolves type names through it (`resolveType` goes); `FLOAT(p)` parses (a parser unit test)
- [ ] 4.2 Result types (design D7): arithmetic, unary operators, `//`, `sum`/`avg` argument casts, `RANGE` key types; literal adaptation for the new types; unit tests over bound plans
- [ ] 4.3 A session-level unit test for an added type (`LABEL` over `VARCHAR`): `typeof(CAST(NULL AS label))` is `LABEL`, `CAST('x' AS label)` fails with `type`, `add` refuses `INTEGER` and a second `LABEL`

## 5. Execution (`src/exec/`)

- [ ] 5.1 Vectors: `i8`, `i16`, `f32` data, `get`/`set`; the copy paths in `eval.zig`, `join.zig`, `window.zig`; `compare` and `sort` (floats through `orderDouble`); `hash.zig` hashing and equality (`canonical` for `f32`); unit tests per layout including NaN and -0.0 for `f32`
- [ ] 5.2 Aggregates: `min`/`max` states and `combine` for the new layouts; `DISTINCT` aggregates over them; unit tests
- [ ] 5.3 `zig build slt -- sql-types` and `zig build slt -- query-execution` pass 2.1–2.3

## 6. Parquet (`src/parquet/`, `src/exec/scan.zig`, `src/exec/prune.zig`)

- [ ] 6.1 `mapType` (design D8): signed 8/16-bit, unsigned annotations, `FLOAT`; `Column.Supported` records the source integer; the unit test `expectMapped` cases for every annotation, legacy and logical, and for annotations on the wrong physical type
- [ ] 6.2 `file.zig`: the integer kind family (source × output field) with annotation range checks (`io` errors), `float` and `float_double`; `kindOf` for the lossless widenings; unit tests that decode each kind, including out-of-range raw values
- [ ] 6.3 Schema combination: integer + decimal and `REAL` + `DOUBLE`; floats with exact types still fail
- [ ] 6.4 Statistics: no deprecated `min`/`max` for unsigned columns, unsigned decoding of `min_value`/`max_value`, `FLOAT` bounds with the NaN rule; `prune.zig` over the new types; unit tests including a column whose deprecated stats are signed-ordered
- [ ] 6.5 `zig build slt -- parquet-reader` passes 2.4; the "Damaged files never end the process" scenario still passes with the newly readable columns of `bad_data/`

## 7. Ported tests

- [ ] 7.1 `tests/slt/sql-types/ported_numeric_types.slt`: the cases of design D9 from PostgreSQL `int2.sql`/`float4.sql` and DuckDB `test/sql/types/numeric/`, each record with its source, checked against PostgreSQL 18.7 or DuckDB 2.0.1
- [ ] 7.2 Fuzz seeds: `CAST(... AS FLOAT(24))` and the new type names for the parser; a `numeric.parquet` seed for the Parquet fuzz tests
- [ ] 7.3 `zig build slt` passes with no record failing

## 8. Docs

- [ ] 8.1 `AGENTS.md`: engine notes (the type registry and how the binder resolves names, the new physical layouts, the REAL widening, unsigned Parquet columns and their statistics); the `types` label line names the records left for later steps
- [ ] 8.2 `ARCHITECTURE.md`: vector layouts, the type registry in `types` and its owner, step 5.1 under "Where the planned parts attach"
- [ ] 8.3 `README.md`: the numeric types and names, with the deviations (no unsigned types, `REAL` arithmetic gives `DOUBLE`, `FLOAT` is `DOUBLE`)
- [ ] 8.4 `ROADMAP.md`: step 5.1 in progress when proposing; when archiving, step 5.1 done, step 5.2 next
- [ ] 8.5 After archiving: the `sql-types` spec's Purpose; `sql-types` stays in `openspec/reference/` (its date and list scenarios wait for steps 5.2 and 5.4)
- [ ] 8.6 Record in `design.md` anything implementation changed

## 9. Verification

- [ ] 9.1 `zig build check` passes
- [ ] 9.2 `openspec validate numeric-types --strict` passes
