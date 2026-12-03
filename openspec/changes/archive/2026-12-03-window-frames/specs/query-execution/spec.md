## ADDED Requirements

### Requirement: Window frames
A window SHALL accept a frame clause at its end, after its `ORDER BY` or in
place of it:

```
frame: {ROWS | RANGE | GROUPS} {start | BETWEEN start AND end} [exclusion]
bound: UNBOUNDED PRECEDING | n PRECEDING | CURRENT ROW | n FOLLOWING | UNBOUNDED FOLLOWING
```

For every row the frame SHALL be the rows of its partition, in window
order, from the start bound through the end bound. The short form `start`
SHALL mean `BETWEEN start AND CURRENT ROW`. `exclusion` is described in
"Frame exclusion". The modes differ in what they count:
- `ROWS`: `n PRECEDING`/`FOLLOWING` is the row `n` rows before or after
  the current row, and `CURRENT ROW` is the current row itself.
- `GROUPS`: `n PRECEDING`/`FOLLOWING` is the first row (for a start) or
  the last row (for an end) of the peer group `n` groups before or after
  the current row's peer group, and `CURRENT ROW` is the current row's
  first peer (start) or last peer (end).
- `RANGE`: `CURRENT ROW` is the same as in `GROUPS`. `n PRECEDING` and `n
  FOLLOWING` are rows whose window `ORDER BY` key `k` lies between `x - n`
  and `x + n` for the current row's key `x`. Ascending order looks at
  smaller values for `PRECEDING`, descending order at larger ones. A
  bound that would overflow the key's type SHALL include every row in
  that direction, as in PostgreSQL (tested; DuckDB fails with an overflow
  error). A row with a NULL key SHALL have its NULL peers as the bound,
  and NULL keys are never within an offset of a non-NULL key, as in
  PostgreSQL and DuckDB (tested).

`UNBOUNDED PRECEDING` and `UNBOUNDED FOLLOWING` SHALL be the first and
last row of the partition. Bounds beyond the partition SHALL be clipped to
it, and a start after the end gives an empty frame. Without a window
`ORDER BY`, all rows are peers, and `ROWS` counts rows in an unspecified
order.

An offset `n` SHALL be a constant expression, as in PostgreSQL and the SQL
standard; DuckDB also allows column references (tested, decided
2026-12-03):
- It SHALL NOT reference columns. A column reference SHALL fail with
  category `binding` and a message containing `constant`. An aggregate or
  window function in it SHALL fail with category `binding`. An
  uncorrelated subquery is allowed and evaluated once, as in PostgreSQL
  and DuckDB (tested).
- For `ROWS` and `GROUPS` it SHALL be a number converted as by `CAST(n AS
  BIGINT)`, as `LIMIT` values are (`ROWS 1.5 PRECEDING` is `ROWS 2
  PRECEDING`, as in PostgreSQL and DuckDB, tested).
- For `RANGE` it SHALL be a number. It is added to and subtracted from
  the key as by `+` and `-`, without overflow errors. A decimal offset
  over an integer key is allowed, as in DuckDB; PostgreSQL refuses it
  (tested). A quoted literal adapts to the key's type.
- Evaluated once when the query starts, a negative offset SHALL fail with
  category `execution` and a message containing `negative`. A NULL offset
  SHALL fail with category `execution` and a message containing `NULL`.
  A NaN offset SHALL fail with category `execution`.

These frames SHALL fail with category `syntax`, as in PostgreSQL and DuckDB
(tested):
- a start of `UNBOUNDED FOLLOWING`;
- an end of `UNBOUNDED PRECEDING`;
- a start of `CURRENT ROW` with an end of `n PRECEDING`;
- a start of `n FOLLOWING` with an end of `CURRENT ROW` or `n PRECEDING`.

Each message contains `frame`. `RANGE` with an offset SHALL need exactly
one window `ORDER BY` key, of a numeric type: otherwise it fails with
category `binding` and a message containing `RANGE` and `ORDER BY`, or, for
a key of another type, with category `type` and a message containing
`RANGE`. `GROUPS` SHALL need a window `ORDER BY`, as in PostgreSQL (DuckDB
treats all rows as peers, tested): without one it fails with category
`binding` and a message containing `GROUPS` and `ORDER BY`. `RANGE` and
`ROWS` with only `UNBOUNDED` and `CURRENT ROW` bounds SHALL work with any
window order, including none.

#### Scenario: ROWS frames
- **WHEN** `SELECT i, sum(i) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS a, sum(i) OVER (ORDER BY i ROWS 1 PRECEDING) AS b, sum(i) OVER (ORDER BY i ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) AS c, count(*) OVER (ORDER BY i ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING) AS d FROM (VALUES (1), (2), (3), (4)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 3, 1, 10, 2)`, `(2, 6, 3, 9, 2)`, `(3, 9, 5, 7, 1)`, `(4, 7, 7, 4, 0)` in that order

#### Scenario: Frames within partitions
- **WHEN** `SELECT i, sum(i) OVER (PARTITION BY i % 2 ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS s FROM (VALUES (1), (2), (3), (4), (5)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 4)`, `(2, 6)`, `(3, 9)`, `(4, 6)`, `(5, 8)` in that order

#### Scenario: Empty frames
- **WHEN** `SELECT i, sum(i) OVER (ORDER BY i ROWS BETWEEN 2 FOLLOWING AND 1 FOLLOWING) AS s, count(*) OVER (ORDER BY i ROWS BETWEEN 2 FOLLOWING AND 1 FOLLOWING) AS n FROM (VALUES (1), (2), (3)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, NULL, 0)`, `(2, NULL, 0)`, `(3, NULL, 0)` in that order

#### Scenario: RANGE frames with peers and NULLs
- **WHEN** `SELECT x, count(*) OVER (ORDER BY x RANGE BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS a, sum(x) OVER (ORDER BY x DESC RANGE BETWEEN CURRENT ROW AND 2 FOLLOWING) AS b, count(*) OVER (ORDER BY x RANGE CURRENT ROW) AS c FROM (VALUES (1), (2), (2), (4), (NULL)) AS t(x) ORDER BY x, a` and `SELECT x, sum(i) OVER (ORDER BY x RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS a FROM (VALUES (1, 1), (2, 2), (3, 2), (4, 4), (5, NULL)) AS t(i, x) ORDER BY i` are executed
- **THEN** the first returns `(1, 3, 1, 1)`, `(2, 3, 5, 2)`, `(2, 3, 5, 2)`, `(4, 1, 8, 1)`, `(NULL, 1, NULL, 1)`; the second `(1, NULL)`, `(2, 1)`, `(2, 1)`, `(4, 6)`, `(NULL, 15)`, each in that order

