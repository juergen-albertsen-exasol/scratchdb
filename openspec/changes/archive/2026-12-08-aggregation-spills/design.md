## Context

Step 13.2 (change `sort-spills`) brought spilling: the setting
`temp_directory`, temporary files whose names are deleted at once
(`spill.TempFile`), the chunk encoding of the write-ahead log reused for
spilled rows (`exec/encoding.zig`), and a gauge of what the limit leaves
(`spill.Gauge`, through `pipeline.Env.spill`). Hash aggregation
(`exec/aggregate.zig`: one `hash.GroupTable` and `States` per grouping
set), `DISTINCT` (`exec/distinct.zig`, a streaming hash set) and
`INTERSECT`/`EXCEPT` (`exec/setop.zig`, a counted hash set of the right
input probed by the left) still hold everything they have seen, and fail
with `resources` at the limit.

The owner asked for this change "with your recommendations"; the
decisions below took the recommended options and are open to review.

## Goals / Non-Goals

**Goals:** the three hash operators finish under the limit with the
results they have without it, for every aggregate function and grouping
form; nothing new to configure.

**Non-Goals:** see the proposal (joins, windows, a single huge group,
order-bound `DISTINCT`s, subquery sets, extension host memory, a cap,
compression, threads).

## Decisions

### D1. What spills

Hash aggregation (every grouped level, also the levels that
decorrelation builds), `SELECT DISTINCT` (and so `UNION`, which runs as
`UNION ALL` plus the level's distinct), `DISTINCT ON` without `ORDER BY`,
and `INTERSECT`/`EXCEPT` with and without `ALL`. Not spilled: the
`Distinct` after a sort (`DISTINCT ON ... ORDER BY`: its output must stay
in sort order) and the one of a recursive CTE's `UNION` (each run's new
rows go out in that run); the pipeline leaves `spilling` unset there.

### D2. When an operator spills: a budget of its own

As the sort does (design D5 of sort-spills), an operator takes a budget
at its first push: half of what the limit leaves then, at least 1 MiB
(`spill.Spilling.takeBudget`). Taken at the first push, not at `init`, so
that breakers below it (a sort, an aggregation feeding this one) have
already grown. After each push it compares what it holds with the
budget: `Distinct` its table (`GroupTable.bytesAllocated`), `SetOp` its
table and counts, and `Aggregate` everything allocated through a
`spill.Counter` it wraps around its allocator (groups, every state kind,
`DISTINCT` tables, the batch arena), so no state kind needs a size
function. Beyond the budget the operator is *frozen* (D3–D5).

The sort also spills when an allocation is refused for the limit and
retries; these operators do not: a batch that was half applied to the
group table and states cannot be taken back. A refusal before the
budget is reached fails as in step 13.1.

Without a limit or with `temp_directory = ''`, `pipeline.Env.spill` is
null and nothing spills (step 13.2).

### D3. Aggregation: spill rows, not states

