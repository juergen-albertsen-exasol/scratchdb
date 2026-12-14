## Context

Writes go through three sinks, each fed one batch at a time on the
thread that holds the gate of the query's parallel region (step 15.1):
the `COPY ... TO` sink (`exec/copy.zig`), the load file writer of
streaming loads (`storage/loads.zig`, called by the insert sink), and
the data files of checkpoints (`storage/tables.zig`, `writeDataFile`,
which walks a table version's segments). All three append values to
one `parquet.Writer` (or format CSV/JSON lines) on that thread. The
measurement in the proposal (10 million rows, 4 columns, 12 cores)
puts nearly all of a `COPY`'s time in this encoding: per value, the
`Value` read, the dictionary lookup, statistics; per page, the levels,
the hybrid encoding of indexes and the compression.

## Goals / Non-Goals

Goals: use every core for encoding; files identical at any number of
threads; the first failing row's error; no new failures at the memory
limit. Non-goals: see the proposal.

## Decisions

### D1: Encode whole blocks on tasks, write them in order (no file per thread)

The writer's input is cut into blocks of fixed row counts: a Parquet
row group (`row_group_rows`, 122,880) or 32,768 CSV/JSON lines. A full
block is encoded by a task of its own; the caller goes on filling the
next block; finished blocks are written in the order they were cut.
Since block boundaries depend only on the row count, a file has the
same bytes at any number of threads, and since blocks are written in
order, so does a row's position.

Alternatives considered:

- *One file per thread* (DuckDB's `PER_THREAD_OUTPUT`, from its
  documentation): no ordering at all, but the user gets a directory of
  files whose split depends on the thread count, and table files would
  be cut by morsels. Rejected: results must not depend on threads, and
  `COPY` writes one file.
- *Threads encode their own morsels into row groups before the gate*:
  no copying of rows, but row groups would end at morsel boundaries
  (smaller, thread-dependent), and a sink that is not fed by a parallel
  region (after a sort, an aggregation, a join that spilled, or a
  checkpoint) would stay serial. DuckDB's ordered `COPY` does this
  and then merges small batches into full row groups (from its
  documentation and source), which costs a second pass. Rejected for
  the same reasons.
- *Encode on the gate thread, compress on tasks*: compression is only
  part of the cost (values, dictionaries and statistics are the rest),
  so most of the work would stay serial.

Cost: rows that the caller does not keep are copied into the block
(`sort.copyRows`, flat), about one memcpy per value, small next to the
encoding. A table's held segments are immutable and stay alive for the
checkpoint, so they are not copied (`stable`).

### D2: The Parquet writer as encoder and file

`parquet.writer.Encoder` holds one row group's columns (pages,
dictionaries, statistics, scratch buffers) and `take`s the finished
row group into a `Group`: the column chunks' bytes, one after another,
with each chunk's start, data offset, sizes, value count, dictionary
flag and statistics, all relative to the group. `Writer.addGroup`
appends a group's bytes at the file's end, writes the `RowGroup`
metadata with offsets made absolute, and merges the statistics into
the file's (`Summary`, used by Iceberg manifests). The `Writer` keeps
its own `Encoder` and its `append*`/`endRows` functions for callers
that write on one thread (tests, the Iceberg tool). A `Group`'s
statistics are swapped out of the encoder, so neither allocates per
row group once warm. Output bytes equal the previous writer's.

### D3: `exec/writes.zig`: `Ahead(Ctx, Block)`

A generic driver over a block type with `init`, `deinit`, `encode`
(rows into the block; on a task, reading `Ctx` only), `seal` (finish
the block's encoding; on the task), `emit` (write it out; on the
caller's thread). Slots form a ring that grows to `threads` blocks in
flight plus the one being filled; each slot has its block, an arena for
copied rows and the diagnostic, and a `spill.Counter` through which all
of its memory goes. A full block starts with `std.Io.concurrent` (a
future per block; when no concurrency is available, it runs in place).
Before a new block starts, the oldest block is awaited and emitted
while `threads` blocks are in flight; under a memory limit a block may
be encoded in place instead (D5).

With `threads = 1` blocks are encoded in place as rows arrive, without
copies and without tasks: the same code path, and the same bytes.

Failures: a block's encoding fails into its own diagnostic; the
failure is copied into the statement's when the block is emitted, so
the earliest failing block's failure is reported (blocks are emitted in
order, and within a block rows are encoded in order), and blocks after
it are never written. The caller's output is aborted as before (no file
left). `deinit` awaits every block still in flight before freeing.

