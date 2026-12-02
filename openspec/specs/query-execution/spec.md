# query-execution Specification

## Purpose
How SQL statements execute through the shared session layer: results as
named, typed columns and rows; literals, types and their conversions;
arithmetic, comparison and SQL NULL semantics; the dialect rules (exact
decimals, `/` that never truncates, 64-bit integer arithmetic, quoted
literals that adapt to their context, case-insensitive names); and errors
with a stable category (`syntax`, `binding`, `type`, `execution`, `io`,
`constraint`, `resources`, `internal`) and an optional hint, reported the
same way by every interface. Queries read literals, derived tables or one Parquet file
(capability `parquet-reader`), but no stored tables yet;
`openspec/reference/query-execution` holds the rest of the target.
## Requirements
### Requirement: Execute SQL queries without tables
The system SHALL execute `SELECT` and `VALUES` statements that do not
reference a stored table and SHALL return every result as named, typed
columns and rows. A `SELECT` SHALL consist of a select list (expressions, `*`,
`t.*`, each expression optionally aliased with or without `AS`), an optional
`FROM` with exactly one table reference, and an optional `WHERE`. A table
reference SHALL be a derived table, `(VALUES ...)` or `(SELECT ...)`, or a
quoted Parquet file path (capability `parquet-reader`), optionally followed by
`[AS] alias` and an optional column list `alias(c1, c2, ...)` that renames
the leading columns. Without a column list, the
columns of a `VALUES` list SHALL be named `column1`, `column2`, ...; a `VALUES`
statement on its own SHALL return the same columns. All rows of a `VALUES`
list SHALL have the same number of values, otherwise the statement SHALL fail
with category `syntax` and a message containing `VALUES`. A column list
naming more columns than the table reference has SHALL fail with category
`binding` and a message containing the alias. `*` without `FROM` SHALL fail
with category `binding` and a message containing `*`.

#### Scenario: Literal expressions with aliases
- **WHEN** the query `SELECT 1 + 2 AS three, 'a' || 'b' AS s` is executed
- **THEN** the result has columns `three` and `s` and exactly one row `(3, 'ab')`

#### Scenario: VALUES statement
- **WHEN** the statement `VALUES (1, 'a'), (2, 'b')` is executed
- **THEN** the result has columns `column1` and `column2` and the rows `(1, 'a')`, `(2, 'b')` in that order

#### Scenario: Derived table with a column list
- **WHEN** the query `SELECT y, x FROM (VALUES (1, 'a'), (2, 'b')) AS t(x, y)` is executed
- **THEN** the result has columns `y` and `x` and the rows `('a', 1)`, `('b', 2)`

#### Scenario: Derived table without a column list
- **WHEN** the query `SELECT column2 FROM (VALUES (1, 'a')) t` is executed
- **THEN** the result is one column `column2` with the single value `'a'`

#### Scenario: Subquery as derived table
- **WHEN** the query `SELECT s.z * 10 AS w FROM (SELECT x + 1 AS z FROM (VALUES (1), (2)) AS t(x)) AS s` is executed
- **THEN** the result is one column `w` with the rows `20`, `30`

#### Scenario: Star and qualified star
- **WHEN** the queries `SELECT * FROM (VALUES (1, 'a')) AS t(x, y)` and `SELECT t.*, 0 AS z FROM (VALUES (1, 'a')) AS t(x, y)` are executed
- **THEN** the first returns columns `x`, `y` and the row `(1, 'a')`; the second returns columns `x`, `y`, `z` and the row `(1, 'a', 0)`

#### Scenario: WHERE filters rows
- **WHEN** the query `SELECT x FROM (VALUES (1), (2), (3)) AS t(x) WHERE x > 1` is executed
- **THEN** the result rows are `2` and `3` in that order

#### Scenario: Empty result keeps its columns
- **WHEN** the query `SELECT 1 AS x WHERE false` is executed
- **THEN** the result has one column `x` of type `BIGINT` and zero rows

