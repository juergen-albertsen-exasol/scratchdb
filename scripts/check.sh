#!/usr/bin/env bash
# Full verification gate. Must pass before a change is considered done.
set -euo pipefail
cd "$(dirname "$0")/.."

step() { printf '\n==> %s\n' "$*"; }

step "docs"
scripts/check-docs.sh

step "zig fmt --check"
zig fmt --check build.zig build.zig.zon src

step "zig build test"
zig build test --summary failures

# Portability is a product goal: every target must keep compiling.
step "cross-compile"
for t in x86_64-linux-musl aarch64-linux-musl x86_64-macos aarch64-macos x86_64-windows; do
  zig build -Doptimize=small -Dtarget="$t" --prefix "zig-out/dist/$t"
  echo "$t ok"
done

step "openspec validate"
if command -v openspec >/dev/null 2>&1; then
  openspec validate --all --strict --no-interactive
else
  echo "openspec CLI not found; install with: npm install -g @fission-ai/openspec" >&2
  exit 1
fi

printf '\nAll checks passed.\n'
