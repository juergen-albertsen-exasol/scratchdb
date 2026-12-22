# Platforms

Work after step 26, outside the numbered roadmap in
[`ROADMAP.md`](../ROADMAP.md) (decided 2026-12-22): steps up to 26 give
scratchdb its first viable state, and a topic gets a step number only
when the owner takes it into that table. Decisions and open questions
of this topic live here; references to steps are to `ROADMAP.md`.

## What

Release targets beyond `x86_64-linux-gnu.2.28` and `aarch64-macos`:
Linux arm64 and native Windows x86_64, each a step of its own once
taken into `ROADMAP.md`. The glibc baseline of Linux builds stays
under "Decided" in `ROADMAP.md`.

## Depends on

- Nothing. Native Windows needs a second extension loader (`LoadLibrary`) and DLL builds of every extension; done before [extensions](extensions.md), the extension points are then built for both loaders at once, after it they are ported.

## Decided

- Platforms (revised 2026-12-02): the goal is Linux x86_64 and arm64, macOS arm64 and Windows x86_64; for now only macOS arm64 and Linux x86_64 are built (`zig build dist`) and tested. Intel Macs are out of scope. Linux arm64 and Windows each come in a step of their own, deferred until after the current steps; Windows is native, not through WSL, so it needs a second extension loader (`LoadLibrary`) and a DLL build of every extension. This reverses the 2026-12-01 decision that Windows is no target at all. ClickHouse ships no native Windows build and points to WSL; DuckDB, PostgreSQL and SQLite support Windows natively (from documentation)
