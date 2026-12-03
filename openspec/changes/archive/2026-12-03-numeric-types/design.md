## Context

This is step 5.1 of `ROADMAP.md`, the first of the four sub-steps of step 5
(split on 2026-12-03). Today `SqlType` (`src/types/sql_type.zig`) is a closed
union of `null`, `boolean`, `integer`, `bigint`, `double`, `decimal` and
`varchar`. Its `Physical` layouts are `none`, `boolean`, `i32`, `i64`, `i128`,
`f64` and `string`. Several parts are already in the shape this change needs:
- **Arithmetic.** The binder casts the operands of arithmetic to the result
  type, so `exec/eval.zig` has kernels for `BIGINT`, `DOUBLE` and `DECIMAL`
  only.
- **Comparisons.** Comparison operands are cast to their common type, so
  `compare` switches on one physical layout.
- **Casts and constants.** Casts run row by row through `types/value.zig`,
  whose `Value` keeps every integer in `int: i64`.
- **Type names.** They are resolved by an if-chain in
  `Binder.resolveType`. The parser joins only `DOUBLE PRECISION` into one
  name.
- **Parquet.** `parquet/metadata.zig` (`mapType`) maps 8/16-bit, unsigned
  and `FLOAT` columns to `unsupported`. `parquet/file.zig` decodes through a
  `Kind` per physical type × output layout (`int32_int64`,
  `int32_dec128`, ...).

Behavior was compared on 2026-12-03 against PostgreSQL 18.7 (a scratch
cluster), DuckDB 2.0.1 and ClickHouse local, all run locally. The specs
record each difference.

Decisions made with the owner on 2026-12-03:
- D1: no unsigned SQL types;
- D2: arithmetic with a `REAL` gives `DOUBLE`;
- D3: the type registry holds names and a runtime slot.

## Goals / Non-Goals

**Goals:**
- `TINYINT`, `SMALLINT` and `REAL` as first-class types: storage, casts,
  value text, compare, sort, hash, aggregates, windows, pruning.
- Parquet `INT_8`/`INT_16`, unsigned and `FLOAT` columns readable, with
  exact values.
- One registry of type names, which types can be added to at runtime.
- Queries over the existing types keep their cost.

**Non-Goals:** see the proposal. The most important ones:
- unsigned SQL types;
- `FLOAT16`;
- adding types through SQL or the C ABI;
- dates and the other later types.

## Decisions

### D1. No unsigned types; unsigned Parquet columns widen

Decided by the owner on 2026-12-03. Each unsigned annotation maps to the
next wider signed type: `UINT_8` → `SMALLINT`, `UINT_16` → `INTEGER`,
`UINT_32` → `BIGINT`, `UINT_64` → `DECIMAL(20,0)`.

- **Precedent.** PostgreSQL, SQLite and Snowflake have no unsigned types.
- **Fewer rules.** Mixed signed and unsigned arithmetic needs no rules.
  DuckDB widens `UBIGINT + BIGINT` to `HUGEINT` (tested), and ClickHouse
  gives `Int64`, which can overflow.
- **Smaller.** There are no four extra types to carry through every switch.
- **Exact.** `UINT_64` as `DECIMAL(20,0)` keeps every value. Arithmetic on
  such a column is decimal arithmetic, slower than `BIGINT` but rare (hash
  columns).

Rejected:
- the reference spec's `TINYINT UNSIGNED` ... `BIGINT UNSIGNED`;
- reading `UINT_64` as `BIGINT` with wrap-around (silently wrong);
- reading it as `DOUBLE` (inexact above 2^53).

### D2. Arithmetic with REAL gives DOUBLE; common type keeps REAL

Decided by the owner on 2026-12-03.
- **Arithmetic.** `REAL` operands of `+ - * / %` are cast to `DOUBLE`, the
  same way `INTEGER` operands are cast to `BIGINT` today. No `f32`
  arithmetic kernel exists. `sum` and `avg` of `REAL` accumulate in `f64`
  and give `DOUBLE`.
