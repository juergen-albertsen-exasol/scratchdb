## ADDED Requirements

### Requirement: Recursive CTEs
`WITH RECURSIVE` SHALL be accepted wherever `WITH` is. Its CTEs SHALL
follow "Common table expressions", except that a CTE whose query refers
to its own name is recursive.

**Form.** A recursive CTE's query SHALL have the form `starting part
UNION [ALL] recursive part`, where only the recursive part refers to the
CTE.
- Either part MAY be a query in parentheses with its own clauses, `ORDER
  BY` and `LIMIT` included; these apply per run of that part.
- The following SHALL fail with category `binding`:
  - a self-reference in a query that is not `UNION [ALL]`, i.e. a single
    `SELECT`, `INTERSECT`, `EXCEPT` or `UNION [ALL] BY NAME` (message
    containing the name and `UNION`);
  - a self-reference in the starting part (message containing the name
    and `starting part`); `a UNION ALL b UNION ALL c` with references in
    `b` and `c` is of this kind, since `a UNION ALL b` is the starting
    part;
  - `ORDER BY`, `LIMIT`, `OFFSET` or `FETCH` on the whole `starting part
    UNION recursive part` (message containing the name and the clause).

**Evaluation.**
- The starting part SHALL run once, and its rows are added to the result.
- Then the recursive part SHALL run again and again. In each run, every
  reference to the CTE reads exactly the rows the previous run added (the
  starting part's rows in the first run), and the rows it returns are
  added.
- The recursion SHALL end when a run adds no rows; the starting part
  adding no rows ends it before the first run.
- With `UNION`, a row equal to a row already added SHALL NOT be added
  again, also within one run. Rows are compared as `SELECT DISTINCT`
  compares them: NULL equals NULL.
- With `UNION ALL` every row SHALL be added.
- The order of the CTE's rows is unspecified.

**Names.** The CTE's columns SHALL be named by its column list, else by
the starting part. A CTE in a `WITH RECURSIVE` list that does not refer
to itself SHALL behave as it does without `RECURSIVE`. A recursive CTE
MAY be referenced like any other CTE in the CTEs after it and in the
query, and MAY carry `MATERIALIZED` or `NOT MATERIALIZED`.

**Correlation.** A recursive CTE that refers to columns of an enclosing
query SHALL fail with category `binding` and a message containing the
name and `outer query` (DuckDB and PostgreSQL support this; see
`ROADMAP.md`).

`recursive` SHALL stay a name outside `WITH RECURSIVE`.

#### Scenario: Counting up
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 5) SELECT n FROM t ORDER BY n` is executed
- **THEN** the rows are `1`, `2`, `3`, `4`, `5` in that order

#### Scenario: A path built per row, names from the starting part
- **WHEN** the query `WITH RECURSIVE t AS (SELECT 1 AS n, '1' AS path UNION ALL SELECT n + 1, path || '>' || CAST(n + 1 AS VARCHAR) FROM t WHERE n < 3) SELECT n, path FROM t ORDER BY n` is executed
- **THEN** the result has columns `n`, `path` and the rows `(1, '1')`, `(2, '1>2')`, `(3, '1>2>3')` in that order

#### Scenario: UNION ends cycles in graph data
- **WHEN** the query `WITH RECURSIVE e(a, b) AS (VALUES (1, 2), (2, 3), (3, 1), (3, 4), (5, 6)), r(n) AS (SELECT 1 UNION SELECT e.b FROM r JOIN e ON e.a = r.n) SELECT n FROM r ORDER BY n` is executed
- **THEN** the rows are `1`, `2`, `3`, `4` in that order

#### Scenario: UNION compares NULL as equal
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT CAST(NULL AS BIGINT) UNION SELECT n FROM t) SELECT count(*), count(n) FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT NULL FROM t WHERE n IS NOT NULL) SELECT n FROM t ORDER BY n NULLS LAST` are executed
- **THEN** the first returns `(1, 0)`; the second returns `1`, `NULL` in that order

#### Scenario: An empty starting part
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 WHERE false UNION ALL SELECT n + 1 FROM t) SELECT count(*) FROM t` is executed
- **THEN** the single value is `0`

