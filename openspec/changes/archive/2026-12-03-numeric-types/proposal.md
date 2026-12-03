## Why

scratchdb knows only five value types: `BOOLEAN`, `INTEGER`, `BIGINT`,
`DOUBLE`, `DECIMAL` and `VARCHAR`. Real Parquet files often have 8- and
16-bit integers, unsigned integers and 32-bit floats: Spark's `ByteType` and
`ShortType`, pandas' `int8`/`uint32`/`float32`, Impala's `float_col`. Today a
query that touches such a column fails with "unsupported column", and SQL
has no `TINYINT`, `SMALLINT` or `REAL` to cast to.

The names of the types are also spread out: an if-chain in the binder
resolves type names, and `SqlType` is a closed union. The roadmap asks step
5 to build a type registry that types can be added to at runtime (opened
to extensions in step 19).

This is roadmap step 5.1, the first of the four sub-steps of step 5.

## What Changes

- **New numeric types** `TINYINT` (8-bit), `SMALLINT` (16-bit) and `REAL`
  (32-bit IEEE float), stored in Arrow's `int8`, `int16` and `float32`
  layouts. They work wherever the other numeric types work: comparison,
  sorting, `DISTINCT`, grouping, join keys, `min`/`max`, window keys and
  `RANGE` frames, `IN` lists, `CASE` and `coalesce`.
  - Type names: `TINYINT` (`INT1`), `SMALLINT` (`INT2`), `REAL`
    (`FLOAT4`). `FLOAT(p)` is `REAL` for p from 1 to 24 and `DOUBLE` for
    25 to 53, as in PostgreSQL and DuckDB (tested). Plain `FLOAT` stays
    `DOUBLE`.
- **No unsigned SQL types** (decided 2026-12-03, as PostgreSQL, SQLite and
  Snowflake). Parquet unsigned columns are read as the next wider signed
  type: `UINT_8` as `SMALLINT`, `UINT_16` as `INTEGER`, `UINT_32` as
  `BIGINT`, `UINT_64` as `DECIMAL(20,0)`. Values stay exact. This deviates
  from the reference spec (`TINYINT UNSIGNED` ...), and DuckDB and ClickHouse
  have unsigned types.
- **Arithmetic** keeps its widening rule:
  - `TINYINT` and `SMALLINT` operands compute in 64 bits and give
    `BIGINT`, as `INTEGER` does already.
  - Any arithmetic with a `REAL` operand gives `DOUBLE` (decided
    2026-12-03). PostgreSQL keeps `REAL + REAL` as `REAL`, and DuckDB keeps
    `REAL + 1.5` as `REAL` (tested). `sum(REAL)` and `avg(REAL)` are
    `DOUBLE`.
- **Common types** of `CASE` branches, `VALUES` columns, comparison
  operands and combined Parquet schemas:
  - two integer types give the wider one (`TINYINT` with `SMALLINT` is
    `SMALLINT`);
  - two `REAL`s give `REAL`;
  - `REAL` with any other numeric type gives `DOUBLE`. So `r = 1.1`
    compares as `DOUBLE` and is false for a `REAL` 1.1, as in PostgreSQL
    and ClickHouse (DuckDB says true, tested).
- **Casts** between every pair of numeric types, text and `BOOLEAN`:
  - narrowing out of range fails with category `type`;
  - a value beyond `REAL`'s range fails with category `type`, as in
    PostgreSQL and DuckDB (tested);
  - to `REAL`, values round to the nearest `REAL`.
- **Value text** of `REAL`: the shortest digits that read back to the same
  `REAL` (`1.1`, not `1.100000023841858`), with the notation rules of
  `DOUBLE`, as DuckDB prints it (tested).
- **Parquet**:
  - `INT_8`/`INT_16` (and the `INTEGER(8|16, signed)` logical types) and
    `FLOAT` columns become readable, as do the unsigned columns (see
    above).
  - Combining file schemas widens along the integer chain (`TINYINT` →
    `SMALLINT` → `INTEGER` → `BIGINT`), and from `REAL` to `DOUBLE`. An
    integer type and a decimal now combine to a decimal (lossless), where
    they failed before, so `UINT_64` files combine with `INT64` files.
  - Row-group pruning works on the new columns. For unsigned columns it
    uses only `min_value`/`max_value`, because the deprecated `min`/`max`
    were written in signed order.
