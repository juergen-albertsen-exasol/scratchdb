## ADDED Requirements

### Requirement: ORDER BY inside aggregate calls
An aggregate call SHALL accept `ORDER BY key [ASC | DESC] [NULLS FIRST |
NULLS LAST], ...` after its last argument, inside the parentheses. Keys are
expressions over the aggregate's input rows, as its arguments are, with the
default direction and NULL placement of the query's `ORDER BY` (`ASC`,
NULLs last). For `string_agg` the keys SHALL decide the order of the
concatenated values (rows with equal keys in an unspecified order); the
other built-in aggregates SHALL accept the clause and give the same result
as without it. With `DISTINCT`, every key SHALL be one of the call's
arguments; otherwise the call SHALL fail with category `binding` and a
message containing `DISTINCT` and `ORDER BY`. `ORDER BY` inside a call
SHALL fail with category `binding` for a call with `OVER`, for an
extension aggregate and for a function that is not an aggregate.
PostgreSQL 18 and DuckDB 2.0.1 accept the clause on every aggregate
(tested); PostgreSQL also refuses it with `OVER` and requires the keys
among the arguments with `DISTINCT` (tested).

#### Scenario: Ordering the values of string_agg
- **WHEN** `SELECT string_agg(x, ',' ORDER BY x DESC), string_agg(x, ',' ORDER BY y NULLS FIRST, x) FROM (VALUES ('b', 2), ('a', NULL), ('c', 1)) AS t(x, y)` is executed
- **THEN** the row is `('c,b,a', 'a,c,b')`

#### Scenario: Ignored by aggregates that do not depend on order
- **WHEN** `SELECT sum(x ORDER BY x DESC), count(*), max(x ORDER BY x) FROM (VALUES (1), (2), (3)) AS t(x)` is executed
- **THEN** the row is `(6, 3, 3)`

#### Scenario: Invalid ORDER BY inside a call
- **WHEN** `SELECT string_agg(DISTINCT x, ',' ORDER BY y) FROM (VALUES ('a', 1)) AS t(x, y)`, `SELECT string_agg(x, ',' ORDER BY x) OVER () FROM (VALUES ('a')) AS t(x)` or `SELECT upper(x ORDER BY x) FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** each fails with category `binding`
- **WHEN** `SELECT string_agg(DISTINCT x, ',' ORDER BY x) FROM (VALUES ('b'), ('a'), ('b')) AS t(x)` is executed
- **THEN** the row is `('a,b')`

### Requirement: string_agg
`string_agg(value, separator)` SHALL return the non-NULL values of `value`
in one `VARCHAR`, with `separator` between consecutive values; NULL when
there is none. A value of a type other than `VARCHAR` SHALL be written as
its text, as `CAST(value AS VARCHAR)` writes it; a list value SHALL fail
with category `type`. The separator SHALL be a constant `VARCHAR` (a
quoted literal adapts); a separator that is not constant SHALL fail with
category `binding`; a NULL separator SHALL concatenate the values without
one. A result longer than 1 GiB SHALL fail with category `execution`.
Without `ORDER BY` inside the call, the order of the values is
unspecified, except over a window, where the values come in the window's
order. It SHALL work with `DISTINCT`, `FILTER` and as a window aggregate
over any frame. PostgreSQL 18 accepts only text values and takes a
separator per row; DuckDB 2.0.1 converts values to text, requires a
constant separator and returns NULL for a NULL one (tested).

#### Scenario: Concatenating per group
- **WHEN** `SELECT g, string_agg(x, ', ' ORDER BY x) FROM (VALUES (1, 'b'), (1, 'a'), (1, NULL), (2, 'c'), (3, NULL)) AS t(g, x) GROUP BY g ORDER BY g` is executed
- **THEN** the rows are `(1, 'a, b')`, `(2, 'c')`, `(3, NULL)` in that order

#### Scenario: Values of other types and a NULL separator
- **WHEN** `SELECT string_agg(n, '-' ORDER BY n), string_agg(d, ' ' ORDER BY d), string_agg(CAST(n AS VARCHAR), NULL ORDER BY n) FROM (VALUES (2, DATE '2024-01-02'), (1, DATE '2024-01-01')) AS t(n, d)` is executed
- **THEN** the row is `('1-2', '2024-01-01 2024-01-02', '12')`

#### Scenario: As a window aggregate
- **WHEN** `SELECT x, string_agg(x, ',') OVER (ORDER BY x), string_agg(x, ',') OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM (VALUES ('a'), ('b'), ('c')) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `('a', 'a', 'a')`, `('b', 'a,b', 'a,b')`, `('c', 'a,b,c', 'b,c')` in that order

