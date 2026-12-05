## ADDED Requirements

### Requirement: Rounding functions
`round(x [, n])` SHALL round `x` to `n` decimal places (0 without `n`),
halfway values away from zero, for every numeric type. `trunc(x [, n])`
SHALL cut `x` to `n` decimal places toward zero. `ceil(x)` (also spelled
`ceiling`) SHALL return the smallest whole number not below `x`, `floor(x)`
the largest not above it. `n` SHALL be an integer and MAY be negative,
which rounds or cuts to tens, hundreds, ... (`round(1234.5, -2)` is 1200).
A NULL argument SHALL give NULL.

The result type SHALL follow the argument:
- An integer argument (`TINYINT` to `BIGINT`) SHALL give `BIGINT`; with
  `n` ≥ 0 or without `n` its value is unchanged.
- A `REAL` or `DOUBLE` argument SHALL give `DOUBLE`.
- A `DECIMAL(p,s)` argument SHALL stay a decimal. With a constant `n`:
  `n` ≥ `s` gives `DECIMAL(p,s)` unchanged; 0 ≤ `n` < `s` gives
  `DECIMAL(min(p-s+n+1, 38), n)`; `n` < 0 gives `DECIMAL(min(p-s+1, 38),
  0)`. `ceil` and `floor` give `DECIMAL(min(p-s+1, 38), 0)` (unchanged
  when `s` is 0). With an `n` that is not constant the result is
  `DECIMAL(min(p+1, 38), s)`, rounded or cut at `n` places and padded
  with zeros.
- A quoted literal SHALL be read as a decimal number (`round('2.5')` is
  3).

A result that does not fit its type (`round(9223372036854775807, -1)`)
SHALL fail with category `execution`. Any other argument type SHALL fail
with category `type`.

This follows DuckDB 2.0.1 (tested), which also rounds `DOUBLE` halfway
values away from zero and keeps decimals decimal (with `DECIMAL(p, n)`
types). PostgreSQL 18 rounds `DOUBLE PRECISION` halfway values to even
(`round(2.5::float8)` is 2, tested), rounds `NUMERIC` away from zero, and
has no `round(double precision, integer)`.

#### Scenario: Halfway values round away from zero
- **WHEN** `SELECT round(2.5), round(-2.5), round(CAST(2.5 AS DOUBLE)), round(CAST(-0.5 AS DOUBLE)), round(7), round('2.5')` is executed
- **THEN** the row is `(3, -3, 3.0, -1.0, 7, 3)`

#### Scenario: Decimal places, also negative
- **WHEN** `SELECT round(1.2345, 2), trunc(1.789, 2), trunc(-1.789, 2), round(1234.5, -2), trunc(1299, -2), round(CAST(1.25 AS DOUBLE), 1), round(1250, -2)` is executed
- **THEN** the row is `(1.23, 1.78, -1.78, 1200, 1200, 1.3, 1300)`

#### Scenario: Ceiling and floor
- **WHEN** `SELECT ceil(1.2), ceiling(-1.2), floor(1.8), floor(-1.2), ceil(CAST(1.5 AS DOUBLE)), floor(5), trunc(-1.8)` is executed
- **THEN** the row is `(2, -1, 1, -2, 2.0, 5, -1)`

#### Scenario: Result types
- **WHEN** `SELECT typeof(round(1.234, 2)), typeof(round(9.99, 1)), typeof(round(1.234)), typeof(round(1.234, 5)), typeof(round(1234.5, -2)), typeof(ceil(12.34)), typeof(floor(CAST(1 AS INTEGER))), typeof(trunc(CAST(1.5 AS REAL)))` is executed
- **THEN** the row is `('DECIMAL(4,2)', 'DECIMAL(3,1)', 'DECIMAL(2,0)', 'DECIMAL(4,3)', 'DECIMAL(5,0)', 'DECIMAL(3,0)', 'BIGINT', 'DOUBLE')`

#### Scenario: Rounding to a non-constant number of places
- **WHEN** `SELECT round(1.2345, n), typeof(round(1.2345, n)) FROM (VALUES (1), (3)) AS t(n) ORDER BY n` is executed
- **THEN** the rows are `(1.2000, 'DECIMAL(6,4)')` and `(1.2350, 'DECIMAL(6,4)')` in that order

