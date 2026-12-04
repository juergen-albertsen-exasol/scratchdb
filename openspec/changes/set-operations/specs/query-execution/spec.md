## ADDED Requirements

### Requirement: Set operations
The system SHALL combine the rows of two queries with `left UNION [ALL |
DISTINCT] right`, `left INTERSECT [ALL | DISTINCT] right` and `left EXCEPT
[ALL | DISTINCT] right`. Without `ALL` (or with `DISTINCT`), the result SHALL
contain each distinct row once:

- `UNION`: every row that is in the left or the right input;
- `INTERSECT`: every row that is in both inputs;
- `EXCEPT`: every row of the left input that is not in the right input.

With `ALL`, duplicates SHALL be kept as multisets: a row that occurs `m`
times in the left input and `n` times in the right input SHALL occur `m +
n` times in `UNION ALL`, `min(m, n)` times in `INTERSECT ALL` and `max(m -
n, 0)` times in `EXCEPT ALL`.

Two rows SHALL be the same row when every column is not distinct, as for
`SELECT DISTINCT`: NULL equals NULL, NaN equals NaN, -0.0 equals 0.0.
Without `ORDER BY` the rows come in an unspecified order. `MINUS` SHALL NOT
be accepted as a spelling of `EXCEPT` (Oracle, Snowflake and Exasol accept it,
from documentation; PostgreSQL 18, DuckDB 2.0.1, SQLite and ClickHouse do not,
tested): `SELECT 1 MINUS SELECT 2` reads `minus` as a column alias and SHALL
fail with category `syntax`.

#### Scenario: UNION removes duplicates and keeps one NULL
- **WHEN** `SELECT x FROM (VALUES (1), (2), (NULL), (2)) AS t(x) UNION SELECT y FROM (VALUES (2), (3), (NULL)) AS u(y) ORDER BY 1` is executed
- **THEN** the rows are `(1)`, `(2)`, `(3)`, `(NULL)` in that order

#### Scenario: UNION ALL keeps every row
- **WHEN** `SELECT x FROM (VALUES (1), (2), (NULL), (2)) AS t(x) UNION ALL SELECT y FROM (VALUES (2), (3), (NULL)) AS u(y) ORDER BY 1` is executed
- **THEN** the rows are `(1)`, `(2)`, `(2)`, `(2)`, `(3)`, `(NULL)`, `(NULL)` in that order

#### Scenario: UNION DISTINCT is UNION
- **WHEN** `SELECT 1 AS a UNION DISTINCT SELECT 1 UNION DISTINCT SELECT 2 ORDER BY a` is executed
- **THEN** the rows are `(1)`, `(2)` in that order

#### Scenario: INTERSECT and INTERSECT ALL
- **WHEN** `SELECT x FROM (VALUES (1), (1), (1), (2), (NULL), (NULL)) AS t(x) INTERSECT SELECT y FROM (VALUES (1), (1), (NULL), (3)) AS u(y) ORDER BY 1` and the same query with `INTERSECT ALL` are executed
- **THEN** the first returns `(1)`, `(NULL)` in that order, and the second `(1)`, `(1)`, `(NULL)` in that order

#### Scenario: EXCEPT and EXCEPT ALL
- **WHEN** `SELECT x FROM (VALUES (1), (1), (1), (2), (NULL), (NULL)) AS t(x) EXCEPT SELECT y FROM (VALUES (1), (NULL)) AS u(y) ORDER BY 1` and the same query with `EXCEPT ALL` are executed
- **THEN** the first returns the single row `(2)`, and the second `(1)`, `(1)`, `(2)`, `(NULL)` in that order

#### Scenario: Rows of several columns
- **WHEN** `SELECT 1 AS a, 'x' AS b UNION SELECT 1, 'x' UNION SELECT 1, 'y' UNION SELECT NULL, 'x' ORDER BY b, a` is executed
- **THEN** the rows are `(1, 'x')`, `(NULL, 'x')`, `(1, 'y')` in that order

