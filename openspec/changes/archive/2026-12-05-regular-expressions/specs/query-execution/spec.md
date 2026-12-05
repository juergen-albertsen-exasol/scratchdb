## ADDED Requirements

### Requirement: Regular expression matching
`s ~ p` SHALL be true when the regular expression `p` matches somewhere
in `s`; `s ~* p` the same ignoring case; `s !~ p` and `s !~* p` their
negations. `regexp_like(s, p [, flags])` SHALL be the same as `s ~ p`
with the given flags. The operators SHALL bind like `||` (tighter than
`LIKE` and comparisons, looser than `+` and `-`). Arguments SHALL be
`VARCHAR` (quoted literals adapt; other types fail with category `type`),
and a NULL argument SHALL give NULL.

Patterns SHALL use this syntax: literal characters; `.` for any
character; bracket expressions `[...]` with ranges, `^` for negation and
the classes `[:alpha:]`, `[:digit:]`, `[:alnum:]`, `[:upper:]`,
`[:lower:]`, `[:space:]`, `[:punct:]`, `[:xdigit:]`, `[:word:]`,
`[:blank:]`, `[:cntrl:]`, `[:print:]`, `[:graph:]`; the escapes `\d`,
`\D`, `\w`, `\W`, `\s`, `\S` (ASCII digits, word characters and white
space), `\b` and `\B` (word boundary and its negation), `\n`, `\t`, `\r`,
`\f`, `\v`, `\xhh`, and a backslash before punctuation for that
character; `^` and `$`; groups `(...)` and non-capturing groups
`(?:...)`; alternation `|`; quantifiers `*`, `+`, `?`, `{n}`, `{n,}` and
`{n,m}` (counts up to 1000), each with a lazy form followed by `?`. A `{`
that does not start a count SHALL be a literal. Among the matches
starting at the leftmost position, the one chosen SHALL be the first
by preference: alternatives from left to right, greedy quantifiers
longest, lazy ones shortest (RE2's and DuckDB's rule; PostgreSQL
prefers the longest match).

`flags` SHALL be a string of letters, a later one overriding an earlier
one: `i` ignores case (Unicode simple case mapping), `c` respects case,
`n` or `m` make matching newline-sensitive (`.` and negated brackets do
not match a newline; `^` and `$` also match after and before one), `s`
(the default) is not newline-sensitive (`.` matches a newline; `^` and
`$` match only at the start and end of `s`), `g` replaces every match and
is allowed only in `regexp_replace`.

An invalid pattern SHALL fail with category `execution` and a message
starting "invalid regular expression:", also when the pattern is a
constant. Backreferences (`\1` to `\9`) in a pattern SHALL fail this way
with a hint that they are not supported. An unknown flag, or `g` where it
is not allowed, SHALL fail with category `execution`.

#### Scenario: Operators and regexp_like
- **WHEN** `SELECT 'abc' ~ 'b', 'abc' ~* 'B', 'abc' !~ 'b', 'abc' !~* 'X', regexp_like('abc', '^a'), regexp_like('ABC', 'b', 'i'), NULL ~ 'a'` is run
- **THEN** the row is `true, true, false, true, true, true, NULL`

#### Scenario: Syntax
- **WHEN** `SELECT 'AB-1234' ~ '^[A-Z]{2}-\d{4}$', 'ab' ~ '[[:alpha:]]+', 'a.b' ~ 'a\.b', 'axb' ~ 'a\.b', 'cat dog' ~ '\bdog', 'catdog' ~ '\bdog', 'a{b' ~ 'a{b', 'color' ~ 'colou?r', 'xyz' ~ '^(?:x|y)+z$'` is run
- **THEN** the row is `true, true, true, false, true, false, true, true, true`

#### Scenario: Flags and newlines
- **WHEN** `SELECT 'a' || chr(10) || 'b' ~ 'a.b', regexp_like('a' || chr(10) || 'b', 'a.b', 'n'), regexp_like('x' || chr(10) || 'b', '^b', 'n'), 'x' || chr(10) || 'b' ~ '^b', regexp_like('ÄB', 'äb', 'i'), regexp_like('AB', 'ab', 'ic')` is run
- **THEN** the row is `true, false, true, false, true, false`

#### Scenario: Invalid patterns and flags
- **WHEN** `SELECT 'x' ~ '(a'` is run
- **THEN** it fails with category `execution` and a message containing "invalid regular expression: missing )"
- **WHEN** `SELECT 'aa' ~ '(a)\1'` is run
- **THEN** it fails with category `execution` and a message containing "backreferences"
- **WHEN** `SELECT regexp_like('a', 'a', 'z')` is run
- **THEN** it fails with category `execution` and a message containing "invalid regular expression option"
- **WHEN** `SELECT regexp_like('a', 'a', 'g')` is run
- **THEN** it fails with category `execution` and a message containing "does not support the global option"

### Requirement: Regular expression replacement and extraction
`regexp_replace(s, p, replacement [, flags])` SHALL replace the first
match of `p` in `s`, or with flag `g` every non-overlapping match, by
`replacement`, in which `\0` and `\&` SHALL stand for the whole match,
`\1` to `\9` for a group (empty when the group took no part), `\\` for a
backslash, and a backslash before anything else SHALL stay as written.
After an empty match, the next match SHALL be searched one character
later.

