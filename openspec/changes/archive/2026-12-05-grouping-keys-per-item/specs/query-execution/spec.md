## MODIFIED Requirements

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

Each key SHALL belong to a select-list item where it can: a `GROUP BY`
item given as a position or a select-list alias is the key of that
select-list item; an item given as an expression equal to the expression
of a select-list item is the key of the first such item (as in PostgreSQL
18, tested); any other expression is a key of its own. `GROUP BY` items
that resolve to the same select-list item, or to equal expressions
belonging to no select-list item, SHALL be one key. So the same expression
can be several keys: in `SELECT g AS a1, g AS a2 ... GROUP BY a1, ROLLUP
(a2)` the keys are `a1` and `a2`, and in the set `(a1)` the item `a2` is
NULL, as in PostgreSQL 18 and DuckDB 2.0.1 (tested). Under a `GROUP BY`
without grouping sets this makes no difference.

A select-list item that is a key SHALL be NULL in a row whose set leaves
its key out. Every other expression (another select-list item, `HAVING`,
`ORDER BY`, the arguments and keys of window functions) that contains a
part equal to one or more keys SHALL see that part's value when at least
one of those keys is in the row's set, and NULL only when all of them are
outside it. PostgreSQL 18 instead takes the key of the first select-list
item equal to the part, and DuckDB 2.0.1 the key bound last (both
tested); in `SELECT g AS a1, g AS a2, g * 10 AS h ... GROUP BY ROLLUP
(a2, a1)` both return `h` as NULL in the set `(a2)`, where scratchdb
returns `g * 10`. scratchdb's rule does not depend on the order of the
items, and it agrees with `grouping()` in all three databases.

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

#### Scenario: Equal keys through different aliases and positions
- **WHEN** `SELECT g AS alias1, g AS alias2 FROM (VALUES (1), (2), (3)) AS t(g) GROUP BY alias1, ROLLUP (alias2) ORDER BY alias1, alias2`, `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY 1, ROLLUP (2) ORDER BY 1, 2` and `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY CUBE (a1, a2) ORDER BY 1, 2` are executed
- **THEN** the first returns `(1, 1)`, `(1, NULL)`, `(2, 2)`, `(2, NULL)`, `(3, 3)`, `(3, NULL)` in that order; the second `(1, 1, 2)`, `(1, NULL, 2)`, `(2, 2, 1)`, `(2, NULL, 1)` in that order; the third `(1, 1, 2)`, `(1, NULL, 2)`, `(2, 2, 1)`, `(2, NULL, 1)`, `(NULL, 1, 2)`, `(NULL, 2, 1)`, `(NULL, NULL, 3)` in that order

#### Scenario: An expression key belongs to the first equal select-list item
- **WHEN** `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY g, ROLLUP (a2) ORDER BY 1, 2` and `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY a1, ROLLUP (g) ORDER BY 1, 2, 3` are executed
- **THEN** the first returns `(1, 1, 2)`, `(1, NULL, 2)`, `(2, 2, 1)`, `(2, NULL, 1)` in that order; the second (where `g` is the key of `a1`, so `a2` is no key) `(1, 1, 2)`, `(1, 1, 2)`, `(2, 2, 1)`, `(2, 2, 1)` in that order

#### Scenario: Other expressions see a value while an equal key is in the set
- **WHEN** `SELECT g AS a1, g AS a2, g * 10 AS h, g AS a3 FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY ROLLUP (a2, a1) ORDER BY 2, 1` and `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY ROLLUP (a1, a2) HAVING g IS NULL` are executed
- **THEN** the first returns `(1, 1, 10, 1)`, `(NULL, 1, 10, 1)`, `(2, 2, 20, 2)`, `(NULL, 2, 20, 2)`, `(NULL, NULL, NULL, NULL)` in that order; the second the single row `(NULL, NULL, 3)`

#### Scenario: Equal keys from different aliases under a plain GROUP BY
- **WHEN** `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (NULL)) AS t(g) GROUP BY a1, a2 ORDER BY 1` is executed
- **THEN** the rows are `(1, 1, 2)`, `(NULL, NULL, 1)` in that order

### Requirement: grouping()
`grouping(key, ...)` SHALL return an `INTEGER`: for each argument, from the
most significant bit of the result to the least, 1 when that key is not in
the grouping set of the row and 0 when it is. So it tells a subtotal's NULL
from a NULL in the data. Each argument SHALL be an expression identical to a
`GROUP BY` key (as in "Grouped queries"); any other argument SHALL fail with
category `binding` and a message containing `grouping` and `GROUP BY`. It
takes 1 to 31 arguments; more fail with category `binding` and a message
containing `31`. The type and the limit follow PostgreSQL 18 (tested);
DuckDB 2.0.1 returns `BIGINT` (tested). When an argument is equal to
several keys (the same expression as the keys of different select-list
items, see "Grouping sets"), its bit SHALL be 1 only when all of those
keys are outside the row's set, as in PostgreSQL 18 (tested). An argument
is an expression over the input columns; a select-list alias is no
argument, as in PostgreSQL 18 (DuckDB 2.0.1 accepts one; both tested).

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

#### Scenario: grouping() of an expression that is several keys
- **WHEN** `SELECT g AS a1, g AS a2, grouping(g) AS gg FROM (VALUES (1), (2)) AS t(g) GROUP BY ROLLUP (a2, a1) ORDER BY 2, 1` and `SELECT g AS a1, g AS a2, grouping(g, g) AS gg FROM (VALUES (1)) AS t(g) GROUP BY ROLLUP (a1, a2) ORDER BY 3, 2` are executed
- **THEN** the first returns `(1, 1, 0)`, `(NULL, 1, 0)`, `(2, 2, 0)`, `(NULL, 2, 0)`, `(NULL, NULL, 1)` in that order; the second `(1, 1, 0)`, `(1, NULL, 0)`, `(NULL, NULL, 3)` in that order

#### Scenario: grouping() under a plain GROUP BY
- **WHEN** `SELECT x, grouping(x) AS g FROM (VALUES (1), (NULL)) AS t(x) GROUP BY x ORDER BY x` is executed
- **THEN** the rows are `(1, 0)`, `(NULL, 0)` in that order

#### Scenario: Misplaced grouping()
- **WHEN** `SELECT grouping(n) FROM (VALUES ('eu', 1)) AS t(r, n) GROUP BY r`, `SELECT grouping(r) FROM (VALUES ('eu')) AS t(r)`, `SELECT r FROM (VALUES ('eu')) AS t(r) WHERE grouping(r) = 0 GROUP BY r`, `SELECT sum(grouping(r)) FROM (VALUES ('eu')) AS t(r) GROUP BY r`, `SELECT grouping(r) OVER () FROM (VALUES ('eu')) AS t(r) GROUP BY r` and `SELECT grouping(x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x) FROM (VALUES (1)) AS t(x) GROUP BY x` are executed
- **THEN** each fails with category `binding`; the messages contain `grouping` and `GROUP BY`; `grouping` and `GROUP BY`; `WHERE`; `nested`; `grouping`; and `31` respectively