#### Scenario: Over a Parquet file
- **WHEN** the query `WITH RECURSIVE t(id, names) AS (SELECT id, name FROM 'testdata/people.parquet' WHERE id = 1 UNION ALL SELECT p.id, t.names || ',' || p.name FROM t JOIN 'testdata/people.parquet' AS p ON p.id = t.id + 1) SELECT names FROM t ORDER BY id` is executed
- **THEN** the rows are `'alice'`, `'alice,bob'`, `'alice,bob,carol'` in that order

#### Scenario: Parenthesized parts with ORDER BY and LIMIT per run
- **WHEN** the query `WITH RECURSIVE t(n) AS ((SELECT x FROM (VALUES (3), (1), (2)) AS v(x) ORDER BY x LIMIT 1) UNION ALL (SELECT n + 1 FROM t WHERE n < 30 ORDER BY n DESC LIMIT 1)) SELECT min(n), max(n), count(*) FROM t` is executed
- **THEN** the single row is `(1, 30, 30)`

#### Scenario: Referenced several times, materialized or not
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3) SELECT count(*) FROM t AS a, t AS b`, the same with `t(n) AS MATERIALIZED (...)` and the same with `t(n) AS NOT MATERIALIZED (...)` are executed
- **THEN** each returns `(9)`

#### Scenario: Recursive and plain CTEs in one list
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3), u AS (SELECT n * 10 AS m FROM t), w(k) AS (SELECT 1 UNION ALL SELECT k + 1 FROM w WHERE k < (SELECT max(m) FROM u)) SELECT max(k), count(*) FROM w` is executed
- **THEN** the single row is `(30, 30)`

#### Scenario: WITH RECURSIVE without a recursive CTE
- **WHEN** the queries `WITH RECURSIVE t AS (SELECT 1 AS x) SELECT * FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION SELECT 1) SELECT * FROM t` are executed
- **THEN** each returns the single row `(1)`

#### Scenario: Inside a subquery and a derived table
- **WHEN** the query `SELECT id, (WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3) SELECT sum(n) FROM t) AS s FROM (WITH RECURSIVE u(id) AS (SELECT 1 UNION ALL SELECT id + 1 FROM u WHERE id < 2) SELECT id FROM u) AS d ORDER BY id` is executed
- **THEN** the rows are `(1, 6)`, `(2, 6)` in that order

#### Scenario: Invalid forms
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT n FROM t) SELECT * FROM t`, `WITH RECURSIVE t(n) AS (SELECT 1 INTERSECT SELECT n + 1 FROM t) SELECT * FROM t`, `WITH RECURSIVE t(n) AS (SELECT 1 AS n UNION ALL BY NAME SELECT n + 1 AS n FROM t WHERE n < 3) SELECT * FROM t`, `WITH RECURSIVE t(n) AS (SELECT 1 FROM t UNION ALL SELECT 1) SELECT * FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3 UNION ALL SELECT n + 10 FROM t WHERE n < 3) SELECT * FROM t` are executed
- **THEN** each fails with category `binding` and a message containing `t`; the first three messages contain `UNION`, the last two `starting part`

#### Scenario: ORDER BY and LIMIT on the whole recursive query
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3 ORDER BY n) SELECT * FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3 LIMIT 2) SELECT * FROM t` are executed
- **THEN** they fail with category `binding` and messages containing `t` and `ORDER BY`, and `t` and `LIMIT`, respectively

#### Scenario: Correlated recursive CTE
- **WHEN** the query `SELECT k, (WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < k) SELECT count(*) FROM t) AS c FROM (VALUES (2), (4)) AS v(k)` is executed
- **THEN** it fails with category `binding` and a message containing `t` and `outer query`

#### Scenario: The word stays a name
- **WHEN** the query `SELECT 1 AS recursive` is executed
- **THEN** the result has the column `recursive` and the row `(1)`

### Requirement: Recursive references
The recursive part of a recursive CTE SHALL refer to the CTE only as a
table in `FROM`, at any depth of nesting: directly, in a join, in a
derived table, in a `LATERAL` input, or in a CTE defined inside the
recursive part.
- It MAY refer to it several times. It MAY refer to it on the
  NULL-supplying side of an outer join, and under aggregates and window
  functions. Every reference reads the rows the previous run added.
- A reference inside a subquery in an expression (scalar, `IN`, `EXISTS`,
  `ANY`/`ALL`) SHALL fail with category `binding` and a message containing
  the name and `subquery`. This holds also when the subquery reads the
  CTE through a CTE defined inside the recursive part.