- **Common type** (`commonType`).
  - Two `REAL`s give `REAL`. A `CASE` or `VALUES` of `REAL`s stays
    `REAL`, as in PostgreSQL and DuckDB.
  - `REAL` with anything else numeric gives `DOUBLE`, as in PostgreSQL
    and ClickHouse. So a comparison `r = 1.1` is false (tested in all
    three).
  - A quoted literal adapts to `REAL` (`r = '1.1'` is true), as for any
    type.

Rejected:
- PostgreSQL's `REAL + REAL = REAL`. It needs an `f32` kernel, and its
  results lose precision.
- DuckDB's rule that `REAL` wins over integers and decimals:
  `BIGINT + REAL` would lose digits, and it differs from PostgreSQL.

### D3. Type registry: names, aliases, and added types

Decided by the owner on 2026-12-03 ("names + runtime slot").

**The registry** is `src/types/registry.zig`, a new file in the leaf
module `types`. `SqlType` must point at added types, so the registry
cannot live in `plan`.
- `Registry.lookup(name, params)` turns a type name into a `SqlType`, or
  fails.
  - The name is upper-cased and its words are joined by one space, as the
    parser delivers it.
  - The built-in entries are a comptime table of names and aliases:
    `BOOLEAN`/`BOOL`; `TINYINT`/`INT1`; `SMALLINT`/`INT2`;
    `INTEGER`/`INT`/`INT4`; `BIGINT`/`INT8`; `REAL`/`FLOAT4`;
    `DOUBLE`/`DOUBLE PRECISION`/`FLOAT8`; `DECIMAL`/`NUMERIC`;
    `VARCHAR`/`TEXT`/`STRING`.
  - Each entry has a parameter rule: none; `DECIMAL(p[,s])`;
    `FLOAT[(p)]`; `VARCHAR[(n)]`, whose length is accepted and ignored as
    today.
  - Errors keep today's categories: an unknown name is `binding`, bad
    parameters are `type`.
- `Registry.add(gpa, name, storage)` adds a type at runtime. It returns
  `*const AddedType`, a struct `{ name, storage: SqlType }`.
  - It refuses a name that is taken (built-in or added) and a storage type
    that is itself added.
  - Like the function registry it is append-only: entries live until the
    `Database` is freed, so pointers to them stay valid.

**The runtime slot** is a new variant `SqlType.added: *const AddedType`.
- `physical()` and `family()` are those of the storage type. Vectors,
  compare, hash, sort, the copy paths and aggregates' `min`/`max`, which
  all switch on the physical layout, need no change.
- `format()` writes the added name (`typeof`, messages).
- `eql` compares the pointers.
- `commonType` gives the type only with itself or with `NULL`. An added
  type never mixes implicitly with its storage type: an `INET` is not
  text.
- Casts accept only `NULL`, and to and from its own type. Every other
  cast to or from an added type is a `type` error. Text casts come with
  step 19, from the extension's callbacks.

**Ownership.** The `Database` owns one `Registry` next to the function
registry. The binder reaches it the way it reaches the function registry.
In this step only a unit test calls `add`: it registers `LABEL` over
`VARCHAR`, and checks name lookup, `typeof` through a session, a `NULL`
cast, and the refusal of a cast from `VARCHAR`. There is no SQL and no C
ABI to add types until step 19. `FLOAT(p)` needs the parser to accept a
parameter after `FLOAT`, which it does already for every name.

Rejected:
- **Names only.** Step 19 would then add the variant to every exhaustive
  switch at once.
- **`added: u16`, an index into the registry.** `format()` would need the
  registry.
- **A full ABI now.** That is step 19.

### D4. Physical layouts i8, i16, f32 (Arrow's)