`regexp_count(s, p [, start [, flags]])` SHALL return, as `BIGINT`, the
number of non-overlapping matches at or after character `start`
(default 1), counted as `g` replaces them. `regexp_substr(s, p [, start
[, n [, flags [, group]]]])` SHALL return the `n`-th (default 1)
non-overlapping match at or after character `start` (default 1), or its
group `group` (default 0, the whole match); NULL when there is no such
match or the group does not exist or took no part.
`regexp_extract(s, p [, group [, flags]])` SHALL be `regexp_substr(s,
p, 1, 1, flags, group)`. `start` or `n` below 1 and a negative `group`
SHALL fail with category `execution`. Positions count characters from 1.
A NULL argument SHALL give NULL.

#### Scenario: Replacing
- **WHEN** `SELECT regexp_replace('banana', 'a', 'o'), regexp_replace('banana', 'a', 'o', 'g'), regexp_replace('Hello World', '(\w+) (\w+)', '\2 \1'), regexp_replace('abc', 'b', '[\0|\&]'), regexp_replace('abc', '', '-', 'g'), regexp_replace('ABC', 'b', 'x', 'i'), regexp_replace('a1b22', '\d+', '#', 'g')` is run
- **THEN** the row is `bonana, bonono, World Hello, a[b|b]c, -a-b-c-, AxC, a#b#`

#### Scenario: Extracting and counting
- **WHEN** `SELECT regexp_substr('banana', 'an.'), regexp_substr('banana', 'an', 1, 2), regexp_substr('banana', 'x'), regexp_extract('alice@example.com', '@(.+)$', 1), regexp_extract('abcd', 'a|ab'), regexp_count('banana', 'an'), regexp_count('aaaa', 'aa'), regexp_count('abc', '')` is run
- **THEN** the row is `ana, an, NULL, example.com, a, 2, 2, 4`

#### Scenario: Positions and groups
- **WHEN** `SELECT regexp_substr('banana', 'a', 3), regexp_count('banana', 'a', 3), regexp_substr('äbä', 'ä', 2), regexp_substr('ab', '(a)(x)?', 1, 1, '', 2), regexp_extract('ab', '(a)', 5)` is run
- **THEN** the row is `a, 2, ä, NULL, NULL`
- **WHEN** `SELECT regexp_substr('a', 'a', 0)` is run
- **THEN** it fails with category `execution`

### Requirement: SIMILAR TO
`s [NOT] SIMILAR TO p [ESCAPE e]` SHALL be true when the whole of `s`
matches the SQL pattern `p`, in which `%` matches any sequence of
characters, `_` any one character, `|`, `*`, `+`, `?`, `{m,n}`, `(...)`
and `[...]` have their regular-expression meaning, `.`, `^` and `$` are
literals, and the escape character (default `\`; `ESCAPE ''` for none)
makes the next character a literal. This is the SQL standard's and
PostgreSQL's definition (tested); DuckDB matches `p` as a regular
expression instead. An escape of more than one character SHALL fail with
category `execution`. A NULL operand SHALL give NULL. `SIMILAR TO` SHALL
bind like `LIKE`.

#### Scenario: Standard patterns
- **WHEN** `SELECT 'abc' SIMILAR TO 'a%', 'abc' SIMILAR TO 'b%', 'abc' SIMILAR TO '(a|b)*c', 'ab' SIMILAR TO 'a_', 'a.' SIMILAR TO 'a.', 'ax' SIMILAR TO 'a.', 'aXb' SIMILAR TO 'a[A-Z]b', 'abc' NOT SIMILAR TO 'a%', NULL SIMILAR TO 'a'` is run
- **THEN** the row is `true, false, true, true, true, false, true, false, NULL`

#### Scenario: Escapes
- **WHEN** `SELECT 'a%' SIMILAR TO 'a#%' ESCAPE '#', 'ab' SIMILAR TO 'a#%' ESCAPE '#', 'a%' SIMILAR TO 'a\%', 'a\b' SIMILAR TO 'a\b' ESCAPE ''` is run
- **THEN** the row is `true, false, true, true`
- **WHEN** `SELECT 'a' SIMILAR TO 'a' ESCAPE '##'` is run
- **THEN** it fails with category `execution`

### Requirement: Bounded regular expression matching time
Matching a regular expression SHALL take time proportional to the length
of the text times the size of the pattern, for every pattern. Patterns
that make backtracking matchers take exponential time (such as `(a+)+b`)
SHALL be no exception. A pattern whose compiled form exceeds the
engine's size limit SHALL fail with category `execution` and a message
containing "too large".

#### Scenario: No catastrophic backtracking
- **WHEN** `SELECT repeat('a', 100000) ~ '(a+)+b', repeat('a', 100000) ~ '(a|aa)*$'` is run
- **THEN** the row is `false, true`, returned without delay

#### Scenario: Too large
- **WHEN** `SELECT 'a' ~ '((a{1000}){1000}){1000}'` is run
- **THEN** it fails with category `execution` and a message containing "too large"