#### Scenario: VALUES rows of different lengths
- **WHEN** the statement `VALUES (1, 2), (3)` is executed
- **THEN** an error with category `syntax` is returned and its message contains `VALUES`

#### Scenario: Too many column aliases
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS t(x, y)` is executed
- **THEN** an error with category `binding` is returned and its message contains `t`

#### Scenario: Star without FROM
- **WHEN** the query `SELECT *` is executed
- **THEN** an error with category `binding` is returned and its message contains `*`

#### Scenario: Parquet file as table reference
- **WHEN** the query `SELECT t.x FROM 'testdata/people.parquet' AS t(x) WHERE t.x > 1` is executed
- **THEN** the result is one column `x` with the rows `2`, `3` in that order

### Requirement: Literals and their types
The system SHALL support the types `BOOLEAN`, `INTEGER` (32-bit), `BIGINT`
(64-bit), `DOUBLE`, `DECIMAL(p,s)` with 1 ≤ p ≤ 38 and 0 ≤ s ≤ p, `VARCHAR`
(UTF-8 text), and the type `NULL` of the `NULL` literal, and SHALL report
them with `typeof(expr)`, which returns the type name as `VARCHAR`
(`BOOLEAN`, `INTEGER`, `BIGINT`, `DOUBLE`, `DECIMAL(p,s)`, `VARCHAR`, `NULL`).
Literals SHALL have these types:
- an integer literal is `BIGINT`; if it does not fit in 64 bits, it is
  `DECIMAL(p,0)` with p its number of digits; more than 38 digits is an
  error with category `type` containing the literal;
- a literal with a decimal point is `DECIMAL(p,s)`, with s the digits after
  the point and p = s + the digits before the point (at least 1, leading
  zeros ignored); more than 38 digits is an error with category `type`;
- a literal with an exponent (`1e20`, `2.5E-3`) is `DOUBLE`;
- `TRUE` and `FALSE` are `BOOLEAN`; `NULL` has the type `NULL`;
- a quoted string literal (`'it''s'`, with `''` for a quote) is `VARCHAR`
  unless its context gives it another type (see "Literals adapt to their
  context").
SQL text SHALL be valid UTF-8; otherwise the statement fails with category
`syntax`. `typeof` with other than one argument SHALL fail with category
`binding` and a message containing `typeof`.

#### Scenario: Numeric literal types
- **WHEN** `SELECT typeof(1), typeof(9223372036854775808), typeof(1.5), typeof(0.3), typeof(123.456), typeof(1e20)` is executed
- **THEN** the row is `('BIGINT', 'DECIMAL(19,0)', 'DECIMAL(2,1)', 'DECIMAL(2,1)', 'DECIMAL(6,3)', 'DOUBLE')`

#### Scenario: Other literal types
- **WHEN** `SELECT typeof(true), typeof('a'), typeof(NULL), typeof(CAST(1 AS INTEGER))` is executed
- **THEN** the row is `('BOOLEAN', 'VARCHAR', 'NULL', 'INTEGER')`

#### Scenario: Decimal literals are exact
- **WHEN** `SELECT 0.1 + 0.2 = 0.3 AS eq, 0.1 + 0.2 AS s` is executed
- **THEN** the row is `(true, 0.3)`

#### Scenario: Literal with too many digits
- **WHEN** `SELECT 123456789012345678901234567890123456789` (39 digits) is executed
- **THEN** an error with category `type` is returned and its message contains `123456789012345678901234567890123456789`

#### Scenario: Quotes inside strings
- **WHEN** `SELECT 'it''s' AS s, length('it''s') AS n` is executed
- **THEN** the row is `('it''s', 4)`, i.e. the text `it's` and `4`

#### Scenario: typeof needs one argument
- **WHEN** `SELECT typeof(1, 2)` is executed
- **THEN** an error with category `binding` is returned and its message contains `typeof`