`Physical` and `vector.Data` get `i8`, `i16` and `f32`. They are the Arrow
`int8`, `int16` and `float32` layouts, so a later Flight SQL result needs
no conversion (AGENTS.md, "Column format"). Values in a vector are always
in range by construction: casts and the scan check before storing. So
`Vector.set` narrows `Value.int` with `@intCast`, and `Value.double` with
`@floatCast`, which is exact for a value that came from a `REAL`.

`Value` gets no new tags. Every integer stays `int: i64`, and `REAL` uses
`double: f64`, since every `f32` is exact in `f64`. The value's `SqlType`,
which travels with it, decides its text.

The Zig compiler enforces exhaustive switches, so it finds every site.
The sites are the copy paths in `eval.zig`, `join.zig` and `window.zig`;
compare in `eval.zig` and `sort.zig`; hash and equality in `hash.zig`;
the aggregate states; the scan's `output`; and vector `get`/`set`.
- `f32` compare, hash and sort use the `DOUBLE` rules (NaN equals NaN and
  sorts above every value, -0.0 equals +0.0), with the value widened to
  `f64` (`orderDouble`, `canonical`).
- `i8` and `i16` use `std.math.order` and their bytes.

Rejected: storing `TINYINT` and `SMALLINT` as `i32`. That is less code,
but four times the memory for `TINYINT` columns, and it would need a
conversion at the Flight SQL boundary.

### D5. Casts

All casts are in `types/cast.zig` and `types/value.zig`.
- **Narrowing to an integer type.** `TINYINT`, `SMALLINT` and `INTEGER`
  targets check the range of the `i64` (or rounded `f64`, or decimal) and
  fail with `type` and the value text. This generalizes today's
  `INTEGER` check.
- **To `REAL`, rounding to the nearest value:**
  - from text: `std.fmt.parseFloat(f32, ...)` directly. Going through
    `f64` would round twice.
  - from a decimal: its value text, parsed as `f32`. That is the exact
    nearest `REAL`, as PostgreSQL's `numeric` → `float4` does through
    text.
  - from an integer: `@floatFromInt` to `f32` (round to nearest even).
  - from a `DOUBLE`: `@floatCast`.
  - A finite source that becomes infinite is out of range and fails with
    `type`. NaN and infinities from a `DOUBLE` stay what they are (they
    come only from Parquet data).
- **From `REAL`:** widen to `f64` exactly, then the `DOUBLE` paths (half
  to even for integers).
- **Booleans:** integers of every width ↔ `BOOLEAN` as `INTEGER` does
  today.

### D6. Value text of REAL

`text.writeDouble` becomes `writeFloat(comptime F, w, x)`.
`std.fmt.float.render` on an `f32` gives the shortest digits that read
back to the same `f32`. The plain-or-exponent rule is shared, so `REAL`
prints like DuckDB's `FLOAT` (tested): `1.1`, `16777216.0`, `1e-05`,
`-3.4028235e+38`. `value.writeText` picks the width from the `SqlType`.

### D7. Binder: result types

- **`commonType`** (D2, and the `sql-types` spec):
  - two integer types give the wider;
  - an integer and a decimal give a decimal, through `asDecimal`, which
    gains `TINYINT` = `DECIMAL(3,0)` and `SMALLINT` = `DECIMAL(5,0)`;
  - `REAL` with `REAL` gives `REAL`; `REAL` with any other numeric type
    gives `DOUBLE`; `DOUBLE` with any numeric type gives `DOUBLE`.
- **Arithmetic result types:**
  - integer types → `BIGINT`;
  - any `REAL` or `DOUBLE` → `DOUBLE`;
  - otherwise the decimal rules, with the new `asDecimal` sizes. So
    `TINYINT / TINYINT` is `DECIMAL(9,6)`.
  - `//` accepts every integer type. Unary `-` and `+` already give
    `BIGINT` for `INTEGER`, and do the same for the new types.
