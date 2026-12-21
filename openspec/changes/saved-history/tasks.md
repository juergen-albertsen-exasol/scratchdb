## 1. Secrets

- [ ] 1.1 Tests first: unit tests of `sql.split.carriesSecret` (`CREATE USER ... PASSWORD`, `alter user` lower case, `CREATE USER bob` without `PASSWORD`, `CREATE OR REPLACE PERSISTENT SECRET`, `CREATE TEMP SECRET`, `SELECT 'password'`, `-- create secret` comment, a second statement carrying one, an unclosed string after `PASSWORD`, `CREATE TABLE secret (a INT)`)
- [ ] 1.2 `sql.split.carriesSecret` (design D6), exported as `session.carriesSecret`

## 2. History file

- [ ] 2.1 Tests first (`src/cli/history.zig`, temporary directory): `encode`/`decode` round trip (line breaks, backslashes, `\x` kept); `pathOf` for the variable, empty variable, `HOME`, no `HOME`; scenarios "Where the file is created" (modes `0700`/`0600`), "The newest 1,000 entries are loaded", "A long file is trimmed when loaded" (mode kept `0600`), "A cut-off last line is dropped", "Invalid lines are skipped", "Two shells append to one file" (two `File`s on one path), "A file that cannot be written" (one warning, then off)
- [ ] 2.2 `src/cli/history.zig`: `pathOf`, `File.load` with lock, decode, trim by atomic replace (design D3), `File.append` with lock and positional write (D4), warnings (D7)

## 3. Editor

- [ ] 3.1 Tests first (`editor.zig`): "A statement typed with a leading space is not added"; a recording store gets added entries but not secrets ("Statements with secrets are not saved", session part); `adopt` keeps the newest 1,000
- [ ] 3.2 `Editor.store`, `Editor.adopt`, leading-space rule in `addHistory` (design D1, D5)
- [ ] 3.3 Tests first: reverse search scenarios with `shellOutput` ("Find and run an older statement", "Ctrl-R steps to older matches", "Smart case", "Esc keeps the match for editing", "Ctrl-G restores the typed buffer", "No match") and redraw tests ("The search prompt", "A multi-line match"); key tests for Backspace in the text, Ctrl-C cancelling, an arrow key leaving with the match, Ctrl-R with an empty text, a multi-byte search text
- [ ] 3.4 Search mode in the editor (design D8): Ctrl-R, `find` with smart case, search prompt redraw, leaving and cancelling
- [ ] 3.5 Fuzz seeds with Ctrl-R sequences (search keys, Esc alone and in sequences)

## 4. Wiring

- [ ] 4.1 `terminal.Interactive`: owns a `history.File`, loads at the first edited line, gives the editor a store; `main.zig` passes `HOME`, `SCRATCHDB_HISTORY`, stderr
- [ ] 4.2 Tests for "Statements survive the session", "A multi-line statement is one line of the file", "SCRATCHDB_HISTORY names the file or turns it off", "Statements with secrets are not saved" (file part): an editor with a `history.File` store over a temporary directory, then a second editor loading it (in `history.zig` or `terminal.zig` tests)
- [ ] 4.3 Try the shell by hand on a pseudo-terminal with `script` and `HOME` set to a temporary directory: statements saved, a second run recalls them with Up and Ctrl-R

## 5. Docs

- [ ] 5.1 `README.md`: history file, `SCRATCHDB_HISTORY`, leading space, Ctrl-R keys
- [ ] 5.2 `AGENTS.md` (layout line of `src/cli/`), `ARCHITECTURE.md` (CLI module: history file); `--help` text names `SCRATCHDB_HISTORY` if it lists variables
- [ ] 5.3 `ROADMAP.md`: step 17.2 done with the archive link, 17.3 next

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate saved-history --strict` passes
