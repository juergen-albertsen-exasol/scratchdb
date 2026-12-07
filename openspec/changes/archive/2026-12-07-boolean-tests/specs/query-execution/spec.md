## ADDED Requirements

### Requirement: Boolean tests

The engine SHALL support the boolean tests `x IS TRUE`, `x IS NOT TRUE`,
`x IS FALSE`, `x IS NOT FALSE`, `x IS UNKNOWN` and `x IS NOT UNKNOWN`
(SQL feature F571), with the precedence of `IS [NOT] NULL`. Each SHALL have
type `BOOLEAN` and SHALL never be NULL: for `x` true, false and NULL the
results are

| test | true | false | NULL |
|---|---|---|---|
| `IS TRUE` | true | false | false |
| `IS NOT TRUE` | false | true | true |
| `IS FALSE` | false | true | false |
| `IS NOT FALSE` | true | false | true |
| `IS UNKNOWN` | false | false | true |
| `IS NOT UNKNOWN` | true | true | false |

The operand SHALL be `BOOLEAN`. A quoted literal or `NULL` SHALL take the
type `BOOLEAN`, as an operand of `AND` does (a quoted literal that is no
valid `BOOLEAN` fails with category `type`). An operand of any other type
SHALL fail with category `type` and a message naming the test and the
operand's type. `TRUE`, `FALSE` and `UNKNOWN` after `IS [NOT]` are no
expressions: `x IS (TRUE)` and `x IS 1` are syntax errors, as in
PostgreSQL.

#### Scenario: Truth table over true, false and NULL
- **WHEN** the query is `SELECT b IS TRUE, b IS NOT TRUE, b IS FALSE, b IS NOT FALSE, b IS UNKNOWN, b IS NOT UNKNOWN FROM (VALUES (true), (false), (NULL)) AS t(b)`
- **THEN** the rows are `true false false true false true`, `false true true false false true` and `false true false true true false`, in that order

#### Scenario: IS NOT TRUE keeps the rows a condition does not keep
- **WHEN** the query is `SELECT x FROM (VALUES (1), (2), (NULL)) AS t(x) WHERE x > 1 IS NOT TRUE ORDER BY x`
- **THEN** the rows are `1` and `NULL`

#### Scenario: Boolean tests bind tighter than NOT and looser than comparisons
- **WHEN** the query is `SELECT 1 = 1 IS TRUE, NOT false IS TRUE, 2 > NULL IS UNKNOWN`
- **THEN** the row is `true true true` (`(1 = 1) IS TRUE`, `NOT (false IS TRUE)`, `(2 > NULL) IS UNKNOWN`)

#### Scenario: NULL and quoted literals as operands
- **WHEN** the query is `SELECT NULL IS UNKNOWN, NULL IS NOT FALSE, 'true' IS TRUE, 'f' IS NOT FALSE`
- **THEN** the row is `true true true false`

#### Scenario: A quoted literal that is no BOOLEAN
- **WHEN** the query is `SELECT 'x' IS TRUE`
- **THEN** it fails with category `type` and a message containing `'x' is not a valid BOOLEAN`

#### Scenario: An operand of another type
- **WHEN** the query is `SELECT 1 IS TRUE`
- **THEN** it fails with category `type` and a message containing `IS TRUE needs a BOOLEAN operand, not BIGINT`
- **WHEN** the query is `SELECT 'x'::VARCHAR IS NOT UNKNOWN`
- **THEN** it fails with category `type` and a message containing `IS NOT UNKNOWN needs a BOOLEAN operand, not VARCHAR`

#### Scenario: The word after IS is no expression
- **WHEN** the query is `SELECT true IS (TRUE)`
- **THEN** it fails with category `syntax`

#### Scenario: Column names of boolean tests
- **WHEN** the query is `SELECT b IS NOT TRUE FROM (VALUES (true)) AS t(b)`
- **THEN** the result has one column named `b IS NOT TRUE` and the row `false`
