#!/usr/bin/env bash
# Mechanical documentation checks (run by `zig build check`).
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

# Every directory under src/ has a row in the module table of ARCHITECTURE.md.
for dir in src/*/; do
  [[ -d "$dir" ]] || continue
  name=$(basename "$dir")
  grep -q "^| \`$name\` |" ARCHITECTURE.md || fail "module '$name' missing from the module table in ARCHITECTURE.md"
done

# Every `zig build` step defined in build.zig is documented in AGENTS.md.
for step in $(grep -oE 'b\.step\("[a-z-]+"' build.zig | sed -E 's/.*"([a-z-]+)"/\1/'); do
  grep -Eq "^zig build ${step}( |$)" AGENTS.md || fail "build step '$step' missing from the build section in AGENTS.md"
done

# Every dependency in build.zig.zon has a row under "Dependencies" in AGENTS.md.
for dep in $(sed -n '/^    \.dependencies = \.{/,/^    },/p' build.zig.zon | grep -oE '^        \.[A-Za-z0-9_]+ = ' | sed -E 's/^ *\.([A-Za-z0-9_]+).*/\1/' | sort -u); do
  grep -q "^| \`$dep\` |" AGENTS.md || fail "dependency '$dep' missing from 'Dependencies' in AGENTS.md"
done

# Every file with tests under src/<dir>/ is referenced in the `test` block
# of src/<dir>.zig (`_ = name;` of its import, or `_ = @import(...)`).
# Without it, a filtered test binary (the shards of `zig build unit`,
# `zig build focus`) compiles none of the file's tests.
for file in $(grep -rl '^test ' src/*/ | sort); do
  rel=${file#src/}
  root="src/${rel%%/*}.zig"
  tests=$(awk '/^test \{/ {on=1} on {print} on && /^\}/ {on=0}' "$root")
  grep -qF "_ = @import(\"$rel\");" <<<"$tests" && continue
  name=$({ grep -oE "const [A-Za-z0-9_]+ = @import\(\"$rel\"\)" "$root" || true; } | head -1 | awk '{print $2}')
  [[ -n "$name" ]] && grep -qE "^    _ = $name;" <<<"$tests" && continue
  fail "tests of $file not referenced in the test block of $root (filtered test runs would skip them)"
done

if (( missing )); then
  echo "docs: update the files above (see 'Keeping docs current' in AGENTS.md)" >&2
  exit 1
fi
echo "docs: ok"
