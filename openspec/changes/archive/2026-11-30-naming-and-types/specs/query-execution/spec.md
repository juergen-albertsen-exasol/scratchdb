## ADDED Requirements

### Requirement: Result column names
Every result column SHALL have a name. A column produced by an alias takes the
alias; a plain column reference takes the column's name. Any other select-list
expression SHALL be named after its SQL text exactly as written, with each run
of whitespace collapsed to one space. If a name produced this way repeats an
earlier output name in the same select list, it SHALL get the suffix `_1`, the
next repeat `_2`, and so on. These rules apply to every `SELECT`, including
subqueries and common table expressions.

#### Scenario: Expressions are named after their text
- **WHEN** `SELECT 1 + 2, upper('a'), count(*) FROM (VALUES (1)) AS t(x)` is executed
- **THEN** the result columns are named `1 + 2`, `upper('a')`, `count(*)` and the row is `(3, 'A', 1)`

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

#### Scenario: Grouping and ordering by expressions still work
- **WHEN** `SELECT x % 2, count(*) FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY x % 2 ORDER BY x % 2` is executed
- **THEN** the result columns are named `x % 2`, `count(*)` and the rows are `(0, 1)`, `(1, 2)`
