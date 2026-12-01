# scratchdb (Zig)

A relational, in-memory, columnar SQL database for analytics, written from
scratch in Zig: its own parser, planner, vectorized executor and Parquet
reader, in one small, statically linked binary for Linux, macOS and Windows.

This is a rewrite of the Rust version (branch `main`, built on Apache
DataFusion) and is at the very beginning: the binary only prints its version.
The Rust version's behavior is the target.

- How we work and test: [AGENTS.md](AGENTS.md)
- What the Zig engine does today: [openspec/specs/](openspec/specs/)
- What it is heading for: [openspec/reference/](openspec/reference/)
- What's in flight: [openspec/changes/](openspec/changes/)
- What's next: [ROADMAP.md](ROADMAP.md)

Building needs Zig 0.17.1 (`brew install zig`).

```sh
zig build -l                                  # list tasks
zig build test                                # run tests
zig build check                               # full verification gate
zig build dist                                # release binaries for every target
zig build -Doptimize=small --prefix ~/.local  # install scratchdb to ~/.local/bin
```
