## Context

Step 21 of `ROADMAP.md`. Four decisions of 2026-12-22 (the "Decided"
table, removed there by this change): one `VARCHAR` column `plan` of
indented rows; every statement with a plan, `ANALYZE` running writes for
real; PostgreSQL's option list with `ANALYZE`, `TIMING` and `FORMAT
TEXT|JSON`; `ANALYZE` shows rows and own time per operator, threads and
spilled bytes, estimates waiting for step 23.

How others show plans: PostgreSQL returns one text column `QUERY PLAN`
with an indented tree, `(cost=... rows=...)` estimates and, with
`ANALYZE`, `(actual time=a..b rows=n loops=l)` where the time includes the
node's children; `TIMING off` leaves times out; `FORMAT JSON` gives one
row (from documentation; no server ran locally). DuckDB 2.0.1 (tested)
draws boxes in a cell by default, has `FORMAT json` with
`extra_info` key/value pairs, and its `ANALYZE` shows rows and time per
operator excluding the children. SQLite's `EXPLAIN QUERY PLAN` returns
`id, parent, notused, detail` rows. ClickHouse returns one column
`explain` (from documentation).

The bound plan (`plan/bound.zig`) is a tree of query levels, each with a
source and the operators `pipeline.runQuery` builds for it; joins,
CTEs, set operations and subqueries hang off it. Execution is push-based:
each operator is a `Sink` for the one below and pushes into the one
above; breakers (aggregation, window, sort, distinct, the join's build
side) push their rows in `finish`. Parallel regions (`exec/parallel.zig`)
run copies of a chain's stages and probes per thread.

## Goals / Non-Goals

**Goals:** the decided surface; a plan text that is deterministic (so
`.slt` files pin it) and the same tree in plain `EXPLAIN` and in
`ANALYZE`; counters that cost nothing when `ANALYZE` is not used.

**Non-Goals:** estimates and costs; memory per operator; spilled bytes per
operator; `EXPLAIN` of `ALTER TABLE`; plans of past statements in a
system table.

## Decisions

### D1. Statement and parsing

`ast.Statement.explain` holds `ast.Explain`: `analyze`, `timing`
(optional: null when not written), `format` (`text`, `json`), the inner
statement (`*Statement`) and spans. `EXPLAIN` is read as a statement's
first word only (it leaves `later_statements`). After it: `ANALYZE`
followed by the statement; or `(` that does not start a query
(`queryAhead`, or `(` again) as the option list, each option a name and
an optional value word (`true`, `false`, `on`, `off`; `text`, `json`),
separated by commas; then the inner statement through `statement()`. Any
statement parses after `EXPLAIN`; which ones have a plan is the
session's question (D5), so `EXPLAIN SET ...` is a `binding` error, as is
`EXPLAIN EXPLAIN ...`. Option errors are `syntax` errors at the option:
unknown option, unknown value, repeated option, and `TIMING` without
`ANALYZE` true (PostgreSQL: "EXPLAIN option TIMING requires ANALYZE").

### D2. The plan tree (`exec/explain.zig`)

`explain.build(a, plan, how, top)` turns a `bound.Plan` into a list of
root `Node`s: `name`, `details` (ordered `Detail`s: key and value, a
single word, or a value written without its key, `bare`, as a `filter`'s
condition), `children`, and `at`/`op` (D3) for `ANALYZE`. `explain.text`
writes the rows (two spaces per depth, `name`, two spaces and the details
joined by `; `, then the actuals); `explain.json` writes the JSON array
with `types.text_formats.writeJsonString`. Living in `exec` lets it ask
`scan.morsels`, `stored.morsels` and `parallel.chainOf` what execution
would do.

Per query level the operators come in the order `runQuery` builds them
(spec "Plan rows"). A level's first stage (filter plus projections) is
shown only when it filters or computes: projections that are exactly the
source's columns in order, without a filter, are left out, so the identity
levels of join inputs, derived tables and `SELECT *` add no rows. A
projection that is a column reference prints the level's output name (or,
for a stage below a window or `unnest`, the source column's name); any
other its span. Spans are the user's text, or a view's text (the binder's
grown text, which `Plan.text` holds), so no expression printer is needed.

Implementation found expressions the binder makes without text of their
own (`exprIn`): decorrelation's domain columns and keys, `MERGE`'s action
and `CASE` columns, an upsert's key equalities (whose span is the whole
statement), a series' default step. A column reference without a
one-word text prints its input's column name where the caller knows the
input (join keys), else `#<index>`; a constant without its own text (or
whose text is a word such as `current_date`, folded) prints its value; any
other such expression prints `(generated)`. Sort keys print the output
column's name; `NULLS FIRST` is the only non-default (NULLs sort last in
both directions in this engine, `nulls_first orelse false`).

