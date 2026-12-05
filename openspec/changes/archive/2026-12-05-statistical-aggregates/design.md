## Context

This is step 6.7.2 of `ROADMAP.md`. Aggregates are `bound.AggregateFunction`
members, named in `functions.aggregate_names` and typed by
`Binder.aggregateSignature`. `exec/aggregate.zig` keeps one `State` per
call with a `Kind` per state layout; `update` adds a batch, `combine`
merges groups (for window aggregates over sliding frames, the segment
tree), `finalize` produces results. Hash aggregation and the window share
these states, so a new kind works in both.

Comparisons with PostgreSQL 18.7 and DuckDB 2.0.1 were run locally; the
decisions follow the recommendations of the 2026-12-05 session.

## Goals / Non-Goals

**Goals:** the variance and standard deviation aggregates and
`bool_and`/`bool_or`, with the same window, `DISTINCT` and `FILTER`
support as `sum`.

**Non-Goals:** `covar_*`, `corr`, `regr_*`, `every`, `bit_and`/`bit_or`,
`NUMERIC` precision for statistics.

## Decisions

### D1. Welford's moments in DOUBLE

The state per group is the count, the mean and the sum of squared
differences from the mean (`m2`), updated per value with Welford's method
and merged with Chan's formula (`delta = mean_b - mean_a`, `m2 = m2_a +
m2_b + delta² · n_a · n_b / n`). Both are numerically stable, unlike
`Σx²` minus `(Σx)²/n`, which cancels badly for large values with a
small spread. DuckDB uses the same method; PostgreSQL uses the
Youngs-Cramer method in `float8` and exact `NUMERIC` sums for exact
types. The argument is cast to `DOUBLE` when binding, so one state
layout serves every numeric type; the result is `DOUBLE` (DuckDB's
type; PostgreSQL returns `NUMERIC` for exact types).

The variances are `m2 / (n - 1)` and `m2 / n`, the deviations their
square roots; with too few values the result is NULL. A mean or `m2`
that becomes infinite from finite values fails with the overflow error
of `sum`; NaN or infinite inputs are carried along (the result is NaN).

### D2. bool_and and bool_or are min and max

Over booleans (false < true), `bool_and` is `min` and `bool_or` is `max`,
NULLs skipped and NULL without values. They reuse the `min_max_int`
state, whose comparison direction is taken from the function. The
argument must be `BOOLEAN`; `NULL` and quoted literals adapt as for
`NOT`.

### D3. Names

`stddev` and `variance` are aliases bound to `stddev_samp` and
`var_samp`, as in both databases; `builtinAggregate` maps names to
functions through a table, and `functions.aggregate_names` lists every
spelling so extensions cannot take them.
