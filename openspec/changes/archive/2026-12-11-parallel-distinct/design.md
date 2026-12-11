## Context

Parallel regions (`src/exec/parallel.zig`, changes `parallel-scans` and
`parallel-joins`) run a level's source through a chain of steps (levels
that filter and project, join probes) on up to `threads` threads; the
top of a region is the level's first stage followed by the gate (rows in
morsel order), a per-thread partial aggregation merged by first
appearance, or the gate alone in front of the level's own operator.

What still runs on one thread:

- `DISTINCT` and `DISTINCT ON` without `ORDER BY` (`exec/distinct.zig`)
  sit behind the gate: every row of the region is hashed and probed on
  the statement's thread.
- A level whose source is a set operation is not a chain:
  `runSetOperation` runs each operand with `runQuery` (each possibly a
  region of its own whose gate feeds the operator), `UNION` into the
  level, `INTERSECT`/`EXCEPT` into `exec/setop.zig`'s build side (a
  `GroupTable` with a count per distinct row) and probe.
- An aggregation with a `DISTINCT` call is not `Aggregate.mergeable`, so
  the region gates every row into the level's aggregation, whose `State`
  keeps a `seen` table of (group id, arguments) per call.

## Goals / Non-Goals

**Goals:** these operators use every core; their results and the order of
rows and groups without `ORDER BY` equal those of one thread; memory stays
bounded by the memory limit as before.

**Non-Goals:** see the proposal.

## Decisions

### D1 `DISTINCT` drops repeats per thread, before the gate

Each thread of a region in `stage` mode whose level has `DISTINCT` (or
`DISTINCT ON` without `ORDER BY`) puts a `distinct.Local` between its
stage and the gate: a `GroupTable` over the level's key columns (the
output columns, or the `DISTINCT ON` keys). A row whose key the table
holds is dropped; a new one is added and passed on. The level's own
`Distinct` stays where it is, behind the gate.

Why this keeps the result of one thread: a thread takes morsels in
increasing order and pushes their rows in order, so a row its table
already holds has an earlier occurrence in source order; dropping it
cannot drop the first row of a group, which is the one `DISTINCT` keeps
(with its hidden sort keys and, for `DISTINCT ON`, its other columns).
The level's `Distinct` therefore sees a subsequence of the rows that
contains every group's first row, in order, and passes on exactly what it
would pass on alone. `LIMIT` still stops the region early.

Bounds: the table is cleared when it holds more than `local_bytes`
(4 MiB); after a clear, a thread whose table dropped fewer than one row
in eight since the last clear stops filtering (values barely repeat: the
work would be done twice). Clearing only drops fewer repeats, never a
first row. The 4 MiB count toward what a thread may hold under a memory
limit (`per_thread` in `segment`).

Rejected: per-thread tables merged by position at the end (as partial
aggregation does). It parallelizes all-distinct inputs too, but loses
streaming: `SELECT DISTINCT ... LIMIT n` would read everything, and every
distinct row is inserted twice anyway.

### D2 Set operations: operands as chains into the result level

`runSetOperation` gets the result level and its first stage. For each
operand that is a streaming level (filter and projections only, D4 of
parallel-scans) over a chain, `parallel.tryRunOperand` runs a region
whose steps are the operand's chain, the operand's own level, and for
`INTERSECT`/`EXCEPT` without `ALL` a `setop` step; its top is the result
level's stage (identity projections, never an aggregation) with the
per-thread `DISTINCT` of D1 when the level is distinct, then the gate.
`UNION` runs the left operand's region, then the right one's (unless a
`stop` came back); the result level's `Distinct` behind the gate sees
rows in the order of one thread. A thread's `distinct.Local` lives for one
region, so it is per operand; D1's argument holds within each, and the
right operand's rows come after the left's in both runs.

The `setop` step (`SetOp.probeRead`) only reads: per row it finds the
row's count and passes it when `INTERSECT` finds one or `EXCEPT` none,
without counting down. Rows pass in order through the gate. `ALL`
counts down per row, so which repeat passes depends on the order: its
probe stays on one thread behind the left operand's region, as does the
probe of an operator whose build side froze (its probe spills rows).

### D3 Set operations: the right input counted per thread

`parallel.buildSetOp` runs the right operand as a region with the
`count` top: each thread's `setop.Local` (a `GroupTable` over all
columns and a count per row) counts the rows of its morsels. When a
thread ends, or its table holds more than its share (half the
operator's budget divided by the threads, as for partial aggregations),
it is absorbed into the operator under the region's lock
(`SetOp.absorb`): each row is found or added with its count added, so
the operator's table and counts equal those of one thread (the order
of ids differs, which nothing observes). A frozen operator counts rows
it holds and spills the others, `count` times for `ALL` (once
otherwise: only "some" matters). When the right input is not a chain,
it runs as before.

### D4 `DISTINCT` aggregates: pairs per thread, merged by partition

