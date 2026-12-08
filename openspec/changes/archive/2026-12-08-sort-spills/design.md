## Context

Step 13.1 (change `memory-limit`) bounds what a database allocates:
every counted allocation goes through `Database.accounting`, which
refuses one beyond `memory_limit`, and the statement fails with
`resources` (`memory limit exceeded`). The sort (`src/exec/sort.zig`)
copies every pushed row into chunks in an arena, keeps a `Ref` per row
(or a heap of `limit + offset` refs for top-N), and in `finish` sorts
the refs with `pdq` and pushes batches of `batch_size` downstream. It is
used for `ORDER BY` and, with every projection passed on, before
`DISTINCT ON`. The window (`exec/window.zig`) copies its rows the same
way but sorts positions itself and needs random access to its rows for
frames.

The write-ahead log already encodes vectors column by column in chunks
of at most `batch_size` rows, every type included
(`src/storage/encoding.zig`, design D6 of data-directory).

The reference (`openspec/reference/memory-management/`, "Queries at the
limit") wants sorts, grouped aggregation and joins to spill. Step 13 is
split into 13.1–13.4 (decided 2026-12-08); this is 13.2. The owner asked
for the change "with your recommendations", so the decisions below were
taken with the recommended options and are open to review.

## Goals / Non-Goals

**Goals:** `ORDER BY` (full, top-N, before `DISTINCT ON`) over more rows
than fit under the limit, with the same results; the setting
`temp_directory`; temporary files that never outlive their statement;
the pieces steps 13.3 and 13.4 reuse (files, run format, memory gauge).

**Non-Goals:** see the proposal (aggregation, joins, windows, ordered
aggregates, results, a size cap, compression, threads).

## Decisions

### D1. What spills: the sort operator

`Sort` spills in all three of its uses: `ORDER BY` without a limit,
top-N (`ORDER BY ... LIMIT n OFFSET m`, which keeps `n + m` rows: a
large `OFFSET` keeps almost every row), and the sort before `DISTINCT
ON` (which then keeps only one row per key in `Distinct`, a hash table
of keys: step 13.3). The sort's input and output are unchanged, so
nothing above or below it changes.

The window is not included (D8).

### D2. The setting `temp_directory`

A global setting (`SET GLOBAL`, `RESET GLOBAL`, `SHOW`, config file,
saved in a data directory, as `memory_limit`): the directory temporary
files go to. Default: `<data_dir>/tmp` with a data directory, else the
operating system's temporary directory (the environment variable
`TMPDIR` when set and not empty, else `/tmp`). `SHOW` shows the
directory in use, so the default shows as a path, not `NULL`. A
relative path given to `SET GLOBAL` is resolved against the process's
working directory when set, one in the config file against the config
file's directory (as `data_dir` is); the value is stored and shown
absolute. The empty string turns spilling off: a sort at the limit then
fails with `resources` as in step 13.1. `NULL` and non-strings fail
with `binding` ("takes a string literal"), as for every string setting.
The directory is not checked when set; it is created (with missing
parents) when a statement first spills, and an error there is `io`:
`cannot use temp_directory "<path>": <reason>`, with the hint `SET
GLOBAL temp_directory = '<dir>' chooses another one; '' turns spilling
off`.

Other databases (from documentation, DuckDB also tested locally):
DuckDB's `temp_directory` is `<database file>.tmp` for a database file
and `.tmp` in the working directory in memory, `''` turns spilling off
(its error then says so), created when first needed. PostgreSQL writes
to `base/pgsql_tmp` inside the data directory, or the tablespaces of
`temp_tablespaces`. ClickHouse has the server setting `tmp_path`
(`/var/lib/clickhouse/tmp/`). SQLite uses `TMPDIR`, else `/var/tmp`,
`/usr/tmp`, `/tmp`. Ours follows DuckDB's name and `''`, and puts the
files inside the data directory as PostgreSQL does; in memory it takes
the operating system's place rather than the working directory, where
a `.tmp` directory would appear in the user's project.

Rejected: a session setting (spilled files are the database's
resource, as the limit is); a bootstrap-only setting (it could not be
changed without a restart).

### D3. Temporary files

`src/exec/spill.zig` (a file in `exec`, no new module): `TempFile.create`
creates the directory if needed (`std.Io.Dir.makePath`), creates a file
`scratchdb-<16 random hex digits>.tmp` exclusively, and deletes its
name at once, keeping the open handle. On Linux and macOS the file lives
until the handle is closed, so the space is returned when the statement
ends, also when it fails, and a crash leaves no file behind: there is
nothing to clean up at opening. One sort uses at most two files (D6).
Reading and writing go through `std.Io.File` with positional readers
and writers (the pitfall in `AGENTS.md`: set the position, flush before
reading).