Names the bound plan lacked: `bound.Parquet.names` (the combined
schema's column names, for `columns:`), `bound.TableScan.name` (the
display name) and `names`, `bound.Cte.name`. The binder fills them where
it builds those values.

Parallelism in plain `EXPLAIN` (D7) is predicted (`Builder.threads`; never
inside a recursive part, which runs on one thread) by the rule
`parallel.tryRun` follows for a scan: `threads > 1`, a chain bottom
(`chainOf` reaches the scan; positions never), and at least two morsels
(`scan.morsels` after pruning, `stored.morsels` by `morsel_rows`), the
threads `min(threads, morsels)`. Chains with joins run regions even for
one morsel, and under a memory limit a region may take fewer threads;
plain `EXPLAIN` does not show those cases, `ANALYZE` shows what ran.

### D3. Counters (`exec/profile.zig`)

`pipeline.Env.profile: ?*Profile`. A `Profile` maps a key — the address of
a bound object (`bound.Query`, `bound.Join`, `bound.Subquery`'s query,
`bound.Cte`) and an `Op` (`scan`, `stage`, `aggregate`, `window`, `post`,
`expand`, `final`, `distinct`, `sort`, `distinct_on`, `limit`, `join`,
`setop`, `recursive`, `cte`, `write`) — to a `Counter` of atomics: `rows`,
`incl_ns`, `down_ns`, `threads`, `morsels`. The map is filled when
operators are made, under a mutex (`std.Io.Mutex`), never per batch.
Plain `EXPLAIN` uses the same keys to find nothing; `ANALYZE` looks each
node's key up: no counter is `never executed`.

Time is measured at the edges between operators. An `Edge` is a sink in
front of a sink: it records, per push, the rows and the time the push
took; the rows and time go to the producer's counter as output (`rows`,
`down_ns`) and the time to the consumer's counter as input (`incl_ns`).
A breaker's `finish` and a source's push loop add their elapsed time to
their own `incl_ns`. An operator's own time is `incl_ns - down_ns`
(clamped at 0). With one edge per connection the arithmetic needs no
knowledge of what is between two printed operators: an unprinted
identity stage's time falls between both and is not shown (it copies no
values). The clock is `std.Io.Clock.awake`, read twice per push of a
batch (up to 2,048 rows), so measuring costs little; without `ANALYZE`
no edge exists and `runQuery` builds exactly what it built before.

Threads: counters are atomics and each thread's copies of stages, probes,
per-thread sorts and partial aggregations get edges of their own to the
same counters, so rows and times add up over threads. The region's top
pushes into the level's operator through a `parallel.Top.downstream` edge
that only records the consumer's input (the per-thread edges counted the
stage's rows already). Work spread over threads by `Workers.forEach` (key
tables of a parallel build, merges of partial aggregations, window
ranges, sort merges) is measured as wall time on the calling thread.
When a region runs, `Run.region` records `threads` and `morsels` on the
scan level's counter. Each worker of a region (`workOrFail`) wraps the
connections of its copies in edges built top-down from the mode
(`stage`, `count`, `sort`, `collect`, `partial`) through the steps
(`level`, `join`, `setop`, whose `SetOp.counter` the readers use), the
counter `above` being the consumer of the next connection; its source
loop's time goes to the scan level's counter. `parallel.Top` carries the
level's entries behind such edges (`downstream`, `stage_entry`,
`aggregate_entry`), used instead of the stage's and aggregation's own
sinks. The merge of partial aggregations and the adoption of per-thread
sorts add their time to the level's `aggregate` and `sort` counters;
`prepareParts`/`insertPart` of a parallel build to the join's.

Repeated runs (correlated subqueries, LATERAL inputs, recursive parts,
inlined CTEs read twice) add to the same counters: the rows are totals
over every run.

### D4. Spilled bytes