### Requirement: Arithmetic
The operators `+`, `-`, `*`, `/`, `//`, `%` and unary `-`/`+` SHALL apply to
numeric types with these result types, where `INTEGER` counts as
`DECIMAL(10,0)` and `BIGINT` as `DECIMAL(19,0)` in decimal rules:
- `INTEGER` and `BIGINT` operands of `+ - * %` give `BIGINT` (64-bit
  arithmetic; `INTEGER` widens);
- if either operand is `DOUBLE`, `+ - * / %` give `DOUBLE`;
- otherwise, with a `DECIMAL` operand: `+` and `-` give scale
  s = max(s1, s2) and precision max(p1 − s1, p2 − s2) + s + 1; `*` gives
  scale s1 + s2 and precision p1 + p2; `%` gives scale max(s1, s2);
- `/` never truncates: for integer and decimal operands it gives `DECIMAL`
  with scale s = max(s1, min(s1 + 6, 12)) and precision (p1 − s1) + s2 + s,
  rounding the last digit half away from zero;
- `//` is truncating integer division (toward zero) and accepts only
  integer operands, giving `BIGINT`; other operands fail with category
  `type` and a message containing `//`;
- `%` takes the sign of the dividend.
Precision is capped at 38; a scale above 38 fails with category `type`. A
result that does not fit its type (beyond 64 bits for `BIGINT`, beyond 38
digits for `DECIMAL`, infinite for `DOUBLE`) SHALL fail with category
`execution`, a message containing `overflow` and the expression, and a hint
containing `CAST`. Division (`/`, `//`, `%`) by zero, for every numeric type,
SHALL fail with category `execution`, a message containing `division by
zero` and the expression, and a hint containing `NULLIF`. Arithmetic on a
non-numeric typed operand SHALL fail with category `type` and a message
containing the operator and both type names.

#### Scenario: Division never truncates
- **WHEN** `SELECT 7 / 2 AS a, 7.0 / 2 AS b, 1.0 / 3 AS c, 0.3 / 3 = 0.1 AS d, typeof(7 / 2) AS t` is executed
- **THEN** the row is `(3.500000, 3.5000000, 0.3333333, true, 'DECIMAL(25,6)')`

#### Scenario: Integer division and remainder
- **WHEN** `SELECT 7 // 2 AS a, -7 // 2 AS b, -7 % 2 AS c, 7.5 % 2 AS d` is executed
- **THEN** the row is `(3, -3, -1, 1.5)`

#### Scenario: Integer arithmetic is 64-bit
- **WHEN** `SELECT CAST(2147483647 AS INTEGER) + CAST(1 AS INTEGER) AS a, typeof(CAST(1 AS INTEGER) * 2) AS t` is executed
- **THEN** the row is `(2147483648, 'BIGINT')`

#### Scenario: Decimal result types
- **WHEN** `SELECT 1.5 * 2.25 AS a, typeof(1.5 * 2.25) AS t, 1.50 + 1 AS b, typeof(0.1 + 0.2) AS u` is executed
- **THEN** the row is `(3.375, 'DECIMAL(5,3)', 2.50, 'DECIMAL(3,1)')`

#### Scenario: DOUBLE operands give DOUBLE
- **WHEN** `SELECT CAST(1 AS DOUBLE) / 4 AS a, typeof(1.5 + CAST(1 AS DOUBLE)) AS t` is executed
- **THEN** the row is `(0.25, 'DOUBLE')`

#### Scenario: Integer overflow
- **WHEN** `SELECT 9223372036854775807 + 1` is executed
- **THEN** an error with category `execution` is returned and its message contains `overflow` and `CAST`

#### Scenario: Division by zero
- **WHEN** `SELECT x / 0 FROM (VALUES (1)) AS t(x)` is executed, and then `SELECT 1.5 // 0`, `SELECT 5 % 0` and `SELECT CAST(1 AS DOUBLE) / 0`
- **THEN** the first fails with category `execution` and a message containing `division by zero` (case-insensitive) and `NULLIF`; `1.5 // 0` fails with category `type` (`//` needs integers); `5 % 0` and the `DOUBLE` division fail like the first

