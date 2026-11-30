# Project tasks. Run `just` to list them.

# Pass recipe arguments to the shell as "$@" so quoting survives.
set positional-arguments

# List available tasks
default:
    @just --list

# Debug build
build:
    cargo build

# Optimized, stripped release build (target/release/scratchdb)
dist:
    cargo build --release

# Build release and install scratchdb (location: install.root in ~/.cargo/config.toml)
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

# Run scratchdb with arguments, e.g. `just run -c "SELECT 1"`
run *args:
    cargo run -- "$@"

# Regenerate Parquet fixtures in testdata/
testdata:
    cargo xtask gen-testdata
