## 1. Context

- [ ] 1.1 Tests first (`src/sql/complete.zig`): `context` for each kind (statement, relation after every introducing word and after a comma in `FROM` but not in the select list, setting after `SET`/`RESET`/`SET GLOBAL`, show, names, meta), qualifiers of one and two parts (quoted too), relations with and without aliases found before and after the cursor, a table function not taken as a relation, the second statement of a buffer, and `none` inside a string, a quoted name, a block comment, a line comment, a number, at a line start with an empty word
- [ ] 1.2 `src/sql/complete.zig` (design D1, D2, D8): word, tokens, kind, qualifier, relations, keyword lists; `parser.isReserved` public; exported as `sql.complete` and `session.completion`

## 2. Names

- [ ] 2.1 Tests first (`src/cli/complete.zig`, a local session): candidates for each kind with names from `information_schema` (scenarios "Complete a table after FROM", "... of a schema", "... a column ... later in the statement", "... through an alias", "Complete a function", "Complete a setting", "A name that needs quotes", "Completion sees the open transaction"); keyword case (D2); quoting (D5); suffixes (D4); a failing runner gives keywords only
- [ ] 2.2 `src/cli/complete.zig`: `Names` over a `shell.Runner`: the query of D3, keyword candidates, filter, sort, dedupe, suffixes

## 3. Editor

- [ ] 3.1 Tests first (`editor.zig`, with a fixed completer and through `shell.run`): one candidate replaces the word with suffix at line end only; common prefix; list in columns below the statement and redraw; at most 100 listed and `(<n> more)`; no candidates; no completer: Tab ignored; scenarios "Complete a keyword in the case typed", "No match, inside a string, at the start of a line", "A meta command", "Completion queries are not in the history", "Several candidates: common prefix, then a list", "Only the first 100 candidates are listed"
- [ ] 3.2 `editor.Completer`, Tab handling, insertion and list (D4, D6, D7)
- [ ] 3.3 `shell.LineSource.attachFn`, `runWith` attaches its runner; `editor.Source` and `terminal.Interactive` set the completer
- [ ] 3.4 Fuzz seeds with Tab (the fuzz editor gets a fixed completer)

## 4. Client mode

- [ ] 4.1 Test in `src/cli/run.zig` over the `Remote` server: scenario "Completion in client mode"
- [ ] 4.2 Try the shell by hand on a pseudo-terminal with `script`: keyword, table, list

## 5. Docs

- [ ] 5.1 `README.md` (Tab), `.help` text
- [ ] 5.2 `AGENTS.md` (layout lines of `src/sql/` and `src/cli/`), `ARCHITECTURE.md` (CLI and SQL modules)
- [ ] 5.3 `ROADMAP.md`: step 17.3 done with the archive link, 17.4 next

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate tab-completion --strict` passes
