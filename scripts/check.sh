#!/usr/bin/env bash
# Full verification gate. Must pass before a change is considered done.
set -euo pipefail
cd "$(dirname "$0")/.."

step() { printf '\n==> %s\n' "$*"; }

step "docs"
scripts/check-docs.sh

step "cargo fmt --check"
cargo fmt --all -- --check

step "cargo clippy"
cargo clippy --workspace --all-targets --locked -- -D warnings

step "cargo test"
cargo test --workspace --locked

step "openspec validate"
if command -v openspec >/dev/null 2>&1; then
  openspec validate --all --strict --no-interactive
else
  echo "openspec CLI not found; install with: npm install -g @fission-ai/openspec" >&2
  exit 1
fi

printf '\nAll checks passed.\n'
