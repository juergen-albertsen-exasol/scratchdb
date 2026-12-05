## ADDED Requirements

### Requirement: DISTINCT ON
`SELECT DISTINCT ON (key, ...) items` SHALL return, for each distinct tuple
of the keys, one row: the first row of that tuple in `ORDER BY` order.
Tuples SHALL compare as rows of `SELECT DISTINCT` do (NULL equals NULL, NaN
equals NaN, -0.0 equals 0.0). `ORDER BY` MAY be any list of keys; the
result SHALL come in `ORDER BY` order. This follows DuckDB 2.0.1 (tested).
PostgreSQL 18 requires `ORDER BY` to start with the `DISTINCT ON` keys and
fails otherwise (tested), and every query it accepts gives the same result
here. Without `ORDER BY`, which row of a tuple is returned, and the order
of the rows, are unspecified. `LIMIT` and `OFFSET` SHALL count the rows
that remain after `DISTINCT ON`.

A key SHALL be resolved as an `ORDER BY` key is (see "ORDER BY"): a bare
integer literal is a select-list position, a bare name an output column,
anything else an expression over the input columns, with select-list
aliases as a fallback. A key need not be in the select list. A position
outside the select list SHALL fail with category `binding` and a message
containing `DISTINCT ON` and the position. An empty key list (`DISTINCT ON
()`) SHALL fail with category `syntax`. A key of a list type SHALL fail
with category `type`, as `SELECT DISTINCT` over one does. Unlike `SELECT
DISTINCT`, `ORDER BY` keys need not appear in the select list.
`DISTINCT ON` SHALL apply after aggregation, window functions and
`QUALIFY`.

In the scenarios, `T` stands for `(VALUES (1, 3, 'a'), (1, 1, 'b'), (2, 5,
'c'), (2, NULL, 'd'), (NULL, 7, 'e'), (NULL, 2, 'f')) AS t(g, x, y)`.

#### Scenario: The first row per key in ORDER BY order
- **WHEN** `SELECT DISTINCT ON (g) g, x, y FROM T ORDER BY g, x` and `SELECT DISTINCT ON (g) g, x, y FROM T ORDER BY g, x DESC` are executed
- **THEN** the first returns `(1, 1, 'b')`, `(2, 5, 'c')`, `(NULL, 2, 'f')` in that order, and the second `(1, 3, 'a')`, `(2, 5, 'c')`, `(NULL, 7, 'e')` in that order

#### Scenario: ORDER BY need not start with the keys
- **WHEN** `SELECT DISTINCT ON (g) g, x FROM T ORDER BY x` is executed
- **THEN** the rows are `(1, 1)`, `(NULL, 2)`, `(2, 5)` in that order

#### Scenario: Positions, aliases, expressions and keys outside the select list
- **WHEN** `SELECT DISTINCT ON (1) g, x FROM T ORDER BY 1, 2`, `SELECT DISTINCT ON (a) g AS a, x FROM T ORDER BY a, x`, `SELECT DISTINCT ON (g % 2) g, x FROM T ORDER BY g % 2, x` and `SELECT DISTINCT ON (g) x FROM T ORDER BY g, x` are executed
- **THEN** the first returns `(1, 1)`, `(2, 5)`, `(NULL, 2)`; the second `(1, 1)`, `(2, 5)`, `(NULL, 2)` with columns `a`, `x`; the third `(2, 5)`, `(1, 1)`, `(NULL, 2)`; the fourth `(1)`, `(5)`, `(2)`; each in that order

#### Scenario: Without ORDER BY one row per key
- **WHEN** `SELECT DISTINCT ON (g) g FROM T` and `SELECT count(*) FROM (SELECT DISTINCT ON (g) g, x FROM T) AS s` are executed
- **THEN** the first returns the rows `(1)`, `(2)`, `(NULL)` in some order, and the second `(3)`

#### Scenario: LIMIT and OFFSET count the remaining rows
- **WHEN** `SELECT DISTINCT ON (g) g, x FROM T ORDER BY g, x LIMIT 1 OFFSET 1` is executed
- **THEN** the only row is `(2, 5)`

