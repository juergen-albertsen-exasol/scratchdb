## Context

Temporary files are `spill.TempFile`s: the sort writes runs into two of
them (`exec/sort.zig`), the hash operators chunks of partitions into a
`SpillFile` (`exec/spill.zig`). Their names are deleted at creation, so
their space returns when they are closed, at the latest when the
statement ends. The decision for this step is in `ROADMAP.md` ("Decided"
table, 2026-12-09): a global `max_temp_directory_size` as DuckDB's,
default 90% of the free disk space.

## Goals / Non-Goals

**Goals:** a database never holds more temporary bytes than the cap; a
statement that would go beyond fails cleanly and frees its files.

**Non-Goals:** see the proposal.

## Decisions

### D1. The setting

`max_temp_directory_size`, scope `global`, value a `TempCap`: bytes
(`parseSize`, integers allowed as for `memory_limit`; `0` allowed: every
spill fails) or a percentage greater than 0 and at most 100 (`'50%'`).
`SHOW` gives a size as `formatSize` does (`1.0 MiB`) and a percentage as
`<n>% of available disk space` (DuckDB's text, tested); saved and read
back as `<bytes>` or `<n>%`. Default `90%` (DuckDB's default, tested).
DuckDB refuses `0` without a unit (tested); we take it, as `SET GLOBAL
memory_limit = 0` style integers are bytes elsewhere.

### D2. Counting

The `Database` keeps one atomic counter of the bytes its temporary
files hold (all sessions); `spillOf` passes it and the effective cap in
`spill.Spill`. A `TempFile` created through `TempFile.open` remembers
both and the bytes it has counted. Whoever extends the file calls
`grow(end)` once the bytes are written (`Partitions.add` after each
batch of chunks, the sort after each run and merged run): the
difference to what the file counted is added to the counter, and when
the counter then exceeds the file's limit the statement fails with
`resources`. `truncate` and `close` give back what the file counted, so
a failed statement frees its share as it unwinds. The check comes after
the write, so the files may pass the cap by one write (at most a run's
or a batch's chunks) before the statement fails; checking before would
need the encoded size up front.

### D3. A percentage

A percentage is resolved when a temporary file is created: its limit is
the percentage of (free space of the file's file system, read with
`fstatfs` on the open file, plus the bytes the counter holds then). Adding
the counter makes the base the space available to temporary files, which
does not shrink as they grow; one system call per file, not per write.
`fs/disk_space.zig` reads `f_bavail` × block size: on Linux through the
`fstatfs` system call (no libc needed; the kernel's `struct statfs` of
64-bit targets), on macOS through libc's `fstatfs` (64-bit `struct
statfs` of arm64). Other targets (Windows later) report unsupported, and
a percentage then caps nothing.

### D4. Failure

`resources`, message `temporary files exceed max_temp_directory_size
(<limit>)`, hint `SET GLOBAL max_temp_directory_size = '<size>' raises
it; temporary files are written when a query spills`. `<limit>` is the
cap in bytes formatted as sizes are shown (`spill.formatBytes`, since
`exec` cannot reach `session`'s `formatSize`; same format).

Alternatives (comparison in `ROADMAP.md`): a limit per statement
(PostgreSQL `temp_file_limit` is per process, from documentation): one
statement stays bounded but several together can still fill the disk;
none: the disk fills, and the log and checkpoints fail with it.

### D5. Tests

`tests/slt/memory-management/temp_file_cap.slt`: default, set, shown,
reset, invalid values, a cap reached by a sort and by a join, `0`, a
percentage, and a query after a failure. Zig tests: `spill.zig` counts
growth, truncation and closing and fails beyond the limit;
`disk_space.zig` reads a plausible free space for a file in the
temporary directory; `settings.zig` parses and shows the values.

## Risks / Trade-offs

- [Overshoot] The cap can be passed by one write before the statement
  fails → small against any useful cap; documented.
- [Shared disk] Other programs filling the disk after a file's limit
  was computed are not seen until the next file → acceptable; the `io`
  error for a full disk remains the last line.
