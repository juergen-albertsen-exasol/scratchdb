## MODIFIED Requirements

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
