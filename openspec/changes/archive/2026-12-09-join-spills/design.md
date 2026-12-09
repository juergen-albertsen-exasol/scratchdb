## Context

Step 13.3 (change `aggregation-spills`) brought hash partitions to
temporary files (`spill.Partitions`, `spill.SpillFile`, `partitionOf`), a
budget per operator taken at its first push (`Spilling.takeBudget`) and
the pattern "freeze beyond the budget, write what does not fit to 16
partitions, finish each partition through a fresh operator one level
deeper". The join (`exec/join.zig`) copies its whole right input into a
`Build` (row chunks, a `GroupTable` of keys, chains per key) and probes
it with the left input; at the limit it fails with `resources`.

The owner asked for this step "with your recommendations"; the
decisions below took the recommended options and are open to review.

## Goals / Non-Goals

**Goals:** a hash join of every kind finishes under the limit with the
rows it has without it; nothing new to configure.

**Non-Goals:** see the proposal (nested loops, LATERAL and kept build
sides, windows, a cap, hybrid hash join, compression, threads).

## Decisions

### D1. Which joins spill

A join with key pairs (`left_keys`), not LATERAL and without
`keep_build`: the pipeline sets `Join.spilling` only for those. A nested
loop pairs every row with every row, so there is no key to partition by;
a LATERAL join builds per left batch (small by construction); a kept
build side is read again by later runs of a correlated subquery, which
partition files consumed by `finish` cannot serve.

### D2. When the build side spills

At the first build push the join takes its budget (half of what the
limit leaves, at least 1 MiB), as the other operators do. After each
build push it measures what the build holds: the storage arena's
capacity, the lists (`chunks`, `refs`, `next`, `heads`, `tails`) and the
key table (`GroupTable.bytesAllocated`). Beyond the budget the join
*freezes*.

### D3. Freezing writes the whole build side out (grace hash join)

Frozen, the join writes every build row it holds to one of 16 partitions
by the hash of its key values (`hash.hashRow` over the evaluated
right-key vectors), frees the build side, and from then on writes every
further build row to its partition too. The probe side then writes every
left row to the probe partition of the same number (the hash of its
left-key vectors; keys of a pair have one type, so equal keys hash
equally). `finish` joins each pair `p` through a fresh `Join` one level
deeper (its build from build partition `p`, then its probe from probe
partition `p`), which may freeze in turn (up to 16 levels, the bits of
the hash), and frees the pair's chunks.

Rows with a NULL key (outside the `null_safe` ones) never match. Build
rows with one are dropped unless the join keeps build rows (`RIGHT`,
`FULL`), probe rows with one unless it keeps probe rows (`LEFT`,
`FULL`); kept ones go to the partition of their hash like any other row
and come out unmatched in their pair. A pair runs when its probe side
can produce rows (`probeNeeded`: build rows, or a join that keeps probe
rows) or its build rows must come out unmatched; empty pairs are
skipped.

**One key that does not fit.** If, at freezing, every row held lands in
one partition, the rows (almost surely) share one key, and partitioning
would rewrite them at every level without splitting them. The join then
does not freeze and never tries again: it keeps building in memory and
fails at the limit, as a single group does in the aggregation.

Alternatives: *hybrid hash join* (PostgreSQL keeps batch 0 in memory
and spills the others, from documentation; DuckDB radix-partitions the
build side and processes as many partitions per round as fit, spilling
probe rows of the others, from documentation): keeping a part of the
build side saves writing it, but needs the table rebuilt for the kept
partitions and their probe rows sorted out at probe time. Writing
everything is simpler and costs one extra write and read of the rows
that would have stayed; it can grow into a hybrid join later without
changing results. *Sort-merge join over the spilling sort*: sorts both
inputs completely even when only a little does not fit.

### D4. Order

Rows of a spilled join come pair by pair, so their order differs from
the join in memory; SQL promises none without `ORDER BY`. A join that
does not freeze keeps its order.

### D5. Files

One `SpillFile` per top-level join, created at the first spilled row,
borrowed by the deeper levels; build and probe rows of every partition
are appended as chunks in the log's encoding (`Partitions.add`). Build
chunks hold the right input's columns, probe chunks the left input's;
keys are evaluated again when a pair runs. The file's name is gone at
once and its space returns when the statement ends.

### D6. Tests

`tests/slt/memory-management/join_spills.slt` carries the SQL scenarios
(8 MiB, at most a million rows a side, so debug runs stay short). Zig
tests in `join.zig` force the budget (`Spilling.budget`) and compare a
spilled join with the one in memory for every kind, with a residual,
NULL and null-safe keys, merged columns, duplicate keys, a `stop` while
pairs run, budgets of 1 byte (every level that can freezes) and 64 KiB,
and the one-key case (no freeze).

## Risks / Trade-offs

- [Everything written] Once frozen, both inputs are written and read
  once more, also the part that would have fit → slower than a hybrid
  join by up to that write; acceptable until benchmarks say otherwise.
- [Skew] A partition dominated by a few huge keys is rewritten at each
  level until it fits or every row lands in one partition.
- [Disk use] Up to one more copy of the rows per level; a cap is step
  13.6.