- Subqueries in the recursive part that do not read the CTE, correlated
  ones included, SHALL work as anywhere else.
- PostgreSQL refuses several references, aggregates and outer joins;
  DuckDB allows references in subqueries. This follows DuckDB without
  subqueries.

#### Scenario: Two references in one run
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT a.n + b.n FROM t AS a, t AS b WHERE a.n < 10) SELECT n FROM t ORDER BY n` is executed
- **THEN** the rows are `1`, `2`, `4`, `8`, `16` in that order

#### Scenario: Two recursive branches in parentheses
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL (SELECT n + 1 FROM t WHERE n < 3 UNION ALL SELECT n + 10 FROM t WHERE n < 3)) SELECT n FROM t ORDER BY n` is executed
- **THEN** the rows are `1`, `2`, `3`, `11`, `12` in that order

#### Scenario: Aggregates, window functions and outer joins over the previous run
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT max(n) + 1 FROM t HAVING max(n) < 3) SELECT n FROM t ORDER BY n`, `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + row_number() OVER () FROM t WHERE n < 3) SELECT n FROM t ORDER BY n` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM (SELECT 1 AS x) AS s LEFT JOIN t ON true WHERE n < 3) SELECT n FROM t ORDER BY n` are executed
- **THEN** each returns `1`, `2`, `3` in that order

#### Scenario: Derived tables, LATERAL inputs and inner CTEs
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM (SELECT * FROM t) AS s WHERE n < 3) SELECT n FROM t ORDER BY n`, `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT s.m FROM (VALUES (1)) AS v(x), LATERAL (SELECT n + x AS m FROM t WHERE n < 3) AS s) SELECT n FROM t ORDER BY n` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL (WITH u AS MATERIALIZED (SELECT n FROM t) SELECT a.n + 1 FROM u AS a JOIN u AS b ON a.n = b.n WHERE a.n < 3)) SELECT n FROM t ORDER BY n` are executed
- **THEN** each returns `1`, `2`, `3` in that order

#### Scenario: Subqueries that do not read the CTE
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < (SELECT max(x) FROM (VALUES (2), (4)) AS v(x)) AND EXISTS (SELECT 1 FROM (VALUES (1), (2), (3)) AS w(y) WHERE y = n)) SELECT n FROM t ORDER BY n` is executed
- **THEN** the rows are `1`, `2`, `3`, `4` in that order

#### Scenario: A reference inside a subquery
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT 2 WHERE EXISTS (SELECT 1 FROM t WHERE n < 2)) SELECT * FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL (WITH u AS (SELECT n FROM t) SELECT n + 1 FROM u WHERE n < (SELECT max(n) FROM u) + 1 AND n < 3)) SELECT * FROM t` are executed
- **THEN** each fails with category `binding` and a message containing `t` and `subquery`

### Requirement: Recursive CTE column types
A recursive CTE's column types SHALL be the starting part's column
types, except that a `DECIMAL(p,s)` column SHALL be `DECIMAL(38,s)`. An
untyped literal in the starting part takes the type it would take as the
only operand of a set operation (a quoted literal `VARCHAR`).

**Converting the recursive part.** Each value of the recursive part
SHALL be converted to its column's type when it is:
- an integer, into an integer or decimal column;
- a decimal of the same or a smaller scale, into a decimal column;
- `REAL`, into a `DOUBLE` column;
- NULL or an untyped literal that can take the column's type, into any
  column;
- of the column's type exactly, for every other type.

A converted value out of the column's range SHALL fail as the same
`CAST` fails.

**Other types.** Any other type SHALL fail with category `type`, a message
containing the CTE's name, the column's name, and both types, and a hint
containing `CAST`. This covers:
- an integer column receiving a decimal or float;
- a decimal of a larger scale;
- a `DATE` column receiving a `TIMESTAMP`;
- a starting part's NULL column receiving anything but NULL.

PostgreSQL requires both parts to have one type and fails otherwise;
DuckDB casts silently (rounding `1.5` into an integer column) and keeps
`DECIMAL(2,1)` for `1.0`.

