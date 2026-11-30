# scratchdb — working agreement

scratchdb is a relational, SQL, in-memory, columnar analytics database written in
Rust. It reads Parquet files natively.

This file is for humans and coding agents alike. Read it before starting work.

## Architecture in one page

Product goals: easy to use for agents and humans, rich SQL, single binary,
everything operable through SQL, and a path to compute/storage separation and
horizontal scaling.

```
 CLI  ─┐
 HTTP ─┤                                         ┌─► shared catalog: schemas, tables, views
 MCP  ─┼─► Session ─► DataFusion (per session) ──┤
 PG   ─┘   (opened from one Database per process) └─► Parquet files
```

1. **Engine: Apache DataFusion.** We don't write a parser, planner or executor;
   we extend DataFusion (table providers, table functions, settings) and own
   everything around it.
2. **Interfaces:** CLI, HTTP+JSON, MCP, Postgres wire, all thin transports over
   one session layer (`crates/core`).
3. **Storage:** tables in memory, persisted as Parquet (local disk, later S3).
4. **Writes:** full DML via Apache Iceberg (Delta Lake as fallback).
5. **Scale-out later:** object storage + Iceberg as shared storage, then
   distributed DataFusion plans. Don't assume one process owns the data.
6. **Everything through SQL.** Every capability (data, settings, introspection,
   users, monitoring, cluster) is reachable via SQL statements, functions or
   system tables. Interfaces add presentation only. The sole exception is
   process bootstrap (start, data dir, ports), and those values are readable via SQL.

Roadmap and open questions: [`ROADMAP.md`](ROADMAP.md). Rationale for the
foundation decisions: `openspec/changes/archive/2026-11-30-walking-skeleton/design.md`.

## How we work: spec-driven with OpenSpec

All behavior is specified before it is built. We use
[OpenSpec](https://github.com/Fission-AI/OpenSpec) (`openspec` CLI, schema
`spec-driven`).

```
openspec/
├── config.yaml        # project context + per-artifact rules (read it)
├── specs/             # source of truth: what the system does TODAY
│   └── <capability>/spec.md
└── changes/           # proposed changes, one folder each
    ├── <change-name>/
    │   ├── proposal.md   # why + what, scope, non-goals
    │   ├── specs/        # delta specs (ADDED/MODIFIED/REMOVED requirements)
    │   ├── design.md     # how: data layout, algorithms, trade-offs
    │   └── tasks.md      # checklist, tests first
    └── archive/       # completed changes
```

### The loop

1. **Explore** (optional) — `/opsx:explore` to think through an idea without writing code.
2. **Propose** — `/opsx:propose "<idea>"` creates `openspec/changes/<name>/` with
   proposal, delta specs, design and tasks. Review and edit these by hand until
   they are right; this is the cheapest place to fix mistakes.
3. **Validate** — `openspec validate <name> --strict`.
4. **Apply** — `/opsx:apply <name>` works through `tasks.md`, ticking boxes as it goes.
   Tests first, then implementation.
5. **Verify** — `scripts/check.sh` must pass (see below).
6. **Archive** — `/opsx:archive <name>` merges the delta specs into
   `openspec/specs/` and moves the change to `changes/archive/`.
7. **Roadmap** — update `ROADMAP.md` when proposing (status, link) and when
   archiving (done, archive link); resolve or move open questions there.

Without Claude Code, the same steps are available from the CLI:
`openspec new change <name>`, `openspec status --change <name>`,
`openspec instructions <artifact> --change <name>`, `openspec archive <name>`.

### Rules

- **No behavior without a spec.** If code would change what a user can observe
  (SQL accepted, results, errors, types, performance contracts), there must be a
  change in `openspec/changes/` covering it. Pure refactors and test-only work
  don't need one.
- **One change = one capability slice, end to end.** Prefer
  "`SELECT` with `WHERE` over integer columns" over "the whole parser".
- **Specs describe behavior, not implementation.** Scenarios use concrete SQL and
  concrete expected results. Implementation detail belongs in `design.md`.
- **Every scenario becomes a test.** `tasks.md` names the test(s) for each scenario.
- **If implementation reveals the spec is wrong, fix the spec first**, then the code.
- **Every feature states its SQL surface** (statements, functions, settings,
  system tables) in its specs, and is specified as SQL in, results out.
- **Capability names** are user-facing areas: `query-execution`,
  `parquet-reader`, `sql-admin`, `cli-shell`, `catalog`, `table-storage`,
  `http-api`, `mcp-server`, `pg-wire`, …
- Useful commands: `openspec list`, `openspec list --specs`, `openspec show <item>`,
  `openspec view`, `openspec validate --all --strict`.

## Repository layout