`spill.Spill.written: ?*std.atomic.Value(u64)`, copied into every
`TempFile`, which adds each growth `grow` counts; truncating does not
subtract, so it is the bytes written over the statement. The session
makes the counter for `EXPLAIN ANALYZE` and the `total` row shows it
(as `settings.formatSize` writes sizes; `exec/explain.zig` has its own
copy, `exec` cannot import `session`) when not 0. Without a profile
`grow` counts as before; with one and no `usage` counter it still
advances `counted`. Per operator it would need every
spilling operator to report its files; left for later.

### D5. Running EXPLAIN (`session.zig`)

In `runInTransaction`, after `env` and `exec_env` are made: the inner
statement decides. Plain `EXPLAIN` binds it as its statement would
(`bind`, `bindInsert`, `bindDelete`, `bindUpdate`, `bindMerge`,
`bindCreateTable` with a query, `bindCopy`) into a `bound.Plan` and a
`explain.Top` (the write row: kind, target, details), builds the tree and
returns its rows like `DESCRIBE` (a collected `Result`, also for Flight
SQL's `Session.open`). Anything else fails with the `binding` message.

`EXPLAIN ANALYZE` makes a `Profile` (the database's allocator and `io`)
and sets `Session.explain_profile` while the statement runs, which
`runInTransaction` copies into `exec_env.profile` and
`exec_env.spill.written`, and runs the inner statement: a query binds and runs through `pipeline.run` into a
sink that counts and drops rows (outside the database lock, as queries
do); a write runs through `runInTransaction` itself with that `exec_env`
and a scratch `Result` (its count is the `total`'s rows). The plan to
describe is the first plan `pipeline.run` saw (`Profile.plan`, a copy:
callers keep their plans on the stack, e.g. `changeStatement`'s
`DmlPlan`, so a pointer dangled; `Profile.root` keeps the address of the
original top query, which its counters are keyed by, and the builder maps
the copy's top query to it); a write that ran no plan (`CREATE TABLE ...
IF NOT EXISTS` of an existing table) is described by the plan bound
before running it, every operator `never executed`. The plain binding
always happens first (it gives the write's row): every
write runs its plan through `pipeline.run` first (`Insert.run`,
`Dml.run`, the copy sink); key checks read stored rows through
`keycheck` without `pipeline.run`. The write's own row gets its rows
from the count and its time as the statement's wall time less its input's
inclusive time (what was left is the sink's work, key checks, the
commit's preparation). The `total` row's time is the wall time
from before binding to after the run.

`Session.returnsRows` says yes for `EXPLAIN`, so Flight SQL's
`CommandStatementUpdate` refuses it like other statements with rows.
`EXPLAIN` cannot be prepared (`parsePrepared` refuses it as other
non-query statements).

### D6. Never executed, stop and failures

An operator that never got a counter was never made: a subquery no row
reached, a join's input below an empty build side, the right input of an
`INTERSECT` whose left side ended. A `LIMIT` that stops early leaves
operators below it with the rows they produced before `stop`. A failing
statement fails `EXPLAIN ANALYZE` with its error; nothing is shown.

### D7. Deterministic tests

Times vary, so `.slt` files use `TIMING false`; rows per operator do not
depend on threads except for the scan's `threads:`/`morsels:` details,
so explain files set `threads` themselves, and the scenarios with
threads read Parquet files (morsels are row groups, not
`--morsel-rows`). Session tests check the time format.

## Risks / Trade-offs

- [Own time from inclusive minus downstream] Clock reads per batch add a
  little to every operator; the times include the edges' own cost. →
  Only with `ANALYZE`; batches are up to 2,048 rows.
- [Prediction of parallelism in plain `EXPLAIN`] It can differ from what
  runs (memory limit, chains with joins). → `ANALYZE` shows what ran;
  the spec says "would run".
- [Spans as expression text] A rewritten expression shows the text it came
  from (a `BETWEEN` as written, a pushed-down conjunct as its part of the
  `WHERE`). → It is the user's text, which is what they look for.
- [Writes under ANALYZE] They write, as PostgreSQL's do. → The spec says so;
  `BEGIN ... ROLLBACK` undoes them.

## Alternatives considered

- A pretty-printer of bound expressions: bound expressions are rewritten
  (casts, column indexes into other rows) and would print unlike the
  user's SQL; spans need no code.
- Counters inside every operator: every operator and its parallel copies
  would change; edges keep operators unchanged.
- Running `ANALYZE` on one thread: simpler counters, but the plan would
  not show what the statement does.
- Structured rows (`id`, `parent`, `operator`, `detail`) as SQLite: harder
  to read, rejected by the owner.