#### Scenario: Integer and date columns
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT CAST(1 AS INTEGER) UNION ALL SELECT n + 1 FROM t WHERE n < 3) SELECT max(n), typeof(max(n)) FROM t` and `WITH RECURSIVE t(d) AS (SELECT DATE '2024-01-30' UNION ALL SELECT d + 1 FROM t WHERE d < DATE '2024-02-02') SELECT d FROM t ORDER BY d` are executed
- **THEN** the first returns `(3, 'INTEGER')`; the second returns `2024-01-30`, `2024-01-31`, `2024-02-01`, `2024-02-02` in that order

#### Scenario: A decimal counter does not overflow its literal's precision
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1.0 UNION ALL SELECT n + 1.0 FROM t WHERE n < 20) SELECT max(n), typeof(max(n)) FROM t` is executed
- **THEN** the single row is `(20.0, 'DECIMAL(38,1)')`

#### Scenario: NULL, strings and an untyped literal in the recursive part
- **WHEN** the query `WITH RECURSIVE t(s, x) AS (SELECT 'a', 1 UNION ALL SELECT s || 'b', NULL FROM t WHERE length(s) < 3) SELECT s, x, typeof(s) FROM t ORDER BY s` is executed
- **THEN** the rows are `('a', 1, 'VARCHAR')`, `('ab', NULL, 'VARCHAR')`, `('abb', NULL, 'VARCHAR')` in that order

#### Scenario: A value out of the column's range
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT CAST(100 AS TINYINT) UNION ALL SELECT n + 100 FROM t WHERE n < 200) SELECT * FROM t` is executed
- **THEN** it fails with category `type` and a message containing `out of range for TINYINT`, as `CAST(200 AS TINYINT)` does

#### Scenario: Types that do not convert
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 0.5 FROM t WHERE n < 2) SELECT * FROM t`, `WITH RECURSIVE t(n) AS (SELECT 1.0 UNION ALL SELECT n * 1.5 FROM t WHERE n < 2) SELECT * FROM t`, `WITH RECURSIVE t(d) AS (SELECT DATE '2024-01-01' UNION ALL SELECT d + INTERVAL '1 day' FROM t WHERE d < DATE '2024-01-03') SELECT * FROM t` and `WITH RECURSIVE t(n) AS (SELECT NULL UNION ALL SELECT 1 FROM t WHERE n IS NULL) SELECT * FROM t` are executed
- **THEN** each fails with category `type`, a message containing `t` and the column's name (`n`, `n`, `d`, `n`), and a hint containing `CAST`

### Requirement: Runaway recursion
A recursive CTE SHALL fail with category `execution` and a message
containing its name and `1000000` when its recursive part has run
1,000,000 times and the last run still added rows. That is, a run number
1,000,001 never starts. Step 12 makes the limit a setting; until then it
is fixed. PostgreSQL, DuckDB and SQLite have no limit; MySQL stops after
1,000 rounds and SQL Server after 100.

A recursive CTE that runs as part of the query that uses it (see "Common
table expressions": used once, without `MATERIALIZED`) SHALL stop when
that query needs no more rows. An outer `LIMIT` or an `EXISTS` therefore
ends a recursion that has no stopping condition. A materialized recursive
CTE SHALL run to its end.

#### Scenario: The limit
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 1000000) SELECT count(*), max(n) FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 1000001) SELECT count(*) FROM t` are executed
- **THEN** the first returns `(1000000, 1000000)`; the second fails with category `execution` and a message containing `t` and `1000000`

#### Scenario: No stopping condition
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT count(*) FROM t` is executed
- **THEN** it fails with category `execution` and a message containing `t` and `1000000`