#### Scenario: After aggregation and window functions
- **WHEN** `SELECT DISTINCT ON (g) g, x, count(*) AS n FROM T GROUP BY g, x ORDER BY g, x DESC` and `SELECT DISTINCT ON (g) g, sum(x) OVER (PARTITION BY g) AS s FROM T ORDER BY g` are executed
- **THEN** the first returns `(1, 3, 1)`, `(2, 5, 1)`, `(NULL, 7, 1)`, and the second `(1, 4)`, `(2, 5)`, `(NULL, 9)`, each in that order

#### Scenario: Invalid DISTINCT ON
- **WHEN** `SELECT DISTINCT ON (3) g, x FROM T` and `SELECT DISTINCT ON () g FROM T` are executed
- **THEN** the first fails with category `binding` and a message containing `DISTINCT ON` and `3`, and the second fails with category `syntax`

### Requirement: QUALIFY
`QUALIFY condition` SHALL keep only the rows of a `SELECT` for which the
condition is `true`, after window functions are computed (as `HAVING`
does after aggregates); rows where it is `false` or NULL are dropped. The
clause SHALL come after `WINDOW` and before `ORDER BY`:

```
SELECT ... FROM ... WHERE ... GROUP BY ... HAVING ... WINDOW ... QUALIFY condition ORDER BY ...
```

The condition SHALL see the input columns, the select list's aliases (as
`ORDER BY` does), window function calls (also over named windows), and in
a grouped query the keys and aggregates (aggregates in `QUALIFY` count
toward grouping the level, as in `HAVING`). `SELECT DISTINCT`, `DISTINCT
ON`, `ORDER BY`, `LIMIT` and `OFFSET` SHALL apply to the rows `QUALIFY`
keeps.

A level with `QUALIFY` and no window function call (in the select list,
`QUALIFY` or `ORDER BY`) SHALL fail with category `binding` and a message
containing `QUALIFY` and `window`. DuckDB 2.0.1 does the same (tested), as
do Snowflake and Databricks (from documentation); BigQuery requires none
(from documentation). A condition that is not `BOOLEAN` SHALL fail with
category `type` and a message containing `QUALIFY` and `BOOLEAN`, as
`WHERE` does; DuckDB 2.0.1 accepts an integer (tested). PostgreSQL 18 and
SQLite have no `QUALIFY` (tested: syntax error). `QUALIFY` SHALL be a
reserved word: `SELECT 1 AS qualify` fails with category `syntax`.

In the scenarios, `T` stands for `(VALUES (1, 3, 'a'), (1, 1, 'b'), (2, 5,
'c'), (2, NULL, 'd'), (NULL, 7, 'e'), (NULL, 2, 'f')) AS t(g, x, y)`.

#### Scenario: The first row per partition
- **WHEN** `SELECT g, x FROM T QUALIFY row_number() OVER (PARTITION BY g ORDER BY x) = 1 ORDER BY g` is executed
- **THEN** the rows are `(1, 1)`, `(2, 5)`, `(NULL, 2)` in that order

#### Scenario: Through a select-list alias and a named window
- **WHEN** `SELECT g, x, row_number() OVER (PARTITION BY g ORDER BY x DESC) AS rn FROM T QUALIFY rn = 1 ORDER BY g` and `SELECT g, x FROM T WINDOW w AS (PARTITION BY g ORDER BY x) QUALIFY row_number() OVER w = 1 ORDER BY g` are executed
- **THEN** the first returns `(1, 3, 1)`, `(2, 5, 1)`, `(NULL, 7, 1)`, and the second `(1, 1)`, `(2, 5)`, `(NULL, 2)`, each in that order

#### Scenario: Window functions only in QUALIFY, with other conditions
- **WHEN** `SELECT g FROM T QUALIFY sum(x) OVER (PARTITION BY g) > 3 AND x = 1` is executed
- **THEN** the only row is `(1)`

#### Scenario: A NULL condition drops the row
- **WHEN** `SELECT y FROM T QUALIFY lag(x) OVER (ORDER BY y) > 2 ORDER BY y` is executed
- **THEN** the rows are `('b')`, `('d')`, `('f')` in that order

