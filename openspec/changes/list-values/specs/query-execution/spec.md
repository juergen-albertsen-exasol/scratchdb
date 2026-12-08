## ADDED Requirements

### Requirement: List length functions
`len(l)`, `cardinality(l)` and `array_length(l)` SHALL return the number
of elements of the list `l` as `BIGINT`, NULL elements included; NULL for
a NULL list. `array_length(l, d)` SHALL return the same for `d = 1` and
NULL for any other dimension (PostgreSQL's dimension argument; PostgreSQL
gives NULL for an empty array, we give 0 as DuckDB does). An argument that
is not a list SHALL fail with category `type` and a message containing
the function's name.

#### Scenario: Lengths
- **WHEN** `SELECT len([1, NULL, 3]) AS a, cardinality([]) AS b, array_length([[1], [2]]) AS c, array_length([1, 2], 1) AS d, array_length([1, 2], 2) AS e, len(CAST(NULL AS INTEGER[])) AS f, typeof(len([1])) AS t` is executed
- **THEN** the row is `(3, 0, 2, 2, NULL, NULL, 'BIGINT')`

#### Scenario: Lengths of columns
- **WHEN** `SELECT n, len(i) AS a, len(nn[-1]) AS b FROM 'testdata/lists.parquet' ORDER BY n` is executed
- **THEN** the rows are `(1, 3, 2)`, `(2, 0, NULL)`, `(3, NULL, NULL)`, `(4, 2, 1)` in that order

#### Scenario: Length of a value that is no list
- **WHEN** `SELECT len(5)` is executed
- **THEN** an error with category `type` is returned and its message contains `len`

### Requirement: array_agg
The system SHALL provide the aggregate `array_agg(x [ORDER BY keys])` and
its alias `list(x [ORDER BY keys])`, which return, per group, the list of `x`'s values of the group's
rows, NULLs included, in the order of the `ORDER BY` keys (see "ORDER BY
inside aggregate calls"; ties in input order) or, without keys, in input
order; the type is `T[]` for `x` of type `T` (`NULL[]` for a NULL
literal). A group without rows SHALL give NULL. `DISTINCT` SHALL keep each
value once (with `ORDER BY` only when its keys are the argument itself),
`FILTER` SHALL apply, and `array_agg` SHALL be usable as a window function
over any frame. PostgreSQL and DuckDB keep NULLs and give NULL for no rows
in the same way.

#### Scenario: Collecting values
- **WHEN** `SELECT g, array_agg(x) AS a, array_agg(x ORDER BY x DESC) AS b, list(x ORDER BY x NULLS FIRST) AS c FROM (VALUES (1, 3), (1, NULL), (1, 1), (2, 5)) AS t(g, x) GROUP BY g ORDER BY g` is executed
- **THEN** the rows are `(1, '[3, NULL, 1]', '[3, 1, NULL]', '[NULL, 1, 3]')` and `(2, '[5]', '[5]', '[5]')` in that order

#### Scenario: No rows, DISTINCT and FILTER
- **WHEN** `SELECT array_agg(x) AS a FROM (VALUES (1)) AS t(x) WHERE x > 1`, `SELECT array_agg(DISTINCT x ORDER BY x) AS b, array_agg(x) FILTER (WHERE x > 1) AS c FROM (VALUES (2), (1), (2)) AS t(x)` and `SELECT typeof(array_agg(s)) AS t FROM 'testdata/lists.parquet'` are executed
- **THEN** the first returns `(NULL)`, the second `('[1, 2]', '[2, 2]')`, the third `('VARCHAR[][]')`

#### Scenario: array_agg as a window function
- **WHEN** `SELECT x, array_agg(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS w, array_agg(x) OVER (ORDER BY x) AS r FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, '[1]', '[1]')`, `(2, '[1, 2]', '[1, 2]')`, `(3, '[2, 3]', '[1, 2, 3]')` in that order
