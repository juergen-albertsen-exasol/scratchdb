## Context

Step 17.4 (archive `2026-12-21-syntax-highlighting`) chose the
terminal's 16 basic colors so that every theme draws them for its own
background (its design D2). The owner compared three screenshots in
Ghostty on 2026-12-21: DuckDB 2.0.1's shell, scratchdb's shell, and a SQL
code block printed by Claude Code, and asked for Claude Code's colors.

## Decisions

### D1. Claude Code's colors, still basic SGR codes (owner, 2026-12-21)

In the screenshot of Claude Code's code block, keywords are a muted blue,
strings a salmon red, numbers and comments the same khaki green, and type
names (`date`, `INTERVAL`) a soft grey; names and function names are
plain. In the same terminal theme scratchdb's green strings showed in that
very khaki, so these are the theme's basic colors: blue, red and green,
the grey a dim cyan. The mapping matches the default theme of
`cli-highlight` (highlight.js for terminals: keyword blue, string red,
number and comment green, type dim cyan; from its source as remembered,
not checked), which renders code blocks in terminal tools such as
Claude Code. Basic codes keep D2 of step 17.4: no terminal query, the
theme adapts them to dark and light backgrounds.

Compared (tested 2026-12-21 with DuckDB 2.0.1 through `.history` on a
pseudo-terminal): DuckDB uses 256-color codes chosen for the background:
keywords bold blue (`38;5;33` dark, `38;5;27` light), strings gold
(`38;5;220`) or olive (`38;5;58`), numbers pink (`38;5;212`) or purple
(`38;5;90`), comments grey (`90`); it leaves type names (`date`, also in
`CAST(... AS date)`) plain and colors only its keyword list (`key`,
`name`, `DAY` included). Rejected: copying DuckDB's 256-color palette (a
background query, and not what the owner asked for).

### D2. Type names as a class

`highlight.Class` gains `type`. A type name is a keyword of completion's
list that names a built-in type (`BIGINT`, `BOOLEAN`, `BYTEA`, `DATE`,
`DECIMAL`, `DOUBLE`, `INTEGER`, `INTERVAL`, `REAL`, `SMALLINT`, `TIME`,
`TIMESTAMP`, `TINYINT`, `UUID`, `VARCHAR`), a list in `highlight.zig`
(`sql` cannot import the type registry of `types`, and aliases outside the
keyword list stay plain, as other names). `ARRAY`, `MAP`, `STRUCT`, `ROW`
and `ZONE` stay keywords: they also build values or follow `TIME`.

## Risks / Trade-offs

- [Comments and numbers share green] → as in the code blocks the owner
  chose; comments rarely sit next to numbers.
- [Dim (`ESC[2m`) is ignored by some terminals] → type names then show in
  plain cyan, still apart from keywords.