#### Scenario: Empty inputs
- **WHEN** `SELECT 1 AS a WHERE false UNION ALL SELECT 2`, `SELECT 1 AS a INTERSECT SELECT 1 WHERE false` and `SELECT 1 AS a EXCEPT SELECT 1 WHERE false` are executed
- **THEN** the first returns the single row `(2)`, the second no rows, and the third the single row `(1)`

#### Scenario: Parquet inputs
- **WHEN** `SELECT count(*) FROM (SELECT id FROM 'testdata/people.parquet' UNION ALL SELECT id FROM 'testdata/people.parquet') AS t` and the same query with `UNION` are executed
- **THEN** the first returns `(6)` and the second `(3)`

#### Scenario: MINUS is not EXCEPT
- **WHEN** `SELECT 1 MINUS SELECT 2` is executed
- **THEN** it fails with category `syntax`

### Requirement: Set operation precedence and parentheses
`INTERSECT` SHALL bind more tightly than `UNION` and `EXCEPT`; `UNION` and
`EXCEPT` SHALL bind equally and associate from left to right (SQL standard,
PostgreSQL 18, DuckDB 2.0.1 and ClickHouse, tested; SQLite evaluates strictly
from left to right). A query in parentheses SHALL be an operand of a set
operation and SHALL also be a statement on its own; parentheses may nest.

`WITH` before the first operand SHALL apply to the whole set operation, and
its CTEs SHALL be visible in every operand. `ORDER BY`, `LIMIT`, `OFFSET` and
`FETCH` after the last operand SHALL apply to the result of the whole set
operation. An operand with its own `WITH`, `ORDER BY`, `LIMIT`, `OFFSET` or
`FETCH` SHALL be written in parentheses; written without them, an operand
followed by `UNION`, `INTERSECT` or `EXCEPT` after such a clause SHALL fail
with category `syntax` and a message containing `parentheses`.

Limitation: where an expression or a `FROM` item may start, `((` is read as
a parenthesized expression or join, so a query whose first operand is
parenthesized SHALL NOT be recognized there: `FROM ((SELECT 1) UNION SELECT
2) AS t` fails with category `syntax`, while `FROM (SELECT 1 UNION (SELECT 2))
AS t` works. PostgreSQL 18 and DuckDB 2.0.1 accept both (tested).

#### Scenario: INTERSECT before UNION
- **WHEN** `SELECT 1 AS x UNION SELECT 2 INTERSECT SELECT 2 ORDER BY 1` and `(SELECT 1 AS x UNION SELECT 2) INTERSECT SELECT 2` are executed
- **THEN** the first returns `(1)`, `(2)` in that order, and the second the single row `(2)`

#### Scenario: UNION and EXCEPT from left to right
- **WHEN** `SELECT 1 AS x UNION ALL SELECT 1 EXCEPT SELECT 1` and `SELECT 1 AS x EXCEPT SELECT 1 UNION ALL SELECT 1` are executed
- **THEN** the first returns no rows, and the second the single row `(1)`

#### Scenario: Parenthesized operands with their own ORDER BY and LIMIT
- **WHEN** `(SELECT x FROM (VALUES (3), (1), (2)) AS t(x) ORDER BY x LIMIT 2) UNION ALL (SELECT 9) ORDER BY 1 DESC` is executed
- **THEN** the rows are `(9)`, `(2)`, `(1)` in that order

#### Scenario: A parenthesized query as a statement
- **WHEN** `(SELECT 1 AS a)` and `((SELECT 2 AS b ORDER BY 1))` are executed
- **THEN** the first returns the single row `(1)` with column `a`, and the second the single row `(2)` with column `b`

#### Scenario: WITH applies to every operand
- **WHEN** `WITH t(x) AS (VALUES (1), (2)) SELECT x FROM t UNION ALL SELECT x + 10 FROM t ORDER BY x` is executed
- **THEN** the rows are `(1)`, `(2)`, `(11)`, `(12)` in that order

#### Scenario: An operand with ORDER BY needs parentheses
- **WHEN** `SELECT 1 AS a ORDER BY 1 UNION SELECT 2` and `SELECT 1 AS a LIMIT 1 UNION ALL SELECT 2` are executed
- **THEN** both fail with category `syntax` and a message containing `parentheses`

