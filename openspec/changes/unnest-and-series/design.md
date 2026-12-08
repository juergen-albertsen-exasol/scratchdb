## Context

Lists became values in step 11.1 (`list-values`). Rows that come from a
list or a series need a source that produces rows from argument values,
and select-list `unnest` needs rows to multiply inside a query level.
LATERAL derived tables and their decorrelation (design D5, D7 of
zig-correlated-subqueries) already run a subquery once per distinct
tuple of outer values.

Decisions taken 2026-12-08 with the recommended options (the owner asked
to apply step 11 "using your recommendations without asking").
DuckDB 2.0.1 tested locally; PostgreSQL from documentation.

## Goals / Non-Goals

**Goals:** `unnest`, `generate_series`, `range` in `FROM`, `WITH
ORDINALITY`, implicit LATERAL, select-list `unnest`.

**Non-Goals:** see the proposal.

## Decisions

### D1. Table functions are a source, made lateral by decorrelation

`bound.Source.generate` holds a `bound.Generate`: the kind, the argument
expressions, `ordinality`, and an optional domain slot. A table function
in `FROM` binds as a query level over that source (`Binder.generateLevel`),
its arguments bound under a frame as a LATERAL derived table's query is:
references to the items before it (implicitly LATERAL, as PostgreSQL and
DuckDB do for functions in `FROM`) and to outer queries become
parameters. With parameters, the level is decorrelated like any LATERAL
input; `decorrelate.generateSource` sets `Generate.domain`, so the
function runs once per domain row (its arguments evaluated over the
domain batch) and each output row starts with that domain row. The join
built for a LATERAL input then matches rows to their tuples. No new join
or subquery machinery is needed.

Column names follow PostgreSQL and DuckDB: `unnest` (each list),
`generate_series`, `range`, `ordinality`. The reference spec
(`memory-management`) names the series column `value` (DataFusion's
name, from the earlier implementation); we follow PostgreSQL and DuckDB
instead, and the pending records use `generate_series`. An alias without
column list names a single column (`unnest(l) AS u`).

`unnest` takes several lists, zipped and padded with NULL (PostgreSQL's
multi-argument `unnest`); DuckDB's table function takes one. Series:
DuckDB's signatures (one to three arguments, `range` excluding `stop`,
`DATE` arguments as `TIMESTAMP`); integer series are `BIGINT`; timestamp
steps are added repeatedly (calendar months and days; in the session's
zone for `TIMESTAMPTZ`), as both do (DuckDB tested:
`range(TIMESTAMP '2024-01-31', ..., INTERVAL 1 MONTH)` gives Jan 31, Feb
29, Mar 29, Apr 29). A step of 0 is an `execution` error (DuckDB fails at
bind time for constants; PostgreSQL at run time); overflow ends the series.

`exec/generate.zig` builds output batches in an arena reset after each
batch is pushed, so a series of millions of rows needs one batch of
memory.

### D2. Joins keep build order per key

A LATERAL input runs into a hash join's build side keyed by its domain
columns. Build chains used to prepend (`heads`/`next`), so a key's rows
came out reversed: `unnest([1, 2, 3])` gave 3, 2, 1 per row. `join.Build`
now also keeps `tails` and appends, so every hash join returns a key's
build rows in input order. This costs one `u32` per distinct key. No
result was specified to depend on the old order.

### D3. Select-list `unnest` expands between two projections

`unnest(l)` in a select list binds as a call of `Function.unnest` whose
`option` numbers it within the level (at most 256). `Binder.srf` says
where it may appear: collected while the select list's items are bound,
`nested` inside an `unnest` argument, forbidden elsewhere (also inside
aggregate and window arguments, checked through `agg`/`win`). After the
grouped and window rewrites, `assembleUnnest` builds `bound.Unnest`:
`inputs` are the lists' arguments, then each level column the projections
use; the projections (hidden `ORDER BY` keys included) are rewritten onto
the expanded row (`decorrelate.mapExpr` with `Map.unnest`, the call
becoming the column of its index). `HAVING`, `QUALIFY`, `GROUP BY` keys
and window inputs reached through an alias are refused.

The pipeline then runs the level's last projection stage over
`Unnest.inputs`, `generate.Expand` (each row repeated for its longest
list, elements in the list columns), and a final stage of the
projections. `DISTINCT`, `ORDER BY` and `LIMIT` follow unchanged. A
correlated level puts the domain columns right after the lists in
`inputs` (`decorrelate.level`), so they pass through the expansion.

Rewriting select-list `unnest` into a LATERAL join (as some engines do)
was considered: it would need the level split into two levels and
parameters built after binding; the expansion stage is smaller and keeps
the evaluation order (grouping and windows before `unnest`) that
PostgreSQL and DuckDB have.

### D4. A first LATERAL item

A `LATERAL` derived table with no `FROM` item before it got a lateral
frame whose parameters nothing filled ("domain slot 0 has no rows", an
`internal` error) when it referenced an outer query. Such an item now
gets a derived frame (`tableRef`: `before`), through which references
reach the frames further out, as for any derived table. Table functions
use the same rule.

## Risks / Trade-offs

- [The expansion copies every value of the expanded rows] → one batch at
  a time; typed copies can follow if a benchmark asks.
- [Hash join chains need `tails`] → 4 bytes per distinct key.