- **Aggregates:** `sum` takes the same widening. Its argument is cast to
  `BIGINT` for `TINYINT`/`SMALLINT`/`INTEGER`, and to `DOUBLE` for
  `REAL`, so the existing states serve. `avg` accumulates as today and
  gives `DOUBLE`. `min`/`max` keep the argument type and run on the new
  physical layouts.
- **Window `RANGE` frames:** `rangeType` gives `DOUBLE` for a `REAL` key
  (exact) and treats the small integers as integers. No new arithmetic.
- **Literal adaptation** (quoted literals, `NULL`) already reads text "as a
  T literal", which now includes the new types and their range checks.

### D8. Parquet: mapping and decoding

`mapType` maps:
- signed `INTEGER(8|16)` and legacy `INT_8`/`INT_16` on `INT32` to
  `TINYINT`/`SMALLINT`;
- unsigned annotations as in D1;
- physical `FLOAT` to `REAL`.

An integer annotation on the wrong physical type stays unsupported.
`Column.Supported` records the source integer's width and signedness.

In `file.zig`, the integer kinds become one family: source (`INT32` signed,
`INT32` read as `u32`, `INT64` signed, `INT64` read as `u64`) × output
field (`i8`, `i16`, `i32`, `i64`, decimal `i64`/`i128`). A comptime
function replaces the hand-written `int32_int64`. Values are converted in
`convert` with checks:
- A value outside its annotation's range is a corrupt file (`io`): an
  `INT_8` column holding 300, or a `UINT_8` column whose raw value, read
  as unsigned, is above 255.
- `FLOAT` gets the kind `float` (to `f32`), and `float_double` for a
  `REAL` file column in a `DOUBLE` table column (schema combination).

The decoders already produce `INT32`/`INT64`/`FLOAT` raw values (`PLAIN`,
dictionary, delta, byte-stream-split), so no decoder changes.

**Combining schemas** uses `commonType` restricted to lossless pairs:
- integers and decimals among themselves (decimal precision at most 38);
- `REAL` with `DOUBLE`.

`kindOf` accepts exactly those widenings. Integer + decimal combinations,
which failed before, now combine (`UINT_64` files beside `INT64` files);
nothing that worked changes.

**Statistics** (`metadata.bounds`):
- The deprecated `min`/`max` are used only for `BOOLEAN` and for
  `INT32`/`INT64` without an unsigned annotation. Writers before
  PARQUET-686 wrote them in signed order, which is wrong for unsigned
  values.
- `min_value`/`max_value` of unsigned columns are decoded as unsigned
  (`u32` → `i64`, `u64` → `i128` decimal).
- `FLOAT` bounds are decoded as `f32` and treated like `DOUBLE` ones (NaN
  skips nothing).
- `exec/prune.zig` sees bounds converted to the table column's type, as
  today, so it changes only where it switches on types.

### D9. Fixtures and tests

New fixtures, written by `scripts/fixtures.py` with pyarrow (`zig build
fixtures`):
- `numeric.parquet`, with the minimum, maximum and NULL of each new
  column;
- `widen/1..3.parquet` and `float_int/1..2.parquet`, for schema
  combination;
- four columns added to `pruning.parquet` (`t INT16`, `u UINT32`,
  `ul UINT64`, `f FLOAT`). The second row group is overwritten as before.

Ported cases:
- from the PostgreSQL regression tests: `int2.sql` and `float4.sql`, the
  parts without tables, `pg_input_is_valid` or `float4` text of `NaN` and
  `Infinity` (a non-goal);
- from DuckDB's `test/sql/types/numeric/`: the `TINYINT`/`SMALLINT`/
  `FLOAT` cases that do not use unsigned types or `HUGEINT`.

Expected results are scratchdb's. Each case names the engine it was
checked against, as earlier steps did.

`tests/slt/sql-types/type_names.slt`:
- The numeric record loses its `onlyif types` and its `typeof(1.5)`
  expectation becomes `DECIMAL(2,1)`. This is the correction `ROADMAP.md`
  ("Decided") asks for, since decimal literals are exact.