#### Scenario: QUALIFY in a grouped query
- **WHEN** `SELECT g, sum(x) AS s FROM T GROUP BY g QUALIFY rank() OVER (ORDER BY sum(x) DESC) = 1` is executed
- **THEN** the only row is `(NULL, 9)`

#### Scenario: DISTINCT, ORDER BY and LIMIT come after QUALIFY
- **WHEN** `SELECT DISTINCT g FROM T QUALIFY x > 4 AND count(*) OVER () = 6 ORDER BY g`, `SELECT g, x FROM T QUALIFY row_number() OVER (ORDER BY x) <= 2 ORDER BY x DESC LIMIT 1` and `SELECT g FROM T QUALIFY g > 1 ORDER BY row_number() OVER ()` are executed
- **THEN** the first returns `(2)`, `(NULL)` in that order, the second only `(NULL, 2)`, and the third `(2)`, `(2)`

#### Scenario: QUALIFY without FROM
- **WHEN** `SELECT 1 AS a QUALIFY row_number() OVER () = 1` is executed
- **THEN** the only row is `(1)`

#### Scenario: Invalid QUALIFY
- **WHEN** `SELECT g FROM T QUALIFY x > 2`, `SELECT g FROM T QUALIFY row_number() OVER ()`, `SELECT g FROM T QUALIFY row_number() OVER w = 1 WINDOW w AS ()`, `SELECT g FROM T QUALIFY true HAVING true` and `SELECT 1 AS qualify` are executed
- **THEN** the first fails with category `binding` and a message containing `QUALIFY` and `window`, the second with category `type` and a message containing `QUALIFY` and `BOOLEAN`, and the others with category `syntax`

### Requirement: SELECT * EXCLUDE and REPLACE
A `*` or `t.*` in the select list SHALL accept the modifiers

```
* [EXCLUDE (name, ...)] [REPLACE (expr AS name, ...)]
```

in that order; a single item MAY be written without parentheses (`*
EXCLUDE x`). A `name` MAY be qualified (`t.x`) and SHALL match the
columns of the star as column references do (see "Name matching"). An
unqualified name SHALL match every column of the star with that name
(both `g` columns of `t JOIN u ON t.g = u.g`), a qualified one only that
table's. `EXCLUDE` SHALL leave the matched columns out of the star.
`REPLACE` SHALL put the expression in place of each matched column, at
its position, named by the column's name, with the expression's type; the
expression is bound as a select-list item (input columns, aggregates and
window functions allowed as there). `ORDER BY` names and `GROUP BY ALL`
SHALL see the replaced output column.

The following SHALL fail with category `binding` and a message containing
the name and `EXCLUDE` or `REPLACE`: a name that matches no column of the
star; a name given twice in one list; a name given in both lists. A select
list left without columns SHALL fail with category `binding` and a message
containing `EXCLUDE`. `EXCLUDE` and `REPLACE` SHALL stay names everywhere
else (`replace(...)` remains the string function).

This follows DuckDB 2.0.1 (tested); Snowflake uses the same spelling (from
documentation). ClickHouse and BigQuery write `* EXCEPT (...)`, which is
not offered because it reads like the set operation. PostgreSQL 18 and
SQLite have neither (tested: syntax error).

In the scenarios, `T` stands for `(VALUES (1, 3, 'a')) AS t(g, x, y)` and
`U` for `(VALUES (1, 9)) AS u(g, z)`.

#### Scenario: Excluding columns
- **WHEN** `SELECT * EXCLUDE (x) FROM T`, `SELECT * EXCLUDE (X, "y") FROM T` and `SELECT * EXCLUDE x FROM T` are executed
- **THEN** the first and third return columns `g`, `y` with the row `(1, 'a')`, and the second column `g` with the row `(1)`