Once frozen, a row whose group the table holds updates that group's
states as before; a row of any other group is written to one of 16
partitions by four bits of its keys' hash (`spill.partitionOf`: the top
bits first, so the low bits the hash table probes by still spread a
partition's rows). A spilled row holds what the aggregation needs to
finish without the source: the grouping set's keys, every argument of
every call except `grouping()` with its `FILTER` value, and, when the
level has a mask (decorrelation's left join), whether the row updates
aggregates (`Aggregate.row_types`). Each grouping set has its own
partitions. `finish` pushes the groups held, frees them, then runs each
partition in a pass of its own (`drain`): a fresh table and states,
filled from the partition's chunks, which may freeze in turn and spill
to 16 partitions one level deeper (up to 16 levels, the bits of the
hash), then pushes that pass's groups. Every row of a group not held
lands in the same partition in input order, so order-dependent
aggregates (`string_agg` without `ORDER BY`, ties of ordered ones) see
their rows in the same order. Sets without keys hold one group and never
spill.

This is how PostgreSQL's hash aggregation has spilled since version 13
(from documentation): keep the groups in the table, spill the tuples of
new groups to partitions, aggregate each partition later, repartition
when needed.

**Merge mode.** Aggregates that keep a value per row (`string_agg`,
`array_agg`, `median`, `percentile_cont`/`_disc`, `min`/`max` of lists
and structs: `Concat` and `Ordered` states) keep growing in groups that
are held, so keeping those groups gains little: in a `GROUP BY k` over
interleaved keys every group exists early. When a level has such an
aggregate and no `DISTINCT` aggregate, a frozen aggregation spills
*every* row, also those of groups held (`Mode.spill_all`), and each
partition's pass first takes over the held groups of its partition
(`takeOver`: their keys inserted, their states merged with
`States.combine`), then adds the spilled rows, which came later. Held
groups thus stay until all partitions are done, so the aggregation
freezes at half its budget, and a pass freezes when its own memory (a
`Counter` per pass) passes what the budget leaves beside everything the
aggregation holds, at least an eighth of the budget; a pass that froze
is the held set of the passes below it. A level whose held set is a
single group never freezes in merge mode: spilling cannot split one
group, and every level would only rewrite all of it. `Ordered` states
gain `combine` (rows of the source groups copied in their order), which
windows did not need (they run ordered aggregates per row).

Without merge mode (counts, sums, extremes, `DISTINCT` aggregates), held
groups keep their few bytes or their `DISTINCT` table; a `DISTINCT`
aggregate's table of held groups can still grow past the limit.

Rejected: spilling partial states (DuckDB's partitioned aggregate hash
tables keep states in a row layout that its buffer manager evicts, and
ClickHouse writes partially aggregated two-level buckets,
`max_bytes_before_external_group_by`; from documentation): every state
kind would need a serialized form, extension states included, which the
extension ABI does not have. Sorting the input by the keys through the
spilling sort and aggregating group by group (PostgreSQL's
`GroupAggregate`): every row is sorted and kept even when most groups
fit, where partitions only write the rows of groups that do not.

### D4. DISTINCT

Frozen, a row found in the set is dropped; any other row (every column,
the carried ones too) goes to a partition, since it may repeat another
spilled row. `finish` (new, called by the pipeline after the operators
above it have finished, before the sort) frees the set and pushes each
partition through a fresh `Distinct` one level deeper, which passes its
new rows downstream and may spill again; all levels share one file. A
key not in the frozen set has all its rows in one partition in input
order, so the first row of each group is still the one passed on; only
the groups' order changes. A `stop` from downstream ends it.

### D5. INTERSECT and EXCEPT

The build side (right input) freezes like a `Distinct`: a row found
counts as before, any other goes to build partition `p`. A probe row
(left input) found in the frozen table is decided as before (all rows of
a held key are in the table); any other goes to probe partition `p`.
`finish` runs each pair `p` through a fresh `SetOp` one level deeper
(build, then probe when needed), so equal rows always meet. `probeNeeded`
is true once frozen.

### D6. The file

One temporary file per operator (`spill.SpillFile`; deeper `Distinct` and
`SetOp` levels borrow it), created at the first spill. `Partitions.add`
appends one chunk per partition that gets rows of a batch, in the log's
encoding without checksums, and records offset and length per chunk;
passes read their chunks back by position, with a read buffer no larger
than the chunk (reading ahead would read other partitions' rows).
Constant vectors are flattened first (`spill.flat`), since the encoding
takes none. The file grows until the statement ends; its name is gone at
once (design D3 of sort-spills).

### D7. Results and order

Results equal those without the limit. Groups (and `DISTINCT` rows) of
partitions come after the groups held, so their order differs; SQL
promises none without `ORDER BY`, and `ORDER BY` sorts after them.

### D8. Adapted reference scenario

The reference's "Grouped aggregation spills under a small limit" groups
5,000,000 rows into 2,500,000 groups under 16 MiB. The scenarios here
use 8 MiB and up to 2,000,000 rows (500,000 groups), so that debug test
runs stay short; each one fails with `resources` when spilling is off
(checked for three of them in the tests).

### D9. Tests

`tests/slt/memory-management/aggregation_spills.slt` carries the SQL
scenarios. Zig tests force the budget (`Spilling.budget`, a gauge that
never limits): `aggregate.zig` compares spilled and in-memory results
over grouping sets with and without a mask, `FILTER`, a `DISTINCT`
aggregate, `grouping()`, and ordered `string_agg` (merge mode) at a
budget of 1 byte (every level freezes) and of 64 KiB; `distinct.zig` the
first row per group and a `stop` while draining; `setop.zig` all four
operators; `spill.zig` the counter and partitions read back. A
decorrelated aggregation (mask) cannot be made to spill from SQL: the
subquery runner's per-tuple entries reach the limit first.

### D10. Debug builds

Passes allocate tables and states afresh, which Zig's debug allocator
makes slow (a stack trace per allocation, AGENTS.md). In a ReleaseSafe
build a `string_agg ... ORDER BY` over 1,000,000 rows and 200,000 groups
under 8 MiB takes 1.3 s (0.25 s without a limit); in a debug build 20 s.
The scenarios are sized for debug runs.

## Risks / Trade-offs

- [Merge mode keeps held groups] The groups held at freezing stay until
  every partition has taken them over → the aggregation freezes at half
  its budget in merge mode.
- [Distinct aggregates] Held groups' `DISTINCT` tables keep growing → can
  still fail at the limit with few groups and many distinct values each.
- [Disk use] Deeper levels append to the same file → up to one more copy
  of the spilled rows per level; a cap is an open question.
- [Order of groups] Tests or users relying on insertion order without
  `ORDER BY` see a different order once spilling starts.