- **Type names and `typeof`** move into a new capability `sql-types`,
  adapted from the reference spec.
- **Type registry** (decided 2026-12-03):
  - one table of every type name and alias, held by the `Database`, which
    the binder, `typeof` and error messages use;
  - a variant of `SqlType` for a type added at runtime: a name over a core
    storage type, which every operator handles as its storage type.
  - In this step only a unit test adds a type. There is no SQL and no C ABI
    to add types until step 19.

SQL surface:
- Type names `TINYINT`, `INT1`, `SMALLINT`, `INT2`, `REAL`, `FLOAT4`,
  `FLOAT(p)` in `CAST` and `::`.
- `typeof` reports `TINYINT`, `SMALLINT` and `REAL`.
- No new functions, statements, settings or system tables.

## Capabilities

### New Capabilities

- `sql-types`: the SQL types users see and their names. It holds "SQL type
  names", "typeof function" (from the reference spec, adapted: no unsigned
  types, decimal literals stay `DECIMAL`) and "Numeric types" (widths,
  ranges, common types). Rows for dates, binary data and lists come with
  steps 5.2 to 5.4.

### Modified Capabilities

- `query-execution`:
  - "Literals and their types": the type list grows. `typeof` moves to
    `sql-types`.
  - "Arithmetic": `TINYINT` and `SMALLINT` widen to `BIGINT`, and `REAL`
    to `DOUBLE`.
  - "Literals adapt to their context": the widening chain includes the
    new types.
  - "Casts": the new type names and conversions.
  - "Value text": the text of `REAL` values.
  - "Aggregate functions": the result types of `sum` and `avg` for the new
    types.
- `parquet-reader`:
  - "Parquet type mapping": 8- and 16-bit, unsigned and `FLOAT` columns.
  - "Combining file schemas": the widening rules for the new types.
  - "Row-group pruning": statistics of the new columns, and the unsigned
    order.
  - "Parquet files from other writers": columns of `alltypes_plain`,
    `byte_stream_split.zstd` and `concatenated_gzip_members` that become
    readable.

## Non-goals

- Unsigned SQL types (decided 2026-12-03, see above).
- `HUGEINT` or other 128-bit integer types. `DECIMAL(38,0)` covers that
  range.
- Parquet `FLOAT16` columns. They stay unsupported until a later step
  reads them as `REAL`.
- Dates, times, timestamps and intervals (step 5.2), time zones (step
  5.3), `BYTEA`, lists and `LZ4_RAW` (step 5.4).
- Adding types through SQL or the extension ABI (step 19).
- Text forms `NaN` and `Infinity` in casts. They stay invalid text for
  `REAL` as for `DOUBLE`.
- Math functions (`abs`, `round`, ...), which come with step 9.

## Impact

- Code:
  - `src/types/`:
    - `SqlType` gets `tinyint`, `smallint`, `real` and the runtime-added
      type;
    - `Physical` gets `i8`, `i16` and `f32`;
    - the type registry (names, aliases, added types);
    - casts, value text, common types.
  - `src/sql/`: `FLOAT(p)` in type names.
  - `src/plan/`: type names through the registry, the arithmetic and
    aggregate result types.
  - `src/exec/`: vectors, the copy, compare and hash paths, sort keys,
    aggregate states, and the scan's conversion of the new Parquet columns.
  - `src/parquet/`: type mapping, statistics of the new columns.
  - `src/session/`: the `Database` owns the type registry.
- Tests:
  - `tests/slt/sql-types/type_names.slt` loses its `onlyif types` on the
    numeric record. The date and list records keep it until steps 5.2 and
    5.4.
  - New `.slt` files under `tests/slt/sql-types/`,
    `tests/slt/query-execution/` and `tests/slt/parquet-reader/`.
  - Numeric cases ported from the PostgreSQL regression tests (`int2`,
    `float4`) and from DuckDB's `test/sql/types/`.
  - New fixtures (`numeric.parquet`, `widen/`) and new columns in
    `pruning.parquet`.
  - Unit tests for the registry, casts and value text.
- Dependencies: none.
- Docs:
  - `README.md` (types);
  - `AGENTS.md` (engine notes, the `types` label);
  - `ARCHITECTURE.md` (vector layout, the type registry);
  - `ROADMAP.md`;
  - `testdata/README.md`.