#### Scenario: Excluding a name that several columns have
- **WHEN** `SELECT * EXCLUDE (g) FROM T JOIN U ON t.g = u.g`, `SELECT * EXCLUDE (t.g) FROM T JOIN U ON t.g = u.g`, `SELECT * EXCLUDE (g) FROM T JOIN U USING (g)` and `SELECT t.* EXCLUDE (x), u.* FROM T, U` are executed
- **THEN** the first returns columns `x`, `y`, `z` with `(3, 'a', 9)`; the second `x`, `y`, `g`, `z` with `(3, 'a', 1, 9)`; the third `x`, `y`, `z` with `(3, 'a', 9)`; the fourth `g`, `y`, `g`, `z` with `(1, 'a', 1, 9)`

#### Scenario: Replacing columns
- **WHEN** `SELECT * REPLACE (x * 10 AS x) FROM T`, `SELECT * REPLACE (upper(y) AS y, 'q' AS g) FROM T`, `SELECT * REPLACE (y || g AS x) FROM T` and `SELECT * EXCLUDE (g) REPLACE (x + 1 AS x) FROM T` are executed
- **THEN** the first returns columns `g`, `x`, `y` with `(1, 30, 'a')`; the second `('q', 3, 'A')` with `g` of type `VARCHAR`; the third `(1, 'a1', 'a')`; the fourth columns `x`, `y` with `(4, 'a')`

#### Scenario: Replacing a name that several columns have
- **WHEN** `SELECT * REPLACE (t.g * 10 AS g) FROM T JOIN U ON t.g = u.g` is executed
- **THEN** the columns are `g`, `x`, `y`, `g`, `z` and the row is `(10, 3, 'a', 10, 9)`

#### Scenario: ORDER BY and GROUP BY ALL see the output columns
- **WHEN** `SELECT * REPLACE (-x AS x) FROM (VALUES (1), (2)) AS v(x) ORDER BY x` and `SELECT * EXCLUDE (x) FROM (VALUES (1, 3, 'a'), (1, 4, 'a')) AS t(g, x, y) GROUP BY ALL` are executed
- **THEN** the first returns `(-2)`, `(-1)` in that order, and the second only `(1, 'a')`

#### Scenario: Invalid EXCLUDE and REPLACE
- **WHEN** `SELECT * EXCLUDE (nope) FROM T`, `SELECT * REPLACE (1 AS nope) FROM T`, `SELECT * EXCLUDE (u.g) FROM T`, `SELECT t.* EXCLUDE (z) FROM T, U`, `SELECT * EXCLUDE (x, X) FROM T`, `SELECT * EXCLUDE (x) REPLACE (x + 1 AS x) FROM T` and `SELECT * EXCLUDE (g, x, y) FROM T` are executed
- **THEN** each fails with category `binding`; the messages contain `nope` and `EXCLUDE`, `nope` and `REPLACE`, `g` and `EXCLUDE`, `z` and `EXCLUDE`, `x` and `EXCLUDE`, `x` and `REPLACE`, and `EXCLUDE` respectively

#### Scenario: Excluding every star column next to other items
- **WHEN** `SELECT * EXCLUDE (g, x, y), 0 AS zero FROM T` is executed
- **THEN** the only column is `zero` and the row is `(0)`

#### Scenario: The words stay names
- **WHEN** `SELECT 1 AS exclude, replace('ab', 'a', 'c') AS replace` and `SELECT 2 exclude` are executed
- **THEN** the first returns columns `exclude`, `replace` with `(1, 'cb')`, and the second column `exclude` with `(2)`

### Requirement: Row selection conveniences in subqueries
`DISTINCT ON`, `QUALIFY`, `EXCLUDE` and `REPLACE` SHALL work in every
`SELECT`: in derived tables, CTEs, subqueries (correlated ones included,
where `DISTINCT ON` and `QUALIFY` apply per outer row), `LATERAL` inputs
and operands of set operations.

In the scenarios, `T` stands for `(VALUES (1, 3, 'a'), (1, 1, 'b'), (2, 5,
'c'), (2, NULL, 'd'), (NULL, 7, 'e'), (NULL, 2, 'f')) AS t(g, x, y)`.

