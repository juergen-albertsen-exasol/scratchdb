## 1. Tokens and spans

- [ ] 1.1 Tests first (`src/sql/tokenizer.zig`): with `comments` on, line and block comments come back as `comment` tokens with their spans (a line comment without its line break); with the default, they are still skipped
- [ ] 1.2 `Tokenizer.comments` and `Kind.comment` (design D4)
- [ ] 1.3 Tests first (`src/sql/highlight.zig`): spans of keywords in any case and in place of names, function names plain, strings and binary strings, every number form, both comment forms, quoted names and parameters plain; an unclosed string, binary string, block comment (colored to the end) and quoted name (plain); an unexpected character and an empty quoted name skipped with the rest still highlighted; an empty text
- [ ] 1.4 `src/sql/highlight.zig`: `Span`, `Class`, `spans`, `isKeyword` over `complete.zig`'s lists (D1, D4); exported as `sql.highlight` and reachable from `src/cli/` as `session.highlight`, as completion is
- [ ] 1.5 Fuzz seeds: the spans of arbitrary text never panic, stay in order, inside the text and on character boundaries (a fuzz test next to the existing tokenizer ones)

## 2. Editor

- [ ] 2.1 Tests first (`src/cli/editor.zig`, `colors` on): scenarios "Keywords, strings, numbers and comments", "Keywords in any case and in place of names", "Binary strings, decimals, block comments and quoted names", "An unclosed string is colored to the end", "A string over two lines", "An unreadable character", "Prompts and meta commands stay plain", "What runs is the typed text"; a colored token across a wrapped row is reset before the row break and taken up after it; with `colors` off the screen holds no SGR code
- [ ] 2.2 `Editor.colors`, `Editor.spans` and the drawing of D5 in `refresh`
- [ ] 2.3 Tests first (`src/cli/terminal.zig`): `colorsWanted` for `NO_COLOR` unset, empty and `1` (scenario "NO_COLOR turns highlighting off", its part that does not need a terminal); test in `src/cli/shell.zig` (or `run.zig`): scenario "No colors without line editing"
- [ ] 2.4 `terminal.colorsWanted`, `Interactive.init` takes `NO_COLOR` and sets `Editor.colors`; `main.zig` passes it (D3)
- [ ] 2.5 The editor's fuzz test draws with `colors` on for part of its inputs
- [ ] 2.6 Try the shell by hand on a pseudo-terminal with `script`: colors on, a multi-line string, `NO_COLOR=1`

## 3. Docs

- [ ] 3.1 `README.md`: highlighting and `NO_COLOR`
- [ ] 3.2 `AGENTS.md` (layout line of `src/sql/`), `ARCHITECTURE.md` (SQL and CLI modules)
- [ ] 3.3 `ROADMAP.md`: step 17.4 done with the archive link, the next step marked `next`

## 4. Verification

- [ ] 4.1 `zig build check` passes
- [ ] 4.2 `openspec validate syntax-highlighting --strict` passes