#### Scenario: LIMIT and EXISTS stop the recursion
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT n FROM t LIMIT 3` and `SELECT EXISTS (WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT * FROM t WHERE n = 5) AS e` are executed
- **THEN** the first returns three rows, `1`, `2`, `3` in any order; the second returns `true`

#### Scenario: A materialized recursive CTE runs to its end
- **WHEN** the query `WITH RECURSIVE t(n) AS MATERIALIZED (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT n FROM t LIMIT 3` is executed
- **THEN** it fails with category `execution` and a message containing `t` and `1000000`

## MODIFIED Requirements

### Requirement: Common table expressions
A query SHALL accept a `WITH` clause before it: `WITH name [(c1, c2, ...)]
AS [MATERIALIZED | NOT MATERIALIZED] (query)`, more of them separated by
commas, then the query. This holds for a whole statement, a derived table
and a subquery. Each common table expression (CTE) SHALL be usable by its
name as a table reference in the CTEs after it and in the query, with its
columns named by the column list (leading columns) or else by the query.
A CTE name SHALL be matched case-insensitively, and SHALL hide a CTE of the
same name of an enclosing query. A CTE MAY be referenced any number of
times, and each reference SHALL return all its rows. The same name twice
in one `WITH` SHALL fail with category `binding` and a message containing
the name and `more than once`. A reference to a CTE of the same `WITH` that
comes later SHALL fail with category `binding` and a message containing
the name; this holds also after `WITH RECURSIVE` (see "Recursive CTEs").
A column list naming more columns than the CTE has SHALL fail
with category `binding` and a message containing the name. Every CTE SHALL be bound, also when it is not used, so a
binding error in an unused CTE fails the statement (as PostgreSQL does; a
deliberate difference from DuckDB, which ignores unused CTEs). A CTE that
is not used SHALL NOT run. `MATERIALIZED` and `NOT MATERIALIZED` SHALL NOT
change results. Without them, a CTE used once SHALL run as part of the
query that uses it, and a CTE used more than once SHALL run once, its rows
kept for every reference (as PostgreSQL and DuckDB do); `MATERIALIZED`
SHALL run it once and keep its rows, `NOT MATERIALIZED` SHALL run it for
each reference.

#### Scenario: CTEs referencing earlier ones
- **WHEN** the query `WITH t(x) AS (VALUES (1), (2)), u AS (SELECT x * 10 AS y FROM t) SELECT x, y FROM t, u WHERE y = x * 10 ORDER BY x` is executed
- **THEN** the rows are `(1, 10)`, `(2, 20)` in that order

#### Scenario: Column list renames leading columns
- **WHEN** the query `WITH t AS (SELECT 1 AS x, 2 AS y) SELECT * FROM t AS a(p)` is executed
- **THEN** the result has columns `p`, `y` and the row `(1, 2)`

#### Scenario: Inner WITH hides an outer CTE
- **WHEN** the query `WITH t AS (SELECT 1 AS x) SELECT (SELECT x FROM t) + 1 AS v, x FROM (WITH t AS (SELECT 5 AS x) SELECT x FROM t) AS s` is executed
- **THEN** the single row is `(2, 5)`

#### Scenario: Case-insensitive names and several references
- **WHEN** the queries `WITH T AS (SELECT 1 AS x) SELECT x FROM t` and `WITH t AS (SELECT x FROM (VALUES (1), (2), (3)) AS v(x)) SELECT count(*) FROM t AS a, t AS b` are executed
- **THEN** the first returns `(1)`; the second returns `(9)`

#### Scenario: MATERIALIZED hints do not change results
- **WHEN** the queries `WITH t AS MATERIALIZED (SELECT x FROM (VALUES (1), (2), (3)) AS v(x)) SELECT count(*) FROM t AS a, t AS b` and `WITH t AS NOT MATERIALIZED (SELECT x FROM (VALUES (1), (2), (3)) AS v(x)) SELECT count(*) FROM t AS a, t AS b` are executed
- **THEN** each returns `(9)`

#### Scenario: A CTE over Parquet used twice
- **WHEN** the query `WITH p AS (SELECT * FROM 'testdata/people.parquet') SELECT name FROM p WHERE id IN (SELECT id FROM p WHERE age > 30)` is executed
- **THEN** the single row is `('alice')`

#### Scenario: Unused CTEs
- **WHEN** the queries `WITH c AS (SELECT 1 / 0 AS z) SELECT 1 AS v` and `WITH c AS (SELECT nope) SELECT 1 AS v` are executed
- **THEN** the first returns `(1)`; the second fails with category `binding` and a message containing `nope`

#### Scenario: CTE errors
- **WHEN** the queries `WITH t AS (SELECT 1 AS x), T AS (SELECT 2 AS x) SELECT * FROM t`, `WITH a AS (SELECT * FROM b), b AS (SELECT 1 AS x) SELECT * FROM a`, `WITH RECURSIVE a AS (SELECT * FROM b), b AS (SELECT 1 AS x) SELECT * FROM a` and `WITH t AS (SELECT 1 AS x) SELECT * FROM t AS a(p, q)` are executed
- **THEN** they fail with category `binding` (message containing `t` and `more than once`), `binding` (message containing `b`), `binding` (message containing `b`) and `binding` (message containing `a`) respectively
