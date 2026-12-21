## Why

Step 17.4 (change syntax-highlighting) colored keywords bold, strings
green, numbers cyan and comments grey. Seen in a terminal next to DuckDB's
shell and next to the code blocks Claude Code prints in the same terminal
(Ghostty), the owner found it dull and asked on 2026-12-21 for the colors
of Claude Code's SQL code blocks.

## What Changes

- Keywords blue (`ESC[34m`) instead of bold.
- Type names (`DATE`, `INTEGER`, `INTERVAL`, ...: the keywords that name
  a built-in type) get a class of their own: dim cyan (`ESC[2;36m`),
  which most themes draw as a soft grey.
- Strings red (`ESC[31m`), numbers green (`ESC[32m`), comments green
  (`ESC[32m`).
- Everything else stays as step 17.4 specified: still the terminal's
  basic colors (design D2 of syntax-highlighting), `NO_COLOR`, plain
  prompts, unclosed tokens colored to the end.

SQL surface: none (presentation of the interactive shell).

Non-goals: user-chosen colors, 256-color or true-color codes, a light or
dark mode, coloring interval units (`DAY`) or function names.

No new dependency.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-shell`: "Syntax highlighting" gets the new colors and the type-name
  class.

## Impact

- `src/sql/highlight.zig`: class `type`, the list of type names.
- `src/cli/editor.zig`: the codes per class and the tests' expected screens.
- `README.md`, `ROADMAP.md`.
