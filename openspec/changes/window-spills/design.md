## Context

The window operator (`exec/window.zig`) copies every input row into
chunks, and `finish` computes the calls one specification (partition and
order keys) at a time over all rows, then pushes the rows with one result
column per call. Step 13.3 built hash partitions in temporary files and
the pattern "freeze beyond a budget, write rows to 16 partitions, finish
each through a fresh operator one level deeper"; step 13.4 used it for
the join, writing everything held at the freeze.

The owner asked for this step "with your recommendations"; the
decisions below took the recommended options and are open to review.

## Goals / Non-Goals

**Goals:** windows with `PARTITION BY` finish under the limit with the
results they have without it, for every function and frame; nothing new
to configure.

**Non-Goals:** see the proposal.

## Decisions

### D1. When the window spills

At the first push the window takes its budget (half of what the limit
leaves, at least 1 MiB). After each push it compares what it holds with
it: the storage arena's capacity, the `chunks` and `refs` lists, and an
estimate of what `finish` will allocate per row (`finish_bytes_per_row`
= 24 bytes plus 16 per call: sorted positions, peer groups, frame bounds
and a result value), since `finish` allocates in proportion to the rows
held and must fit in what the budget leaves beside them. Beyond the
budget it freezes, as the join does (design D3 of join-spills): every row
held is written to one of 16 partitions by the hash of its spill columns
(D3), the rows are freed, and every later row is written to its
partition too. If every row held lands in one partition (one partition
of the window, almost surely), it does not freeze and never tries again:
it stays in memory and fails at the limit. A window whose calls have no
`PARTITION BY` never freezes.

### D2. Hash partitions instead of an external sort

Rows of one window partition have equal `PARTITION BY` values, so they
land in one hash partition; a hash partition is a set of whole window
partitions, and the window in memory computes it exactly as it would
compute them among all rows. `finish` runs each hash partition through a
fresh `Window` one level deeper (sharing the file), which may freeze in
turn (up to 16 levels). The roadmap's wording ("sorts them externally by
partition and order keys and computes one partition at a time") named an
external sort; the hash partitions reach the same goal with the pieces
of step 13.3, write each row once per level instead of sorting runs and
merging them, and keep the order keys to the window in memory. DuckDB
also hash-partitions window input by its partition keys (from
documentation); PostgreSQL sorts by partition and order keys through its
spilling sort and streams partitions (from documentation).

### D3. Calls of different partitions: stages

Hash partitions by the values of `PARTITION BY a` serve every call whose
`PARTITION BY` includes `a` (`a, b` partitions lie within `a`
partitions). The window picks the spill columns covering the most calls
(fewest columns on a tie) among its calls' partition lists. When it
freezes and calls are left that those columns do not serve (`PARTITION
BY b`, or none), `finish` builds two stages: the hash partitions run
through windows with the served calls only, whose output (input columns,
then those results) feeds a second `Window` over the remaining calls; its
inputs are the first stage's columns (the extra ones are only carried),
it spills by its own choice of columns when it must, and a last sink
puts the result columns back into the order of the calls. Stage plans
(`bound.Window` with the subset of calls and the extended inputs) live in
an arena of the window.

### D4. Order and stops

Rows of a spilled window come partition by partition (and stage by
stage), so their order differs from the window in memory; SQL promises
none without `ORDER BY`. A `stop` from downstream (a `LIMIT`) ends the
remaining partitions.

### D5. Tests

`tests/slt/memory-management/window_spills.slt` carries the SQL
scenarios (8 MiB, up to a million rows). Zig tests in `pipeline.zig`
force the budget (`Env.spill_budget`) and compare spilled windows with
windows in memory: ranks, `lag`/`lead` with `IGNORE NULLS`, value
functions, aggregates over sliding, growing and whole frames, a
`DISTINCT` aggregate, `QUALIFY`, two stages (calls with different
partitions, also one without `PARTITION BY`), a `LIMIT`, and one
partition (no freeze).

## Risks / Trade-offs

- [Estimate] `finish_bytes_per_row` is an estimate; a call that
  allocates more per row (segment trees of wide states, `string_agg`
  over long frames) can still reach the limit in a partition group that
  the estimate let through.
- [Stages] A second stage writes every row again with the first results
  attached → more disk traffic for queries mixing partitionings.
- [Disk use] Up to one more copy of the rows per level; a cap is step
  13.6.