#### Scenario: RANGE offsets of other types and at the edges
- **WHEN** `SELECT x, sum(x) OVER (ORDER BY x RANGE BETWEEN 0.5 PRECEDING AND 0.5 FOLLOWING) AS a, count(*) OVER (ORDER BY x RANGE '1' PRECEDING) AS b FROM (VALUES (1), (2), (2)) AS t(x) ORDER BY x` and `SELECT x, sum(x) OVER (ORDER BY x RANGE BETWEEN 9223372036854775807 PRECEDING AND 9223372036854775807 FOLLOWING) AS b, count(*) OVER (ORDER BY x DESC RANGE BETWEEN 9223372036854775807 PRECEDING AND CURRENT ROW) AS c FROM (VALUES (-9223372036854775807), (2), (9223372036854775806)) AS t(x) ORDER BY x` are executed
- **THEN** the first returns `(1, 1, 1)`, `(2, 4, 3)`, `(2, 4, 3)`; the second `(-9223372036854775807, -9223372036854775807, 1)`, `(2, 9223372036854775808, 2)`, `(9223372036854775806, 9223372036854775808, 1)`, each in that order

#### Scenario: RANGE over doubles
- **WHEN** over `testdata/nan.parquet` (`(id, d)`: `(1, 1.5)`, `(2, NaN)`, `(3, NULL)`), `SELECT x, count(*) OVER (ORDER BY y RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) AS n FROM (SELECT t.x, CASE WHEN t.x = 3 THEN p.d ELSE CAST(t.x AS DOUBLE) / 2 + 1 END AS y FROM (VALUES (1), (2), (3)) AS t(x), 'testdata/nan.parquet' AS p WHERE p.id = 2) AS s ORDER BY x` is executed (keys 1.5, 2.0 and NaN)
- **THEN** the rows are `(1, 1)`, `(2, 2)`, `(3, 1)` in that order

#### Scenario: GROUPS frames
- **WHEN** `SELECT x, sum(i) OVER (ORDER BY x GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW) AS a, count(*) OVER (ORDER BY x GROUPS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING) AS b FROM (VALUES (1, 1), (2, 2), (3, 2), (4, 4), (5, NULL)) AS t(i, x) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, 4)`, `(2, 6, 2)`, `(2, 6, 2)`, `(4, 9, 1)`, `(NULL, 9, 0)` in that order

#### Scenario: Frames without a window order
- **WHEN** `SELECT x, sum(x) OVER (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS a, sum(x) OVER (RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS b FROM (VALUES (1), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 3, 3)`, `(2, 3, 3)` in that order

#### Scenario: Frames in a LATERAL derived table
- **WHEN** `SELECT l.x, s.v FROM (VALUES (1), (2)) AS l(x), LATERAL (SELECT sum(y) OVER (ORDER BY y ROWS 1 PRECEDING) AS v FROM (VALUES (1), (2), (3)) AS i(y) WHERE i.y > l.x) AS s ORDER BY 1, 2` is executed
- **THEN** the rows are `(1, 2)`, `(1, 5)`, `(2, 3)` in that order

#### Scenario: Constant offsets
- **WHEN** `SELECT sum(i) OVER (ORDER BY i ROWS 1.5 PRECEDING) AS s FROM (VALUES (1), (2), (3)) AS t(i) ORDER BY s`, `SELECT sum(i) OVER (ORDER BY i ROWS (SELECT 1) PRECEDING) AS s FROM (VALUES (1), (2), (3)) AS t(i) ORDER BY s` and `SELECT sum(i) OVER (ORDER BY i RANGE 1 + 1 PRECEDING) AS s FROM (VALUES (1), (2), (3)) AS t(i) ORDER BY s` are executed
- **THEN** the first returns `(1)`, `(3)`, `(6)`; the second `(1)`, `(3)`, `(5)`; the third `(1)`, `(3)`, `(6)`, each in that order

#### Scenario: Frames are ignored by ranking and offset functions
- **WHEN** `SELECT i, row_number() OVER (ORDER BY i ROWS 1 PRECEDING) AS rn, rank() OVER (ORDER BY i ROWS CURRENT ROW) AS r, lag(i) OVER (ORDER BY i ROWS BETWEEN CURRENT ROW AND CURRENT ROW) AS l, ntile(2) OVER (ORDER BY i ROWS CURRENT ROW) AS n, cume_dist() OVER (ORDER BY i ROWS CURRENT ROW) AS c FROM (VALUES (1), (2)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, 1, NULL, 1, 0.5)`, `(2, 2, 2, 1, 2, 1.0)` in that order

#### Scenario: Frame bounds in the wrong order
- **WHEN** `SELECT sum(i) OVER (ROWS UNBOUNDED FOLLOWING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (ORDER BY i GROUPS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED PRECEDING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (ROWS BETWEEN CURRENT ROW AND 1 PRECEDING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (ROWS BETWEEN 1 FOLLOWING AND CURRENT ROW) FROM (VALUES (1)) AS t(i)` and `SELECT sum(i) OVER (ROWS BETWEEN 1 FOLLOWING AND 1 PRECEDING) FROM (VALUES (1)) AS t(i)` are executed
- **THEN** each fails with category `syntax` and a message containing `frame`

#### Scenario: Offsets that are not constants
- **WHEN** `SELECT sum(i) OVER (ORDER BY i ROWS BETWEEN i PRECEDING AND CURRENT ROW) FROM (VALUES (1)) AS t(i)` and `SELECT sum(i) OVER (ORDER BY i ROWS count(*) PRECEDING) FROM (VALUES (1)) AS t(i)` are executed
- **THEN** each fails with category `binding`; the first message contains `constant`

#### Scenario: Negative, NULL and NaN offsets
- **WHEN** `SELECT sum(i) OVER (ORDER BY i ROWS -1 PRECEDING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (ORDER BY i GROUPS BETWEEN CURRENT ROW AND NULL FOLLOWING) FROM (VALUES (1)) AS t(i)` and `SELECT count(*) OVER (ORDER BY y RANGE (SELECT d FROM 'testdata/nan.parquet' WHERE id = 2) PRECEDING) FROM (VALUES (CAST(1 AS DOUBLE))) AS t(y)` (a NaN offset) are executed
- **THEN** each fails with category `execution`; the messages contain `negative`, `NULL`, and `NaN` respectively

