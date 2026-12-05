## Context

This is step 6.7.1 of `ROADMAP.md`. Scalar functions are bound in
`Binder.call` from the `known` table (name, `bound.Function`, argument
counts, and for generically checked functions the argument kinds and the
result type), which must list the names of `functions.scalar_names` in the
same order. `exec/eval.zig` runs a `call` node in `call`, which dispatches
to per-family helpers (`dateTimeCall`, `stringCall`, ...). Arithmetic is
bound by `Binder.arith`, which already gives `%` its decimal result type
and its `execution` error for division by zero. Floating-point arithmetic
that overflows already fails with `execution`.

The comparisons were run locally against PostgreSQL 18.7 and DuckDB
2.0.1; the decisions below follow the recommendations of the 2026-12-05
session (the owner asked for steps 6.7 and 6.8 to follow the
recommendations without further questions).

## Goals / Non-Goals

**Goals:** the common numeric functions of PostgreSQL and DuckDB, with
result types that keep decimals exact, and errors where a result is not a
real number.

**Non-Goals:** `random()` and other volatile functions (no function is
volatile yet, and `bound.sameExpr` would merge two calls; AGENTS.md
pitfall), `gcd`/`lcm`/`factorial`, `isnan`/`isinf`, bit functions, and
`NUMERIC` precision beyond `DOUBLE` for the transcendental functions.

## Decisions

### D1. One rounding rule: half away from zero

`round` rounds halfway values away from zero for decimals, integers (with
negative `n`) and doubles. DuckDB does the same for every type;
PostgreSQL does it for `NUMERIC` but rounds `DOUBLE PRECISION` half to
even (it calls the C library's `rint`). One rule for every type is easier
to predict, and the difference only shows on doubles that are exactly
halfway. For doubles, `round(x, n)` multiplies by 10^n, rounds with
`@round` (half away from zero) and divides; when 10^n or `x * 10^n` is not
finite, `x` is returned unchanged (it has no digits there to round).
Rejected: half to even for doubles (PostgreSQL) — a second rule for one
type.

### D2. Decimal results keep exactness

A decimal argument gives a decimal result, typed so that the rounded value
always fits except at precision 38:
- `round`/`trunc(x, n)` with a constant `n` in `[0, s)`: `DECIMAL(min(p - s
  + n + 1, 38), n)` (one more digit before the point for a carry:
  `round(9.99, 1)` is `10.0`);
- `n` ≥ `s`: unchanged; `n` < 0: scale 0, `DECIMAL(min(p - s + 1, 38), 0)`;
- `ceil`/`floor`: as `n = 0`;
- a non-constant `n`: `DECIMAL(min(p + 1, 38), s)`, the scale kept, so the
  type is known when binding.

DuckDB keeps the precision `p` and sets the scale to `n` (`round(1.234, 2)`
is `DECIMAL(4,2)` in both, `ceil(12.34)` `DECIMAL(4,0)` there and
`DECIMAL(3,0)` here). PostgreSQL's `NUMERIC` has no fixed type. A
carry beyond 38 digits fails with `execution` (the overflow message of
arithmetic). The values are computed on the scaled `i128`
(`decimal.roundScaled`: divide by 10^(s - n) with the remainder deciding
the carry, then multiply back when the scale is kept).

Integers stay `BIGINT`: `round(x, n)` with `n` < 0 rounds to multiples of
10^-n with a checked multiply (`n` < -19 gives 0, since every `BIGINT` is
below half of 10^20; `round(9223372036854775807, -19)` overflows). `ceil`/`floor`/`round`/`trunc` without negative `n`
return the argument cast to `BIGINT`. PostgreSQL and DuckDB keep the
integer type too (DuckDB the same width, PostgreSQL converts to `NUMERIC`
or `DOUBLE` for `ceil`/`floor`).

### D3. DOUBLE for the transcendental functions

`sqrt`, `power`, `exp`, the logarithms and trigonometry take and return
`DOUBLE` (integers and decimals are cast). DuckDB does the same;
PostgreSQL has `NUMERIC` versions of `sqrt`, `power`, `exp`, `ln` and
`log` that compute to many digits. Our decimals hold at most 38 digits
and these results are rarely exact, so `DOUBLE` is the honest type.
`pi()` folds to a `DOUBLE` constant when binding.

### D4. Results that are not real numbers fail

PostgreSQL fails `sqrt(-1)`, `ln(0)`, `asin(2)`, `power(0, -1)`,
`power(-8, 0.5)` and `exp(1000)` with an error; DuckDB returns NaN,
`-inf` or NULL. We follow PostgreSQL: a NaN in the result of a query
over clean data is almost always a mistake, and NaN compares as the
largest value, so it would surface far from its cause. Our `DOUBLE`
arithmetic already fails on overflow, so the same holds for functions.

The check is generic: when every argument of a row is finite and the
result is NaN or infinite, the row fails, with a message per function and
cause (`sqrt: cannot take the square root of a negative number`, `ln:
cannot take the logarithm of zero`, ...) and `{name}: the result of {expr}
does not fit DOUBLE` for infinities that are not domain errors
(`exp(1000)`, `cot(0)`; PostgreSQL returns `Infinity` for `cot(0)`).
`log(1, x)` divides by `ln(1) = 0` and fails with "the base must not be
1". A NaN or infinite argument skips the check, so NaN from a Parquet
file passes through, as it does through arithmetic.

### D5. greatest and least use the comparison kernel

The arguments are unified like `coalesce`'s (`Binder.unify`, quoted
literals adapt, lists refused with `type`). Evaluation starts from the
first argument's vector and folds each further one in with the
comparison kernel (`compare` with `.gt` or `.lt`), taking the new value
where the current one is NULL or the comparison is true. So strings,
dates, decimals and NaN order exactly as `ORDER BY` and `<` do.

### D6. Signatures

The math functions get their own branch in `Binder.call` (`mathCall`)
instead of `checkedCall`'s kinds, since their result type depends on the
argument type. A numeric argument is an integer, decimal or float type;
`NULL` adapts to `BIGINT` for `abs`/`sign`/rounding and `DOUBLE` for the
others; a quoted literal is read as a decimal (`adaptTo` with
`DECIMAL(38,0)`, so it keeps its digits) or as a `DOUBLE`. `mod(a, b)`
binds through `Binder.arith(.mod, ...)` and so is `a % b` in every
respect. `ceiling` and `pow` are aliases in the table.

## Risks / Trade-offs

- `round` on doubles by multiply-and-divide can be off by one unit in the
  last place for large `n` (`round(2.675, 2)` is 2.68 here and 2.67 in
  exact arithmetic of the stored binary value); DuckDB has the same
  behavior. Users who need exact decimal places use `DECIMAL`.
- Errors instead of NaN differ from DuckDB; a query ported from DuckDB
  that relies on NaN fails loudly, which is the intended direction.
