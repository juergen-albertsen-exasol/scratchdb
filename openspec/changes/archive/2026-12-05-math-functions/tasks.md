## 1. Tests from the spec scenarios

- [x] 1.1 `tests/slt/query-execution/rounding_functions.slt` (query-execution "Rounding functions"). Scenarios: "Halfway values round away from zero", "Decimal places, also negative", "Ceiling and floor", "Result types", "Rounding to a non-constant number of places", "Rounding past the type's range", "Invalid arguments". Also cover NULL arguments (`round(NULL)`, `round(1.5, NULL)`), integer `round` with `n` < -19, and doubles with large `n`.
- [x] 1.2 `tests/slt/query-execution/absolute_value_sign_and_remainder.slt` (query-execution "Absolute value, sign and remainder"). Scenarios: "Absolute value and sign", "mod is the remainder operator", "abs overflows like negation". Also a non-numeric argument (`type`).
- [x] 1.3 `tests/slt/query-execution/greatest_and_least.slt` (query-execution "greatest and least"). Scenarios: "Numbers, strings and dates", "NULLs are ignored", "Per row", "Types that do not combine". Also a list argument (`type`) and more rows than a batch (`testdata/many_rows.parquet`).
- [x] 1.4 `tests/slt/query-execution/mathematical_functions.slt` (query-execution "Mathematical functions"). Scenarios: "Roots, powers and logarithms", "Trigonometry and angles", "Integer arguments give DOUBLE", "Arguments outside the domain", "Domain errors per row", "NaN passes through", "Invalid arguments".
- [x] 1.5 Run `zig build slt` and confirm that the new records fail for the expected reasons before implementing.

## 2. Binder

- [x] 2.1 `bound.Function`: the new members; `functions.scalar_names` and the `known` table in the same order (design D6).
- [x] 2.2 `Binder.mathCall`: argument checks and result types for rounding (D2), `abs`/`sign`, the `DOUBLE` functions (D3); `pi()` folded; `mod` through `arith`; `greatest`/`least` through `unify` (D5).
- [x] 2.3 Binder unit tests: result types of `round` with constant and non-constant `n`, `ceil` of a decimal, `mod` bound as `%`.

## 3. Execution

- [x] 3.1 `types/decimal.zig`: `roundScaled` (round half away from zero or cut to a scale, kept or reduced) with unit tests, including carries and overflow at 38 digits.
- [x] 3.2 `exec/eval.zig`: `mathCall` for rounding, `abs`, `sign`, the `DOUBLE` functions with the domain checks (D4), and `greatest`/`least` (D5); unit tests for the double rounding helper.

## 4. Docs and gate

- [x] 4.1 AGENTS.md engine notes (binding and evaluation of the math functions), README function list if it has one.
- [x] 4.2 `zig build check`.