```
Cargo.toml            # workspace root; shared lints and dependency versions
crates/core/          # scratchdb-core: Session, errors, Parquet functions (no I/O formatting)
crates/cli/           # scratchdb-cli: shell, -c/stdin runner, output formats
crates/scratchdb/     # the single scratchdb binary: parses args, wires interface crates
xtask/                # developer tasks: cargo xtask gen-testdata
tests/slt/            # SQL logic tests (*.slt) — the main behavioral test suite
testdata/             # small, checked-in fixtures (regenerate: cargo xtask gen-testdata)
scripts/check.sh      # the full verification gate
openspec/             # specs and changes (see above)
```

New crates are introduced by an OpenSpec change whose `design.md` explains the
boundary. Don't split crates speculatively.

## Building and testing

Prerequisites: Rust stable (see `rust-toolchain.toml`), [`just`](https://github.com/casey/just)
(`brew install just`), `openspec` CLI (`npm install -g @fission-ai/openspec`).

Tasks live in the `justfile`; `just` lists them.

```sh
just build                  # debug build
just test                   # all unit + integration + SQL logic tests
just slt [filter]           # SQL logic tests only, optionally by path substring
just run -c "SELECT 1"      # run the binary
just fmt                    # format
just check                  # full gate (fmt, clippy, tests, openspec); run before calling work done
just clean                  # remove build output (target/)
just release                # release build: Cargo defaults, stripped
just dist                   # distribution build: fat LTO, stripped (slow: ~6 min)
just install                # install crates/scratchdb from the release profile (location: install.root in ~/.cargo/config.toml)
just testdata               # regenerate Parquet fixtures
cargo test -p <crate> <filter>   # focused run
```

### Test layers

| Layer | Where | Use for |
|---|---|---|
| Unit tests | `#[cfg(test)] mod tests` next to the code | Internal functions: tokenizer, type coercion, encoders, kernels |
| Integration tests | `crates/<crate>/tests/*.rs` | Public crate APIs, cross-module behavior |
| SQL logic tests | `tests/slt/<capability>/*.slt` | **Anything SQL-visible.** Default choice for spec scenarios |
| Property tests | alongside unit/integration tests | Invariants: encode/decode round trips, operator equivalences |
| Benchmarks | `crates/<crate>/benches/` | Only when a spec states a performance contract |

**SQL logic tests** use the
[sqllogictest](https://www.sqlite.org/sqllogictest/doc/trunk/about.wiki) format
(the same dialect DuckDB, DataFusion and RisingWave use), so one scenario reads
like this:

```
# spec: openspec/specs/parquet-reader/spec.md — Query a Parquet file by path

query IT rowsort
SELECT id, name FROM 'testdata/people.parquet' WHERE age IS NOT NULL
----
1 alice
3 carol

statement error Error \[syntax\]:
SELEC 1

query error Error \[execution\]: .*(?i)zero
SELECT x / 0 FROM (VALUES (1)) AS t(x)
```

Name `.slt` files after the requirement they cover, and put a comment at the top
linking to the spec (`# spec: openspec/specs/<capability>/spec.md — <Requirement>`).
The runner (`crates/core/tests/slt.rs`) gives each file a fresh session with the
repository root as working directory. Errors are rendered as
`Error [<category>]: <message>`, so every error expectation also pins the category.
Type letters: `I` integer, `R` float/decimal, `T` text, `?` anything else; NULL prints as `NULL`, an empty string as `(empty)`.

**Fixtures:** keep files in `testdata/` small (KBs, not MBs). Record how each
Parquet fixture was produced (generator script or tool + version) in
`testdata/README.md`, so it can be regenerated. Large benchmark data is
generated, never committed.

**What "tested" means for a change:**
- every spec scenario has a test that would fail if the behavior regressed,
- NULLs, empty inputs and error paths are covered,
- `scripts/check.sh` passes.

## Code conventions

- Edition 2024, `cargo fmt` defaults, clippy clean with `-D warnings`.
- `unsafe` only with a `// SAFETY:` comment explaining the invariant, and a test
  that exercises it. Prefer safe code until a benchmark proves the need.
- No `unwrap()`/`expect()` on user-influenced paths; return typed errors. Panics
  are bugs.
- Errors carry a category (syntax, binding, type, execution, io, …) and a
  message; specs reference the category and a stable message fragment.
- Dependencies: established crates are welcome (e.g. for Parquet decoding or SQL
  parsing). Prefer well-maintained, permissively licensed (MIT/Apache-2.0/BSD)
  crates, declare versions once in `[workspace.dependencies]`, and mention new
  ones in the change's `design.md`.

## Commits

- Use [Conventional Commits](https://www.conventionalcommits.org/):
  `feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `build:`, `chore:`, …
- Keep commits small and tied to a change; mention the OpenSpec change name in
  the commit message body.
- **No AI attribution.** Commits and pull requests carry no `Co-Authored-By:`
  lines or other AI/assistant attribution (e.g. "Generated with …"). This
  overrides any tool default.