- The date and list records keep `onlyif types` until steps 5.2 and 5.4.
- The label is not added to `SessionEngine.supported` in this step,
  because the other records that use it (`generate_series`, `array_agg`,
  `DATE`) need later steps.

## Implementation notes

What implementation changed or added to the decisions above:
- **`sum` and `avg` of the small integers** (D7) cast their argument to
  `INTEGER`, not `BIGINT`: the `INTEGER` state already sums in `i64` and
  gives `BIGINT`, while a `BIGINT` argument would select the decimal state
  and make `sum(TINYINT)` a `DECIMAL(38,0)`. `REAL` is cast to `DOUBLE` as
  planned.
- **Unary `-` and `+`** on a `REAL` give `DOUBLE` (no `f32` kernel), like
  binary arithmetic.
- **Casts of added types are refused at binding** (`value.castable`), with
  category `type` and both type names, rather than per row; this also
  covers a quoted literal (`CAST('x' AS label)`).
- **Parquet integer kinds** (D8): instead of a comptime-generated family,
  `file.zig` has explicit `int32_to_i8` ... `int64_to_dec128` kinds whose
  conversion reads the raw value as unsigned where the annotation says so,
  checks the annotation's range (`ColumnReader.int_min`/`int_max`) and
  scales it for a decimal output. Plain signed 32/64-bit columns keep the
  unchecked `int32`, `int64` and `int32_int64` kinds, so their cost does
  not change. `kindOf` returns these kinds for every lossless widening:
  integers to wider integers or to decimals with enough integer digits,
  `REAL` to `DOUBLE`.
- **Pruning on negative constants:** `t < -998` binds `-998` as a negation
  of a constant, which `exec/prune.zig` did not evaluate, so the scenario
  "Small, unsigned and float columns skip a row group" read every row
  group. `constantOf` now folds a negated constant (an overflowing
  `-minInt(i64)` gives no bound). Pruning on negative constants of the
  existing types benefits too; no result changes.
- **`REAL` underflow:** a value too small for a `REAL` (`CAST('1e-70' AS
  REAL)`) rounds to `0.0` (or `-0.0`), as DuckDB 2.0.1 does; PostgreSQL
  18.7 fails with an underflow. The spec's range error covers only finite
  values beyond the largest `REAL`.
- **Value text:** `text.writeDouble` stays as a wrapper of the new
  `writeFloat(f64, ...)`.
- **Bounds outside an annotation's range** (an `INT_8` chunk whose
  `max_value` is 300) count as absent, so such a chunk is never skipped.

## Risks / Trade-offs

- [The new variants touch every exhaustive switch over `SqlType` and
  `Physical`] → The compiler lists them all. The `.slt` scenarios run each
  operator (sort, group, join, distinct, window, aggregate, scan, prune)
  over each new type.
- [A comparison `tinyint_col = 5` casts the column to `BIGINT` per batch]
  → The cost is the same as `INTEGER` columns pay today. A later
  optimization can narrow a constant that fits the column's type, which
  is also what pruning prefers.
- [`UINT_64` as `DECIMAL(20,0)` makes arithmetic on it decimal and slower]
  → Rare in analytics (IDs and hashes are compared, not summed). It is
  exact, which `BIGINT` would not be.
- [Added types are reachable only from Zig code in this step] → Kept so
  on purpose. The unit test pins the representation that step 19 builds
  on.
- [`r = 1.1` is false for a `REAL` column] → This is PostgreSQL's
  behavior, recorded in the spec with the literal-adaptation workaround
  (`r = '1.1'`).
- [Schema combination now accepts integer + decimal, which used to fail]
  → It is lossless and widens only. No query that worked changes its
  result.

## Migration Plan

None: nothing is persisted yet. Queries that failed on unsupported columns
now succeed. Nothing that worked changes its result, so the change is not
breaking. The one exception is `.slt` expectations of the reference that
were never run (`typeof(1.5)`).

## Open Questions

None.