When the query itself fails while blocks are in flight, its error is
reported; an encoding failure in a block not yet emitted is dropped. A
single thread would have reported whichever came first in row order;
with several the query's error can win. The spec's error scenario has
only encoding failures; recorded here as a known difference.

### D4: Checkpoints write tables one after another, at the global `threads`

A checkpoint writes each changed table's data files in turn; each
file's row groups are encoded on up to `threads` threads (D1). Writing
several tables at once would add little where it matters (one large
table) and would complicate the rollback of a failed checkpoint, which
removes what was written table by table. The thread count is the
database-wide value (`SET GLOBAL threads`, the config file, the
default; `Database.writing`), since checkpoints also run after commits
of any session and at close. `COPY` and load files use the session's
`threads`, as their queries do.

### D5: Memory

Under a memory limit (`pipeline.Env.gauge`, set whenever a limit is,
independent of spilling's `temp_directory`; `Database.gauge` for
checkpoints), the first block is encoded in place, as with one thread:
its slot's counter then gives the cost of a block (`peak`: its encoder,
group and copied rows). A later block goes to a task only when the
limit leaves `peak` for every block in flight plus two; otherwise the
blocks in flight are emitted and the block is encoded in place, without
copying rows and reusing the slot's encoder. So under a tight limit a
write uses the memory it used on one thread, and a write that succeeds
on one thread does not fail at the limit on several (the
streaming-load scenario of 4,000,000 rows under 16 MiB, the export of
a spilled sort under 8 MiB). Without a limit, up to `threads` blocks
are in flight: about `threads` row groups of copied rows and their
encoders (a few MiB each for typical columns).

## Risks / Trade-offs

- Futures are awaited by whichever thread holds the gate at the time
  (the sink is called under the region's mutex); `std.Io.Threaded`
  allows any thread to await a future.
- `threads` blocks in flight beside a parallel query oversubscribe the
  cores for a while; the encoding is the bottleneck, so the query's
  threads mostly wait at the gate.
- Copying rows costs memory bandwidth; measured below.

## Found during implementation

- Copying a row group's pages into the `Group` (or swapping the
  buffers and freeing the encoder's) made a `COPY` of a spilled sort
  under 8 MiB fail: the pages regrow per row group, and growth peaks
  beyond the limit. The `Group` now borrows the encoder's pages until it
  is written; the encoder clears them (keeping capacity) when its next
  page closes.
- Under a limit, a second block on a task beside the first (copied
  rows, a second encoder of about 7 MiB for a row group of unique
  `BIGINT`s with dictionaries) made a 4,000,000-row load under 16 MiB
  fail. Hence D5: the first block under a limit is encoded in place,
  and later ones go to tasks only with room for them; otherwise in
  place, as with one thread.
- A parallel scan of a load file under 16 MiB fails now and then (about
  1 run in 15), also on `main` and after a load written on one thread:
  not caused by this change; recorded as an open question in
  `ROADMAP.md`. The scenario "A load on several threads under a memory
  limit" reads its table back after the limit is reset.

## Measurements

On an M-series Mac with 12 cores, ReleaseFast, a 10-million-row Parquet
file (`id BIGINT`, `k BIGINT`, `s VARCHAR` of 50,000 distinct values,
`d DECIMAL`):

| Statement | before, 12 threads | after, 12 threads | after, 1 thread |
|---|---|---|---|
| `SELECT count(*), sum(length(s)), max(d)` | 0.06 s | 0.06 s | 0.45 s |
| `COPY ... TO 'o.parquet'` | 0.63 s | 0.23 s | 0.98 s |
| `COPY ... TO 'o.csv'` | 0.90 s | 0.24 s | 1.21 s |
| `COPY ... TO 'o.json'` | — | 0.26 s | 1.44 s |

Best of three runs each. The files are the same at 1 and 12 threads
(same MD5). What remains at 12 threads is mostly the gate thread:
the query's rows, copied into blocks one batch at a time.
