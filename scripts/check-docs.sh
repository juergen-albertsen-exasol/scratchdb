#!/usr/bin/env bash
# Mechanical documentation checks (run by scripts/check.sh).
# Catches docs that fall behind the code; judgement-based staleness is covered
# by the "Keeping docs current" table in AGENTS.md.
set -euo pipefail
cd "$(dirname "$0")/.."

missing=0
fail() { echo "docs: $*" >&2; missing=1; }

# Every capability in openspec/specs is named in both capability lists.
naming_rule=$(grep -m1 "Name capabilities after" openspec/config.yaml || true)
for dir in openspec/specs/*/; do
  [[ -d "$dir" ]] || continue
  cap=$(basename "$dir")
  grep -q "\`$cap\`" AGENTS.md || fail "capability '$cap' missing from the capability names in AGENTS.md"
  [[ "$naming_rule" == *"$cap"* ]] || fail "capability '$cap' missing from the naming rule in openspec/config.yaml"
done

# Every directory under src/ appears in the repository layout in AGENTS.md.
for dir in src/*/; do
  [[ -d "$dir" ]] || continue
  grep -q "^${dir}" AGENTS.md || fail "source directory '$dir' missing from the repository layout in AGENTS.md"
done

# Every just recipe (except the default listing) is documented in AGENTS.md.
if command -v just >/dev/null 2>&1; then
  for recipe in $(just --summary); do
    [[ "$recipe" == default ]] && continue
    grep -Eq "^just ${recipe}( |$)" AGENTS.md || fail "just recipe '$recipe' missing from the build section in AGENTS.md"
  done
else
  fail "just not found; install with: brew install just"
fi

# Every dependency in build.zig.zon has a row under "Dependencies" in AGENTS.md.
for dep in $(sed -n '/^    \.dependencies = \.{/,/^    },/p' build.zig.zon | grep -oE '^        \.[A-Za-z0-9_]+ = ' | sed -E 's/^ *\.([A-Za-z0-9_]+).*/\1/' | sort -u); do
  grep -q "^| \`$dep\` |" AGENTS.md || fail "dependency '$dep' missing from 'Dependencies' in AGENTS.md"
done

if (( missing )); then
  echo "docs: update the files above (see 'Keeping docs current' in AGENTS.md)" >&2
  exit 1
fi
echo "docs: ok"