#### Scenario: RANGE and GROUPS need a window order
- **WHEN** `SELECT sum(i) OVER (ORDER BY i, i RANGE 1 PRECEDING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (RANGE 1 PRECEDING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (ORDER BY s RANGE 1 PRECEDING) FROM (VALUES (1, 'a')) AS t(i, s)`, `SELECT sum(i) OVER (ORDER BY i RANGE 'a' PRECEDING) FROM (VALUES (1)) AS t(i)` and `SELECT sum(i) OVER (GROUPS 1 PRECEDING) FROM (VALUES (1)) AS t(i)` are executed
- **THEN** the first two fail with category `binding` and a message containing `RANGE` and `ORDER BY`, the third and fourth with category `type` and a message containing `RANGE`, and the last with category `binding` and a message containing `GROUPS` and `ORDER BY`

### Requirement: Frame exclusion
A frame clause SHALL accept an exclusion at its end, which removes rows from
every row's frame after its bounds are applied:
- `EXCLUDE NO OTHERS`: nothing (the default);
- `EXCLUDE CURRENT ROW`: the current row;
- `EXCLUDE GROUP`: the current row and its peers;
- `EXCLUDE TIES`: the current row's peers, but not the current row.

These SHALL apply in every frame mode, as in PostgreSQL and DuckDB (tested).
An exclusion without a frame clause before it SHALL fail with category
`syntax`, as in both (tested).

#### Scenario: The four exclusions
- **WHEN** `SELECT x, sum(i) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE CURRENT ROW) AS a, sum(i) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE GROUP) AS b, sum(i) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE TIES) AS c, sum(i) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE NO OTHERS) AS d FROM (VALUES (1, 1), (2, 2), (3, 2), (4, 4)) AS t(i, x) ORDER BY i` is executed
- **THEN** the rows are `(1, 9, 9, 10, 10)`, `(2, 8, 5, 7, 10)`, `(2, 7, 5, 8, 10)`, `(4, 6, 6, 10, 10)` in that order

#### Scenario: Excluding the whole frame
- **WHEN** `SELECT i, sum(i) OVER (ORDER BY i ROWS CURRENT ROW EXCLUDE CURRENT ROW) AS a, count(i) OVER (ORDER BY i ROWS CURRENT ROW EXCLUDE CURRENT ROW) AS b, sum(i) OVER (ORDER BY i GROUPS 1 PRECEDING EXCLUDE GROUP) AS c FROM (VALUES (1), (2)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, NULL, 0, NULL)`, `(2, NULL, 0, 1)` in that order

#### Scenario: Exclusion without a frame
- **WHEN** `SELECT sum(i) OVER (ORDER BY i EXCLUDE CURRENT ROW) FROM (VALUES (1)) AS t(i)` is executed
- **THEN** an error with category `syntax` is returned

### Requirement: Value window functions
`first_value(x)`, `last_value(x)` and `nth_value(x, n)` SHALL return the
value of `x` in the first row, the last row, and the `n`-th row (from 1) of
the current row's frame (see "Window frames" and "Frame exclusion"), or
NULL when the frame is empty or has fewer than `n` rows. A NULL value of
`x` in that row is returned as NULL. The result type SHALL be the type of
`x`. With the default frame, `last_value` therefore returns the current
row's last peer, as in PostgreSQL and DuckDB (tested).

`n` SHALL be an expression of an integer type, evaluated per row, as in
PostgreSQL and DuckDB (tested). A NULL `n` gives NULL, and `n < 1` SHALL fail
with category `execution` and a message containing `nth_value`, as in
PostgreSQL (DuckDB returns NULL, tested). A call with a wrong number of
arguments, `*`, `DISTINCT` or `ALL` SHALL fail with category `binding` and a
message containing the function name. An `n` of another type SHALL fail with
category `type` and a message containing `nth_value`. A call without `OVER`
SHALL fail with category `binding` and a message containing the function
name and `OVER`.

#### Scenario: Values over a sliding frame
- **WHEN** `SELECT i, x, first_value(x) OVER w AS f, last_value(x) OVER w AS l, nth_value(x, 2) OVER w AS n FROM (VALUES (1, 'a'), (2, NULL), (3, 'c'), (4, 'd')) AS t(i, x) WINDOW w AS (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) ORDER BY i` is executed
- **THEN** the rows are `(1, 'a', 'a', NULL, NULL)`, `(2, NULL, 'a', 'c', NULL)`, `(3, 'c', NULL, 'd', 'c')`, `(4, 'd', 'c', 'd', 'd')` in that order

#### Scenario: Values over the default frame
- **WHEN** `SELECT i, first_value(i) OVER (ORDER BY x) AS f, last_value(i) OVER (ORDER BY x) AS l, nth_value(i, 3) OVER (ORDER BY x) AS n FROM (VALUES (1, 1), (2, 2), (3, 2), (4, 4)) AS t(i, x) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, 1, NULL)`, `(2, 1, 3, 3)`, `(3, 1, 3, 3)`, `(4, 1, 4, 3)` in that order

#### Scenario: Positions per row, empty frames and exclusions
- **WHEN** `SELECT i, nth_value(i, i) OVER (ORDER BY i ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS a, nth_value(i, NULL) OVER () AS b, first_value(i) OVER (ORDER BY i ROWS BETWEEN 2 FOLLOWING AND 3 FOLLOWING) AS c, first_value(i) OVER (ORDER BY i ROWS 1 PRECEDING EXCLUDE CURRENT ROW) AS d, last_value(i) OVER (ORDER BY i ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE CURRENT ROW) AS e FROM (VALUES (1), (2), (3)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, NULL, 3, NULL, 3)`, `(2, 2, NULL, NULL, 1, 3)`, `(3, 3, NULL, NULL, 2, 2)` in that order

#### Scenario: Value function types
- **WHEN** `SELECT typeof(first_value(x) OVER ()) AS a, typeof(nth_value(s, 1) OVER ()) AS b FROM (VALUES (1.5, 'a')) AS t(x, s)` is executed
- **THEN** the row is `('DECIMAL(2,1)', 'VARCHAR')`