`Aggregate.mergeable` admits `DISTINCT` calls of `count`, `sum`, `avg`,
`min`, `max` (not of lists or structs), `bool_and`, `bool_or` and the
variances and standard deviations: their states combine and do not
depend on the order of rows. A partial aggregation (one per thread) sets
`States.collect_distinct`: a `DISTINCT` call only records its new
(local group id, arguments) pairs in its `seen` table, as one thread
does, without updating its state. At the merge:

1. Groups are absorbed in order of first appearance, as before;
   `absorb` now also returns, per partial, where each of its groups went
   (`map`). `DISTINCT` calls are skipped there.
2. Per partial and `DISTINCT` call, on several threads (`forEach`): each
   pair gets the level's group id and the hash of (group id, arguments);
   pairs are sorted into `distinct_parts` (64) partitions by its top
   bits.
3. Per partition, on several threads: a `GroupTable` over (group id,
   arguments) takes the pairs of every partial; each new one updates a
   state of the call's function without `DISTINCT` (`plain`), indexed by
   the partition's own numbering of the groups it holds.
4. On the statement's thread: each partition's states are combined into
   the level's state of their groups (`State.combine`).

A pair lands in one partition only, so each distinct pair counts once.
A value repeated in many groups or a group with many values spreads over
the partitions, so neither `count(DISTINCT x)` over a whole table nor
many groups with few values each keep one thread busy. Errors in step 3
(an overflowing sum) are reported from the lowest failing partition, so
they are deterministic; that a partial sum overflows where the whole
would not is accepted, as for partial `sum` (step 15.1).

Where the partitioned merge cannot run, the pairs go into the level's
own `seen` tables on the statement's thread (`Aggregate.feedDistinct`:
`States.update` with the level's group ids, so the level deduplicates
as one thread does): when a partial is absorbed early (it outgrew its
share under a memory limit), and from then on for every partial of that
region, since the level then holds pairs of its own. A chain that runs
more than one region in partial mode (a spilled join's partitions, or the
unmatched rows of a right or full join) gates into the level's
aggregation as before when it has `DISTINCT` calls (`runChain`), since a
second merge would not see the first one's pairs.

Rejected (2026-12-11, ROADMAP): merging whole per-thread tables on one
thread; with many distinct values it inserts nearly every value again.

### D5 Memory

Per-thread tables come from the statement's accounting allocator.
`distinct.Local` is bounded by D1; `setop.Local` and the partials by
their share (D3, D6 of parallel-scans). The partition tables of D4
together hold at most the pairs the partials hold, and are freed after
step 4; the partials' `seen` tables are freed with the partials. The
level's operators spill as before.

## Risks / Trade-offs

- [All-distinct input to `DISTINCT`] → the per-thread tables stop after
  their first clear (D1); the level's `Distinct` still does one insert
  per row on one thread.
- [Overflow in a partition's partial sum where one thread's sum would
  not overflow, or the reverse] → accepted as for partial `sum`; the
  message is the same.
- [Memory at the merge of D4: partition tables beside the partials'
  pairs] → bounded by the shares; a statement over the limit fails as
  "Queries at the limit" says.

## Found during implementation

- A grouped `DISTINCT` aggregate whose groups all stay in memory can
  still fail at the limit, at any number of threads and before this
  change too: with `CREATE TABLE u AS SELECT generate_series AS x FROM
  generate_series(1, 200000)` and `memory_limit = '24MiB'`, `SELECT
  count(*), sum(c) FROM (SELECT x % 50000 AS g, count(DISTINCT x) AS c,
  sum(DISTINCT x % 3) AS s FROM u GROUP BY g)` fails with `resources`.
  The `seen` tables of held groups keep growing after the aggregation
  froze, and only rows of new groups spill. The scenario of the
  `memory-management` delta spec therefore uses keyless `DISTINCT`
  aggregates; spilling the pairs of held groups is left for a later
  change.
- Timings, release build, 20 million rows, 8 threads, against the commit
  before: `count(DISTINCT x)` over 20 million distinct values 1.55 s →
  0.46 s; grouped `count(DISTINCT s)` 0.68 s → 0.10 s; `SELECT DISTINCT
  s` (50,000 values) 0.28 s → 0.03 s; an `EXCEPT` 0.59 s → 0.12 s.
  Unchanged at one thread.

## Tests

Spec scenarios as SQL logic tests at 1 and 4 threads
(`tests/slt/query-execution/parallel_distinct.slt`,
`tests/slt/memory-management/aggregation_spills.slt`); Zig tests in
`parallel.zig` compare 4 and 12 threads with one (rows, order, batches
where the gate keeps them) for `DISTINCT`, `DISTINCT ON`, `UNION`,
`INTERSECT`, `EXCEPT` (with and without `ALL`), `DISTINCT` aggregates
(grouped, keyless, grouping sets, `FILTER`, through joins), with forced
small budgets (early absorption, spilling), and count the regions and
partitioned merges they expect.
