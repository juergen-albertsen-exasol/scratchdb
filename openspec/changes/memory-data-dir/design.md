## Context

The data directory comes from `--data-dir`, else `SCRATCHDB_DATA_DIR`,
else the key `data_dir` of a named config file (`cli/run.zig`'s `open`,
`cli/serve.zig`'s `open`). `serve` also takes `--memory`, which wins over
the variable and the file and is refused together with `--data-dir`.
Without any of them `serve` refuses to start, so a server never loses
its data silently. A config file has no way to ask for memory.

## Goals / Non-Goals

Goals: a config file (and the variable) can choose a database in memory,
also for `serve`. Non-goals: in the proposal.

## Decisions

### D1. The data directory `:memory:` (decided by the owner, 2026-12-18)

`data_dir = ":memory:"` rather than a new key. Compared:
- SQLite: the file name `:memory:` opens an in-memory database (also in
  `ATTACH`); a file of that name needs a path such as `./:memory:`
  (tested locally: `sqlite3 :memory: "SELECT 1"` creates no file; the
  rest from documentation).
- DuckDB: `duckdb :memory:` and `ATTACH ':memory:'`; no argument also
  means memory (tested locally: `duckdb :memory: -c "SELECT 1"` runs
  without creating a file).
- PostgreSQL, ClickHouse, MySQL: no in-memory mode for a whole server.

Rejected: `memory = true`. Config keys are setting names
(`settings.find`), so it would need a bootstrap setting `memory` in `SHOW
ALL` that only repeats `data_dir IS NULL`, and a file holding both
`memory = true` and `data_dir` would need its own error. One key that
names where data lives cannot contradict itself.

### D2. Everywhere a data directory is named

`:memory:` means memory for `--data-dir` and `SCRATCHDB_DATA_DIR` too,
not only in the file: the same text meaning a directory in one place and
memory in another would surprise. Precedence is unchanged (option,
variable, file), so `SCRATCHDB_DATA_DIR=:memory:` overrides a file's
`data_dir`, and `--data-dir db` overrides both. The match is exact
(case-sensitive, no trimming), as in SQLite.

### D3. Implementation

`session.config.memory_dir` is `":memory:"`. `config.apply` keeps it as
is instead of resolving it against the file's directory, so
`Database.config_data_dir` holds `":memory:"`. Both `open` functions pick
the data directory as before and then treat `":memory:"` as none: no
`openDirectory`, no data directory's `scratchdb.toml`. `serve` counts it
as memory, so it does not refuse to start; `--memory` with `--data-dir`
stays refused whatever the value. `data_dir` reads NULL and its source
`default`, as for any database in memory (the source column describes the
value shown).

## Risks / Trade-offs

- A directory named `:memory:` given without `./` is no longer opened:
  nobody is expected to rely on that, and `./:memory:` still works.
