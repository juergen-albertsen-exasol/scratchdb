## MODIFIED Requirements

### Requirement: Syntax highlighting
With line editing, the shell SHALL draw the buffer being edited with
colors, using the terminal's basic SGR codes (written here with `ESC` for
the escape character):
- a keyword: blue, `ESC[34m`;
- a type name: dim cyan, `ESC[2;36m`;
- a string literal (`'...'`, `X'...'`): red, `ESC[31m`;
- a number (`42`, `1.5`, `.5`, `1e3`): green, `ESC[32m`;
- a comment (`-- ...` to the end of its line, `/* ... */`): green,
  `ESC[32m`;
each followed by `ESC[0m` where it ends. Everything else (names, quoted
names, operators, punctuation, parameters, blanks) SHALL be drawn without
a color code.

A keyword is a word (an unquoted name) that equals, ignoring ASCII case,
one of the keywords Tab completion offers: the statement keywords (`ABORT`
... `WITH`) and the other keywords, type names included (`ALL` ...
`ZONE`). A type name is one of these keywords that names a built-in type:
`BIGINT`, `BOOLEAN`, `BYTEA`, `DATE`, `DECIMAL`, `DOUBLE`, `INTEGER`,
`INTERVAL`, `REAL`, `SMALLINT`, `TIME`, `TIMESTAMP`, `TINYINT`, `UUID`,
`VARCHAR`. Both are colored wherever they stand, also where they serve as
a name (`date` in `SELECT date FROM t`). Function names that are not
keywords (`upper`, `count`) stay plain.

A string literal, quoted name or block comment that is not closed SHALL be
drawn as what it started (a string or comment colored, a quoted name
plain) to the end of the buffer. A character the tokenizer cannot read
(`#`) is drawn plain, and the rest of the buffer is still highlighted.

No color SHALL be active while a prompt is drawn: before every row break
the editor draws inside a colored token (a line break of the buffer or a
wrapped row) it SHALL write `ESC[0m`, and it SHALL write the token's code
again where the token continues. The prompt `scratchdb> `, the
continuation prompt, the reverse-search prompt and Tab's candidate list
SHALL be drawn plain; the match shown while searching is highlighted like
any buffer. A buffer whose first non-blank character is `.` (a meta
command) SHALL be drawn plain. The text handed to the shell and kept in
the history SHALL be the typed text, without color codes.

Highlighting SHALL be off when the environment variable `NO_COLOR` is set
to a non-empty value. Without line editing (stdin or stdout not a
terminal, `TERM` unset, empty, `dumb`, `cons25` or `emacs`) the shell
SHALL write no color codes.

#### Scenario: Keywords, strings, numbers and comments
- **WHEN** the keys `SELECT 'a' AS s, 42 -- note` are typed
- **THEN** the screen shows `ESC[34mSELECTESC[0m ESC[31m'a'ESC[0m ESC[34mASESC[0m s, ESC[32m42ESC[0m ESC[32m-- noteESC[0m`

#### Scenario: Type names
- **WHEN** the keys `SELECT CAST(x AS integer), INTERVAL 3 DAY` are typed
- **THEN** the screen shows `ESC[34mSELECTESC[0m ESC[34mCASTESC[0m(x ESC[34mASESC[0m ESC[2;36mintegerESC[0m), ESC[2;36mINTERVALESC[0m ESC[32m3ESC[0m DAY`

#### Scenario: Keywords in any case and in place of names
- **WHEN** the keys `select date, upper(x) from t` are typed
- **THEN** the screen shows `ESC[34mselectESC[0m ESC[2;36mdateESC[0m, upper(x) ESC[34mfromESC[0m t`

#### Scenario: Binary strings, decimals, block comments and quoted names
- **WHEN** the keys `SELECT X'0a', 1.5e3 /* c */ AS "Select"` are typed
- **THEN** the screen shows `ESC[34mSELECTESC[0m ESC[31mX'0a'ESC[0m, ESC[32m1.5e3ESC[0m ESC[32m/* c */ESC[0m ESC[34mASESC[0m "Select"`

#### Scenario: An unclosed string is colored to the end
- **WHEN** the keys `SELECT 'ab` are typed
- **THEN** the screen shows `ESC[34mSELECTESC[0m ESC[31m'abESC[0m`

#### Scenario: A string over two lines
- **WHEN** the keys `SELECT 'a`, Enter, `b';` are typed
- **THEN** the screen shows `ESC[31m'aESC[0m`, a line break, the continuation prompt `     -> ` without a color code before it, and `ESC[31mb'ESC[0m;`

#### Scenario: An unreadable character
- **WHEN** the keys `SELECT # 1` are typed
- **THEN** the screen shows `ESC[34mSELECTESC[0m # ESC[32m1ESC[0m`

#### Scenario: Prompts and meta commands stay plain
- **WHEN** the keys `.help` are typed, and in another buffer `SELECT 1 AS a;`, Enter, Ctrl-R, `as`
- **THEN** `.help` is drawn without color codes after the prompt `scratchdb> `; the search shows `(search)'as': ESC[34mSELECTESC[0m ESC[32m1ESC[0m ESC[34mASESC[0m a;`, its prompt plain

#### Scenario: What runs is the typed text
- **WHEN** the keys `SELECT 'x' AS a;`, Enter are typed with `--format csv`
- **THEN** stdout shows `a\nx\n` and the history holds `SELECT 'x' AS a;`

#### Scenario: NO_COLOR turns highlighting off
- **WHEN** the shell runs on a terminal with `NO_COLOR=1` and the keys `SELECT 1` are typed
- **THEN** the screen shows `scratchdb> SELECT 1` with no `ESC[` code but the editor's cursor movements; with `NO_COLOR` set to the empty string, `SELECT` is drawn as `ESC[34mSELECTESC[0m`

#### Scenario: No colors without line editing
- **WHEN** `SELECT 'a' AS s;` is piped into `scratchdb --format csv`
- **THEN** stdout is `s\na\n`, without any escape character