#### Scenario: NULLIF avoids the error
- **WHEN** `SELECT x / NULLIF(y, 0) AS q FROM (VALUES (1, 0), (4, 2)) AS t(x, y)` is executed
- **THEN** the rows are `NULL` and `2.000000`

#### Scenario: Arithmetic on text
- **WHEN** `SELECT x + 1 FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** an error with category `type` is returned and its message contains `+`, `VARCHAR` and `BIGINT`

### Requirement: Comparison, boolean logic and NULL semantics
The comparison operators `=`, `<>`, `!=`, `<`, `<=`, `>`, `>=` SHALL compare
numeric values numerically across `INTEGER`, `BIGINT`, `DECIMAL` and
`DOUBLE` (where NaN, which a Parquet file can hold, SHALL equal NaN and
compare greater than every other `DOUBLE` value, and -0.0 SHALL equal 0.0),
`VARCHAR` values by byte order of their UTF-8 encoding (Unicode
code point order), and `BOOLEAN` values with `false < true`. The system SHALL
apply SQL three-valued logic: comparisons and arithmetic with NULL yield
NULL; `IS NULL` and `IS NOT NULL` yield `true` or `false`; `AND`, `OR` and
`NOT` follow the SQL truth tables; `WHERE` keeps only rows whose condition is
`true`. Operator precedence SHALL be, from tightest: `::`, unary `-`/`+`,
`* / // %`, `+ -`, `||`, comparisons, `IS [NOT] NULL`, `NOT`, `AND`, `OR`.
A `WHERE` condition that is not `BOOLEAN` SHALL fail with category `type`.

#### Scenario: Comparison with NULL
- **WHEN** the query `SELECT NULL = NULL AS eq, NULL IS NULL AS isnull, 1 + NULL AS sum` is executed
- **THEN** the result is one row with `eq = NULL`, `isnull = true`, `sum = NULL`

#### Scenario: Three-valued logic
- **WHEN** `SELECT NULL AND false AS a, NULL AND true AS b, NULL OR true AS c, NULL OR false AS d, NOT CAST(NULL AS BOOLEAN) AS e` is executed
- **THEN** the row is `(false, NULL, true, NULL, NULL)`

#### Scenario: WHERE drops NULL conditions
- **WHEN** `SELECT x FROM (VALUES (1), (NULL), (3)) AS t(x) WHERE x <> 3` is executed
- **THEN** the only row is `1`

#### Scenario: Numbers compare numerically across types
- **WHEN** `SELECT 1.50 = 1.5 AS a, 2 < 2.5 AS b, CAST(0.5 AS DOUBLE) = 0.5 AS c` is executed
- **THEN** the row is `(true, true, true)`

#### Scenario: Strings compare by code point
- **WHEN** `SELECT 'B' < 'a' AS a, 'abc' < 'abd' AS b, 'ab' < 'abc' AS c` is executed
- **THEN** the row is `(true, true, true)`

#### Scenario: Precedence
- **WHEN** `SELECT 1 + 2 * 3 AS a, -2 * 3 AS b, 'x' || 1 + 2 AS c, NOT 1 = 2 AND 2 = 2 AS d` is executed
- **THEN** the row is `(7, -6, 'x3', true)`

#### Scenario: Non-boolean WHERE
- **WHEN** `SELECT 1 WHERE 1` is executed
- **THEN** an error with category `type` is returned

#### Scenario: NaN equals itself and sorts above every number
- **WHEN** `SELECT id, d = d AS self, d > 100 AS big, d <> 1.5 AS ne FROM 'testdata/nan.parquet'` is executed, where `d` holds 1.5, NaN and NULL and the file's statistics for `d` say min = max = 1.5 (writers leave NaN out)
- **THEN** the rows are `(1, true, false, false)`, `(2, true, true, true)`, `(3, NULL, NULL, NULL)`

