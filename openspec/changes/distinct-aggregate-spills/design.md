## Context

Hash aggregation (`src/exec/aggregate.zig`) spills since step 13.3
(change `aggregation-spills`): after a push leaves the aggregation above
its budget it freezes; a row of a group the table holds still updates
that group, a row of any other group is written to the set's partitions
and aggregated in a later pass (`drain`). A `DISTINCT` call keeps a
`seen` table per call (`State.seen`, keyed by group id and arguments);
a row updates the call's state only when its pair is new there. After a
freeze the held groups keep inserting into `seen`, so a call with many
values per held group (few groups, or no `GROUP BY` at all) grows
without bound and fails at the limit. `merge_groups` (merge mode) is
never on with a `DISTINCT` call, so only the plain frozen mode matters.

## Goals / Non-Goals

**Goals:** the pairs of held groups spill once frozen, in every place a
set freezes (the level, a draining pass, the level of a parallel
aggregation); results unchanged; held memory bounded by the budget.

**Non-Goals:** window `DISTINCT` aggregates; spilling inside
`DistinctMerge`; the order of output rows (unchanged anyway).

## Decisions

### D1: Pairs of held groups go to per-call partitions after the freeze

`SetState` gets `pairs: []spill.Partitions` (one per aggregate call,
allocated on the first pair written, from the backing allocator, like
`parts`). In `addRows` with mode `frozen`, a `DISTINCT` call's update of
held rows does not go to `States.update`; `spillPairs` instead:

1. drops rows whose `FILTER` is not true and, unless the function
   receives NULLs, rows with a NULL argument (the rows `distinctRows`
   would drop);
2. drops rows whose pair the call's `seen` table holds (`find`, no
   insert: the table stays as it was at the freeze);
3. writes the rest as rows `(group id BIGINT, arguments...)` (the
   `seen` table's types) to `pairs[i]`, partitioned by
   `hash.hashRow` over all columns of the pair at depth 0.

The same file (`Aggregate.file`) holds them. The group id is the set's
own, so a draining pass writes ids of its pass set. `feedDistinct`
(parallel absorption into a frozen level) routes through `spillPairs`
too, with the filter column omitted (its pairs passed the filter in the
partial).

Rejected: bounding the `seen` tables in memory and merging them as
`DistinctMerge` does (option 2 of the open question): it only moves the
limit. Rejected: spilling whole rows of held groups too (as merge mode
does), which would need non-`DISTINCT` states to combine, re-reading
every row.

### D2: Pairs are counted before the set is emitted

`drainPairs(set, depth)` runs before every `emit` of a set that holds
pair partitions (in `finish` for the level's sets, in `drain` for a
pass). It first frees the calls' `seen` tables (no longer needed: every
spilled pair is new relative to them), then per call and partition:

- a `GroupTable` of the pair types, allocated through a `spill.Counter`
  of its own over `Aggregate.gpa`, is swapped into the state's `seen`;
- each chunk is read (`SpillFile.read`) and passed to `States.update`
  with the group ids from column 0 (and a constant `true` filter
  column when the call has a `FILTER`), so `distinctRows` deduplicates
  against the partition's table and updates the state for new pairs;
- when the table holds more than `max(budget - held, budget / 8)` (as
  merge mode's passes) and `depth + 1 < spill.levels`, the partition
  freezes: later rows whose pair the table holds are dropped, the others
  are written to a deeper `Partitions` at `depth + 1` (next four bits of
  the same hash), drained after the table is freed.

A pair lands in exactly one partition at each level, and a pair either
reached the table before it froze (later copies dropped) or every copy
went deeper, so each distinct pair updates the state exactly once.
The state is restored to `seen = null` afterwards; nothing inserts into
it again, since emission follows.

Cost: every pair of a held group after the freeze is written and read
once per level it passes (usually one), O(pairs) work and I/O; the
lookup in the frozen `seen` keeps repeated pairs from being written.

### D3: Where the freeze applies

`a.frozen` (the level) and the local `frozen` of `drain` both pass mode
`frozen` to `addRows`, so a pass that freezes spills its held groups'
pairs to its pass set's `pairs`, drained before the pass emits. Sets
without keys (no `GROUP BY`, or the empty grouping set) hold their one
group: after the freeze their `DISTINCT` pairs spill the same way.
Parallel regions: a frozen level gets batches pushed (`raw`) or partials
absorbed (`feedDistinct`), both covered.

## Risks / Trade-offs

- A `DISTINCT` aggregate over one group now writes its new values to
  disk after the freeze instead of failing; with `temp_directory = ''`
  it fails as before.
- `max_temp_directory_size` caps the files as for every spill.
