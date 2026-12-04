## MODIFIED Requirements

### Requirement: GROUP BY
`GROUP BY key, ...` SHALL divide the rows that pass `WHERE` into groups of
rows whose keys are all not distinct (NULL equals NULL, NaN equals NaN,
-0.0 equals 0.0, as in `SELECT DISTINCT`), and SHALL return one row per
group. Without `ORDER BY`, the groups come in an unspecified order. A query
with `GROUP BY` over no rows SHALL return no rows, except one row for each
empty grouping set (`GROUP BY ()`, the last set of `ROLLUP`, see "Grouping
sets"). A key SHALL be resolved as:
- a bare integer literal: the select-list expression at that position
  (1-based). A position outside the select list fails with category
  `binding` and a message containing the position. A position whose
  expression contains an aggregate fails with category `binding` and a
  message containing `GROUP BY`;
- a bare name: the input column of that name if there is one (see "Name
  matching"), otherwise the select-list expression with that alias. This
  is the rule PostgreSQL and DuckDB follow (tested);
- otherwise an expression over the input columns. A name inside it that
  is only a select-list alias fails with category `binding` and a message
  containing the name, as in PostgreSQL and DuckDB (tested).

These rules also apply to the keys inside `GROUPING SETS`, `ROLLUP` and
`CUBE`. An aggregate or `grouping()` inside a key SHALL fail with category
`binding` and a message containing `GROUP BY`.

#### Scenario: Grouping and ordering by expressions still work
- **WHEN** `SELECT x % 2, count(*) FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY x % 2 ORDER BY x % 2` is executed
- **THEN** the result columns are named `x % 2`, `count(*)` and the rows are `(0, 1)`, `(1, 2)`

#### Scenario: NULL keys form one group
- **WHEN** `SELECT x, count(*) AS n FROM (VALUES (1), (NULL), (NULL)) AS t(x) GROUP BY x ORDER BY x` is executed
- **THEN** the rows are `(1, 1)`, `(NULL, 2)` in that order

#### Scenario: Zeros of both signs are one group
- **WHEN** `SELECT count(*) AS n FROM (VALUES (CAST('0' AS DOUBLE)), (CAST('-0' AS DOUBLE))) AS t(x) GROUP BY x` is executed
- **THEN** the only row is `(2)`

#### Scenario: Several keys
- **WHEN** `SELECT x, y, sum(z) AS s FROM (VALUES (1, 'a', 10), (1, 'a', 5), (1, 'b', 1), (2, 'a', 7)) AS t(x, y, z) GROUP BY x, y ORDER BY x, y` is executed
- **THEN** the rows are `(1, 'a', 15)`, `(1, 'b', 1)`, `(2, 'a', 7)` in that order

#### Scenario: Positions and aliases
- **WHEN** `SELECT x % 2 AS p, count(*) AS n FROM (VALUES (1), (2), (3)) AS t(x)` is executed with `GROUP BY 1 ORDER BY 1` and with `GROUP BY p ORDER BY p`
- **THEN** each returns `(0, 1)`, `(1, 2)` in that order

#### Scenario: An input column wins over an alias
- **WHEN** `SELECT -x AS x, count(*) AS n FROM (VALUES (1), (2), (2)) AS t(x) GROUP BY x ORDER BY 1` is executed
- **THEN** the rows are `(-2, 2)`, `(-1, 1)` in that order

#### Scenario: GROUP BY over no rows
- **WHEN** `SELECT x, count(*) FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY x` is executed
- **THEN** the result has the columns `x` and `count(*)` and zero rows

#### Scenario: The empty grouping set over no rows
- **WHEN** `SELECT count(*) AS c FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY ()` and `SELECT count(*) AS c FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY ROLLUP (x)` are executed
- **THEN** each returns the single row `(0)`

#### Scenario: Many groups across batches
- **WHEN** `SELECT n % 3 AS k, count(*), min(n), max(n) FROM 'testdata/many_rows.parquet' GROUP BY k ORDER BY k`, `SELECT count(*) AS g FROM (SELECT n % 2500 AS k, count(*) AS c FROM 'testdata/many_rows.parquet' GROUP BY k) AS t WHERE c = 2` and `SELECT count(*) AS g FROM (SELECT s FROM 'testdata/many_rows.parquet' GROUP BY s) AS t` are executed
- **THEN** the first returns `(0, 1667, 0, 4998)`, `(1, 1667, 1, 4999)`, `(2, 1666, 2, 4997)` in that order, the second `(2500)`, and the third `(4286)` (4,285 distinct strings and one NULL group)

#### Scenario: Invalid keys
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY 3`, `SELECT count(*) FROM (VALUES (1)) AS t(x) GROUP BY 1`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY count(*)`, `SELECT x % 2 AS p FROM (VALUES (1)) AS t(x) GROUP BY p + 0`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY nope`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY ROLLUP (x, count(*))` and `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY grouping(x)` are executed
- **THEN** each fails with category `binding`, with messages containing `3`, `GROUP BY`, `GROUP BY`, `p`, `nope`, `GROUP BY` and `GROUP BY` respectively

## ADDED Requirements

### Requirement: Grouping sets
`GROUP BY GROUPING SETS (set, ...)` SHALL group the rows once per grouping
set and SHALL return the groups of every set together. A set is a key
(`a`), a parenthesized list of keys (`(a, b)`), the empty set `()`, or a
nested `ROLLUP`, `CUBE` or `GROUPING SETS`, whose sets are inserted in its
place. In a row of a set, every key of the `GROUP BY` that is not in that
set SHALL be NULL, of the key's type; an expression over such a key sees
the NULL. Sets that occur more than once SHALL return their groups once per
occurrence, as in PostgreSQL 18 and DuckDB 2.0.1 (tested). Without `ORDER
BY` the rows come in an unspecified order.

A `GROUP BY` with several comma-separated elements (keys, `()`, `(a, b)`,
`ROLLUP`, `CUBE`, `GROUPING SETS`) SHALL group by the cross product of
their sets: each combination of one set from every element, joined into one
set. `GROUP BY a, b` is the one set `(a, b)`; `GROUP BY a, ROLLUP (b)` is
the sets `(a, b)` and `(a)`. A parenthesized list `(a, b)` as a whole
element means its keys; `GROUP BY ()` groups all rows into one group, as an
aggregate without `GROUP BY` does. A list may contain parenthesized lists,
whose keys it takes in their place (`((a, b))` is `(a, b)`, `(a, (b, c))`
is `(a, b, c)`), as in PostgreSQL 18 and DuckDB 2.0.1 (tested); `()` inside
a list fails with category `syntax`, as in PostgreSQL 18.

A `GROUP BY` that expands to more than 4096 grouping sets SHALL fail with
category `binding` and a message containing `4096` (PostgreSQL 18's limit,
tested; DuckDB 2.0.1 allows 65535, tested).

The words `GROUPING SETS`, `ROLLUP` and `CUBE` SHALL start these forms only
at the start of a `GROUP BY` element and before `(`; elsewhere `grouping`,
`sets`, `rollup` and `cube` stay names.

#### Scenario: Grouping sets with the empty set
- **WHEN** `SELECT r, y, sum(n) AS s FROM (VALUES ('eu', 2024, 10), ('eu', 2025, 20), ('us', 2024, 5)) AS t(r, y, n) GROUP BY GROUPING SETS ((r, y), (r), ()) ORDER BY r, y` is executed
- **THEN** the rows are `('eu', 2024, 10)`, `('eu', 2025, 20)`, `('eu', NULL, 30)`, `('us', 2024, 5)`, `('us', NULL, 5)`, `(NULL, NULL, 35)` in that order

#### Scenario: A key and a grouping element combine by cross product
- **WHEN** `SELECT r, y, count(*) AS c FROM (VALUES ('eu', 2024), ('eu', 2025), ('us', 2024)) AS t(r, y) GROUP BY r, ROLLUP (y) ORDER BY r, y` is executed
- **THEN** the rows are `('eu', 2024, 1)`, `('eu', 2025, 1)`, `('eu', NULL, 2)`, `('us', 2024, 1)`, `('us', NULL, 1)` in that order

#### Scenario: Duplicate sets repeat their groups
- **WHEN** `SELECT r, count(*) AS c FROM (VALUES ('eu'), ('us')) AS t(r) GROUP BY GROUPING SETS ((r), (r)) ORDER BY r` is executed
- **THEN** the rows are `('eu', 1)`, `('eu', 1)`, `('us', 1)`, `('us', 1)` in that order

#### Scenario: Nested sets and expressions over missing keys
- **WHEN** `SELECT r, y, count(*) AS c FROM (VALUES ('eu', 2024), ('eu', 2025), ('us', 2024)) AS t(r, y) GROUP BY GROUPING SETS (r, ROLLUP (y)) ORDER BY r, y, c` and `SELECT r || '!' AS e, count(*) AS c FROM (VALUES ('eu'), ('us')) AS t(r) GROUP BY GROUPING SETS ((r), ()) ORDER BY e` are executed
- **THEN** the first returns `('eu', NULL, 2)`, `('us', NULL, 1)`, `(NULL, 2024, 2)`, `(NULL, 2025, 1)`, `(NULL, NULL, 3)` in that order; the second `('eu!', 1)`, `('us!', 1)`, `(NULL, 2)` in that order

#### Scenario: Nested lists
- **WHEN** `SELECT r, y, count(*) AS c FROM (VALUES ('eu', 2024), ('us', 2024)) AS t(r, y) GROUP BY GROUPING SETS (((r, y)), (r, (y)), ((r))) ORDER BY r, y` and `SELECT count(*) FROM (VALUES (1)) AS t(r) GROUP BY (r, ())` are executed
- **THEN** the first returns `('eu', 2024, 1)`, `('eu', 2024, 1)`, `('eu', NULL, 1)`, `('us', 2024, 1)`, `('us', 2024, 1)`, `('us', NULL, 1)` in that order; the second fails with category `syntax`

#### Scenario: Columns outside every set
- **WHEN** `SELECT r, n FROM (VALUES ('eu', 1)) AS t(r, n) GROUP BY ROLLUP (r)` is executed
- **THEN** it fails with category `binding` and a message containing `n` and `GROUP BY`

#### Scenario: Too many grouping sets
- **WHEN** `SELECT count(*) FROM (VALUES (1)) AS t(n) GROUP BY CUBE (n, n, n, n, n, n, n, n, n, n, n, n, n)`, `SELECT count(*) FROM (VALUES (1)) AS t(n) GROUP BY CUBE (n, n, n, n, n, n), CUBE (n, n, n, n, n, n), ROLLUP (n)` and `SELECT count(*) AS c FROM (SELECT count(*) FROM (VALUES (1)) AS t(n) GROUP BY CUBE (n, n, n, n, n, n, n, n, n, n, n, n)) AS g` are executed
- **THEN** the first two fail with category `binding` and a message containing `4096`, and the third returns `(4096)`

#### Scenario: The words stay names
- **WHEN** `SELECT rollup, cube, count(*) AS c FROM (VALUES (1, 2), (1, 2)) AS t(rollup, cube) GROUP BY rollup, cube` is executed
- **THEN** the only row is `(1, 2, 2)`

### Requirement: ROLLUP and CUBE
`ROLLUP (e1, e2, ..., en)` SHALL be the grouping sets `(e1, ..., en)`,
`(e1, ..., en-1)`, ..., `(e1)`, `()`: subtotals from the right and a grand
total. `CUBE (e1, ..., en)` SHALL be every subset of its items (2^n sets).
An item of either is a key or a parenthesized list of keys that is kept
together (`ROLLUP ((r, y))` is the sets `(r, y)` and `()`).

#### Scenario: ROLLUP gives subtotals and a grand total
- **WHEN** `SELECT r, y, sum(n) AS s FROM (VALUES ('eu', 2024, 10), ('eu', 2025, 20), ('us', 2024, 5)) AS t(r, y, n) GROUP BY ROLLUP (r, y) ORDER BY r NULLS FIRST, y NULLS FIRST` is executed
- **THEN** the rows are `(NULL, NULL, 35)`, `('eu', NULL, 30)`, `('eu', 2024, 10)`, `('eu', 2025, 20)`, `('us', NULL, 5)`, `('us', 2024, 5)` in that order

#### Scenario: CUBE gives every combination
- **WHEN** `SELECT r, y, sum(n) AS s FROM (VALUES ('eu', 2024, 10), ('eu', 2025, 20), ('us', 2024, 5)) AS t(r, y, n) GROUP BY CUBE (r, y) ORDER BY r, y` is executed
- **THEN** the rows are `('eu', 2024, 10)`, `('eu', 2025, 20)`, `('eu', NULL, 30)`, `('us', 2024, 5)`, `('us', NULL, 5)`, `(NULL, 2024, 15)`, `(NULL, 2025, 20)`, `(NULL, NULL, 35)` in that order

#### Scenario: Composite items and expressions
- **WHEN** `SELECT r, y, count(*) AS c FROM (VALUES ('eu', 2024), ('eu', 2025), ('us', 2024)) AS t(r, y) GROUP BY ROLLUP ((r, y)) ORDER BY r, y` and `SELECT x % 2 AS p, count(*) AS c FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY ROLLUP (x % 2) ORDER BY p` are executed
- **THEN** the first returns `('eu', 2024, 1)`, `('eu', 2025, 1)`, `('us', 2024, 1)`, `(NULL, NULL, 3)` in that order; the second `(0, 1)`, `(1, 2)`, `(NULL, 3)` in that order

### Requirement: grouping()
`grouping(key, ...)` SHALL return an `INTEGER`: for each argument, from the
most significant bit of the result to the least, 1 when that key is not in
the grouping set of the row and 0 when it is. So it tells a subtotal's NULL
from a NULL in the data. Each argument SHALL be an expression identical to a
`GROUP BY` key (as in "Grouped queries"); any other argument SHALL fail with
category `binding` and a message containing `grouping` and `GROUP BY`. It
takes 1 to 31 arguments; more fail with category `binding` and a message
containing `31`. The type and the limit follow PostgreSQL 18 (tested);
DuckDB 2.0.1 returns `BIGINT` (tested).

`grouping()` SHALL be allowed where aggregate calls are allowed (the select
list, `HAVING`, `ORDER BY`, and the arguments and keys of window functions
of a grouped query) and SHALL fail with category `binding` where they are
not: in `WHERE` (message containing `WHERE`), inside an aggregate's
arguments or `FILTER` (message containing `nested` or `FILTER`), with
`OVER` (message containing `grouping`), and in a query without `GROUP BY`
(message containing `grouping` and `GROUP BY`). Under a `GROUP BY` without
grouping sets it SHALL return 0.

#### Scenario: Subtotals tell their NULL apart
- **WHEN** `SELECT r, grouping(r) AS g, sum(n) AS s FROM (VALUES ('eu', 10), (NULL, 1)) AS t(r, n) GROUP BY ROLLUP (r) ORDER BY g, r` is executed
- **THEN** the rows are `('eu', 0, 10)`, `(NULL, 0, 1)`, `(NULL, 1, 11)` in that order

#### Scenario: Several arguments form a bit mask
- **WHEN** `SELECT r, y, grouping(r, y) AS g, typeof(grouping(r, y)) AS t FROM (VALUES ('eu', 2024)) AS t(r, y) GROUP BY CUBE (r, y) ORDER BY g` is executed
- **THEN** the rows are `('eu', 2024, 0, 'INTEGER')`, `('eu', NULL, 1, 'INTEGER')`, `(NULL, 2024, 2, 'INTEGER')`, `(NULL, NULL, 3, 'INTEGER')` in that order

#### Scenario: grouping() in HAVING, ORDER BY and window functions
- **WHEN** `SELECT r, sum(n) AS s FROM (VALUES ('eu', 10), ('us', 5)) AS t(r, n) GROUP BY ROLLUP (r) HAVING grouping(r) = 1` and `SELECT r, sum(n) AS s, rank() OVER (ORDER BY grouping(r), sum(n) DESC) AS k FROM (VALUES ('eu', 10), ('us', 5), ('eu', 1)) AS t(r, n) GROUP BY ROLLUP (r) ORDER BY k` are executed
- **THEN** the first returns the single row `(NULL, 15)`; the second `('eu', 11, 1)`, `('us', 5, 2)`, `(NULL, 16, 3)` in that order

#### Scenario: grouping() under a plain GROUP BY
- **WHEN** `SELECT x, grouping(x) AS g FROM (VALUES (1), (NULL)) AS t(x) GROUP BY x ORDER BY x` is executed
- **THEN** the rows are `(1, 0)`, `(NULL, 0)` in that order

#### Scenario: Misplaced grouping()
- **WHEN** `SELECT grouping(n) FROM (VALUES ('eu', 1)) AS t(r, n) GROUP BY r`, `SELECT grouping(r) FROM (VALUES ('eu')) AS t(r)`, `SELECT r FROM (VALUES ('eu')) AS t(r) WHERE grouping(r) = 0 GROUP BY r`, `SELECT sum(grouping(r)) FROM (VALUES ('eu')) AS t(r) GROUP BY r`, `SELECT grouping(r) OVER () FROM (VALUES ('eu')) AS t(r) GROUP BY r` and `SELECT grouping(x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x) FROM (VALUES (1)) AS t(x) GROUP BY x` are executed
- **THEN** each fails with category `binding`; the messages contain `grouping` and `GROUP BY`; `grouping` and `GROUP BY`; `WHERE`; `nested`; `grouping`; and `31` respectively

### Requirement: Aggregate FILTER
An aggregate call SHALL accept `FILTER (WHERE condition)` after its
closing parenthesis (and before `OVER`). The aggregate SHALL then see only
the rows for which the condition is `true`; NULL and `false` exclude a
row. All other rules of the aggregate (NULL arguments, `DISTINCT`, the
result over no rows) SHALL apply to the remaining rows. `count(*)` counts
them. Over a group in which no row passes, an aggregate SHALL return what it
returns over no rows (`count` 0, the others NULL). This holds for built-in
aggregates, for aggregates from extensions (their `update` sees only the
remaining rows), and for aggregate window functions, whose frames keep their
rows but whose aggregate sees only the rows of the frame that pass.

The condition SHALL be `BOOLEAN` (a NULL literal is one); any other type
fails with category `type` and a message containing `FILTER` and
`BOOLEAN`, as in PostgreSQL 18 (DuckDB 2.0.1 accepts `FILTER (WHERE 1)`;
both tested). It is evaluated per input row over the input columns, like
the aggregate's arguments, so an aggregate, `grouping()` or window function
inside it SHALL fail with category `binding` and a message containing
`FILTER`. `FILTER` on a function that is not an aggregate (a scalar function,
or a window function such as `row_number`) SHALL fail with category
`binding` and a message containing `FILTER` and the function's name.
Calls that differ only in their `FILTER` are different calls. `filter` stays
a name: it starts the clause only before `(`. A result column is named after
the call as written, `FILTER` clause included.

#### Scenario: Conditional aggregates over one group
- **WHEN** `SELECT count(*) FILTER (WHERE n > 5) AS big, sum(n) FILTER (WHERE r = 'eu') AS eu, count(*) FILTER (WHERE NULL) AS none, avg(n) FILTER (WHERE false) AS a FROM (VALUES ('eu', 10), ('eu', 20), ('us', 5), (NULL, 1)) AS t(r, n)` is executed
- **THEN** the only row is `(2, 30, 0, NULL)`

#### Scenario: FILTER per group and with DISTINCT
- **WHEN** `SELECT r, count(*) FILTER (WHERE n > 5) AS big, count(DISTINCT n) FILTER (WHERE n < 20) AS d FROM (VALUES ('eu', 10), ('eu', 20), ('eu', 10), ('us', 5)) AS t(r, n) GROUP BY r ORDER BY r` is executed
- **THEN** the rows are `('eu', 3, 1)`, `('us', 0, 1)` in that order

#### Scenario: FILTER in window functions
- **WHEN** `SELECT n, sum(n) FILTER (WHERE n % 2 = 0) OVER (ORDER BY n) AS s FROM (VALUES (1), (2), (3), (4)) AS t(n) ORDER BY n` and `SELECT n, count(*) FILTER (WHERE n > 1) OVER (ORDER BY n ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS c FROM (VALUES (1), (2), (3), (4)) AS t(n) ORDER BY n` are executed
- **THEN** the first returns `(1, NULL)`, `(2, 2)`, `(3, 2)`, `(4, 6)` in that order; the second `(1, 1)`, `(2, 2)`, `(3, 3)`, `(4, 2)` in that order

#### Scenario: FILTER on aggregates from extensions
- **WHEN** the test extension is loaded and `SELECT longest(s) FILTER (WHERE k = 1) AS l, null_count(s) FILTER (WHERE k = 1) AS n FROM (VALUES (1, 'ab'), (1, NULL), (2, 'zzz')) AS t(k, s)` is executed
- **THEN** the only row is `('ab', 1)`

#### Scenario: Column names and the word filter
- **WHEN** `SELECT count(*) FILTER (WHERE x > 1), count(*) filter FROM (VALUES (1), (2)) AS t(x)` is executed
- **THEN** the result columns are named `count(*) FILTER (WHERE x > 1)` and `filter`, and the only row is `(1, 2)`

#### Scenario: Invalid FILTER
- **WHEN** `SELECT count(*) FILTER (WHERE 1) FROM (VALUES (1)) AS t(x)`, `SELECT abs(x) FILTER (WHERE x > 1) FROM (VALUES (1)) AS t(x)`, `SELECT row_number() FILTER (WHERE x > 1) OVER () FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) FILTER (WHERE count(*) > 1) FROM (VALUES (1)) AS t(x)` and `SELECT sum(x) FILTER (WHERE row_number() OVER () > 1) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first fails with category `type` and a message containing `FILTER` and `BOOLEAN`; the others with category `binding` and messages containing `FILTER` and `abs`, `FILTER` and `row_number`, `FILTER`, and `FILTER` respectively

### Requirement: GROUP BY ALL
`GROUP BY ALL` SHALL group by every select-list item that references a
column of the query's `FROM` (after `*` is expanded) and contains no
aggregate call, window function or `grouping()`, in select-list order. This
is DuckDB's rule (tested); PostgreSQL 18 has no `GROUP BY ALL` (tested). Items
that reference no such column (constants, outer references) are not keys.
Without any key, the query SHALL behave as if it had no `GROUP BY`: grouped
into one group if it has an aggregate or `HAVING`, not grouped otherwise
(DuckDB 2.0.1 and ClickHouse, tested). `HAVING`, `ORDER BY` and window
functions see only these keys, so a column that only they use fails as in
"Grouped queries"; ClickHouse does the same, while DuckDB 2.0.1 adds such a
column to the keys (both tested). `GROUP BY ALL` SHALL stand alone: another
element after it (`GROUP BY ALL, a`, `GROUP BY ALL ROLLUP (a)`) fails with
category `syntax`.

#### Scenario: Keys from the select list
- **WHEN** `SELECT r, y, sum(n) AS s FROM (VALUES ('eu', 2024, 10), ('eu', 2025, 20), ('eu', 2024, 1)) AS t(r, y, n) GROUP BY ALL ORDER BY r, y`, `SELECT upper(r) AS u, count(*) AS c FROM (VALUES ('eu'), ('us'), ('eu')) AS t(r) GROUP BY ALL ORDER BY u` and `SELECT *, count(*) AS c FROM (VALUES (1, 'a'), (1, 'a'), (2, 'b')) AS t(x, y) GROUP BY ALL ORDER BY x` are executed
- **THEN** the first returns `('eu', 2024, 11)`, `('eu', 2025, 20)` in that order; the second `('EU', 2)`, `('US', 1)` in that order; the third `(1, 'a', 2)`, `(2, 'b', 1)` in that order

#### Scenario: No keys
- **WHEN** `SELECT 1 AS one, count(*) AS c FROM (VALUES (1), (2)) AS t(x) GROUP BY ALL` and `SELECT 1 AS one FROM (VALUES (1), (2)) AS t(x) GROUP BY ALL` are executed
- **THEN** the first returns the single row `(1, 2)`; the second `(1)`, `(1)`

#### Scenario: Columns only HAVING uses
- **WHEN** `SELECT r, sum(n) AS s FROM (VALUES ('eu', 2024, 10)) AS t(r, y, n) GROUP BY ALL HAVING y > 2000` and `SELECT r, sum(n) + y FROM (VALUES ('eu', 2024, 10)) AS t(r, y, n) GROUP BY ALL` are executed
- **THEN** each fails with category `binding` and a message containing `y` and `GROUP BY`

#### Scenario: GROUP BY ALL stands alone
- **WHEN** `SELECT r FROM (VALUES ('eu')) AS t(r) GROUP BY ALL, r` and `SELECT r FROM (VALUES ('eu')) AS t(r) GROUP BY ALL r` are executed
- **THEN** each fails with category `syntax`

### Requirement: ORDER BY ALL
`ORDER BY ALL [ASC | DESC] [NULLS FIRST | NULLS LAST]` SHALL sort by every
output column from left to right, each with the given direction and NULL
placement (by default as in "ORDER BY"), as DuckDB 2.0.1 does (tested;
PostgreSQL 18 has no `ORDER BY ALL`, tested). It SHALL work wherever `ORDER
BY` does: after `SELECT` (`DISTINCT` and grouped ones included), `VALUES`, a
set operation and a parenthesized query. It SHALL stand alone: another key
after it fails with category `syntax`.

#### Scenario: All columns from left to right
- **WHEN** `SELECT x, y FROM (VALUES (2, 'a'), (1, 'b'), (1, 'a'), (NULL, 'c')) AS t(x, y) ORDER BY ALL`, the same query with `ORDER BY ALL DESC`, and with `ORDER BY ALL NULLS FIRST` are executed
- **THEN** the first returns `(1, 'a')`, `(1, 'b')`, `(2, 'a')`, `(NULL, 'c')` in that order; the second `(2, 'a')`, `(1, 'b')`, `(1, 'a')`, `(NULL, 'c')` in that order; the third `(NULL, 'c')`, `(1, 'a')`, `(1, 'b')`, `(2, 'a')` in that order

#### Scenario: VALUES, set operations and grouped queries
- **WHEN** `VALUES (2, 'b'), (1, 'z'), (2, 'a') ORDER BY ALL`, `SELECT 2 AS a UNION SELECT 1 UNION SELECT 3 ORDER BY ALL DESC LIMIT 2` and `SELECT x % 2 AS p, sum(x) AS s FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY ALL ORDER BY ALL` are executed
- **THEN** the first returns `(1, 'z')`, `(2, 'a')`, `(2, 'b')` in that order; the second `(3)`, `(2)` in that order; the third `(0, 2)`, `(1, 4)` in that order

#### Scenario: ORDER BY ALL stands alone
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) ORDER BY ALL, x` is executed
- **THEN** it fails with category `syntax`

### Requirement: Grouping extensions in subqueries
The grouping extensions SHALL work in subqueries: grouping sets,
`grouping()`, `FILTER`, `GROUP BY ALL` and `ORDER BY ALL` in derived tables, CTEs, and scalar, `IN`, `EXISTS` and
quantified subqueries, correlated ones and `LATERAL` inputs included, with
the results the same query gives on its own for each outer row. An empty
grouping set in a correlated subquery SHALL return its row also for an
outer row that no inner row matches. An aggregate whose arguments and
`FILTER` condition reference only columns of queries around the subquery
is an outer aggregate (see "Outer aggregates"); the `FILTER` condition
counts like its arguments, as in PostgreSQL 18 (tested).

#### Scenario: ROLLUP in a LATERAL input
- **WHEN** `SELECT o.x, l.k, l.c FROM (VALUES (1), (2)) AS o(x), LATERAL (SELECT k, count(*) AS c FROM (VALUES (1, 'a'), (1, 'b')) AS i(x, k) WHERE i.x = o.x GROUP BY ROLLUP (k)) AS l ORDER BY o.x, l.k` is executed
- **THEN** the rows are `(1, 'a', 1)`, `(1, 'b', 1)`, `(1, NULL, 2)`, `(2, NULL, 0)` in that order

#### Scenario: FILTER in a correlated subquery and in an outer aggregate
- **WHEN** `SELECT x, (SELECT count(*) FILTER (WHERE k > 1) FROM (VALUES (1, 1), (1, 2), (1, 3)) AS i(x, k) WHERE i.x = o.x) AS c FROM (VALUES (1), (2)) AS o(x) ORDER BY x` and `SELECT (SELECT count(*) FILTER (WHERE o.x > 1)) AS c FROM (VALUES (1), (2), (3)) AS o(x)` are executed
- **THEN** the first returns `(1, 2)`, `(2, 0)` in that order; the second the single row `(2)`

#### Scenario: Grouping sets in a scalar subquery and a CTE
- **WHEN** `SELECT x, (SELECT count(*) FROM (VALUES (1), (1)) AS i(k) WHERE k = o.x GROUP BY GROUPING SETS ((), (k)) ORDER BY 1 LIMIT 1) AS c FROM (VALUES (1), (2)) AS o(x) ORDER BY x` and `WITH s AS (SELECT r, sum(n) AS t FROM (VALUES ('eu', 10), ('us', 5)) AS v(r, n) GROUP BY ROLLUP (r)) SELECT * FROM s WHERE r IS NULL` are executed
- **THEN** the first returns `(1, 2)`, `(2, 0)` in that order; the second the single row `(NULL, 15)`