### Requirement: Literals adapt to their context
A quoted string literal SHALL take the type its context needs, in
comparisons, arithmetic, `CASE` branches and function arguments alike: next
to an operand of type T it is read as a T literal, and if its text is not a
valid T value the statement fails with category `type` and a message
containing the text. `NULL` likewise takes the type its context needs. The
values of one `VALUES` column are each other's context: their common type
decides, and a column of only quoted literals is `VARCHAR`. A literal whose
context gives no type (`SELECT '5'`) is `VARCHAR`. Typed
values SHALL never convert implicitly between type families (numbers,
`VARCHAR`, `BOOLEAN`): such a mix fails with category `type`, with a message
containing both type names and the hint `CAST`. Within the numbers, `INTEGER`
widens to `BIGINT`, `BIGINT` to `DECIMAL`, and `DECIMAL` to `DOUBLE` as
needed. `||` SHALL accept one non-`VARCHAR` operand and use its value text;
`||` with no `VARCHAR` operand fails with category `type`.

#### Scenario: Literal adapts in comparison and arithmetic
- **WHEN** `SELECT 1 = '1' AS a, 1 + '5' AS b, 1.5 + '2.25' AS c, true = 'yes' AS d` is executed
- **THEN** the row is `(true, 6, 3.75, true)`

#### Scenario: Literals in a VALUES column
- **WHEN** `SELECT x + 1 AS y, typeof(x) AS t FROM (VALUES (1), ('2')) AS t(x)` is executed
- **THEN** the rows are `(2, 'BIGINT')` and `(3, 'BIGINT')`

#### Scenario: Invalid literal for its context
- **WHEN** `SELECT 1 = 'abc'` is executed
- **THEN** an error with category `type` is returned and its message contains `abc`

#### Scenario: Typed values do not convert
- **WHEN** `SELECT x = s FROM (VALUES (1, '1')) AS t(x, s)` is executed
- **THEN** an error with category `type` is returned and its message contains `BIGINT`, `VARCHAR` and `CAST`

#### Scenario: Concatenation with a number
- **WHEN** `SELECT 'a' || 1 AS a, 'v' || 1.50 AS b, NULL || 'x' AS c` is executed
- **THEN** the row is `('a1', 'v1.50', NULL)`

### Requirement: CASE and conditional functions
A `CASE` expression SHALL return, for `CASE WHEN c THEN v ... [ELSE e] END`
and `CASE x WHEN w THEN v ... [ELSE e] END`, the value of the first branch whose condition is `true`
(simple `CASE` compares with `=`), or the `ELSE` value, or NULL without
`ELSE`. Their result type, and the result types of `coalesce` and `nullif`,
SHALL be the common type of the branch values by the rules of "Literals adapt
to their context"; branch values of different type families fail with
category `type`. A searched `CASE` condition that is not `BOOLEAN` SHALL fail
with category `type`. `coalesce(a, b, ...)` (at least one argument) SHALL
return its first non-NULL argument; `nullif(a, b)` SHALL return NULL if
`a = b` is `true`, otherwise `a`.

#### Scenario: Searched and simple CASE
- **WHEN** `SELECT CASE WHEN x > 1 THEN 'big' ELSE 'small' END AS a, CASE x WHEN 1 THEN 'one' END AS b FROM (VALUES (1), (2)) AS t(x)` is executed
- **THEN** the rows are `('small', 'one')` and `('big', NULL)`

#### Scenario: CASE result type is the common type
- **WHEN** `SELECT typeof(CASE WHEN true THEN 1 ELSE 2.5 END) AS t, CASE WHEN true THEN 1 ELSE 2.5 END AS v` is executed
- **THEN** the row is `('DECIMAL(20,1)', 1.0)`

