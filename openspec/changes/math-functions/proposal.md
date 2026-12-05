## Why

Analytical queries round money, take absolute differences and logarithms,
and pick the larger of two values. Today none of `round`, `abs`, `sqrt`,
`greatest`, ... exists: `SELECT round(2.5)` fails with `function "round"
does not exist`. TPC-DS queries 47, 57 and 89 need `abs`. This is step
6.7.1, the first part of step 6.7 "Function library", which is split into
6.7.1 math functions, 6.7.2 statistical and boolean aggregates, 6.7.3
ordered aggregates and 6.7.4 date and time functions (decided 2026-12-05).

## What Changes

- **Rounding:** `round(x [, n])`, `trunc(x [, n])`, `ceil(x)` (alias
  `ceiling`) and `floor(x)`.
  - `round` rounds half away from zero for every type. DuckDB 2.0.1 does
    the same (tested). PostgreSQL 18 rounds `DOUBLE PRECISION` half to
    even (`round(2.5::float8)` is 2, tested) and `NUMERIC` half away from
    zero.
  - `n` counts decimal places and may be negative (`round(1234.5, -2)` is
    1200), as in both.
  - Decimals stay decimals with a fitting type: `round(1.234, 2)` is
    `DECIMAL(4,2)`, `ceil(12.34)` is `DECIMAL(3,0)` (DuckDB gives
    `DECIMAL(4,0)`; PostgreSQL types every `NUMERIC` without a typmod).
    `DOUBLE` stays `DOUBLE`, integers stay `BIGINT`.
- **Signs and remainders:** `abs(x)`, `sign(x)`, `mod(a, b)` (the same as
  `a % b`).
- **Choosing values:** `greatest(x, ...)` and `least(x, ...)` over values
  of one common type, ignoring NULLs (NULL only when all are NULL), as in
  PostgreSQL and DuckDB (tested).
- **Functions that return `DOUBLE`:** `sqrt`, `cbrt`, `power` (alias
  `pow`), `exp`, `ln`, `log10`, `log2`, `log(x)` (base 10), `log(b, x)`,
  `pi()`, `degrees`, `radians`, `sin`, `cos`, `tan`, `cot`, `asin`,
  `acos`, `atan`, `atan2`. Integer and decimal arguments convert to
  `DOUBLE` (DuckDB's rule; PostgreSQL computes `NUMERIC` arguments as
  `NUMERIC`).
- **Arguments outside a function's domain fail with `execution`**, as in
  PostgreSQL 18 (tested): `sqrt(-1)`, `ln(0)`, `asin(2)`, `power(0, -1)`,
  `power(-8, 0.5)`, `log(1, 8)`, and results too large for `DOUBLE`
  (`exp(1000)`). DuckDB 2.0.1 returns NaN or infinity instead (tested).
  A NaN or infinite argument (from a Parquet file) passes through.
  `abs` of the smallest `BIGINT` overflows with `execution`, as `-x`
  does.
- Left out: `random()` (no function is volatile yet; see the `sameExpr`
  pitfall in `AGENTS.md`), `gcd`, `lcm`, `factorial`, `isnan`/`isinf`.

## Capabilities

### New Capabilities

### Modified Capabilities

- `query-execution`: new requirements "Rounding functions", "Absolute
  value, sign and remainder", "greatest and least" and "Mathematical
  functions".

## Impact

- `src/plan/bound.zig` (new `Function` members), `src/plan/functions.zig`
  (names), `src/plan/binder.zig` (signatures, result types, `pi` folded,
  `mod` bound as `%`), `src/exec/eval.zig` (kernels and domain errors),
  `src/types/decimal.zig` (rounding of decimal values).
- New SQL logic tests under `tests/slt/query-execution/`.
- No new dependency; the functions use Zig's `std.math`.