#### Scenario: Invalid string_agg calls
- **WHEN** `SELECT string_agg(x, y) FROM (VALUES ('a', ',')) AS t(x, y)` is executed
- **THEN** it fails with category `binding` and a message containing `separator`
- **WHEN** `SELECT string_agg(x) FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** it fails with category `binding`

### Requirement: Percentiles and median
`percentile_cont(f) WITHIN GROUP (ORDER BY x)` SHALL return the value at
fraction `f` of the non-NULL values of `x` in that order, interpolating
linearly between the two nearest values: with `n` values `v[0..n-1]` and
`p = f × (n - 1)`, it is `v[floor(p)] + (p - floor(p)) × (v[ceil(p)] -
v[floor(p)])`. `x` SHALL be numeric and the result `DOUBLE`.
`percentile_disc(f) WITHIN GROUP (ORDER BY x)` SHALL return the first
value whose position `k` (counted from 1) satisfies `k ≥ f × n` (the first
value for `f = 0`); `x` MAY be of any type that `ORDER BY` accepts, and
the result has `x`'s type. `DESC` in `WITHIN GROUP` SHALL order the values
descending, so `f` counts from the largest value. `median(x)` SHALL be
`percentile_cont(0.5) WITHIN GROUP (ORDER BY x)`.

`f` SHALL be a constant numeric expression; one that is not constant
SHALL fail with category `binding`. A NULL `f` SHALL give NULL, and an `f`
outside 0 to 1 SHALL fail with category `execution` and a message
containing `between 0 and 1`. Without values the result SHALL be NULL. A
non-numeric `x` of `percentile_cont` or `median` SHALL fail with category
`type`. `WITHIN GROUP` SHALL take exactly one key, SHALL be refused
(`binding`) on any function but `percentile_cont` and `percentile_disc`,
and those two SHALL require it (`binding`). These functions SHALL work
with `FILTER`; with `OVER` they SHALL fail with category `binding`.
PostgreSQL 18 and DuckDB 2.0.1 give the same results (tested); DuckDB
also interpolates dates and timestamps and allows `OVER`; PostgreSQL has
no `median`.

#### Scenario: Continuous and discrete percentiles
- **WHEN** `SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY x), percentile_disc(0.5) WITHIN GROUP (ORDER BY x), percentile_cont(0.25) WITHIN GROUP (ORDER BY x DESC), percentile_disc(0) WITHIN GROUP (ORDER BY x), percentile_cont(1) WITHIN GROUP (ORDER BY x), median(x) FROM (VALUES (1), (2), (3), (4), (NULL)) AS t(x)` is executed
- **THEN** the row is `(2.5, 2, 3.25, 1, 4.0, 2.5)`

#### Scenario: Per group, with strings and FILTER
- **WHEN** `SELECT g, median(x), percentile_disc(0.5) WITHIN GROUP (ORDER BY s), percentile_cont(0.5) WITHIN GROUP (ORDER BY x) FILTER (WHERE x > 1) FROM (VALUES (1, 1, 'b'), (1, 2, 'a'), (1, 4, 'c'), (2, 7, 'z')) AS t(g, x, s) GROUP BY g ORDER BY g` is executed
- **THEN** the rows are `(1, 2.0, 'b', 3.0)` and `(2, 7.0, 'z', 7.0)` in that order

#### Scenario: Fractions that are NULL or out of range
- **WHEN** `SELECT percentile_cont(NULL) WITHIN GROUP (ORDER BY x) FROM (VALUES (1)) AS t(x)` is executed
- **THEN** the row is `(NULL)`
- **WHEN** `SELECT percentile_cont(1.5) WITHIN GROUP (ORDER BY x) FROM (VALUES (1)) AS t(x)` is executed
- **THEN** it fails with category `execution` and a message containing `between 0 and 1`

#### Scenario: Invalid percentile calls
- **WHEN** `SELECT percentile_cont(x) WITHIN GROUP (ORDER BY x) FROM (VALUES (0.5)) AS t(x)`, `SELECT percentile_cont(0.5) FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) WITHIN GROUP (ORDER BY x) FROM (VALUES (1)) AS t(x)` or `SELECT median(x) OVER () FROM (VALUES (1)) AS t(x)` is executed
- **THEN** each fails with category `binding`
- **WHEN** `SELECT median(s) FROM (VALUES ('a')) AS t(s)` is executed
- **THEN** it fails with category `type`