#### Scenario: coalesce and nullif
- **WHEN** `SELECT coalesce(NULL, NULL, 3) AS a, coalesce(NULL, 'x') AS b, nullif(1, 1) AS c, nullif(1, 2) AS d` is executed
- **THEN** the row is `(3, 'x', NULL, 1)`

#### Scenario: Branches of different type families
- **WHEN** `SELECT CASE WHEN true THEN 1 ELSE x END FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** an error with category `type` is returned

### Requirement: Casts
`CAST(x AS t)` and `x::t` SHALL convert between all supported types, with
these type names: `BOOLEAN` (`BOOL`), `INTEGER` (`INT`, `INT4`), `BIGINT`
(`INT8`), `DOUBLE` (`DOUBLE PRECISION`, `FLOAT8`, `FLOAT`), `DECIMAL(p,s)` and
`NUMERIC(p,s)` (`DECIMAL(p)` means scale 0; `DECIMAL` alone means
`DECIMAL(18,3)`), `VARCHAR` (`TEXT`, `STRING`). Conversions:
- from `VARCHAR`: surrounding whitespace is ignored; numbers are read in
  decimal or exponent notation; `BOOLEAN` accepts `true`, `false`, `t`, `f`,
  `yes`, `no`, `on`, `off`, `1`, `0` in any case;
- to `VARCHAR`: the value text (see "Value text");
- `DOUBLE` to an integer type rounds half to even; `DECIMAL` to an integer
  type or to a smaller scale rounds half away from zero; integers to
  `BOOLEAN` give `false` for 0 and `true` otherwise, and back 0 and 1;
- NULL converts to NULL of the target type.
Text that is not a valid value, and values out of the target type's range,
SHALL fail with category `type` and a message containing the value. An
unknown type name SHALL fail with category `binding` and a message containing
the name; `DECIMAL(p,s)` outside 1 ≤ p ≤ 38, 0 ≤ s ≤ p SHALL fail with
category `type`.

#### Scenario: Casts from text
- **WHEN** `SELECT CAST(' 42 ' AS INTEGER) AS a, '2.50'::DECIMAL(4,2) AS b, CAST('1e3' AS DOUBLE) AS c, CAST('Yes' AS BOOLEAN) AS d` is executed
- **THEN** the row is `(42, 2.50, 1000.0, true)`

#### Scenario: Rounding casts
- **WHEN** `SELECT CAST(CAST(2.5 AS DOUBLE) AS INTEGER) AS a, CAST(CAST(3.5 AS DOUBLE) AS INTEGER) AS b, CAST(2.5 AS INTEGER) AS c, CAST(-2.5 AS INTEGER) AS d, CAST(1.25 AS DECIMAL(3,1)) AS e` is executed
- **THEN** the row is `(2, 4, 3, -3, 1.3)`

#### Scenario: Invalid cast
- **WHEN** the query `SELECT CAST('abc' AS INTEGER)` is executed
- **THEN** an error with category `type` is returned and its message contains `abc`

#### Scenario: Out of range
- **WHEN** `SELECT CAST(3000000000 AS INTEGER)` is executed
- **THEN** an error with category `type` is returned and its message contains `3000000000`

#### Scenario: NULL casts and DECIMAL default
- **WHEN** `SELECT CAST(NULL AS INTEGER) AS a, typeof(CAST(NULL AS INTEGER)) AS t, typeof(CAST(1 AS DECIMAL)) AS u` is executed
- **THEN** the row is `(NULL, 'INTEGER', 'DECIMAL(18,3)')`

#### Scenario: Unknown type
- **WHEN** `SELECT CAST(1 AS WHATEVER)` is executed
- **THEN** an error with category `binding` is returned and its message contains `WHATEVER`

### Requirement: String functions
`upper(s)` and `lower(s)` SHALL change the case of ASCII letters and leave all
other characters unchanged; `length(s)` SHALL return the number of Unicode
code points as `BIGINT`. All three SHALL return NULL for NULL and accept a
`VARCHAR` argument or a literal; another typed argument fails with category
`type`. Function names SHALL match case-insensitively. An unknown function
SHALL fail with category `binding` and a message containing its name; a wrong
number of arguments SHALL fail with category `binding` and a message
containing the function name.

#### Scenario: Case and length
- **WHEN** `SELECT upper('aBc') AS u, LOWER('aBc') AS l, length('héllo') AS n, upper(NULL) AS z` is executed
- **THEN** the row is `('ABC', 'abc', 5, NULL)`

#### Scenario: Only ASCII letters change case
- **WHEN** `SELECT upper('é') AS u` is executed
- **THEN** the row is `('é')`

#### Scenario: Unknown function and wrong arguments
- **WHEN** `SELECT nosuchfn(1)`, then `SELECT upper('a', 'b')`, then `SELECT upper(1)` is executed
- **THEN** the first fails with category `binding` containing `nosuchfn`, the second with category `binding` containing `upper`, the third with category `type`

### Requirement: Value text
A value shown as text SHALL be written as follows, wherever it is shown
(`CAST(... AS VARCHAR)`, `||`, and every interface's output):
- integers: decimal digits with a leading `-` when negative;
- `DECIMAL(p,s)`: exactly s digits after the point, at least one digit
  before it (`0.50`, `-1.50`, `3.500000`); s = 0 has no point;
- `DOUBLE`: the shortest digits that read back to the same value; plain
  notation with at least one digit after the point (`3.0`, `0.25`) when
  1e-4 ≤ |x| < 1e16, otherwise exponent notation with a sign and at least two
  exponent digits (`1e+16`, `1e-05`, `1.2345678901234568e+17`); zero is `0.0`;
- `BOOLEAN`: `true` or `false`;
- `VARCHAR`: the text itself.
NULL has no text: `CAST(NULL AS VARCHAR)` is NULL, and each interface shows
NULL in its own way.

#### Scenario: Numbers as text
- **WHEN** `SELECT CAST(1.50 AS VARCHAR) AS a, CAST(-0.5 AS VARCHAR) AS b, CAST(CAST(3 AS DOUBLE) AS VARCHAR) AS c, CAST(CAST(0.1 AS DOUBLE) + CAST(0.2 AS DOUBLE) AS VARCHAR) AS d` is executed
- **THEN** the row is `('1.50', '-0.5', '3.0', '0.30000000000000004')`

#### Scenario: Exponent notation
- **WHEN** `SELECT CAST(1e15 AS VARCHAR) AS a, CAST(1e16 AS VARCHAR) AS b, CAST(0.0001e0 AS VARCHAR) AS c, CAST(1e-5 AS VARCHAR) AS d` is executed
- **THEN** the row is `('1000000000000000.0', '1e+16', '0.0001', '1e-05')`

#### Scenario: Booleans as text
- **WHEN** `SELECT CAST(true AS VARCHAR) AS a, 'is ' || false AS b` is executed
- **THEN** the row is `('true', 'is false')`

### Requirement: Categorized errors
Every failed statement SHALL produce an error with exactly one category from
`syntax`, `binding`, `type`, `execution`, `io`, `constraint`, `resources`,
`internal`, and a message, and MAY carry a hint that says how to avoid the
error. Messages that concern a named object (table, column, function, type)
SHALL contain that name. A failed statement SHALL NOT
return a partial result. Running out of memory SHALL fail with category
`resources`; a defect in scratchdb itself SHALL be reported with category
`internal` rather than ending the process where it can be caught.

#### Scenario: Syntax error
- **WHEN** the statement `SELEC 1` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unterminated string
- **WHEN** the statement `SELECT 'abc` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unknown column
- **WHEN** the query `SELECT foo` is executed
- **THEN** an error with category `binding` is returned and its message contains `foo`

