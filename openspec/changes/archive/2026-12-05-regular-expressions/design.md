## Context

This is step 6.8 of `ROADMAP.md`. The decision of 2026-12-03 makes
regular expressions core and puts them on our own engine, whose matching
time stays bounded. RE2 (C++) and PCRE2 (backtracking) were rejected
then. `LIKE` already shows the pattern: an `ast.like` node, a call of
`like`/`ilike` with `VARCHAR` arguments, and a pattern compiled once per
batch when it is constant (`eval.likeCall`, `types/like.zig`).

Comparisons with PostgreSQL 18.7 and DuckDB 2.0.1 were run locally. The
decisions follow the recommendations of the 2026-12-05 session, which
ran without the owner's questions, as the owner asked.

## Goals / Non-Goals

**Goals:** matching, replacing, extracting and counting with regular
expressions; `SIMILAR TO`; linear matching time.

**Non-Goals:** `regexp_matches` and the split functions (they return
sets or lists; open question), backreferences, lookaround, inline flags
(`(?i)`), named groups, Unicode classes (`\p{L}`), PostgreSQL's
positional `regexp_replace(s, p, r, start, n, flags)` and `regexp_instr`,
`substring(s FROM pattern)`.

## Decisions

### D1. A Pike VM, written by us

The pattern is parsed into a tree and compiled into a program of
instructions: `char`, `any`, `class`, `split` (two successors, the first
preferred), `jmp`, `save` (record a position in a capture slot),
`assert` (`^`, `$`, `\b`, `\B`) and `match`. The Pike VM runs the program
over the text one character at a time. It keeps the list of threads (a
program counter plus capture slots) in priority order, and at most one
thread per instruction. A thread that reaches an instruction already in
the list is dropped. Each character costs at most one step per
instruction, so a search costs O(text length × program size), whatever
the pattern. A backtracking matcher (PCRE2, Java, our SLT runner's
`src/slt/regex.zig`) takes exponential time on `(a+)+b`. RE2 (DuckDB,
ClickHouse) and Rust's `regex` use the same automaton idea as ours.
PostgreSQL's Spencer engine is a hybrid DFA/NFA (from documentation).

Threads are added with an explicit stack, not recursion. The stack also
undoes `save` writes when it backs out of a branch. The thread lists are
sparse sets (`dense`/`sparse` arrays), cleared in constant time. Their
capture slots are flat arrays of `program size × slots` entries. A
`Matcher` owns these buffers and is reused for every row of a batch.