#### Scenario: A first operand in parentheses inside FROM
- **WHEN** `SELECT count(*) FROM (SELECT 1 UNION ALL (SELECT 2)) AS t` and `SELECT count(*) FROM ((SELECT 1) UNION ALL SELECT 2) AS t` are executed
- **THEN** the first returns `(2)`, and the second fails with category `syntax`

### Requirement: Set operation columns and types
Both inputs of a set operation SHALL have the same number of columns;
otherwise the statement SHALL fail with category `binding` and a message
containing the operator (`UNION`, `INTERSECT` or `EXCEPT`) and `same number
of columns`. The result's column names SHALL be those of the first operand
(of the leftmost one in a chain).

Each result column's type SHALL be the common type of the two inputs'
columns by the rule of `VALUES` columns ("Literals adapt to their context"):
types that widen losslessly combine (`BIGINT` and `DECIMAL(2,1)` to
`DECIMAL(20,1)`, `DATE` and `TIMESTAMP` to `TIMESTAMP`), a NULL literal takes
the other side's type, a quoted literal adapts to the other side's type
(failing as its cast would), and two quoted literals are `VARCHAR`. Any other
pair of types SHALL fail with category `type` and a message containing the
operator and both type names, with a hint to use `CAST`. A chain of set
operations SHALL combine types operation by operation, in the order of
evaluation. This is PostgreSQL 18's behavior (tested); DuckDB 2.0.1 combines
more loosely (`INTEGER` with `VARCHAR` to `VARCHAR`, with `BOOLEAN` to
`INTEGER`, tested).

`UNION ALL` SHALL accept list columns (of the same list type); `UNION`,
`INTERSECT` and `EXCEPT` with or without `ALL` compare rows, so a list column
in one of them SHALL fail with category `type`, as for `SELECT DISTINCT`.

#### Scenario: Different numbers of columns
- **WHEN** `SELECT 1, 2 UNION SELECT 1` and `SELECT 1 EXCEPT SELECT 1, 2` are executed
- **THEN** both fail with category `binding`, the first with a message containing `UNION` and `same number of columns`, the second with one containing `EXCEPT` and `same number of columns`

#### Scenario: Names come from the first operand
- **WHEN** `SELECT 1 AS a, 2 AS b UNION ALL SELECT 3 AS c, 4 AS d ORDER BY a` is executed
- **THEN** the columns are named `a` and `b`, and the rows are `(1, 2)`, `(3, 4)` in that order

#### Scenario: Types widen to a common type
- **WHEN** `SELECT a, typeof(a) FROM (SELECT 1 AS a UNION ALL SELECT 2.5) AS t ORDER BY a` and `SELECT typeof(a) FROM (SELECT DATE '2024-01-01' AS a UNION SELECT TIMESTAMP '2024-01-02 03:00') AS t LIMIT 1` are executed
- **THEN** the first returns `(1.0, 'DECIMAL(20,1)')`, `(2.5, 'DECIMAL(20,1)')` in that order, and the second `('TIMESTAMP')`

#### Scenario: Literals adapt to the other side
- **WHEN** `SELECT a, typeof(a) FROM (SELECT 1 AS a UNION ALL SELECT '2' UNION ALL SELECT NULL) AS t ORDER BY a` and `SELECT typeof(a) FROM (SELECT 'x' AS a UNION SELECT 'y') AS t LIMIT 1` are executed
- **THEN** the first returns `(1, 'BIGINT')`, `(2, 'BIGINT')`, `(NULL, 'BIGINT')` in that order, and the second `('VARCHAR')`

#### Scenario: Types without a common type
- **WHEN** `SELECT 1 AS a UNION SELECT CAST('x' AS VARCHAR)`, `SELECT 1 AS a INTERSECT SELECT true` and `SELECT 1 AS a UNION ALL SELECT 'x'` are executed
- **THEN** the first fails with category `type` and a message containing `UNION`, `BIGINT` and `VARCHAR`, the second with category `type` and a message containing `INTERSECT`, `BIGINT` and `BOOLEAN`, and the third with category `type` (`'x'` is no `BIGINT`)

