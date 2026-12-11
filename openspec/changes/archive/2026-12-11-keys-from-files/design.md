## Context

Each key of a table (`table.Key`) has a `hash.GroupTable` index holding a
copy of the key values of every committed row. Inserts into a committed
table look their keys up in it and collect them in the transaction's
private index, which the commit checks against the committed index
(`firstIn`) and adds (`addAll`). A `DELETE`, an `UPDATE` of a key column,
`ON CONFLICT DO UPDATE` and `MERGE` rebuild the indexes over the whole
new version (`table.buildKeys`, reading stored rows' key columns through
a `stored.Cursor`), and the transaction's private indexes become `full`:
at commit they get the keys of the rows others appended meanwhile and
replace the committed ones. Opening a data directory (`tables.open`) and
replay of `rewrite` and `load` records build the indexes over all rows.

## Goals / Non-Goals

**Goals:** memory for keys proportional to the rows held in memory, not
to the table; no index rebuilt from all key columns; the same constraint
behavior as before.

**Non-Goals:** see the proposal (a statement's own keys, bloom filters,
an index on disk, point lookups).

## Decisions

### D1: The committed index covers the held rows

Invariant: for a committed table, `Key.index` holds the key of every live
row of the current committed version that is held in memory, and only
keys of live rows of that version. It may hold keys of stored rows (rows
stored by a checkpoint after their keys went in, the rows of a load).
Keys of stored rows are found by reading the files (D2).

Who keeps it:

- A commit that appended rows adds the transaction's private keys as
  before (`addAll`); the private index of a `full` transaction replaces
  the committed one as before (it holds the held rows of the
  transaction's version, D4).
- A checkpoint, after it stored a table's segments
  (`tables.storeSegments`), rebuilds the table's indexes over its held
  rows (`table.indexHeld`; usually none are left, so the index empties).
  On `OutOfMemory` the old index stays: it still satisfies the invariant.
- After a commit whose transaction loaded rows into a table (D5), the
  table's indexes are rebuilt over its held rows in the same way.
- Opening a data directory builds indexes over held rows: after restore
  there are none, so no key column is read; replay adds held rows'
  keys through the insert sink as before. Replay of a `rewrite` rebuilds
  over held rows only; a `load` record changes no index.

`table.buildKeys` now indexes held segments only. Without a data
directory every row is held, so in-memory databases behave exactly as
before.

### D2: Checking keys against stored rows

`exec/keycheck.zig`'s `scan` reads the key columns of the stored
segments of a version (a temporary `Version` of just those segments,
retained, so `stored.push` reads runs of consecutive segments of a file
as one) and looks each live row's key up in a probe index; a key found at
an id at or after the probe's `from` (the entries a statement added) is a
hit. `checkStored` fails on the first hit with the `constraint` message
of `INSERT` (`insert.duplicate`); `ON CONFLICT DO NOTHING` collects hits
instead.

Row groups are skipped by range: before reading, `scan` computes per key
column the minimum and maximum of the probe's keys (`types.value.order`)
and passes them as `stored.Reading.ranges`; `pushRun` skips a row group
when, for some key column, the group's statistics (`scan.rowGroupStats`,
only columns read as their declared type or a narrow integer read as
`INTEGER`, as for filters) lie entirely below or above the range. `REAL`
and `DOUBLE` key columns get no range (NaN is outside Parquet's bounds).
Reads go through the table byte cache, so repeated checks of the same
row groups read memory.

Cost: one pass over the key columns of the row groups that overlap the
new keys, per statement. Rising keys (ids, timestamps) overlap only the
last row groups; random keys (UUIDs) read every row group's key columns.
Memory: one batch of key columns at a time plus the probe index.

Alternatives rejected: a key index of our own on disk (sorted key files
merged at checkpoints, read through the cache) gives fast lookups for any
key, but is much more code to write and keep correct, and every
checkpoint would rewrite it; keeping every key in memory in a smaller
form (hashes only) still grows with the table and needs the key columns
to resolve hash collisions.

### D3: When inserts check

- `INSERT`, `CREATE TABLE ... AS` and the inserts of `ON CONFLICT DO
  UPDATE` and `MERGE` without updated rows: after the plan has run,
  `Insert.checkStored` probes each key's target index from its mark (the
  keys the statement added) against the stored rows of the version the
  insert started from. Keys an earlier statement of the same transaction
  added (ids below the mark) are not hits: they belong to rows of that
  version, possibly a load's stored rows.
- `ON CONFLICT DO NOTHING` decides per row whether a row is skipped, so
  `keptRows` probes each batch before deciding: the batch's keys of each
  skipping key go into a scratch index, `scan` marks those found in a
  stored row, and such rows count as taken. Per batch this reads the row
  groups overlapping the batch's keys.

A transaction now also refuses a key that its own snapshot holds in a
stored row which a concurrent transaction deleted since (before, a held
row's key in that situation was accepted, a stored row's too). The
transaction sees the row, so refusing it is the snapshot's answer.

### D4: Rewrites

`publishRewrite` (DELETE, UPDATE, upserts, MERGE) rebuilds the indexes
over the new version's held rows (a duplicate among them is the
`constraint` failure). When the statement can have added keys (`UPDATE`
of a key column, `ON CONFLICT DO UPDATE`, `MERGE`; not `DELETE`), it then
probes the rebuilt indexes (all entries) against the version's stored
rows: new rows are always held, and held rows that existed before were
already distinct from the stored ones, so a hit is a new row's
duplicate. The indexes then become the transaction's `full` private
indexes as before.

### D5: Commits

`mergeKeys` gains a check against stored rows that others committed
after the transaction began, which neither its statements saw nor the
committed index holds (a load, or rows a checkpoint stored after their
commit). With `base` the table's version at the transaction's start and
`current` the committed one (nothing to do when they are the same):

- Appending transactions: `firstIn` against the committed index, as
  before, covers others' held rows; then `scan` probes the private index
  (all entries) against the stored segments of `current` that are not
  segments of `base` (by pointer: a segment a checkpoint stored in place
  keeps its pointer and was seen by the transaction's statements).
- `full` transactions: `addRows` adds the keys of the rows others
  appended (from `base`'s row count on) to the private indexes as before
  for held segments, and only looks up those of stored segments (a hit is
  a duplicate; they are not added, D1). Keys of the transaction's own
  loads before its rewrite are no longer in its private index (D4 indexed
  held rows only), so the others' appended rows' keys are also collected
  in a scratch index and probed against the transaction's own stored
  segments that `base` does not have.

`Transaction` remembers the tables it loaded rows into (`loaded`);
after `Commit.finish` the database rebuilds their indexes over held rows
(D1), best effort.

### D6: Memory

The scratch indexes of D2, D3 and D5 use the session's accounting
allocator and are freed at the end of the check. A statement's private
or own keys stay held until commit (non-goal). `Table.bytesHeld` counts
the indexes as before, so `used_by_tables` drops at a checkpoint.

## Risks / Trade-offs

- [Random keys] → every insert statement reads every row group's key
  columns; the byte cache keeps them in memory while they fit. Bloom
  filters would help; recorded in `ROADMAP.md`.
- [ON CONFLICT DO NOTHING per batch] → one read of the overlapping row
  groups per batch of 2,048 rows; fine for rising keys, slow for random
  keys on large stored tables.
- [Invariant drift] → a missed rebuild leaves extra keys, never missing
  ones for held rows; extra keys can only be of live rows, so they never
  refuse a valid insert.