Limits keep memory bounded too: at most 10,000 instructions ("too
large"), repetition counts up to 1,000 (RE2's limit), and at most 1,000
groups and quantifiers together. That last limit bounds the tree's depth,
so the recursion of parser and compiler (implementation showed that
stacked quantifiers such as `a****` nest as deeply as groups do). Thread
memory is capped too: waiting instructions × capture slots at most 2^20
per thread list (8 MiB). Text is read as UTF-8 code points. An invalid byte counts as one
character that matches only `.` and negated classes (as the other string
functions treat it, design D9 of like-and-string-functions).

A leading literal (characters before any group, class or quantifier)
lets the search jump with `std.mem.indexOf` to the next place where a
match can start, when no thread is alive. That keeps `col ~ 'error'`
close to `contains`.

### D2. Leftmost-first matching

Among the matches that start at the leftmost position, the engine picks
the one that the preferred branches give: alternatives from left to
right, greedy quantifiers as long as possible, lazy ones as short as
possible. That is Perl's, RE2's, DuckDB's and Rust's rule (tested in
DuckDB: `regexp_extract('abcd', 'a|ab')` is `a`), and it is what a Pike
VM gives without extra cost. PostgreSQL uses POSIX's longest match for
such patterns (`regexp_substr('abcd', 'a|ab')` is `ab`, tested). The
difference shows only in what is extracted or replaced, never in whether
a string matches.

### D3. Syntax

- Atoms: a literal character, `.` (any character), `[...]` (ranges,
  `^` to negate, `]` first or `-` first or last as a literal, `[:alpha:]`,
  `[:digit:]`, `[:alnum:]`, `[:upper:]`, `[:lower:]`, `[:space:]`,
  `[:punct:]`, `[:xdigit:]`, `[:word:]`, `[:blank:]`, `[:cntrl:]`,
  `[:print:]`, `[:graph:]`), `( )`, `(?: )`, `^`, `$`.
- Escapes: `\d \D \w \W \s \S` (ASCII classes, as in RE2 and DuckDB;
  PostgreSQL's follow the locale), `\b \B` (word boundaries, as in RE2,
  DuckDB and Perl; `\b` is a backspace in PostgreSQL, which writes `\y`),
  `\n \t \r \f \v`, `\xhh`, and a backslash before any punctuation for
  that character. `\1` to `\9` are backreferences and fail with a hint
  ("not supported: they make matching time unbounded"). Any other
  backslash before a letter or digit fails ("invalid escape").
- Quantifiers: `* + ? {n} {n,} {n,m}`, each followed by `?` for the lazy
  form. A `{` that does not start a valid count is a literal, as in RE2.
- `|` between alternatives; an empty alternative matches the empty
  string.

Errors are `execution` errors: the pattern is a value, and a constant
fails the same way when the first row reaches it (`LIKE`'s rule). The
message starts with "invalid regular expression:" and names the problem
("missing )", "unmatched )", "nothing to repeat", "missing ]", "invalid
range z-a", "unknown class [:foo:]", "repetition count above 1000").

### D4. Flags and newlines

A flags argument is a string of letters: `i` ignores case (Unicode simple
case mapping, as `ILIKE`: a character matches when it, its lower case or
its upper case matches), `c` respects case, `n` and `m` make matching
newline-sensitive (`.` and negated classes do not match `\n`, `^` and `$`
also match next to a newline), `s` undoes that, `g` replaces every match.
A later letter overrides an earlier one. Without flags `.` matches a
newline and `^`/`$` match only at the ends, as in PostgreSQL (tested:
`'a' || chr(10) || 'b' ~ 'a.b'` is true; DuckDB says false, tested). `g` with any
function but `regexp_replace` fails (`regexp_like does not support the
global option`, as PostgreSQL), as does an unknown letter (`invalid
regular expression option: "z"`), both `execution`.

### D5. The functions

- `~`, `~*`, `!~`, `!~*` parse at the power of `||` (PostgreSQL's "any
  other operator", above `LIKE` and comparisons, below `+`). They become
  an `ast.like` node, whose `insensitive` flag becomes a `kind` (`like`,
  `ilike`, `similar`, `regex`, `iregex`). They bind to `regexp_like(s,
  p, flags)` with the flags `''` or `'i'`, under `not` when negated.
- All functions take `VARCHAR` arguments (quoted literals adapt) and
  `BIGINT` positions. A NULL argument gives NULL. Positions count
  characters from 1. `start` and `n` below 1 fail, as do a group below 0
  ("must not be negative"). A group above the pattern's groups gives NULL
  (PostgreSQL's `regexp_substr`; DuckDB fails, from documentation).
- `regexp_replace`: in the replacement, `\0` and `\&` insert the whole
  match, `\1` to `\9` a group (empty when it did not take part), `\\` a
  backslash; a backslash before anything else stays as written. With `g`,
  after an empty match the search moves on by one character, so
  `regexp_replace('abc', '', '-', 'g')` is `-a-b-c-` (PostgreSQL and
  DuckDB, tested).
- `regexp_count`: non-overlapping matches, counted as `g` replaces them.
- `regexp_substr(s, p, start, n, flags, group)`: the `n`-th
  non-overlapping match at or after character `start`, or its group.
  `regexp_extract(s, p, group, flags)` is `regexp_substr(s, p, 1, 1,
  flags, group)`. Results are slices of `s`, valid for the batch, as
  `substring`'s are.
- A pattern and flags that are the same as the previous row's reuse the
  compiled program. A constant pattern therefore compiles once per batch.

### D6. SIMILAR TO

`s SIMILAR TO p [ESCAPE e]` translates `p` into a regular expression and
matches it against the whole of `s`: `%` is `.*`, `_` is `.`, the escape
character (default `\`, `ESCAPE ''` none) makes the next character a
literal, `.`, `^`, `$` and `\` are literals, and `| * + ? { } ( ) [ ]`
keep their regex meaning, as in PostgreSQL's `similar_escape`. The
translation is wrapped in `^(?:` and `)$`. An escape longer than one
character fails as `LIKE`'s does. The parser reads `SIMILAR TO` at the
power of `LIKE`. `similar` is no reserved word, so `SELECT 1 similar`
keeps it as an alias.

### D7. regexp_matches is deferred

PostgreSQL's `regexp_matches(s, p [, flags])` returns a set of `text[]`
(one row per match with `g`). DuckDB's returns a boolean. Implementing
either would give users of the other database wrong results without an
error. It stays an open question in `ROADMAP.md`, to be decided with
set-returning functions and list results.

## Risks / Trade-offs

- Leftmost-first differs from PostgreSQL's longest match on some
  extractions (D2). The spec says so.
- Per-thread capture slots cost memory: at most 2^20 slots per thread
  list (D1), allocated once per pattern per batch; patterns that differ
  per row allocate per row, in the batch's arena.
- `AND` evaluates both operands for every row, so an invalid constant
  pattern behind a false condition still fails; `CASE` evaluates a
  branch only on the rows that reach it (implementation found this; the
  same holds for `LIKE`).
- No DFA: a Pike VM is slower per character than RE2's DFA. The literal
  prefix (D1) covers the common case. A DFA can come later behind the
  same interface.

## Conformance

The SQL logic tests compare with PostgreSQL 18.7 and DuckDB 2.0.1
results (tested locally). No external regex suite is ported. The fuzz
test feeds random patterns and texts to the parser and the VM.