#### Scenario: DISTINCT ON in a correlated subquery
- **WHEN** `SELECT o.k, (SELECT DISTINCT ON (g) x FROM T WHERE g = o.k ORDER BY g, x DESC) AS x FROM (VALUES (1), (2), (3)) AS o(k) ORDER BY o.k` is executed
- **THEN** the rows are `(1, 3)`, `(2, 5)`, `(3, NULL)` in that order

#### Scenario: QUALIFY in a LATERAL input and with an outer reference
- **WHEN** `SELECT o.k, l.x FROM (VALUES (1), (2)) AS o(k), LATERAL (SELECT x FROM T WHERE g = o.k QUALIFY row_number() OVER (ORDER BY x DESC) = 1) AS l ORDER BY o.k` and `SELECT o.k, (SELECT count(*) FROM (SELECT x FROM T QUALIFY row_number() OVER (ORDER BY x) <= o.k) AS s) AS n FROM (VALUES (1), (3)) AS o(k) ORDER BY o.k` are executed
- **THEN** the first returns `(1, 3)`, `(2, 5)`, and the second `(1, 1)`, `(3, 3)`, each in that order

#### Scenario: EXCLUDE and REPLACE over a CTE, DISTINCT ON in a set operation
- **WHEN** `WITH c AS (SELECT * EXCLUDE (y) FROM T) SELECT * REPLACE (x * 2 AS x) FROM c WHERE g = 1 ORDER BY x` and `SELECT DISTINCT ON (g) g FROM T UNION ALL SELECT 9 ORDER BY 1` are executed
- **THEN** the first returns `(1, 2)`, `(1, 6)`, and the second `(1)`, `(2)`, `(9)`, `(NULL)`, each in that order

## MODIFIED Requirements

### Requirement: Misplaced window functions
Window function calls SHALL be allowed in a `SELECT`'s select list,
`QUALIFY` and `ORDER BY`. A window function call SHALL fail with category
`binding` and a message containing the clause's name when it appears in
`WHERE`, `GROUP BY`, `HAVING`, a `JOIN` condition, a `VALUES` row, or
`LIMIT`/`OFFSET`, as in PostgreSQL and DuckDB (tested). One inside an
aggregate's argument (without `OVER`) SHALL fail with category `binding`
and a message containing `aggregate`. One inside another window function
call (its arguments, `PARTITION BY` or `ORDER BY`, also through a
select-list alias) SHALL fail with category `binding` and a message
containing `nested`.

`OVER` after a function that is neither a window nor an aggregate function
(built-in or from an extension) SHALL fail with category `binding` and a
message containing the function name and `OVER`.

#### Scenario: Window functions outside the select list and ORDER BY
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) WHERE row_number() OVER () = 1`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY row_number() OVER ()`, `SELECT count(*) FROM (VALUES (1)) AS t(x) HAVING sum(x) OVER () > 0`, `SELECT a.x FROM (VALUES (1)) AS a(x) JOIN (VALUES (1)) AS b(y) ON row_number() OVER () = 1`, `VALUES (row_number() OVER ())` and `SELECT 1 LIMIT row_number() OVER ()` are executed
- **THEN** each fails with category `binding`; the messages contain `WHERE`, `GROUP BY`, `HAVING`, `JOIN`, `VALUES` and `LIMIT` respectively

#### Scenario: Window functions inside aggregates and windows
- **WHEN** `SELECT sum(row_number() OVER ()) FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) OVER (ORDER BY row_number() OVER ()) FROM (VALUES (1)) AS t(x)`, `SELECT sum(row_number() OVER ()) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT row_number() OVER () AS r, sum(x) OVER (ORDER BY r) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** each fails with category `binding`; the first message contains `aggregate`, the others `nested`

#### Scenario: Window functions inside a window function in QUALIFY
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) QUALIFY sum(row_number() OVER ()) OVER () > 0` is executed
- **THEN** it fails with category `binding` and a message containing `nested`

#### Scenario: OVER after a scalar function
- **WHEN** `SELECT upper('a') OVER ()` is executed
- **THEN** an error with category `binding` is returned whose message contains `upper` and `OVER`