#### Scenario: Rounding past the type's range
- **WHEN** `SELECT round(9223372036854775807, -1)` or `SELECT round(CAST(99999999999999999999999999999999999999 AS DECIMAL(38,0)), -1)` is executed
- **THEN** each fails with category `execution` and a message containing `round`

#### Scenario: Invalid arguments
- **WHEN** `SELECT round('abc')`, `SELECT round(1.5, 1.5)`, `SELECT ceil(DATE '2024-01-01')` or `SELECT round(1, 2, 3)` is executed
- **THEN** the first three fail with category `type` and the last with category `binding`

### Requirement: Absolute value, sign and remainder
`abs(x)` SHALL return the absolute value of a number, `sign(x)` -1, 0 or
1 by its sign, and `mod(a, b)` the same as `a % b` (see "Arithmetic"). An
integer argument of `abs` and `sign` SHALL give `BIGINT`, a `REAL` or
`DOUBLE` one `DOUBLE`; `abs` SHALL keep a decimal's type, `sign` SHALL give
`BIGINT` for a decimal (DuckDB 2.0.1 gives `TINYINT`, PostgreSQL 18 a
`NUMERIC`, tested). `sign` of NaN SHALL be NaN. `abs` of the smallest
`BIGINT` SHALL fail with category `execution`, as `-x` does; PostgreSQL 18
fails the same way (tested). A NULL argument SHALL give NULL; a
non-numeric argument SHALL fail with category `type`.

#### Scenario: Absolute value and sign
- **WHEN** `SELECT abs(-2), abs(-2.50), abs(CAST(-1.5 AS DOUBLE)), sign(-7), sign(0), sign(2.5), sign(CAST(-0.5 AS DOUBLE)), typeof(abs(-2.50)), typeof(sign(2.5))` is executed
- **THEN** the row is `(2, 2.50, 1.5, -1, 0, 1, -1.0, 'DECIMAL(3,2)', 'BIGINT')`

#### Scenario: mod is the remainder operator
- **WHEN** `SELECT mod(-7, 3), mod(7.5, 2), mod(NULL, 2)` is executed
- **THEN** the row is `(-1, 1.5, NULL)`
- **WHEN** `SELECT mod(7, 0)` is executed
- **THEN** it fails with category `execution` and a message containing `division by zero`

#### Scenario: abs overflows like negation
- **WHEN** `SELECT abs(-9223372036854775807 - 1)` is executed
- **THEN** it fails with category `execution` and a message containing `overflow`

### Requirement: greatest and least
`greatest(x, ...)` and `least(x, ...)` SHALL return the largest and the
smallest of their arguments, compared as by `<`. The arguments SHALL
combine into one type as the values of a `CASE` do; arguments of types
that do not combine SHALL fail with category `type`, list arguments too.
NULL arguments SHALL be ignored; the result SHALL be NULL only when every
argument is NULL. PostgreSQL 18 and DuckDB 2.0.1 behave the same (tested).
At least one argument SHALL be given (category `binding`).

#### Scenario: Numbers, strings and dates
- **WHEN** `SELECT greatest(1, 2.5, 2), least(3, 1, 2), greatest('apple', 'pear'), least(DATE '2024-01-02', DATE '2023-12-31'), typeof(greatest(1, 2.5))` is executed
- **THEN** the row is `(2.5, 1, 'pear', 2023-12-31, 'DECIMAL(19,1)')`

#### Scenario: NULLs are ignored
- **WHEN** `SELECT greatest(1, NULL, 3), least(NULL, 2), greatest(NULL, NULL)` is executed
- **THEN** the row is `(3, 2, NULL)`

#### Scenario: Per row
- **WHEN** `SELECT least(a, b) FROM (VALUES (1, 5), (7, 2), (NULL, 4)) AS t(a, b) ORDER BY 1` is executed
- **THEN** the rows are `(1)`, `(2)`, `(4)` in that order

#### Scenario: Types that do not combine
- **WHEN** `SELECT greatest(1, DATE '2024-01-01')` or `SELECT least()` is executed
- **THEN** the first fails with category `type` and the second with category `binding`

