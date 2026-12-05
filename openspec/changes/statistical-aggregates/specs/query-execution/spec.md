## ADDED Requirements

### Requirement: Statistical aggregates
`var_samp(x)` SHALL return the sample variance of the non-NULL values of
`x` (the sum of squared differences from their mean, divided by the count
minus 1), `var_pop(x)` the population variance (divided by the count),
`stddev_samp(x)` and `stddev_pop(x)` their square roots. `variance` SHALL
be another name for `var_samp` and `stddev` for `stddev_samp`. The
argument SHALL be numeric (integer, decimal or floating point; a NULL
literal too) and SHALL be computed as `DOUBLE`; the result SHALL be
`DOUBLE`. Any other argument type SHALL fail with category `type`. The
sample forms SHALL return NULL for fewer than two values, the population
forms NULL for none. A result too large for `DOUBLE` SHALL fail with
category `execution`. They SHALL work as window aggregates, with
`DISTINCT` and with `FILTER`, as `sum` does. DuckDB 2.0.1 behaves the same
(tested) but returns `inf` where this fails; PostgreSQL 18 computes integer
and decimal arguments as `NUMERIC` (tested).

#### Scenario: Sample and population statistics
- **WHEN** `SELECT stddev_samp(y), stddev(y), var_samp(y), variance(y), stddev_pop(y), var_pop(y), typeof(stddev(y)) FROM (VALUES (1), (2), (3), (4), (NULL)) AS t(y)` is executed
- **THEN** the row is `(1.2909944487358056, 1.2909944487358056, 1.6666666666666667, 1.6666666666666667, 1.118033988749895, 1.25, 'DOUBLE')`

#### Scenario: Few values
- **WHEN** `SELECT var_samp(y), var_pop(y), stddev_samp(y), stddev_pop(y) FROM (VALUES (5)) AS t(y)` is executed
- **THEN** the row is `(NULL, 0.0, NULL, 0.0)`
- **WHEN** `SELECT var_pop(y), count(*) FROM (VALUES (5)) AS t(y) WHERE y > 5` is executed
- **THEN** the row is `(NULL, 0)`

#### Scenario: Per group, with DISTINCT and FILTER
- **WHEN** `SELECT g, var_pop(y), var_pop(DISTINCT y), var_samp(y) FILTER (WHERE y < 4) FROM (VALUES (1, 1), (1, 1), (1, 4), (2, 3)) AS t(g, y) GROUP BY g ORDER BY g` is executed
- **THEN** the rows are `(1, 2.0, 2.25, 0.0)` and `(2, 0.0, 0.0, NULL)` in that order

#### Scenario: As window aggregates
- **WHEN** `SELECT x, var_pop(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING), stddev_samp(x) OVER () FROM (VALUES (1), (3), (5)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 1.0, 2.0)`, `(3, 2.6666666666666665, 2.0)`, `(5, 1.0, 2.0)` in that order

#### Scenario: Invalid arguments and overflow
- **WHEN** `SELECT var_pop('a' || 'b')` or `SELECT stddev(DATE '2024-01-01')` is executed
- **THEN** each fails with category `type`
- **WHEN** `SELECT var_pop(x) FROM (VALUES (CAST(1e300 AS DOUBLE)), (CAST(-1e300 AS DOUBLE))) AS t(x)` is executed
- **THEN** it fails with category `execution` and a message containing `overflow`

### Requirement: Boolean aggregates
`bool_and(x)` SHALL return true when every non-NULL value of `x` is true
and false when one is false; `bool_or(x)` true when one is true and false
when none is. Both SHALL return NULL when there is no non-NULL value. The
argument SHALL be `BOOLEAN` (a NULL literal too); any other type SHALL
fail with category `type`. They SHALL work as window aggregates, with
`DISTINCT` and with `FILTER`. PostgreSQL 18 and DuckDB 2.0.1 behave the
same (tested); PostgreSQL's `every` is not provided.

#### Scenario: All and any
- **WHEN** `SELECT g, bool_and(b), bool_or(b) FROM (VALUES (1, true), (1, false), (2, true), (2, NULL), (3, NULL)) AS t(g, b) GROUP BY g ORDER BY g` is executed
- **THEN** the rows are `(1, false, true)`, `(2, true, true)`, `(3, NULL, NULL)` in that order

#### Scenario: Over a condition and as a window aggregate
- **WHEN** `SELECT x, bool_or(x > 2) OVER (ORDER BY x), bool_and(x < 3) OVER () FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, false, false)`, `(2, false, false)`, `(3, true, false)` in that order

#### Scenario: Not a boolean
- **WHEN** `SELECT bool_and(1)` is executed
- **THEN** it fails with category `type`