#### Scenario: Wrong value function calls
- **WHEN** `SELECT first_value() OVER ()`, `SELECT last_value(x, 1) OVER () FROM (VALUES (1)) AS t(x)`, `SELECT nth_value(x) OVER () FROM (VALUES (1)) AS t(x)`, `SELECT first_value(DISTINCT x) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT last_value(x) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** each fails with category `binding`; the messages contain `first_value`, `last_value`, `nth_value`, `first_value`, and `last_value` and `OVER` respectively

#### Scenario: Wrong nth_value positions
- **WHEN** `SELECT nth_value(x, 0) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT nth_value(x, 1.5) OVER () FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first fails with category `execution`, the second with category `type`; both messages contain `nth_value`

### Requirement: Distribution window functions
- `ntile(n)` SHALL divide the rows of the partition, in window order, into
  `n` buckets numbered from 1 and return the row's bucket as `BIGINT`. The
  bucket sizes differ by at most one, and the larger buckets come first.
  With more buckets than rows, row `k` gets bucket `k`.
- `percent_rank()` SHALL return `(rank - 1) / (rows in the partition - 1)`
  as `DOUBLE`, or 0 for a partition of one row.
- `cume_dist()` SHALL return the number of rows of the partition up to and
  including the current row's last peer, divided by the number of rows in
  the partition, as `DOUBLE`.