#### Scenario: List columns
- **WHEN** `SELECT count(*) FROM (SELECT i FROM 'testdata/lists.parquet' UNION ALL SELECT i FROM 'testdata/lists.parquet') AS t` and `SELECT i FROM 'testdata/lists.parquet' UNION SELECT i FROM 'testdata/lists.parquet'` are executed
- **THEN** the first returns `(8)`, and the second fails with category `type`

### Requirement: ORDER BY and LIMIT on set operations
`ORDER BY` after a set operation SHALL accept, per key, a column position,
a name of a result column (matched as in "Name matching"), or an expression
over result columns only (`ORDER BY -a`, `ORDER BY lower(name)`). This
follows DuckDB 2.0.1 (tested) and deviates from PostgreSQL 18 and SQLite,
which accept only names and positions (tested), for ease of use. Any other
column reference (a column of an operand's `FROM`, an alias that only a later
operand uses, a qualified name) SHALL fail with category `binding` and a
message containing `output column` and the names of the result columns.
Aggregate and window functions in such a key SHALL fail with category
`binding`. `LIMIT`, `OFFSET` and `FETCH` SHALL apply to the sorted result of
the whole set operation.

#### Scenario: Names, positions and expressions
- **WHEN** `SELECT 2 AS a UNION SELECT 1 UNION SELECT 3 ORDER BY a`, `SELECT 2 AS a UNION SELECT 1 UNION SELECT 3 ORDER BY 1 DESC` and `SELECT 2 AS a UNION SELECT 1 UNION SELECT 3 ORDER BY -a` are executed
- **THEN** the first returns `(1)`, `(2)`, `(3)` in that order, and the second and third `(3)`, `(2)`, `(1)` in that order

#### Scenario: Names match case-insensitively
- **WHEN** `SELECT 'b' AS Name UNION ALL SELECT 'A' ORDER BY lower(name)` is executed
- **THEN** the rows are `('A')`, `('b')` in that order

#### Scenario: Names that are no result column
- **WHEN** `SELECT x AS a FROM (VALUES (2)) AS t(x) UNION SELECT 1 ORDER BY x`, `SELECT 2 AS a UNION SELECT 1 AS b ORDER BY b` and `SELECT 2 AS a UNION SELECT 1 ORDER BY t.a` are executed
- **THEN** each fails with category `binding` and a message containing `output column` and `a`

#### Scenario: Aggregates in ORDER BY of a set operation
- **WHEN** `SELECT 2 AS a UNION SELECT 1 ORDER BY sum(a)` is executed
- **THEN** it fails with category `binding`

#### Scenario: LIMIT and OFFSET apply to the whole result
- **WHEN** `SELECT 3 AS a UNION SELECT 1 UNION SELECT 2 ORDER BY a LIMIT 2 OFFSET 1` and `SELECT 1 AS a UNION ALL SELECT 2 ORDER BY a DESC FETCH FIRST 1 ROW ONLY` are executed
- **THEN** the first returns `(2)`, `(3)` in that order, and the second the single row `(2)`