Implementation: the directory is made by `spill.makeDir`, not
`std.Io.Dir.createDirPath`, which checks an existing part without
following symbolic links and so fails for `/tmp` on macOS (a link to
`/private/tmp`) and everything under it. `/tmp`, macOS's `TMPDIR`
(under `/var`, also a link) and data directories behind links work.

Rejected: Linux's `O_TMPFILE` (Linux only, and the same effect);
names kept until the statement ends with a sweep at opening (a crash
leaves files, and in memory there is no opening to sweep them).

### D4. The run format: the log's chunk encoding

A run is a sequence of chunks of at most `batch_size` rows in sorted
order, every column (hidden keys included), encoded as the write-ahead
log encodes rows (`Encoder`/`Decoder`: validity bitmaps, fixed-width
values as their bytes, strings as lengths then bytes, lists, structs
and maps recursively). Nothing new to write for any type, and the
decoder already checks every length against the bytes that remain.
`src/storage/encoding.zig` moves to `src/exec/encoding.zig` (it encodes
`exec` vectors and imports only `types` and `exec.vector`), and
`storage` imports it from there; its doc comment names both users. The
CRC the encoder keeps is not written into runs; a run is read back by
the process that wrote it, within the statement.

Rejected: Parquet (our writer refuses list columns and pays for
encodings a run read once does not need); Arrow IPC (not built until
step 16).

### D5. When the sort spills