Without a window `ORDER BY` all rows are peers: `percent_rank()` is 0 and
`cume_dist()` is 1. `n` SHALL be an expression of an integer type, evaluated
per row, as in DuckDB (decided 2026-12-03; tested, PostgreSQL takes the value
of the partition's first row). A NULL `n` gives NULL, and `n < 1` SHALL fail
with category `execution` and a message containing `ntile`, as in both
(tested). A call with a wrong number of arguments, `*`, `DISTINCT` or `ALL`
SHALL fail with category `binding` and a message containing the function
name; an `n` of another type SHALL fail with category `type` and a message
containing `ntile`. A call without `OVER` SHALL fail with category
`binding` and a message containing the function name and `OVER`.

#### Scenario: ntile
- **WHEN** `SELECT i, ntile(2) OVER (ORDER BY i) AS a, ntile(4) OVER (ORDER BY i) AS b, ntile(10) OVER (ORDER BY i) AS c, ntile(i) OVER (ORDER BY i) AS d FROM (VALUES (1), (2), (3), (4), (5)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, 1, 1, 1)`, `(2, 1, 1, 2, 1)`, `(3, 1, 2, 3, 2)`, `(4, 2, 3, 4, 3)`, `(5, 2, 4, 5, 5)` in that order

#### Scenario: percent_rank and cume_dist
- **WHEN** `SELECT x, percent_rank() OVER (ORDER BY x) AS p, cume_dist() OVER (ORDER BY x) AS c, percent_rank() OVER (PARTITION BY x) AS q FROM (VALUES (1), (2), (2), (4), (NULL)) AS t(x) ORDER BY x` and `SELECT percent_rank() OVER () AS p, cume_dist() OVER () AS c FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first returns `(1, 0.0, 0.2, 0.0)`, `(2, 0.25, 0.6, 0.0)`, `(2, 0.25, 0.6, 0.0)`, `(4, 0.75, 0.8, 0.0)`, `(NULL, 1.0, 1.0, 0.0)` in that order; the second `(0.0, 1.0)`

#### Scenario: Distribution function types and NULL buckets
- **WHEN** `SELECT typeof(ntile(2) OVER ()) AS a, typeof(percent_rank() OVER ()) AS b, typeof(cume_dist() OVER ()) AS c, ntile(NULL) OVER () AS d` is executed
- **THEN** the row is `('BIGINT', 'DOUBLE', 'DOUBLE', NULL)`

#### Scenario: Wrong distribution function calls
- **WHEN** `SELECT ntile(0) OVER () FROM (VALUES (1)) AS t(x)`, `SELECT ntile(1.5) OVER ()`, `SELECT ntile() OVER ()`, `SELECT percent_rank(1) OVER ()`, `SELECT cume_dist(DISTINCT x) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT ntile(2)` are executed
- **THEN** the first fails with category `execution` and a message containing `ntile`, the second with category `type` and a message containing `ntile`, and the others with category `binding` and messages containing `ntile`, `percent_rank`, `cume_dist`, and `ntile` and `OVER` respectively

### Requirement: IGNORE NULLS
`lag`, `lead`, `first_value`, `last_value` and `nth_value` SHALL accept
`IGNORE NULLS` or `RESPECT NULLS` in either of two places, with the same
meaning (decided 2026-12-03):
- after the call's closing parenthesis, before `OVER`, as the SQL standard,
  Snowflake, Oracle, BigQuery and SQL Server write it (from documentation;
  ClickHouse accepts it, tested);
- inside the parentheses after the last argument, as DuckDB 2.0.1 writes it
  (tested; DuckDB refuses the standard place).

PostgreSQL 18 and SQLite 3.54 accept neither (tested). `RESPECT NULLS` is
the default. With `IGNORE NULLS`, rows whose `x` is NULL SHALL not count:
- `lag(x, offset, default)` and `lead(...)` SHALL return the `offset`-th
  non-NULL value of `x` before (after) the current row in the partition,
  or `default` if there are fewer. An offset of 0 SHALL return the current
  row's `x`, NULL or not, as in DuckDB (tested). A negative offset looks
  the other way.
- `first_value`, `last_value` and `nth_value(x, n)` SHALL return the
  first, last or `n`-th non-NULL value of `x` in the frame, or NULL if
  there is none.

`IGNORE NULLS` or `RESPECT NULLS` on any other function, including
aggregates with `OVER`, SHALL fail with category `binding` and a message
containing the function name and `NULLS`, as DuckDB refuses it on window
aggregates (tested). A call that gives it in both places SHALL fail with
category `syntax`. A call without `OVER` SHALL fail with category `binding`
and a message containing `OVER`.

#### Scenario: IGNORE NULLS in both places
- **WHEN** `SELECT i, lag(x) IGNORE NULLS OVER w AS a, lead(x IGNORE NULLS) OVER w AS b, lag(x, 2, -1) IGNORE NULLS OVER w AS c, first_value(x IGNORE NULLS) OVER (ORDER BY i DESC) AS d, last_value(x) IGNORE NULLS OVER w AS e, nth_value(x, 2) IGNORE NULLS OVER (ORDER BY i ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS f FROM (VALUES (1, 10), (2, NULL), (3, 30), (4, NULL), (5, NULL)) AS t(i, x) WINDOW w AS (ORDER BY i) ORDER BY i` is executed
- **THEN** the rows are `(1, NULL, 30, -1, 30, 10, 30)`, `(2, 10, 30, -1, 30, 10, 30)`, `(3, 10, NULL, -1, 30, 30, 30)`, `(4, 30, NULL, 10, NULL, 30, 30)`, `(5, 30, NULL, 10, NULL, 30, 30)` in that order

#### Scenario: RESPECT NULLS and offsets 0 and -1
- **WHEN** `SELECT i, lag(x) RESPECT NULLS OVER (ORDER BY i) AS a, lag(x RESPECT NULLS) OVER (ORDER BY i) AS b, lag(x, 0 IGNORE NULLS) OVER (ORDER BY i) AS c, lag(x, -1) IGNORE NULLS OVER (ORDER BY i) AS d FROM (VALUES (1, 10), (2, NULL), (3, 30), (4, NULL), (5, NULL)) AS t(i, x) ORDER BY i` is executed
- **THEN** the rows are `(1, NULL, NULL, 10, 30)`, `(2, 10, 10, NULL, 30)`, `(3, NULL, NULL, 30, NULL)`, `(4, 30, 30, NULL, NULL)`, `(5, NULL, NULL, NULL, NULL)` in that order

#### Scenario: IGNORE NULLS across batches
- **WHEN** over `testdata/many_rows.parquet` (5,000 rows, `n` from 0 to 4999, `s` with 4,285 distinct strings and 715 NULLs), `SELECT count(*) FROM (SELECT n, s, first_value(n) OVER (ORDER BY n GROUPS BETWEEN 3000 PRECEDING AND CURRENT ROW EXCLUDE CURRENT ROW) AS f, last_value(s IGNORE NULLS) OVER (ORDER BY n) AS l FROM 'testdata/many_rows.parquet') AS t WHERE f = CASE WHEN n > 3000 THEN n - 3000 ELSE 0 END AND (s IS NULL OR l = s)` is executed
- **THEN** it returns `(4999)`

#### Scenario: IGNORE NULLS where it does not belong
- **WHEN** `SELECT sum(x) IGNORE NULLS OVER () FROM (VALUES (1)) AS t(x)`, `SELECT row_number() RESPECT NULLS OVER ()`, `SELECT lag(x IGNORE NULLS) IGNORE NULLS OVER () FROM (VALUES (1)) AS t(x)` and `SELECT lag(x IGNORE NULLS) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first fails with category `binding` and a message containing `sum` and `NULLS`, the second with category `binding` and a message containing `row_number` and `NULLS`, the third with category `syntax`, the last with category `binding` and a message containing `OVER`

### Requirement: Named windows
A `SELECT` SHALL accept a `WINDOW` clause after its `FROM`, `WHERE`,
`GROUP BY` and `HAVING` parts, which names windows:

```
WINDOW name AS ( [base] [PARTITION BY ...] [ORDER BY ...] [frame] ) [, ...]
```

Window function calls of that `SELECT` (in the select list and in its
`ORDER BY`) SHALL refer to them as `OVER name`, which is that window, or
as `OVER (name ...)`, which is a new window built on it; a definition MAY
build on a window defined before it in the same clause in the same way.
Building on window `w` SHALL take `w`'s `PARTITION BY`, `ORDER BY` and
frame, adding:
- no `PARTITION BY`: one SHALL fail with category `binding` and a message
  containing `PARTITION BY` and the window's name, as in PostgreSQL
  (tested; DuckDB 2.0.1 accepts it);
- an `ORDER BY` only if `w` has none: otherwise it SHALL fail with category
  `binding` and a message containing `ORDER BY`;
- a frame, but only if `w` has none: copying a window with a frame (`OVER
  (w)` or `OVER (w ORDER BY ...)`) SHALL fail with category `binding` and
  a message containing `frame`, while `OVER w` uses it as it is.

These are PostgreSQL's and DuckDB's rules (tested). Window names SHALL match
case-insensitively and be visible only in the `SELECT` that defines them,
not in its subqueries. An unknown name, also one defined later in the
clause or in an outer query, SHALL fail with category `binding` and a
message containing the name and `does not exist`. A name defined twice SHALL
fail with category `binding` and a message containing `already defined`.
Every definition SHALL be bound like a window of that `SELECT`, also one no
call uses, so a name that does not resolve or a column that is not grouped
fails as in PostgreSQL (DuckDB ignores unused definitions, tested). A call
is named after its text, `OVER w` included (see "Result column names").

#### Scenario: Using and building on named windows
- **WHEN** `SELECT i, sum(i) OVER w2 AS a, sum(i) OVER (w ROWS 1 PRECEDING) AS b, count(*) OVER w AS c FROM (VALUES (1), (2), (3)) AS t(i) WINDOW w AS (ORDER BY i), w2 AS (w ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING) ORDER BY i` and `SELECT i, sum(i) OVER (p ORDER BY i) AS a, sum(i) OVER p AS b FROM (VALUES (1), (2), (3)) AS t(i) WINDOW p AS (PARTITION BY i % 2) ORDER BY i` are executed
- **THEN** the first returns `(1, 3, 1, 1)`, `(2, 5, 3, 2)`, `(3, 3, 5, 3)`; the second `(1, 1, 4)`, `(2, 2, 2)`, `(3, 4, 4)`, each in that order

#### Scenario: Names, ORDER BY and column names
- **WHEN** `SELECT i, sum(i) OVER W FROM (VALUES (1), (2)) AS t(i) WINDOW w AS (ORDER BY i) ORDER BY sum(i) OVER w DESC` is executed
- **THEN** the columns are named `i` and `sum(i) OVER W`, and the rows are `(2, 3)`, `(1, 1)` in that order

#### Scenario: A frame used as it is
- **WHEN** `SELECT sum(i) OVER w AS s FROM (VALUES (1), (2), (3)) AS t(i) WINDOW w AS (ORDER BY i ROWS 1 PRECEDING) ORDER BY s` is executed
- **THEN** the rows are `(1)`, `(3)`, `(5)` in that order

#### Scenario: Wrong uses of named windows
- **WHEN** `SELECT sum(i) OVER v FROM (VALUES (1)) AS t(i) WINDOW w AS ()`, `SELECT 1 FROM (VALUES (1)) AS t(i) WINDOW a AS (b), b AS ()`, `SELECT (SELECT sum(y) OVER w FROM (VALUES (1)) AS s(y)) FROM (VALUES (1)) AS t(i) WINDOW w AS ()` and `SELECT 1 FROM (VALUES (1)) AS t(i) WINDOW w AS (), W AS ()` are executed
- **THEN** each fails with category `binding`; the messages contain `v` and `does not exist`, `b` and `does not exist`, `w` and `does not exist`, and `already defined` respectively

#### Scenario: Building on a window against the rules
- **WHEN** `SELECT sum(i) OVER (w ORDER BY i) FROM (VALUES (1)) AS t(i) WINDOW w AS (ORDER BY i)`, `SELECT sum(i) OVER (w PARTITION BY i) FROM (VALUES (1)) AS t(i) WINDOW w AS (ORDER BY i)` and `SELECT sum(i) OVER (w) FROM (VALUES (1)) AS t(i) WINDOW w AS (ORDER BY i ROWS 1 PRECEDING)` are executed
- **THEN** each fails with category `binding`; the messages contain `ORDER BY`, `PARTITION BY`, and `frame` respectively

#### Scenario: Unused definitions are bound
- **WHEN** `SELECT 1 FROM (VALUES (1)) AS t(i) WINDOW w AS (ORDER BY nope)` and `SELECT i FROM (VALUES (1, 2)) AS t(i, j) GROUP BY i WINDOW w AS (ORDER BY j)` are executed
- **THEN** each fails with category `binding`; the messages contain `nope`, and `j` and `GROUP BY` respectively

## MODIFIED Requirements

### Requirement: Window functions
The system SHALL treat a call followed by `OVER (...)` as a window function
call, for window functions and for aggregate functions (built-in or from an
extension):

```
f(args) [IGNORE NULLS | RESPECT NULLS] OVER window
window: name
      | ( [name] [PARTITION BY expr, ...] [ORDER BY key [ASC | DESC] [NULLS FIRST | NULLS LAST], ...] [frame] )
```

A `name` refers to a window of the `SELECT`'s `WINDOW` clause (see "Named
windows"); `frame` is described in "Window frames"; `IGNORE NULLS` and
`RESPECT NULLS`, also written inside the parentheses after the last
argument, in "IGNORE NULLS".

For every row it SHALL compute `f` over the row's partition: the rows
whose `PARTITION BY` values are all not distinct from the row's (NULL
equals NULL, NaN equals NaN, -0.0 equals 0.0, as in `GROUP BY`). Without
`PARTITION BY`, all rows form one partition. The window's `ORDER BY`
SHALL order the rows within the partition as the query's `ORDER BY` orders
rows (see "ORDER BY"): `ASC` by default, NULLs after all values in both
directions unless `NULLS FIRST` is given. PostgreSQL puts NULLs first for
`DESC`, and DuckDB does what scratchdb does. Rows of a partition that are
equal in every window `ORDER BY` key SHALL be peers. Without a window
`ORDER BY`, all rows of the partition are peers.

The window functions are `row_number`, `rank`, `dense_rank` (see "Ranking
window functions"), `lag`, `lead` (see "lag and lead"), `first_value`,
`last_value`, `nth_value` (see "Value window functions") and `ntile`,
`percent_rank`, `cume_dist` (see "Distribution window functions").
Aggregates are described in "Aggregate window functions". Function names
SHALL match case-insensitively. Aggregates and the value window functions
SHALL work over the row's frame (see "Window frames"); the others SHALL
ignore a frame clause, as in PostgreSQL and DuckDB (tested).

Window function calls SHALL be allowed only in the select list and in the
query's `ORDER BY` of a `SELECT` (see "Misplaced window functions"). They
SHALL be computed over the rows that remain after `WHERE`, or, in a
grouped query, over the groups that remain after `HAVING` (see "Window
functions in grouped queries"). `SELECT DISTINCT`, `ORDER BY`, `LIMIT` and
`OFFSET` SHALL apply to the rows with their window results. A query over
no rows SHALL return no rows.

In `PARTITION BY` and the window's `ORDER BY`:
- an expression SHALL be over the input columns, as a `GROUP BY` key is;
- a bare name SHALL be the input column of that name if there is one,
  otherwise the select-list expression with that alias, as in `GROUP BY`.
  PostgreSQL refuses aliases there, and DuckDB accepts them (tested);
- an integer literal SHALL be a constant, not a position, as in
  PostgreSQL and DuckDB (tested). A constant key has the same value in
  every row.

The order in which a query returns its rows without an `ORDER BY` of its
own SHALL be unspecified, also when it has window functions. A window
function call is named after its text like any other expression (see
"Result column names").

`OVER` SHALL be a reserved word: `SELECT 1 over` fails with category
`syntax`, as in PostgreSQL and DuckDB (tested). The quoted name `"over"`
remains a valid name.

#### Scenario: CTE with window function
- **WHEN** the query `WITH t(x) AS (VALUES (1), (2), (3)) SELECT x, SUM(x) OVER (ORDER BY x) AS running FROM t ORDER BY x` is executed
- **THEN** the result rows are `(1, 1)`, `(2, 3)`, `(3, 6)` in that order

#### Scenario: Partitions, with NULL as one partition
- **WHEN** `SELECT g, x, sum(x) OVER (PARTITION BY g) AS s FROM (VALUES ('a', 1), ('a', 2), ('b', 5), (NULL, 7), (NULL, 8)) AS t(g, x) ORDER BY g, x` is executed
- **THEN** the rows are `('a', 1, 3)`, `('a', 2, 3)`, `('b', 5, 5)`, `(NULL, 7, 15)`, `(NULL, 8, 15)` in that order

#### Scenario: An empty window is one partition
- **WHEN** `SELECT x, count(*) OVER () AS n, sum(x) OVER () AS s FROM (VALUES (1), (2), (NULL)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 3, 3)`, `(2, 3, 3)`, `(NULL, 3, 3)` in that order

#### Scenario: Peers share the running value
- **WHEN** `SELECT x, sum(x) OVER (ORDER BY x) AS s FROM (VALUES (1), (2), (2), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 1)`, `(2, 5)`, `(2, 5)`, `(3, 8)` in that order

#### Scenario: Direction and NULL placement of the window order
- **WHEN** `SELECT x, row_number() OVER (ORDER BY x DESC) AS a, row_number() OVER (ORDER BY x NULLS FIRST) AS b FROM (VALUES (1), (NULL), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 2, 2)`, `(2, 1, 3)`, `(NULL, 3, 1)` in that order

#### Scenario: Aliases, input columns and constants in OVER
- **WHEN** `SELECT x % 2 AS p, sum(x) OVER (PARTITION BY p) AS s FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x`, `SELECT -x AS x, row_number() OVER (ORDER BY x) AS rn FROM (VALUES (1), (2)) AS t(x) ORDER BY rn` and `SELECT x, sum(x) OVER (ORDER BY 1) AS s FROM (VALUES (1), (2)) AS t(x) ORDER BY x` are executed
- **THEN** the first returns `(1, 4)`, `(0, 2)`, `(1, 4)`; the second `(-1, 1)`, `(-2, 2)` (the input column `x` wins over the alias); the third `(1, 3)`, `(2, 3)` (the constant makes all rows peers), each in that order

#### Scenario: WHERE before, DISTINCT, ORDER BY and LIMIT after
- **WHEN** `SELECT x, row_number() OVER (ORDER BY x) AS rn FROM (VALUES (1), (2), (3), (4)) AS t(x) WHERE x > 1 ORDER BY rn DESC LIMIT 2`, `SELECT DISTINCT count(*) OVER (PARTITION BY g) AS n FROM (VALUES ('a'), ('a'), ('b')) AS t(g) ORDER BY n` and `SELECT x FROM (VALUES (3), (1), (2)) AS t(x) ORDER BY row_number() OVER (ORDER BY x DESC)` are executed
- **THEN** the first returns `(4, 3)`, `(3, 2)`; the second `(1)`, `(2)`; the third `(3)`, `(2)`, `(1)`, each in that order

#### Scenario: Top rows per group in a derived table
- **WHEN** `SELECT g, x FROM (SELECT g, x, row_number() OVER (PARTITION BY g ORDER BY x DESC) AS rn FROM (VALUES ('a', 1), ('a', 3), ('a', 2), ('b', 5)) AS t(g, x)) AS s WHERE rn <= 2 ORDER BY g, x` is executed
- **THEN** the rows are `('a', 2)`, `('a', 3)`, `('b', 5)` in that order

#### Scenario: Several windows and their column names
- **WHEN** `SELECT x, row_number() OVER (ORDER BY x), row_number() OVER (ORDER BY x DESC) FROM (VALUES (1), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the columns are named `x`, `row_number() OVER (ORDER BY x)`, `row_number() OVER (ORDER BY x DESC)` and the rows are `(1, 1, 2)`, `(2, 2, 1)` in that order

#### Scenario: No rows
- **WHEN** `SELECT x, row_number() OVER (ORDER BY x) AS rn FROM (VALUES (1)) AS t(x) WHERE x > 5` and `SELECT count(*) OVER () AS n FROM (VALUES (1)) AS t(x) WHERE x > 5` are executed
- **THEN** each returns zero rows, the first with the columns `x` and `rn`

#### Scenario: Windows over a Parquet file
- **WHEN** `SELECT name, rank() OVER (ORDER BY age DESC) AS r FROM 'testdata/people.parquet' ORDER BY name` is executed
- **THEN** the rows are `('alice', 1)`, `('bob', 3)`, `('carol', 2)` in that order

#### Scenario: Windows across batches
- **WHEN** over `testdata/many_rows.parquet` (5,000 rows, `n` from 0 to 4999, `s` with 4,285 distinct strings and 715 NULLs), `SELECT count(*) FROM (SELECT n, row_number() OVER (ORDER BY n DESC) AS rn FROM 'testdata/many_rows.parquet') AS t WHERE rn = 5000 - n`, `SELECT min(c), max(c) FROM (SELECT count(*) OVER (PARTITION BY n % 7) AS c FROM 'testdata/many_rows.parquet') AS t`, `SELECT n, sum(n) OVER (ORDER BY n) FROM 'testdata/many_rows.parquet' ORDER BY n DESC LIMIT 1`, `SELECT count(*) FROM (SELECT n, lag(n) OVER (ORDER BY n) AS p, lead(n, 2048) OVER (ORDER BY n) AS q FROM 'testdata/many_rows.parquet') AS t WHERE p = n - 1 AND q = n + 2048` and `SELECT max(d) FROM (SELECT dense_rank() OVER (ORDER BY s) AS d FROM 'testdata/many_rows.parquet') AS t` are executed
- **THEN** they return `(5000)`, `(714, 715)`, `(4999, 12497500)`, `(2951)`, and `4286` as the largest `dense_rank` (the NULLs rank last)

#### Scenario: OVER is reserved
- **WHEN** `SELECT 1 over` and `SELECT 1 AS "over"` are executed
- **THEN** the first fails with category `syntax`; the second returns one column named `over` with the value `1`

### Requirement: Aggregate window functions
Aggregate functions SHALL be window functions when followed by `OVER`:
`count`, `sum`, `avg`, `min`, `max` and aggregate functions from extensions. Their arguments, result
types, NULL rules, `DISTINCT`, `ALL` and errors SHALL be those of "Aggregate
functions" (and, for extension aggregates, of the `extensions` requirement
"Aggregate functions from extensions"), computed over the row's frame (see
"Window frames" and "Frame exclusion") instead of per group. Without a
frame clause:
- without a window `ORDER BY`: all rows of the row's partition;
- with a window `ORDER BY`: the rows of the partition from its first row
  through the last peer of the current row (the default frame, `RANGE
  BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`). Peers therefore share a
  value, as in PostgreSQL and DuckDB (tested).

Over an empty frame, an aggregate SHALL return what it returns for a group
without rows: `count` 0, the others NULL.

`DISTINCT` SHALL be allowed over every frame, sliding frames included: the
function sees each distinct non-NULL value of the frame once. DuckDB 2.0.1
and ClickHouse do the same (tested); PostgreSQL 18 and SQLite 3.54 refuse
`DISTINCT` in window functions (tested), SQL Server refuses it, and
Snowflake and Oracle allow it only without a window `ORDER BY` (from
documentation). An overflow or an error while evaluating an argument SHALL
fail the statement without a partial result, as for aggregates.

#### Scenario: Running counts with NULLs
- **WHEN** `SELECT x, count(x) OVER (ORDER BY x) AS c, count(*) OVER (ORDER BY x) AS n FROM (VALUES (NULL), (NULL), (1)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 1, 1)`, `(NULL, 1, 3)`, `(NULL, 1, 3)` in that order

#### Scenario: avg, min and max
- **WHEN** `SELECT x, avg(x) OVER (ORDER BY x DESC NULLS FIRST) AS a, min(x) OVER (ORDER BY x) AS lo, max(x) OVER (PARTITION BY x IS NULL) AS hi FROM (VALUES (1), (NULL), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 2.0, 1, 3)`, `(3, 3.0, 1, 3)`, `(NULL, NULL, 1, NULL)` in that order

#### Scenario: DISTINCT over partitions and running frames
- **WHEN** `SELECT count(DISTINCT x) OVER (PARTITION BY g) AS c FROM (VALUES ('a', 1), ('a', 1), ('a', 2)) AS t(g, x)`, `SELECT x, count(DISTINCT x) OVER (ORDER BY x) AS c FROM (VALUES (1), (1), (2)) AS t(x) ORDER BY x` and `SELECT sum(DISTINCT x) OVER () AS s, avg(DISTINCT x) OVER () AS a FROM (VALUES (1), (1), (2)) AS t(x)` are executed
- **THEN** the first returns three rows `(2)`; the second `(1, 1)`, `(1, 1)`, `(2, 2)` in that order; the third three rows `(3, 1.5)`

#### Scenario: Decimals and widening
- **WHEN** `SELECT x, sum(x) OVER (PARTITION BY g ORDER BY x) AS s FROM (VALUES ('a', 1.5), ('a', 2.0), ('b', 0.5)) AS t(g, x) ORDER BY g, x` and `SELECT x, sum(x) OVER (ORDER BY x) AS s, typeof(sum(x) OVER ()) AS t FROM (VALUES (9223372036854775807), (1)) AS t(x) ORDER BY x` are executed
- **THEN** the first returns `(1.5, 1.5)`, `(2.0, 3.5)`, `(0.5, 0.5)`; the second `(1, 1, 'DECIMAL(38,0)')`, `(9223372036854775807, 9223372036854775808, 'DECIMAL(38,0)')`, each in that order

#### Scenario: Errors in window aggregates
- **WHEN** `SELECT sum(x) OVER (ORDER BY x) FROM (VALUES (CAST('1e308' AS DOUBLE)), (CAST('1e308' AS DOUBLE))) AS t(x)`, `SELECT x, sum(10 / (x - 1)) OVER () FROM (VALUES (1), (2)) AS t(x)` and `SELECT sum(s) OVER () FROM (VALUES ('1')) AS t(s)` are executed
- **THEN** the first fails with category `execution` and a message containing `overflow` and `sum`, the second with category `execution` and no rows, the third with category `type` and a message containing `sum` and `VARCHAR`

#### Scenario: Moving aggregates
- **WHEN** `SELECT i, avg(i) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS a, min(i) OVER (ORDER BY i ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING) AS lo, max(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND 1 PRECEDING) AS hi FROM (VALUES (1), (2), (3), (4)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 1.5, 2, NULL)`, `(2, 2.0, 3, 1)`, `(3, 3.0, 4, 2)`, `(4, 3.5, NULL, 3)` in that order

#### Scenario: DISTINCT over sliding frames
- **WHEN** `SELECT x, count(DISTINCT x) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS c, sum(DISTINCT x) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS s FROM (VALUES (1, 1), (2, 1), (3, 2), (4, 2), (5, 3)) AS t(i, x) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, 1)`, `(1, 2, 1)`, `(2, 2, 3)`, `(2, 2, 2)`, `(3, 2, 5)` in that order

#### Scenario: Sliding frames across batches
- **WHEN** over `testdata/many_rows.parquet` (5,000 rows, `n` from 0 to 4999, `s` with 4,285 distinct strings and 715 NULLs), `SELECT count(*) FROM (SELECT n, sum(n) OVER (ORDER BY n ROWS BETWEEN 2 PRECEDING AND 2 FOLLOWING) AS s FROM 'testdata/many_rows.parquet') AS t WHERE s = 5 * n` and `SELECT min(c), max(c), sum(c) FROM (SELECT count(DISTINCT s) OVER (ORDER BY n ROWS BETWEEN 1000 PRECEDING AND 1000 FOLLOWING) AS c FROM 'testdata/many_rows.parquet') AS t` are executed
- **THEN** they return `(4996)` and `(858, 1716, 7717000)`

### Requirement: Misplaced window functions
A window function call SHALL fail with category `binding` and a message
containing the clause's name when it appears in `WHERE`, `GROUP BY`,
`HAVING`, a `JOIN` condition, a `VALUES` row, or `LIMIT`/`OFFSET`, as in
PostgreSQL and DuckDB (tested). One inside an aggregate's argument
(without `OVER`) SHALL fail with category `binding` and a message
containing `aggregate`. One inside another window function call (its
arguments, `PARTITION BY` or `ORDER BY`, also through a select-list alias)
SHALL fail with category `binding` and a message containing `nested`.

`OVER` after a function that is neither a window nor an aggregate function
(built-in or from an extension) SHALL fail with category `binding` and a
message containing the function name and `OVER`.

#### Scenario: Window functions outside the select list and ORDER BY
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) WHERE row_number() OVER () = 1`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY row_number() OVER ()`, `SELECT count(*) FROM (VALUES (1)) AS t(x) HAVING sum(x) OVER () > 0`, `SELECT a.x FROM (VALUES (1)) AS a(x) JOIN (VALUES (1)) AS b(y) ON row_number() OVER () = 1`, `VALUES (row_number() OVER ())` and `SELECT 1 LIMIT row_number() OVER ()` are executed
- **THEN** each fails with category `binding`; the messages contain `WHERE`, `GROUP BY`, `HAVING`, `JOIN`, `VALUES` and `LIMIT` respectively

#### Scenario: Window functions inside aggregates and windows
- **WHEN** `SELECT sum(row_number() OVER ()) FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) OVER (ORDER BY row_number() OVER ()) FROM (VALUES (1)) AS t(x)`, `SELECT sum(row_number() OVER ()) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT row_number() OVER () AS r, sum(x) OVER (ORDER BY r) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** each fails with category `binding`; the first message contains `aggregate`, the others `nested`

#### Scenario: OVER after a scalar function
- **WHEN** `SELECT upper('a') OVER ()` is executed
- **THEN** an error with category `binding` is returned whose message contains `upper` and `OVER`