#### Scenario: Unknown table
- **WHEN** the query `SELECT * FROM missing_table` is executed
- **THEN** an error with category `binding` is returned and its message contains `missing_table`

#### Scenario: No partial result
- **WHEN** `SELECT 10 / x AS q FROM (VALUES (5), (0), (2)) AS t(x)` is executed
- **THEN** an error with category `execution` is returned and no rows are returned

### Requirement: Shared session layer
All interfaces SHALL execute SQL through one session layer, so that the same
SQL text produces the same result, column names, types and error categories
on every interface.

#### Scenario: Same result through library and CLI
- **WHEN** `SELECT 1 + 2 AS three` is executed through the session layer API and through `scratchdb -c` with `--format csv`
- **THEN** both return a single column `three` with the single value `3`

### Requirement: Result column names
Every result column SHALL have a name. A column produced by an alias takes the
alias as written; a plain column reference takes the column's name as it was
defined. Any other select-list expression SHALL be named after its SQL text
exactly as written, with each run of whitespace collapsed to one space. If a
name produced this way repeats an earlier output name in the same select list,
it SHALL get the suffix `_1`, the next repeat `_2`, and so on. These rules
apply to every `SELECT`, including subqueries.

#### Scenario: Expressions are named after their text
- **WHEN** `SELECT 1 + 2, upper('a'), x * 2 FROM (VALUES (1)) AS t(x)` is executed
- **THEN** the result columns are named `1 + 2`, `upper('a')`, `x * 2` and the row is `(3, 'A', 2)`