The sort gets a memory gauge from the session (D7): the bytes
`memory_limit` leaves (`limit - used`, 0 when above). At its first push
it takes a budget of half of what is left then, at least 1 MiB; when
the memory its rows hold (the arena's capacity plus the refs) passes
the budget after a push, it writes them as a run and frees them. Half
leaves room for the rest of the query, the merge and the result.
Without a limit (`memory_limit` unset: no limit, as on an unknown
system) or with spilling off (`temp_directory = ''`), there is no
budget and nothing spills.

The budget is a guess: other operators of the same query (a second
sort, a join's build side) also grow. So when copying a batch fails
because the limit refused it (`exceeded` is set) while the sort holds
rows, it writes them as a run and copies the batch again, once; a
second failure, or one with nothing to spill, fails the statement as
before. A sort holding no more than one batch never spills.

ClickHouse spills a sort beyond `max_bytes_before_external_sort`, and
in recent versions beyond a ratio of the available memory (from
documentation); DuckDB's sort works in blocks of its buffer manager,
which evicts them to the temporary directory under pressure (from
documentation); PostgreSQL sorts in `work_mem` per sort and spills
beyond it (from documentation).

Rejected: a fixed per-sort size like `work_mem` (one more setting to
tune; the limit already says how much memory there is); spilling only
on refusal (a refusal can come from any allocation, mid-copy, in
another operator, which then fails instead).

### D6. Runs and the merge

Spilling sorts the held refs with `pdq` and writes the rows in that
order as chunks of `batch_size` rows (one run), recording the run's
offset, chunk count and its largest encoded chunk. For top-N, a run is
cut to its first `limit + offset` rows (no later row can be among
them), and from the first spill on, the sort collects rows as a full
sort does (the heap no longer bounds memory) and cuts each run.

`finish` without runs is unchanged. With runs, the rows still held are
sorted and stay in memory as the last run. A k-way merge then reads one
chunk per run at a time (a cursor: the decoded chunk in an arena reset
per chunk, a row index), keeps the cursors in a binary heap ordered by
their current row (`Sort.order` generalized to rows of two chunks), and
builds output batches of `batch_size` rows, pushing them downstream
(hidden keys dropped as before) and honoring `stop`. For top-N it stops
after `limit + offset` rows. Rows equal in every key come in no
particular order, as before.

Fan-in: a cursor needs about one chunk (the largest encoded chunk is a
fair estimate) plus a read buffer of 64 KiB. When the runs do not fit
the budget at once, the first `F` runs (`F` = budget / that size, at
least 2) are merged into one run written to a second file, and so on
until all runs fit; passes alternate between two files, and the file of
the previous pass is truncated before it is reused. With a 16 MiB limit
and chunks of 2,048 two-column rows (32 KiB) one pass merges about
70 runs of about 4 MiB, roughly 280 MiB of data, so a second pass is
rare.

Implementation changed two things (found with the "Export of a spilled
sort" scenario, which failed at the limit): `finish` writes the rows
still held as the last run too, instead of merging them from memory,
and every spill frees the refs and the chunk list, not only the arena.
Kept in memory, the last run (up to the budget, half of what the limit
left) and the refs' capacity (8 bytes a row, half the size of a
`BIGINT` row) stayed held during the merge, and the Parquet writer of
`COPY` (a row group of 122,880 rows, about 1 MiB a column, plus its
pages) did not fit beside them under 8 MiB. Written out, the merge
holds only one chunk and a read buffer per run, and whatever follows
the sort gets the rest. The cost is one more write and read of at most
the budget.

Complexity: `O(n log n)` comparisons as before (`log k` per merged row);
every row is written once and read once per pass; memory during the
merge is bounded by the fan-in.

### D7. How `exec` learns the limit and the directory

`pipeline.Env` gets `spill: ?Spill`, `Spill` holding the temporary
directory (absolute), `io`, and a gauge `{ ctx, available: *const fn
(ctx) usize }` (a function pointer: `exec` cannot import `session`,
where the accounting allocator lives). `runStatement` fills it from the
session's settings and `Database.accounting`; it is null in memory
without a limit or with `temp_directory = ''`. Every `Exec` that runs a
sort passes it to `Sort.init`. The refusal check of D5 reads
`exceeded` through the same gauge (`refused: *const fn (ctx) bool`,
which also clears it, so a successful retry does not turn a later,
unrelated `OutOfMemory` of the backing allocator into `memory limit
exceeded`).

### D8. Windows: a step of their own (13.5)

A window copies its rows into chunks and keeps them all while it fills
its result columns: frames, `lag`/`lead`, `nth_value` and the segment
tree reach any row of the partition. Spilling its sort alone frees
nothing. A spilling window needs a different shape: an external sort by
partition and order keys, then the window over one partition at a time
(DuckDB's window operator works per hash partition; from
documentation), with a partition larger than memory still failing.
That is a step of its own: `ROADMAP.md` gets step 13.5 "Window spills",
and step 13.2's row drops "the sorts of windows".

### D9. Adapted reference scenarios

The reference's "Sort spills under a small limit" returns all
5,000,000 rows, but results count against the limit (step 13.1, D3), so
a result of 40 MB cannot fit in 16 MiB. The scenarios read the sorted
rows without keeping them: `LIMIT 1 OFFSET n - 1` (a top-N that keeps
every row, so it spills), `DISTINCT ON`, and `COPY (... ORDER BY ...)
TO` a Parquet file read back with `LIMIT`. They sort 2,000,000 rows
under 8 MiB (16 MB of `BIGINT` keys alone) so that debug test runs stay
fast; the column of `generate_series` is `generate_series`.

### D10. Tests

SQL logic tests carry every scenario
(`tests/slt/memory-management/sort_spills.slt`,
`temp_directory.slt`). Zig tests in `sort.zig` run the sort with a
gauge that leaves almost nothing (a run per batch or two), a temporary
directory from `std.testing.tmpDir`, and compare with the in-memory
sort: every test type (strings, NULLs, both directions, NULL
placement), lists and structs, top-N with every budget of the existing
test, hidden columns, `stop` during the merge, multi-pass merges
(fan-in forced to 2), the refusal-and-retry path, an unwritable
directory (`io`), and the directory empty after a run was written
(names removed at once). The existing `queries_at_the_limit.slt` record
that expected the sort to fail now expects its result. The test
sorts use their own limited allocator as the gauge (`Limited` in
`sort.zig`) and force the budget and fan-in through `Spilling.budget`
and `Spilling.fan_in`; `sort_spills.slt` needs `control substitution
on` for `$__TEST_DIR__`, and takes about 16 s in a debug build.

## Risks / Trade-offs

- [Disk full] Writing a run can fail for lack of space → `io` error
  naming `temp_directory`; nothing is left behind (D3). A cap is an
  open question.
- [Budget guesses] Two sorts in one query each take half of what is
  left at their start, so the second gets a quarter → smaller runs, more
  of them; the merge handles any number (D6).
- [Debug speed] Spilling 2,000,000 rows in a debug build takes seconds
  → scenarios stay at that size; larger runs belong to step 21's soak
  tests.
- [Moving `encoding.zig`] The log's encoding becomes shared by an
  operator → its format stays one, defined in one place; a change to
  it is a log format change as before (`scratchdb.format`).
