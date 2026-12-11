## Context

Step 15.1 (`parallel-scans`) built parallel regions (`src/exec/parallel.zig`):
a query level whose source is a Parquet scan or a table, read through a
*chain* of levels that only filter and project, runs on up to `threads`
threads; morsels are handed out in order, a gate passes batches
downstream in morsel order, and the earliest morsel's failure is the
statement's. A join source ends a chain: `runJoin` (`exec/pipeline.zig`)
runs the right input into the join's build side, then the left input
through its probe, each input possibly a region of its own, but the
build (copying rows, hashing keys, inserting them into one
`hash.GroupTable`) and the probe run on the statement's thread behind
the gate.

The join operator (`exec/join.zig`): `Build` holds the right input's
rows in chunks, a `GroupTable` over the keys, `heads`/`tails` per key and
`next` per row, so a key's rows chain in input order; the probe looks up
each left row and pushes pairs in batches; right and full joins mark
matched build rows and emit the others in `finish`. With a budget it
spills (change `join-spills`): beyond the budget it writes every build
row to 16 partitions of a temporary file, then every probe row, and
`finish` joins each partition pair through a join one level deeper.

## Goals / Non-Goals

**Goals:** a join's build and probe use up to `threads` cores; several
joins in a row (`a JOIN b JOIN c`) are probed by the same threads, and
what follows (the level's filter and projections, partial aggregation)
runs on them too; the result and its order equal those of one thread for
joins that do not spill; spilling joins spill per thread and join their
partitions on several threads.

**Non-Goals:** see the proposal (`DISTINCT` and set operations in
15.2.2, sort and window in 15.3, LATERAL and kept build sides, join
reordering).

## Decisions

### D1 Chains through joins

A chain (D4 of parallel-scans) becomes a list of *steps*, bottom-up: a
`level` step is a level's filter and projections, a `join` step is the
probe of a join. `chainOf` continues through a `.join` source when the
join is not LATERAL, has no kept build side (`keep_build`), every key,
the residual and the merged columns are safe for threads (`safe`), and
its left input is a streaming level; it appends the join step, then the
left input's level, and goes on into the left input's source. So for
`SELECT ... FROM a JOIN b ON ... JOIN c ON ... GROUP BY ...` the chain is
`a` → `a`'s level → probe of `a ⋈ b` → its level → probe of `(a ⋈ b) ⋈ c`
→ partial aggregation. The right inputs are not part of the chain: they
are built first (D2).

Each thread builds its own copy of every step: a `Stage` for a level, a
`join.Probe` for a join (D4).

### D2 Builds come first, outermost first

Before the region runs, the joins of the chain are built in the order
one thread builds them: the outermost first (one thread runs the outer
join's right input, then its left input, whose join builds its own right
input). A join's build is parallel when its right input is a chain (D3),
otherwise the right input runs as today into the join's serial build
sink (`runQuery`, possibly a region behind the gate). If an inner, right
or cross join's build side is empty, nothing below it can produce rows:
as with one thread, the joins below it are not built and the source is
not read; the steps above it still run (`finish` of outer joins above,
D5).

Once a join is built, the region runs even with one thread or one
morsel: the builds cannot be repeated by the serial path.

### D3 Parallel build: collect per thread, insert per partition

A *build region* runs the right input's chain with a `collect` top: each
thread pushes its rows through the right level's filter and projections
into its `join.Collector`, which per batch evaluates the right keys,
drops rows with a NULL key (outside `null_safe`) unless the join keeps
unmatched build rows, copies the rows' columns and keys into the
thread's arena (`Build.arenas[w]`), and computes each row's hash and its
*table partition*. A collected chunk carries the position of its batch
(morsel, batch number) and its rows grouped by table partition (a
counting sort: an array of row numbers and `table_parts + 2` offsets; the
last group holds the NULL-key rows, which go into no table).

When the region ends, the chunks of all threads are sorted by position,
which gives every row its id in the order one thread would have given.
The table is then built in `table_parts` (64) partitions, each a
`GroupTable` with its `heads` and `tails` (`Build.parts`); `next` stays
one array over all rows. Threads take partitions from a counter; for its
partition, a thread walks the chunks in order and inserts that
partition's rows in id order, so every key's chain lists its rows in the
order of the right input. Keys are not copied again: the table adopts
the collected key vectors (`GroupTable.adopt`, `insertHashed`), which
live in `Build.arenas` until the build side is freed. A row's table
partition is the top six bits of its hash multiplied by a fixed odd
constant, which mixes all 64 bits; spill partitions use the top bits of
the hash itself (`spill.partitionOf`), and the table slots its low bits.
A serial build keeps one partition and the existing code path.

A probe hashes a row's keys once, picks the partition, and looks it up
there (`GroupTable.findHashed`).

Complexity: collection O(rows) per thread; the sort of chunk positions
O(c log c) for c chunks; the insert O(rows) over all threads, plus
O(c × table_parts) to walk the chunks' offsets. Memory: the collected
keys are kept (as serial builds keep the table's copy), the row ids
cost a `u16` per row and the offsets 132 bytes per chunk.

Rejected: one table filled by every thread with compare-and-swap, as
HyPer/Umbra (morsel-driven paper) and DuckDB (from documentation: its
`JoinHashTable` finalizes a pointer table in parallel with atomic
inserts): the order of a key's rows would then depend on thread timing,
and so would the order of the join's rows. Rejected also: collecting in
parallel and inserting on one thread: inserting is the larger part of a
build.

### D4 Parallel probe

The build side is shared and only read during the probe, except for
the `matched` flags of right and full joins, which threads set with
atomic stores (`@atomicStore`, monotonic; a flag only ever becomes
true). Everything the probe changes per batch moves from `Join` into
`join.Probe` (arenas, candidate pair buffers, the probe batch's matched
flags, `stopped`, `downstream`, the diagnostic); the serial join has one
Probe of its own. Since the gate passes batches in morsel order, and
each probe row's pairs come in chain order, the join's rows come in the
order of one thread.

DuckDB does not keep that order (tested with DuckDB 2.0.1 at 8
threads: `SELECT x FROM a JOIN b ON a.x = b.y LIMIT 3` over 5,000,000
rows returned 245760, 245761, 245762, not the first rows). We keep it,
as step 15.1 keeps the order of scans (the friendlier choice: `LIMIT`
returns the first rows of the left input).

### D5 Unmatched build rows after the region

Right and full joins push their unmatched build rows when every probe
has ended. After a region, its in-memory right and full joins run
`finish` innermost first, each as a *finish morsel* of a second region
of one thread, pushing into the steps above the join (later joins, the
level, partial aggregation), so they come after every probe row, as
with one thread, and flow through the joins above them. A `stop` from
downstream skips them.

### D6 Spilling per thread

A join that spills keeps the decisions of `join-spills` (budget taken at
the first build push, freeze beyond it unless every held row is in one
spill partition, 16 partitions per level). New:

- **Slots.** The spill state is per thread: `Join.slots[w]` holds a
  `SpillFile` and the build and probe `Partitions` of worker `w`; a
  serial join uses slot 0. A slot is written by one thread at a time
  (worker `w` of each region; the statement's thread between regions).
- **Parallel build.** Collectors add their bytes to an atomic total;
  beyond the budget (with 24 bytes per row for the table to come) the
  join freezes, if the rows seen so far are spread over at least two
  spill partitions (an atomic first partition and a flag). From then on
  each collector writes what it holds and every later row to its slot's
  build partitions. After the region the statement's thread writes what
  collectors still hold.
- **Probe.** A frozen join ends the chain's segment (D7): each thread's
  Probe writes its probe rows to its slot's probe partitions.
- **Drain.** The partition pairs of a frozen join become the morsels of
  the next segment: a thread joins pair `p` through a join one level
  deeper (its build chunks from every slot, in slot order, then its probe
  chunks), whose rows go into that thread's steps above the frozen join.
  The deeper join has its own slot and file (no thread shares a file it
  writes) and a budget of `budget / threads`; it may freeze again and
  drains its own partitions on its thread. Reads go through
  `SpillFile.readInto` with the reading thread's buffer and diagnostic,
  since several threads read one file at once (positional reads).

The order of a spilled join's rows is unspecified, as with one thread
(they come partition by partition). Rejected: spilling through one
shared file under a mutex (threads would wait on each other's writes).

### D7 Segments

The work of a region with joins is a list of *segments*, cut at frozen
joins: the first reads the source and ends with the probe of the lowest
frozen join (or the top); each further one reads the partition pairs of
the frozen join below it and ends with the next frozen join's probe (or
the top). Segments run one after another, each a region with its own
morsels, gate, partials and errors; after each segment its in-memory
right and full joins finish (D5). The top (`stage`, `gate`, `partial`,
`collect`) belongs to the last segment. With partial aggregation, each
region merges its partials into the level's aggregation when it ends;
groups first seen in a later region come after the earlier ones, which
is their order of first appearance. A region starts in `raw` mode when
the level's aggregation is already frozen.

### D8 Threads, errors, memory

- A scan segment chooses its threads as in step 15.1 (at most the
  morsels, fewer under a memory limit), but at least one; a partition
  segment uses at most 16.
- Errors: builds run before the probe, as with one thread, so their
  failures come first; within a region the earliest morsel's failure
  wins (D7 of parallel-scans). A failure in a partition-table build
  (out of memory, the limit) is the build's.
- The `Collector`'s arenas, the partitioned table and the chunk lists
  come from the join's allocator (the session's accounting allocator,
  safe for threads) and are freed with the build side (`Build.deinit`,
  or `release` when it freezes).

### D9 Where it lives

`src/exec/join.zig`: `Build.parts`, `Collector`, `Probe`, `Slot`,
`prepareParts` and `insertPart` (the partitioned insert), the drain of one partition
pair (`drainPair`). `src/exec/parallel.zig`: steps, segments, the
`collect` top, partition and finish sources, `buildJoin` (parallel or
serial) used by `runJoin` too, and `forEach` (threads over indexes, for
the table partitions). `src/exec/hash.zig`: `findHashed`, `adopt`,
`insertHashed`. `src/exec/spill.zig`: `readInto`.

## Risks / Trade-offs

- [The probe's gate copies batches of threads ahead of the oldest
  morsel] → as in 15.1; for joins that multiply rows the copies grow
  with the output. Measured by the benchmark (step 18).
- [Partitioned lookups hash a row once more than before (to pick the
  partition)] → no: the hash is computed once and passed to
  `findHashed`; a serial build keeps one partition.
- [A build side that does not fit freezes on several threads at
  slightly different points] → the order of spilled rows is unspecified
  anyway; counts and results are not affected.
- [Unbalanced partitions (one hot key)] → a partition's insert runs on
  one thread; with 64 partitions others keep the remaining threads busy.
- [Found while testing: the byte cache's `reclaim` (step 14.2) takes
  its mutex with `tryLock` so that a reclaim from inside the cache's own
  allocation frees nothing; it also gives up when another thread holds
  the mutex, so a thread at the memory limit can fail although cached
  bytes could be freed] → not fixed here (not a join issue); one run of
  `zig build check` failed `streaming_loads.slt` ("A load larger than
  the memory limit", a scan at 4 threads under 16 MiB) and 22 reruns
  passed. A fix tells the cache's own thread apart from others.