#### Scenario: Text is kept as written, whitespace collapsed
- **WHEN** the text `SELECT UPPER(  'a'  ),  1`, a line break, and `+   2` is executed as one statement
- **THEN** the result columns are named `UPPER( 'a' )` and `1 + 2`

#### Scenario: Aliases and column references keep their names
- **WHEN** `SELECT x, t.y, x + 1 AS z FROM (VALUES (1, 2)) AS t(x, y)` is executed
- **THEN** the result columns are named `x`, `y`, `z`

#### Scenario: Repeated expression names get suffixes
- **WHEN** `SELECT 1 + 1, 1 + 1, 1 + 1` is executed
- **THEN** the result columns are named `1 + 1`, `1 + 1_1`, `1 + 1_2`

#### Scenario: Inner names can be referenced
- **WHEN** `SELECT "x + 1" FROM (SELECT x + 1 FROM (VALUES (1)) AS t(x)) AS s` is executed
- **THEN** the result is one column named `x + 1` with the single value `2`

### Requirement: Name matching
Names (columns, derived-table aliases, functions) SHALL match
case-insensitively, quoted (`"Name"`) or not, and SHALL keep their spelling as
written in results. If a reference matches several names that differ only in
case, the name with exactly the same spelling SHALL win; if none has exactly
the same spelling, the statement SHALL fail with category `binding` and a
message containing the candidates. A name that matches columns of the same
spelling more than once SHALL fail with category `binding` and a message
containing `ambiguous`.

#### Scenario: Case-insensitive match keeps the spelling
- **WHEN** `SELECT customerid, CUSTOMERID AS c FROM (SELECT 1 AS CustomerID) AS t` is executed
- **THEN** the result columns are named `CustomerID` and `c`, and the row is `(1, 1)`

#### Scenario: Exact spelling wins
- **WHEN** `SELECT a, "A" FROM (SELECT 1 AS a, 2 AS "A") AS t` is executed
- **THEN** the row is `(1, 2)`

#### Scenario: No exact match among case variants
- **WHEN** `SELECT aA FROM (SELECT 1 AS "Aa", 2 AS "AA") AS t` is executed
- **THEN** an error with category `binding` is returned and its message contains `Aa` and `AA`

#### Scenario: Ambiguous name
- **WHEN** `SELECT x FROM (SELECT 1 AS x, 2 AS x) AS t` is executed
- **THEN** an error with category `binding` is returned and its message contains `ambiguous`

