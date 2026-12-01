# Project tasks. Run `just` to list them.

# Pass recipe arguments to the shell as "$@" so quoting survives.
set positional-arguments

# Targets built by `just dist`.
dist_targets := "x86_64-linux-musl aarch64-linux-musl x86_64-macos aarch64-macos x86_64-windows"

# List available tasks
default:
    @just --list

# Debug build (zig-out/bin/scratchdb)
build:
    zig build

# Remove build output and the build cache; the next build starts from scratch
clean:
    rm -rf zig-out .zig-cache

# Release build, optimized for size and stripped (zig-out/bin/scratchdb)
release:
    zig build -Doptimize=small

# Release builds for every supported target (zig-out/dist/<target>/bin/)
dist:
    #!/usr/bin/env bash
    set -euo pipefail
    for t in {{dist_targets}}; do
      zig build -Doptimize=small -Dtarget="$t" --prefix "zig-out/dist/$t"
    done
    find zig-out/dist -type f -path '*/bin/*' -exec ls -l {} \; | awk '{print $5, $9}'

# Install the release build to ~/.local/bin
install:
    zig build -Doptimize=small --prefix "$HOME/.local"

# Run all tests
test:
    zig build test --summary failures

# Format code
fmt:
    zig fmt build.zig build.zig.zon src

# Full verification gate: docs, formatting, tests, cross-compilation, openspec validate
check:
    scripts/check.sh

# Client compatibility tests over Postgres wire and Flight SQL (needs psql, uv, a JDK)
compat:
    scripts/compat.sh

# Run scratchdb with arguments, e.g. `just run -c "SELECT 1"`
run *args:
    zig build run -- "$@"
