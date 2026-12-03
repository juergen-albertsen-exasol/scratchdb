## MODIFIED Requirements

### Requirement: Execute SQL queries without tables
The system SHALL execute `SELECT` and `VALUES` statements that do not
reference a stored table and SHALL return every result as named, typed
columns and rows. A `SELECT` SHALL consist of `SELECT`, optionally `DISTINCT` or `ALL` (see
"SELECT DISTINCT"), a select list (expressions, `*`, `t.*`, each expression
optionally aliased with or without `AS`), an optional `FROM` with one or
more items separated by commas, each a table reference or a join of table
references (see "Joins" and "Comma joins"), an optional `WHERE`, an optional `GROUP BY` (see "GROUP
BY") and an optional `HAVING` (see "HAVING"). A `SELECT` or `VALUES` query,
also as a derived table, MAY be followed by `ORDER BY` (see "ORDER BY") and
then by `LIMIT`/`OFFSET` or `OFFSET`/`FETCH` (see "LIMIT and OFFSET"). A table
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

#### Scenario: All clauses together
- **WHEN** `SELECT x % 2 AS p, count(*) AS n FROM (VALUES (1), (2), (3), (4), (5)) AS t(x) WHERE x > 1 GROUP BY p HAVING count(*) > 1 ORDER BY p DESC LIMIT 1` is executed
- **THEN** the only row is `(1, 2)`

#### Scenario: Several items in FROM
- **WHEN** the query `SELECT a.x, b.y FROM (VALUES (1)) AS a(x) JOIN (VALUES (2)) AS b(y) ON true, (VALUES (3)) AS c(z)` is executed
- **THEN** the result has columns `x`, `y` and the single row `(1, 2)`

## ADDED Requirements

### Requirement: Joins
A join SHALL combine two table references or joins, `left JOIN right`, and
SHALL be written as `[INNER] JOIN ... ON condition`, `LEFT [OUTER] JOIN
... ON condition`, `RIGHT [OUTER] JOIN ... ON condition`, `FULL [OUTER]
JOIN ... ON condition`, any of these with `USING (...)` or `NATURAL`
instead of `ON` (see "USING and NATURAL joins"), or `CROSS JOIN` (no
condition). Joins SHALL associate left to right; a join in parentheses
SHALL be one operand. The condition SHALL be a `BOOLEAN` expression,
otherwise the statement SHALL fail with category `type` and a message
containing `ON`. A pair of a left row and a right row SHALL match when
the condition is true for it; false and NULL SHALL NOT match, so rows
with NULL keys never match an equality. An inner join SHALL return every
matching pair; a left join SHALL also return each left row without a
match, with NULL for every right column; a right join SHALL also return
each right row without a match, with NULL for every left column; a full
join SHALL do both; a cross join SHALL return every pair. A row SHALL
appear once per matching pair, so duplicate keys multiply. Rows of a join
SHALL come in no specified order. The columns of a join SHALL be the left
columns followed by the right columns (except for `USING` and `NATURAL`).
Every join type SHALL accept every condition: equalities between an
expression over the left side and one over the right, any other
comparison, `OR`, constants, and conditions on one side only. A condition
on one side only SHALL decide whether pairs match, and SHALL NOT remove
rows of the preserved side of an outer join. The join's inputs SHALL be any
table reference (derived tables, `VALUES`, Parquet paths and
`read_parquet(...)`), and a query over a join SHALL support every other
clause of a `SELECT` (`WHERE`, `GROUP BY` and aggregates, `HAVING`,
`DISTINCT`, `ORDER BY`, `LIMIT`/`OFFSET`), also inside a derived table. An
aggregate function in a join condition SHALL fail with category `binding`
and a message containing `JOIN`.

In the scenarios of this requirement, `L` stands for `(VALUES (1, 'a'),
(2, 'b'), (NULL, 'n')) AS l(k, x)` and `R` for `(VALUES (2, 'c'), (3,
'd'), (NULL, 'm')) AS r(k, y)`.

#### Scenario: Inner join
- **WHEN** the queries `SELECT * FROM L JOIN R ON l.k = r.k` and `SELECT * FROM L INNER JOIN R ON l.k = r.k` are executed
- **THEN** each returns columns `k`, `x`, `k`, `y` and the single row `(2, 'b', 2, 'c')`

#### Scenario: Left join
- **WHEN** the queries `SELECT * FROM L LEFT JOIN R ON l.k = r.k` and `SELECT * FROM L LEFT OUTER JOIN R ON l.k = r.k` are executed
- **THEN** each returns the rows `(1, 'a', NULL, NULL)`, `(2, 'b', 2, 'c')`, `(NULL, 'n', NULL, NULL)` in any order

#### Scenario: Right join
- **WHEN** the query `SELECT * FROM L RIGHT JOIN R ON l.k = r.k` is executed
- **THEN** the rows are `(2, 'b', 2, 'c')`, `(NULL, NULL, 3, 'd')`, `(NULL, NULL, NULL, 'm')` in any order

#### Scenario: Full join
- **WHEN** the query `SELECT * FROM L FULL OUTER JOIN R ON l.k = r.k` is executed
- **THEN** the rows are `(1, 'a', NULL, NULL)`, `(2, 'b', 2, 'c')`, `(NULL, 'n', NULL, NULL)`, `(NULL, NULL, 3, 'd')`, `(NULL, NULL, NULL, 'm')` in any order

#### Scenario: Cross join
- **WHEN** the queries `SELECT count(*) FROM L CROSS JOIN R` and `SELECT l.x, r.y FROM L CROSS JOIN R WHERE l.k = 1 AND r.k = 3` are executed
- **THEN** the first returns `(9)`, the second `('a', 'd')`

#### Scenario: Duplicate keys multiply
- **WHEN** the query `SELECT count(*) FROM (VALUES (1), (1)) AS a(k) JOIN (VALUES (1), (1), (1), (2)) AS b(k) ON a.k = b.k` is executed
- **THEN** the result is `(6)`

#### Scenario: An empty side
- **WHEN** the queries `SELECT count(*) FROM L JOIN (SELECT 1 AS k WHERE false) AS e ON l.k = e.k` and `SELECT l.x, e.k FROM L LEFT JOIN (SELECT 1 AS k WHERE false) AS e ON l.k = e.k` are executed
- **THEN** the first returns `(0)`; the second returns `('a', NULL)`, `('b', NULL)`, `('n', NULL)` in any order

#### Scenario: Keys of different numeric types
- **WHEN** the query `SELECT a.k, b.k FROM (VALUES (1), (2)) AS a(k) JOIN (VALUES (2.0), (2.5)) AS b(k) ON a.k = b.k` is executed
- **THEN** the single row is `(2, 2.0)`

#### Scenario: Keys that cannot be compared
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS a(k) JOIN (VALUES ('1')) AS b(k) ON a.k = b.k` is executed
- **THEN** an error with category `type` is returned and its message contains `BIGINT` and `VARCHAR`

#### Scenario: Range condition
- **WHEN** the query `SELECT ts, name FROM (VALUES (1), (5), (9)) AS e(ts) LEFT JOIN (VALUES (0, 4, 'p1'), (4, 8, 'p2')) AS p(lo, hi, name) ON ts BETWEEN lo AND hi` is executed
- **THEN** the rows are `(1, 'p1')`, `(5, 'p2')`, `(9, NULL)` in any order

#### Scenario: Equality with a further condition
- **WHEN** the query `SELECT l.k, l.v, r.v FROM (VALUES (1, 10), (2, 20)) AS l(k, v) JOIN (VALUES (1, 5), (1, 15), (2, 25)) AS r(k, v) ON l.k = r.k AND r.v > l.v` is executed
- **THEN** the rows are `(1, 10, 15)`, `(2, 20, 25)` in any order

#### Scenario: OR of equalities
- **WHEN** the query `SELECT a.x, b.y FROM (VALUES (1, 2)) AS a(x, z) JOIN (VALUES (2), (3)) AS b(y) ON a.x = b.y OR a.z = b.y` is executed
- **THEN** the single row is `(1, 2)`

#### Scenario: A left-side condition keeps left rows
- **WHEN** the query `SELECT * FROM L LEFT JOIN R ON l.k = r.k AND l.x = 'a'` is executed
- **THEN** the rows are `(1, 'a', NULL, NULL)`, `(2, 'b', NULL, NULL)`, `(NULL, 'n', NULL, NULL)` in any order

#### Scenario: ON and WHERE differ for outer joins
- **WHEN** the query `SELECT l.k, l.x FROM L LEFT JOIN R ON l.k = r.k WHERE r.k IS NULL` is executed
- **THEN** the rows are `(1, 'a')`, `(NULL, 'n')` in any order

#### Scenario: Constant conditions
- **WHEN** the queries `SELECT count(*) FROM L JOIN R ON true`, `SELECT count(*) FROM L JOIN R ON false` and `SELECT count(*) FROM L FULL JOIN R ON NULL` are executed
- **THEN** they return `(9)`, `(0)` and `(6)` respectively

#### Scenario: Chained joins
- **WHEN** the query `SELECT a.v, b.v, c.v FROM (VALUES (1, 'a1'), (2, 'a2')) AS a(k, v) JOIN (VALUES (1, 'b1'), (2, 'b2')) AS b(k, v) ON a.k = b.k LEFT JOIN (VALUES (2, 'c2')) AS c(k, v) ON b.k = c.k` is executed
- **THEN** the rows are `('a1', 'b1', NULL)`, `('a2', 'b2', 'c2')` in any order

#### Scenario: Parenthesized join
- **WHEN** the query `SELECT a.k, b.k, c.k FROM (VALUES (1), (2)) AS a(k) LEFT JOIN ((VALUES (1), (2)) AS b(k) JOIN (VALUES (2)) AS c(k) ON b.k = c.k) ON a.k = b.k` is executed
- **THEN** the rows are `(1, NULL, NULL)`, `(2, 2, 2)` in any order

#### Scenario: Joining Parquet files
- **WHEN** the queries `SELECT p.name, v.tag FROM 'testdata/people.parquet' AS p JOIN (VALUES (1, 'x'), (3, 'y')) AS v(id, tag) ON p.id = v.id` and `SELECT count(*), count(b.s) FROM 'testdata/many_rows.parquet' AS a JOIN 'testdata/many_rows.parquet' AS b ON a.n = b.n` are executed
- **THEN** the first returns `('alice', 'x')`, `('carol', 'y')` in any order; the second returns `(5000, 4285)`

#### Scenario: Results longer than one batch
- **WHEN** the queries `SELECT count(*), count(b.n) FROM (VALUES (1), (2), (3)) AS a(k) CROSS JOIN 'testdata/many_rows.parquet' AS b` and `SELECT count(*) FROM 'testdata/many_rows.parquet' AS a JOIN 'testdata/many_rows.parquet' AS b ON a.n % 1000 = b.n % 1000` are executed
- **THEN** they return `(15000, 15000)` and `(25000)`

#### Scenario: Queries over joins
- **WHEN** the query `SELECT l.x, count(r.k) AS n FROM L LEFT JOIN R ON r.k >= l.k GROUP BY l.x HAVING count(r.k) > 0 ORDER BY n DESC, l.x LIMIT 5` is executed
- **THEN** the rows are `('a', 2)`, `('b', 2)` in that order

#### Scenario: Join inside a derived table
- **WHEN** the query `SELECT s.x || s.y AS xy FROM (SELECT l.x, r.y FROM L JOIN R ON l.k = r.k) AS s` is executed
- **THEN** the single row is `('bc')`

#### Scenario: Condition that is not BOOLEAN
- **WHEN** the query `SELECT * FROM L JOIN R ON l.k` is executed
- **THEN** an error with category `type` is returned and its message contains `ON`

#### Scenario: Aggregate in a join condition
- **WHEN** the query `SELECT * FROM L JOIN R ON count(*) > 0` is executed
- **THEN** an error with category `binding` is returned and its message contains `JOIN`

#### Scenario: JOIN without a condition
- **WHEN** the queries `SELECT * FROM L JOIN R` and `SELECT * FROM L CROSS JOIN R ON true` are executed
- **THEN** each fails with category `syntax`

### Requirement: USING and NATURAL joins
`JOIN ... USING (c1, c2, ...)` SHALL join on the equality of each named
column of the left side with the same-named column of the right side,
and SHALL merge each pair into one column: it SHALL have the name as
written in `USING`, the type both columns are compared in, and SHALL hold
the left value for inner and left joins, the right value for right
joins, and the first non-NULL of left and right for full joins. `*` SHALL
list the merged columns first, in `USING` order, then the remaining
left columns, then the remaining right columns. An unqualified reference to
the name SHALL mean the merged column; the qualified columns (`l.c`,
`r.c`) SHALL stay addressable with their own values, and `l.*` SHALL
include `l.c`. A `USING` name that is missing on either side SHALL fail
with category `binding` and a message containing the name and `USING`;
a name that matches more than one column of one side, or that appears
twice in the list, SHALL fail with category `binding` and a message
containing the name. Columns whose types cannot be compared SHALL fail
with category `type` as for `=`. `NATURAL [INNER | LEFT | RIGHT | FULL]
JOIN` SHALL be `USING` over every column name both sides have, in the
order of the left side. A `NATURAL JOIN` whose sides share no column name
SHALL fail with category `binding`, a message containing `NATURAL` and a
hint containing `CROSS JOIN` (a deliberate deviation from the SQL
standard, PostgreSQL and SQLite, which return the cross product; DuckDB
fails the same way).

In the scenarios of this requirement, `L` and `R` stand for the same
derived tables as in "Joins".

#### Scenario: USING merges the column
- **WHEN** the query `SELECT * FROM L JOIN R USING (k)` is executed
- **THEN** the result has columns `k`, `x`, `y` and the single row `(2, 'b', 'c')`

#### Scenario: Merged column of a full join
- **WHEN** the query `SELECT * FROM L FULL JOIN R USING (k)` is executed
- **THEN** the rows are `(1, 'a', NULL)`, `(2, 'b', 'c')`, `(3, NULL, 'd')`, `(NULL, 'n', NULL)`, `(NULL, NULL, 'm')` in any order

#### Scenario: Merged column of a right join
- **WHEN** the query `SELECT k, x FROM L RIGHT JOIN R USING (k)` is executed
- **THEN** the rows are `(2, 'b')`, `(3, NULL)`, `(NULL, NULL)` in any order

#### Scenario: Qualified columns stay addressable
- **WHEN** the queries `SELECT l.k, r.k, k FROM L FULL JOIN R USING (k) WHERE k IS NOT NULL` and `SELECT l.* FROM L JOIN R USING (k)` are executed
- **THEN** the first returns `(1, NULL, 1)`, `(2, 2, 2)`, `(NULL, 3, 3)` in any order; the second returns columns `k`, `x` and the row `(2, 'b')`

#### Scenario: Several USING columns
- **WHEN** the query `SELECT * FROM (VALUES (1, 1, 'p'), (1, 2, 'q')) AS l(a, b, x) JOIN (VALUES (2, 1, 'r')) AS r(b, a, y) USING (a, b)` is executed
- **THEN** the result has columns `a`, `b`, `x`, `y` and the single row `(1, 2, 'q', 'r')`

#### Scenario: Type of a merged column
- **WHEN** the query `SELECT k FROM (VALUES (1), (2)) AS l(k) FULL JOIN (VALUES (2.0), (3.5)) AS r(k) USING (k)` is executed
- **THEN** the rows are `(1.0)`, `(2.0)`, `(3.5)` in any order

#### Scenario: Joining Parquet with USING
- **WHEN** the query `SELECT * FROM 'testdata/people.parquet' AS p JOIN (VALUES (1, 'x'), (3, 'y')) AS v(id, tag) USING (id)` is executed
- **THEN** the result has columns `id`, `name`, `age`, `tag` and the rows `(1, 'alice', 34, 'x')`, `(3, 'carol', 27, 'y')` in any order

#### Scenario: USING errors
- **WHEN** the queries `SELECT * FROM L JOIN R USING (x)`, `SELECT * FROM L JOIN R USING (k, k)`, `SELECT * FROM (VALUES (1)) AS a(k) JOIN (VALUES (1)) AS b(k) ON true JOIN (VALUES (1)) AS c(k) USING (k)` and `SELECT * FROM (VALUES (1)) AS a(k) JOIN (VALUES ('1')) AS b(k) USING (k)` are executed
- **THEN** they fail with category `binding` (message containing `x` and `USING`), `binding` (message containing `k`), `binding` (message containing `k`) and `type` respectively

#### Scenario: NATURAL join
- **WHEN** the queries `SELECT * FROM L NATURAL JOIN R` and `SELECT * FROM L NATURAL LEFT JOIN R` are executed
- **THEN** the first returns columns `k`, `x`, `y` and the single row `(2, 'b', 'c')`; the second returns `(1, 'a', NULL)`, `(2, 'b', 'c')`, `(NULL, 'n', NULL)` in any order

#### Scenario: NATURAL join without shared columns
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS a(k) NATURAL JOIN (VALUES (2)) AS b(j)` is executed
- **THEN** an error with category `binding` is returned, its message contains `NATURAL` and its hint contains `CROSS JOIN`

### Requirement: Comma joins
Items of a `FROM` list separated by commas SHALL be combined as a cross
join, left to right, and a join (`JOIN ... ON`, `USING`, `NATURAL`,
`CROSS JOIN`) SHALL bind more tightly than the comma. The condition of a
join that follows a comma MAY also reference the items before that comma
(a deliberate deviation from the SQL standard and PostgreSQL, which refuse
it; DuckDB and SQLite accept it). For an inner or left join such a
condition SHALL be evaluated as if the items before the comma were part of
the join's left side; for a right or full join it SHALL fail with
category `binding` and a message containing the referenced table. Results
SHALL be the same as for the equivalent `CROSS JOIN` with the condition
moved to `WHERE` where that is equivalent, so a `WHERE` equality between
two items SHALL join them.

#### Scenario: Comma list with WHERE
- **WHEN** the query `SELECT x, y FROM (VALUES (1), (2)) AS a(x), (VALUES (2), (3)) AS b(y) WHERE x = y` is executed
- **THEN** the single row is `(2, 2)`

#### Scenario: Three items
- **WHEN** the query `SELECT count(*) FROM (VALUES (1), (2)) AS a(x), (VALUES (1), (2), (3)) AS b(y), (VALUES (1), (2)) AS c(z) WHERE a.x = b.y` is executed
- **THEN** the result is `(4)`

#### Scenario: ON referencing an item before the comma
- **WHEN** the queries `SELECT * FROM (VALUES (1)) AS a(x), (VALUES (1)) AS b(y) JOIN (VALUES (1)) AS c(z) ON a.x = c.z` and `SELECT * FROM (VALUES (1), (2)) AS a(x), (VALUES (10)) AS b(y) LEFT JOIN (VALUES (1)) AS c(z) ON a.x = c.z` are executed
- **THEN** the first returns the single row `(1, 1, 1)`; the second returns `(1, 10, 1)`, `(2, 10, NULL)` in any order

#### Scenario: Join binds more tightly than the comma
- **WHEN** the query `SELECT * FROM (VALUES (1), (2)) AS a(x), (VALUES (10)) AS b(y) RIGHT JOIN (VALUES (10), (20)) AS c(z) ON b.y = c.z` is executed
- **THEN** the rows are `(1, 10, 10)`, `(1, NULL, 20)`, `(2, 10, 10)`, `(2, NULL, 20)` in any order

#### Scenario: Right join referencing an item before the comma
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS a(x), (VALUES (1)) AS b(y) RIGHT JOIN (VALUES (1)) AS c(z) ON a.x = c.z` is executed
- **THEN** an error with category `binding` is returned and its message contains `a`

### Requirement: Names in joins
Columns of every table reference of a `FROM` SHALL be visible in the
select list, `WHERE`, `GROUP BY`, `HAVING` and `ORDER BY`, qualified by the
reference's alias or unqualified (with the rules of "Name matching"); an
unqualified name that more than one table reference has SHALL fail with
category `binding` and a message containing `ambiguous` (except a merged
`USING` column). Two table references of one `FROM` with the same alias,
compared case-insensitively, also the default alias of a Parquet path,
SHALL fail with category `binding`, a message containing the alias and
`more than once`. `*` SHALL list the columns of all table references from
left to right (see "USING and NATURAL joins" for merged columns), `t.*`
those of `t`. A join condition SHALL reference only the table references
of its own two sides (and items before a comma, see "Comma joins");
another table reference of the `FROM` SHALL fail with category `binding`
and a message containing its alias. Duplicate output names SHALL be kept
as they are, as for a single table reference.

#### Scenario: Qualified and unqualified names
- **WHEN** the query `SELECT x, r.y, l.k AS lk FROM (VALUES (1, 'a')) AS l(k, x) JOIN (VALUES (1, 'b')) AS r(k, y) ON l.k = r.k` is executed
- **THEN** the single row is `('a', 'b', 1)`

#### Scenario: Ambiguous column
- **WHEN** the query `SELECT k FROM (VALUES (1)) AS l(k) JOIN (VALUES (1)) AS r(k) ON l.k = r.k` is executed
- **THEN** an error with category `binding` is returned and its message contains `ambiguous`

#### Scenario: Star over a join
- **WHEN** the queries `SELECT * FROM (VALUES (1, 'a')) AS l(k, x) JOIN (VALUES (1, 'b')) AS r(k, y) ON l.k = r.k` and `SELECT r.*, l.x FROM (VALUES (1, 'a')) AS l(k, x) JOIN (VALUES (1, 'b')) AS r(k, y) ON l.k = r.k` are executed
- **THEN** the first returns columns `k`, `x`, `k`, `y` and the row `(1, 'a', 1, 'b')`; the second returns columns `k`, `y`, `x` and the row `(1, 'b', 'a')`

#### Scenario: Same alias twice
- **WHEN** the queries `SELECT * FROM (VALUES (1)) AS a(x), (VALUES (2)) AS A(y)` and `SELECT count(*) FROM 'testdata/people.parquet' JOIN 'testdata/people.parquet' ON true` are executed
- **THEN** the first fails with category `binding` and a message containing `a` and `more than once`; the second fails with category `binding` and a message containing `people` and `more than once`

#### Scenario: Condition referencing a later table
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS a(x) JOIN (VALUES (1)) AS b(y) ON a.x = c.z JOIN (VALUES (1)) AS c(z) ON true` is executed
- **THEN** an error with category `binding` is returned and its message contains `c`

### Requirement: Join pushdown
The system SHALL filter a join input before the join with each `WHERE`
conjunct (`AND`) that references the columns of only that input, unless the input is the NULL-supplying side of an outer join (the
right side of a left join, the left side of a right join, either side of
a full join). A conjunct of an `ON` condition that references only the
NULL-supplying side of a left or right join, or either side of an inner
join, SHALL filter that input likewise. When such an input reads Parquet
files, the condition SHALL skip row groups and files as specified in
"Row-group pruning" and "Skipping files by partition value" (capability
`parquet-reader`). Results SHALL be the same as without pushdown.

The scenarios below use `testdata/pruning.parquet` (capability
`parquet-reader`, "Row-group pruning"), whose second row group cannot be
read: a query that reads it fails with category `io`.

#### Scenario: WHERE prunes one side of a join
- **WHEN** the queries `SELECT p.n, v.t FROM 'testdata/pruning.parquet' AS p JOIN (VALUES (1, 'one')) AS v(n, t) ON p.n = v.n WHERE p.n < 3` and `SELECT p.n, v.t FROM 'testdata/pruning.parquet' AS p, (VALUES (1, 'one')) AS v(n, t) WHERE p.n = v.n AND p.n < 3` are executed
- **THEN** each returns the single row `(1, 'one')`

#### Scenario: ON prunes the NULL-supplying side
- **WHEN** the query `SELECT v.n, p.n FROM (VALUES (1), (2000)) AS v(n) LEFT JOIN 'testdata/pruning.parquet' AS p ON p.n = v.n AND p.n < 3` is executed
- **THEN** the rows are `(1, 1)`, `(2000, NULL)` in any order

#### Scenario: WHERE on the preserved side of an outer join prunes it
- **WHEN** the query `SELECT p.n, v.t FROM 'testdata/pruning.parquet' AS p LEFT JOIN (VALUES (1, 'one')) AS v(n, t) ON p.n = v.n WHERE p.n < 3` is executed
- **THEN** the rows are `(0, NULL)`, `(1, 'one')`, `(2, NULL)` in any order

#### Scenario: ON does not filter the preserved side
- **WHEN** the query `SELECT count(*) FROM 'testdata/pruning.parquet' AS p LEFT JOIN (VALUES (1)) AS v(n) ON p.n = v.n AND p.n < 3` is executed
- **THEN** an error with category `io` is returned
