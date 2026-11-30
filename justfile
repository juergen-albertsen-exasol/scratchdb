# Project tasks. Run `just` to list them.

# Pass recipe arguments to the shell as "$@" so quoting survives.
set positional-arguments

# List available tasks
default:
    @just --list

# Debug build
build:
    cargo build

# Remove build output (target/); the next build starts from scratch
clean:
    cargo clean

# Release build: stripped (target/release/scratchdb)
release:
    cargo build --release

# Distribution build: fat LTO, stripped, slow (target/dist/scratchdb)
dist:
    cargo build --profile dist -p scratchdb

# Install scratchdb from the release profile (location: install.root in ~/.cargo/config.toml)
install:
    cargo install --path crates/scratchdb --locked

# Run all tests
test:
    cargo test --workspace

# Run SQL logic tests only, optionally filtered by path substring
slt *filter:
    cargo test -p scratchdb-core --test slt -- "$@"

# Format code
fmt:
    cargo fmt --all

# Full verification gate: fmt, clippy, tests, openspec validate
check:
    scripts/check.sh

# Client compatibility tests over the Postgres wire protocol (needs psql, uv, a JDK)
compat:
    scripts/compat.sh

# Run scratchdb with arguments, e.g. `just run -c "SELECT 1"`
run *args:
    cargo run -- "$@"

# Regenerate Parquet fixtures in testdata/
testdata:
    cargo xtask gen-testdata