### Requirement: Mathematical functions
These functions SHALL return `DOUBLE`, converting integer and decimal
arguments to `DOUBLE` (quoted literals and NULL too); other argument types
SHALL fail with category `type`:
`sqrt(x)`, `cbrt(x)`, `power(x, y)` (also spelled `pow`), `exp(x)`,
`ln(x)`, `log10(x)`, `log2(x)`, `log(x)` (base 10), `log(b, x)` (base
`b`), `degrees(x)`, `radians(x)`, `sin(x)`, `cos(x)`, `tan(x)`, `cot(x)`,
`asin(x)`, `acos(x)`, `atan(x)`, `atan2(y, x)`, and `pi()` (no
arguments). A NULL argument SHALL give NULL. DuckDB 2.0.1 returns
`DOUBLE` the same way; PostgreSQL 18 computes `NUMERIC` arguments as
`NUMERIC` (tested).

With finite arguments, a result that is not a real number SHALL fail
with category `execution` and a message that starts with the function's
name, as in PostgreSQL 18 (tested); DuckDB 2.0.1 returns NaN, infinity
or NULL instead (tested):
- the square root of a negative number;
- the logarithm of zero or of a negative number, also as `log`'s base,
  and base 1;
- zero raised to a negative power, and a negative number raised to a
  power that is not a whole number;
- `asin` or `acos` of a value outside -1 to 1;
- a result too large for `DOUBLE` (`exp(1000)`, `cot(0)`).

A NaN or infinite argument (as Parquet files may hold) SHALL give the
function's IEEE result without an error.

#### Scenario: Roots, powers and logarithms
- **WHEN** `SELECT sqrt(16), cbrt(-27), power(2, 10), pow(2.0, -1), exp(0), ln(1), log10(1000), log2(8), log(100), log(2, 8)` is executed
- **THEN** the row is `(4.0, -3.0, 1024.0, 0.5, 1.0, 0.0, 3.0, 3.0, 2.0, 3.0)`

#### Scenario: Trigonometry and angles
- **WHEN** `SELECT pi(), degrees(pi()), radians(180) = pi(), sin(0), cos(0), atan2(1, 1) * 4 = pi(), asin(1) * 2 = pi(), acos(1), atan(0), tan(0)` is executed
- **THEN** the row is `(3.141592653589793, 180.0, true, 0.0, 1.0, true, true, 0.0, 0.0, 0.0)`

#### Scenario: Integer arguments give DOUBLE
- **WHEN** `SELECT typeof(sqrt(4)), typeof(power(CAST(2 AS INTEGER), 3)), typeof(ln(2.5)), sqrt(NULL), power(2, NULL)` is executed
- **THEN** the row is `('DOUBLE', 'DOUBLE', 'DOUBLE', NULL, NULL)`

#### Scenario: Arguments outside the domain
- **WHEN** `SELECT sqrt(-1)`, `SELECT ln(0)`, `SELECT log10(-5)`, `SELECT log(1, 8)`, `SELECT power(0, -1)`, `SELECT power(-8, 0.5)`, `SELECT asin(2)`, `SELECT exp(1000)` or `SELECT cot(0)` is executed
- **THEN** each fails with category `execution` and a message starting with the function's name

#### Scenario: Domain errors per row
- **WHEN** `SELECT sqrt(x) FROM (VALUES (4), (-4)) AS t(x)` is executed
- **THEN** it fails with category `execution`
- **WHEN** `SELECT sqrt(x) FROM (VALUES (4), (-4)) AS t(x) WHERE x > 0` is executed
- **THEN** the row is `(2.0)`

#### Scenario: NaN passes through
- **WHEN** `SELECT sqrt(d), sign(d), round(d), greatest(d, 0) FROM 'testdata/nan.parquet' WHERE id = 2` is executed
- **THEN** the row is `(NaN, NaN, NaN, NaN)`

#### Scenario: Invalid arguments
- **WHEN** `SELECT sqrt('abc')`, `SELECT sin(DATE '2024-01-01')` or `SELECT pi(1)` is executed
- **THEN** the first two fail with category `type` and the last with category `binding`