### Requirement: UNION BY NAME
`left UNION [ALL | DISTINCT] BY NAME right` SHALL match columns by name
instead of by position (DuckDB 2.0.1's spelling, tested). Names SHALL match
case-insensitively. The result SHALL have the left input's columns in their
order, with their names as the left input spells them, followed by the right
input's columns whose names the left input lacks, in their order. A column
that one input lacks SHALL be NULL in that input's rows. The type of a column
both inputs have SHALL be their common type as in "Set operation columns and
types"; a column only one input has SHALL keep its type. The inputs need not
have the same number of columns. Two columns of one input whose names match
SHALL fail with category `binding` and a message containing the name and
`more than once`. `BY NAME` after `INTERSECT` or `EXCEPT` SHALL fail with
category `syntax` and a message containing `BY NAME` (DuckDB has neither,
tested). PostgreSQL 18, SQLite and ClickHouse have no `BY NAME` (tested).

#### Scenario: Columns matched by name
- **WHEN** `SELECT 1 AS a, 2 AS b UNION ALL BY NAME SELECT 3 AS b, 4 AS c ORDER BY b` is executed
- **THEN** the columns are `a`, `b`, `c`, and the rows are `(1, 2, NULL)`, `(NULL, 3, 4)` in that order

#### Scenario: Names match case-insensitively and keep the left spelling
- **WHEN** `SELECT 1 AS A UNION ALL BY NAME SELECT 2 AS a ORDER BY 1` is executed
- **THEN** the only column is named `A`, and the rows are `(1)`, `(2)` in that order

#### Scenario: Without ALL duplicates are removed
- **WHEN** `SELECT 1 AS a, 'x' AS b UNION BY NAME SELECT 'x' AS b, 1 AS a` is executed
- **THEN** the single row is `(1, 'x')`

#### Scenario: Chains and types
- **WHEN** `SELECT a, b, c, typeof(a) FROM (SELECT 1 AS a UNION ALL BY NAME SELECT 2 AS b UNION ALL BY NAME SELECT 2.5 AS a, 3 AS c) AS t ORDER BY a NULLS FIRST` is executed
- **THEN** the rows are `(NULL, 2, NULL, 'DECIMAL(20,1)')`, `(1.0, NULL, NULL, 'DECIMAL(20,1)')`, `(2.5, NULL, 3, 'DECIMAL(20,1)')` in that order

#### Scenario: Duplicate names in one input
- **WHEN** `SELECT 1 AS a, 2 AS A UNION ALL BY NAME SELECT 3 AS a` is executed
- **THEN** it fails with category `binding` and a message containing `more than once`

#### Scenario: BY NAME only after UNION
- **WHEN** `SELECT 1 AS a INTERSECT BY NAME SELECT 1 AS a` and `SELECT 1 AS a EXCEPT ALL BY NAME SELECT 1 AS a` are executed
- **THEN** both fail with category `syntax` and a message containing `BY NAME`

### Requirement: Set operations in subqueries
A set operation SHALL be accepted wherever a query is: as a derived table,
a CTE body, a scalar, `IN`, `EXISTS` or quantified subquery, and as a
`LATERAL` input. Its operands MAY reference outer columns (correlated
subqueries and `LATERAL` inputs); the set operation SHALL then be computed
separately for each row of the outer query, with the semantics of
"Correlated subqueries".

#### Scenario: Derived tables, CTEs and uncorrelated subqueries
- **WHEN** `WITH u AS (SELECT 1 AS a UNION ALL SELECT 2) SELECT sum(a) FROM u`, `SELECT x FROM (VALUES (1), (2), (3)) AS t(x) WHERE x IN (SELECT 1 UNION SELECT 3) ORDER BY x` and `SELECT (SELECT 1 INTERSECT SELECT 1) AS s` are executed
- **THEN** the first returns `(3)`, the second `(1)`, `(3)` in that order, and the third `(1)`

#### Scenario: Correlated operands
- **WHEN** `SELECT x, (SELECT count(*) FROM (SELECT y FROM (VALUES (1), (2), (2)) AS s(y) WHERE y >= t.x UNION SELECT t.x * 10) AS z) AS c FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 3)`, `(2, 2)`, `(3, 1)` in that order

#### Scenario: Correlated INTERSECT ALL and EXCEPT
- **WHEN** `SELECT x, (SELECT count(*) FROM (SELECT y FROM (VALUES (1), (1), (2)) AS s(y) INTERSECT ALL SELECT t.x) AS z) AS c FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` and `SELECT x FROM (VALUES (1), (2), (3)) AS t(x) WHERE EXISTS (SELECT t.x EXCEPT SELECT 2) ORDER BY x` are executed
- **THEN** the first returns `(1, 1)`, `(2, 1)`, `(3, 0)` in that order, and the second `(1)`, `(3)` in that order

#### Scenario: LATERAL input with a set operation
- **WHEN** `SELECT t.x, l.v FROM (VALUES (1), (2)) AS t(x), LATERAL (SELECT t.x AS v UNION ALL SELECT t.x * 100) AS l ORDER BY 1, 2` is executed
- **THEN** the rows are `(1, 1)`, `(1, 100)`, `(2, 2)`, `(2, 200)` in that order
