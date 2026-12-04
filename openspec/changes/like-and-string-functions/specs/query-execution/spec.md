## MODIFIED Requirements

### Requirement: String functions
`upper(s)` and `lower(s)` SHALL change every character that has a simple
case mapping in the Unicode Character Database (`UnicodeData.txt`, one
character to one character) and leave all other characters unchanged, so
`ß` stays `ß` and the result may have a different number of bytes than the
argument; `length(s)` SHALL return the number of Unicode
code points as `BIGINT`, and for a `BYTEA` argument the number of bytes.
All three SHALL return NULL for NULL and accept a `VARCHAR` argument or a
literal (`length` also a `BYTEA`); another typed argument fails with
category `type`. Function names SHALL match case-insensitively. An unknown function
SHALL fail with category `binding` and a message containing its name; a wrong
number of arguments SHALL fail with category `binding` and a message
containing the function name.

#### Scenario: Case and length
- **WHEN** `SELECT upper('aBc') AS u, LOWER('aBc') AS l, length('héllo') AS n, upper(NULL) AS z` is executed
- **THEN** the row is `('ABC', 'abc', 5, NULL)`

#### Scenario: Non-ASCII letters change case
- **WHEN** `SELECT upper('é') AS a, lower('ÉTÉ') AS b, upper('ß') AS c, lower('İ') AS d, upper('ǆ') AS e, lower('ǅ') AS f, upper('日本') AS g` is executed
- **THEN** the row is `('É', 'été', 'ß', 'i', 'Ǆ', 'ǆ', '日本')`

#### Scenario: Case mapping may change the byte length
- **WHEN** `SELECT upper('ı') AS a, octet_length('ı') AS b, octet_length(upper('ı')) AS c` is executed
- **THEN** the row is `('I', 2, 1)`

#### Scenario: Unknown function and wrong arguments
- **WHEN** `SELECT nosuchfn(1)`, then `SELECT upper('a', 'b')`, then `SELECT upper(1)` is executed
- **THEN** the first fails with category `binding` containing `nosuchfn`, the second with category `binding` containing `upper`, the third with category `type`

#### Scenario: Length of binary strings
- **WHEN** `SELECT length(X'C3A9') AS a, length(CAST(X'C3A9' AS VARCHAR)) AS b, length(CAST(NULL AS BYTEA)) AS c` is executed
- **THEN** the row is `(2, 6, NULL)`

## ADDED Requirements

### Requirement: LIKE and ILIKE
`s LIKE p` SHALL be true when the string `s` matches the pattern `p`, in
which `_` matches exactly one character (a Unicode code point), `%`
matches any sequence of zero or more characters, and every other character
matches itself; the whole of `s` must match. `s NOT LIKE p` SHALL be `NOT
(s LIKE p)`. `ILIKE` and `NOT ILIKE` SHALL do the same after mapping every
character of `s` and `p` other than the escape character to lower case as
`lower` does. Without an `ESCAPE` clause the backslash SHALL be the escape
character, as in PostgreSQL (a deviation from the SQL standard, DuckDB and
SQLite, which have no default escape character): an escape character makes
the character after it match itself (`\%`, `\_`, `\\`). `ESCAPE e` SHALL
name the escape character instead; `ESCAPE ''` SHALL mean no escape
character. A pattern that ends with an escape character SHALL fail with
category `execution` and a message containing `escape`; an `ESCAPE` value
of more than one character SHALL fail with category `execution` and a
message containing `ESCAPE`. When `s`, `p` or `e` is NULL the result SHALL
be NULL. `s`, `p` and `e` SHALL each be a `VARCHAR` or a literal and may be
any expression; another type (also `BYTEA`) SHALL fail with category `type`
and a message containing `LIKE` (or `ILIKE`). `LIKE` and `ILIKE` SHALL bind
tighter than comparison operators and looser than `||` and arithmetic, as
`BETWEEN` and `IN` do; `LIKE`, `ILIKE` and `ESCAPE` SHALL be keywords.

#### Scenario: Wildcards
- **WHEN** `SELECT 'hello' LIKE 'h%' AS a, 'hello' LIKE 'h_llo' AS b, 'hello' LIKE 'h_lo' AS c, 'hello' LIKE '%ll%' AS d, 'hello' LIKE 'hello' AS e, 'hello' LIKE 'Hello' AS f, '' LIKE '%' AS g, '' LIKE '_' AS h, 'aXbXc' LIKE 'a%b%c' AS i` is executed
- **THEN** the row is `(true, true, false, true, true, false, true, false, true)`

#### Scenario: An underscore matches one character, not one byte
- **WHEN** `SELECT '日本語' LIKE '日_語' AS a, 'héllo' LIKE 'h_llo' AS b, 'héllo' LIKE 'h__llo' AS c` is executed
- **THEN** the row is `(true, true, false)`

#### Scenario: NOT LIKE and NULL
- **WHEN** `SELECT 'abc' NOT LIKE 'a%' AS a, 'abc' NOT LIKE 'x%' AS b, NULL LIKE 'a' AS c, 'a' LIKE NULL AS d, 'a' NOT LIKE NULL AS e, 'a' LIKE 'a' ESCAPE NULL AS f` is executed
- **THEN** the row is `(false, true, NULL, NULL, NULL, NULL)`

#### Scenario: Backslash escapes by default
- **WHEN** `SELECT 'a_b' LIKE 'a\_b' AS a, 'axb' LIKE 'a\_b' AS b, '50%' LIKE '50\%' AS c, '500' LIKE '50\%' AS d, 'a\b' LIKE 'a\\b' AS e` is executed
- **THEN** the row is `(true, false, true, false, true)`

#### Scenario: ESCAPE names another escape character or none
- **WHEN** `SELECT 'a%b' LIKE 'a!%b' ESCAPE '!' AS a, 'axb' LIKE 'a!%b' ESCAPE '!' AS b, 'a\b' LIKE 'a\b' ESCAPE '!' AS c, 'C:\dir\x' LIKE 'C:\dir\%' ESCAPE '' AS d` is executed
- **THEN** the row is `(true, false, true, true)`

#### Scenario: Pattern ending in the escape character
- **WHEN** `SELECT 'a\' LIKE 'a\'`, then `SELECT 'a' LIKE 'a!' ESCAPE '!'` is executed
- **THEN** each fails with category `execution` and a message containing `escape`

#### Scenario: ESCAPE longer than one character
- **WHEN** `SELECT 'ab' LIKE 'a%' ESCAPE 'xy'` is executed
- **THEN** it fails with category `execution` and a message containing `ESCAPE`

#### Scenario: ILIKE ignores case
- **WHEN** `SELECT 'ABC' ILIKE 'abc' AS a, 'ÄÖÜ' ILIKE 'äöü%' AS b, 'Ǆ' ILIKE 'ǆ' AS c, 'abc' NOT ILIKE 'A%' AS d, 'A_C' ILIKE 'a\_c' AS e, 'ABC' ILIKE 'a\_c' AS f` is executed
- **THEN** the row is `(true, true, true, false, true, false)`

#### Scenario: Patterns from columns
- **WHEN** `SELECT s, p, s LIKE p AS m FROM (VALUES ('abc', 'a%'), ('abc', '%d'), ('a_c', 'a\_c'), (NULL, '%'), ('x', NULL)) AS t(s, p)` is executed
- **THEN** the rows are `('abc', 'a%', true)`, `('abc', '%d', false)`, `('a_c', 'a\_c', true)`, `(NULL, '%', NULL)`, `('x', NULL, NULL)` in that order

#### Scenario: Precedence
- **WHEN** `SELECT 'ab' LIKE 'a%' = true AS a, NOT 'ab' LIKE 'x%' AS b, 'a' || 'b' LIKE 'ab' AS c, 'ab' LIKE 'a' || '%' AS d, 'ab' LIKE 'a%' AND 'c' LIKE 'c' AS e` is executed
- **THEN** the row is `(true, true, true, true, true)`

#### Scenario: LIKE needs text
- **WHEN** `SELECT 123 LIKE '1%'`, then `SELECT X'61' LIKE 'a'`, then `SELECT 'a' ILIKE 1` is executed
- **THEN** the first two fail with category `type` and a message containing `LIKE`, the third with category `type` and a message containing `ILIKE`

#### Scenario: LIKE in a WHERE clause
- **WHEN** `SELECT name FROM (VALUES ('PROMO BRUSHED'), ('STANDARD BRASS'), ('promo tin'), (NULL)) AS t(name) WHERE name LIKE 'PROMO%' OR name LIKE '%BRASS'` is executed
- **THEN** the rows are `('PROMO BRUSHED')`, `('STANDARD BRASS')` in that order

### Requirement: Substrings
Each substring function SHALL return part of a string: `substring(s FROM
a FOR n)`, `substring(s, a, n)` and `substr(s, a, n)` SHALL return the characters of `s` at positions `a` to `a + n - 1`
(positions count Unicode code points from 1); positions outside `s`
contribute nothing, so a start below 1 only shortens the result, as the SQL
standard and PostgreSQL define it (DuckDB and SQLite count negative starts
from the end instead). Without a length (`substring(s FROM a)`,
`substring(s, a)`, `substr(s, a)`) the result SHALL run to the end of `s`;
`substring(s FOR n)` SHALL start at 1. A negative length SHALL fail with
category `execution` and a message containing `negative substring length`.
`left(s, n)` SHALL return the first `n` characters and `right(s, n)` the
last `n`; a negative `n` SHALL return all but the last (for `left`) or first
(for `right`) `|n|` characters. `overlay(s PLACING r FROM a FOR n)` SHALL
return `substring(s, 1, a - 1) || r || substring(s, a + n)`, and without
`FOR` `n` SHALL be the length of `r`; a start below 1 SHALL fail with
category `execution` as a negative substring length does.
`split_part(s, d, k)` SHALL split `s` at every occurrence of `d` and return
the `k`-th part (from the end when `k` is negative), or `''` when there is
no such part; an empty `d` SHALL leave `s` whole (one part), and `k = 0`
SHALL fail with category `execution` and a message containing `field
position`. All of these SHALL return NULL when any argument is NULL. Text
arguments SHALL be `VARCHAR` or literals and positions, lengths and counts
integers (any integer type) or literals; another type SHALL fail with
category `type` and a message containing the function name.

#### Scenario: Both spellings of substring
- **WHEN** `SELECT substring('hello' FROM 2 FOR 3) AS a, substring('hello', 2, 3) AS b, substr('hello', 2, 3) AS c, substring('hello' FROM 2) AS d, substr('hello', 2) AS e, substring('hello' FOR 2) AS f, substring('日本語', 2, 1) AS g` is executed
- **THEN** the row is `('ell', 'ell', 'ell', 'ello', 'ello', 'he', '本')`

#### Scenario: Positions outside the string
- **WHEN** `SELECT substring('hello', 0, 2) AS a, substring('hello', -1, 3) AS b, substring('hello', 4, 10) AS c, substring('hello', 9) AS d, substring('hello', 2, 0) AS e` is executed
- **THEN** the row is `('h', 'h', 'lo', '', '')`

#### Scenario: Negative substring length
- **WHEN** `SELECT substring('hello', 2, -1)` is executed
- **THEN** it fails with category `execution` and a message containing `negative substring length`

#### Scenario: NULL arguments of substring
- **WHEN** `SELECT substring(NULL, 1, 2) AS a, substring('hello', NULL, 2) AS b, substring('hello' FROM 1 FOR NULL) AS c` is executed
- **THEN** the row is `(NULL, NULL, NULL)`

#### Scenario: left and right
- **WHEN** `SELECT left('héllo', 2) AS a, right('hello', 2) AS b, left('hello', -2) AS c, right('hello', -2) AS d, right('abc', 5) AS e, left('hello', -10) AS f, left(NULL, 2) AS g` is executed
- **THEN** the row is `('hé', 'lo', 'hel', 'llo', 'abc', '', NULL)`

#### Scenario: overlay
- **WHEN** `SELECT overlay('hello' PLACING 'XX' FROM 2 FOR 3) AS a, overlay('hello' PLACING 'XX' FROM 2) AS b, overlay('hello' PLACING 'XX' FROM 9 FOR 1) AS c, overlay('日本語' PLACING 'x' FROM 2 FOR 1) AS d` is executed
- **THEN** the row is `('hXXo', 'hXXlo', 'helloXX', '日x語')`, and `SELECT overlay('hello' PLACING 'XX' FROM 0 FOR 1)` fails with category `execution`

#### Scenario: split_part
- **WHEN** `SELECT split_part('a,b,c', ',', 2) AS a, split_part('a,b,c', ',', -1) AS b, split_part('a,b,c', ',', -3) AS c, split_part('a,b', ',', 5) AS d, split_part('a,b', '', 1) AS e, split_part('', ',', 1) AS f` is executed
- **THEN** the row is `('b', 'c', 'a', '', 'a,b', '')`, and `SELECT split_part('a,b', ',', 0)` fails with category `execution` and a message containing `field position`

#### Scenario: Argument types of substring functions
- **WHEN** `SELECT substring('hello', 1.5)`, then `SELECT left(5, 1)`, then `SELECT substr('hello', CAST(2 AS SMALLINT), CAST(2 AS TINYINT))` is executed
- **THEN** the first fails with category `type` containing `substring`, the second with category `type` containing `left`, and the third returns `('el')`

### Requirement: Searching strings
`position(x IN s)` and `strpos(s, x)` SHALL return the position (in
characters, from 1) of the first occurrence of `x` in `s` as `BIGINT`, 0
when there is none, and 1 for an empty `x`. `starts_with(s, x)`,
`ends_with(s, x)` and `contains(s, x)` SHALL return whether `s` starts with,
ends with or contains `x` (true for an empty `x`). All SHALL return NULL
when an argument is NULL; arguments SHALL be `VARCHAR` or literals, and
another type SHALL fail with category `type`.

#### Scenario: Positions
- **WHEN** `SELECT position('l' IN 'hello') AS a, strpos('hello', 'l') AS b, position('x' IN 'abc') AS c, position('' IN 'abc') AS d, position('é' IN 'héllo') AS e, strpos('日本語', '語') AS f, strpos('ab', NULL) AS g, typeof(strpos('a', 'a')) AS h` is executed
- **THEN** the row is `(3, 3, 0, 1, 2, 3, NULL, 'BIGINT')`

#### Scenario: Prefixes, suffixes and containment
- **WHEN** `SELECT starts_with('hello', 'he') AS a, starts_with('hello', 'lo') AS b, ends_with('hello', 'lo') AS c, contains('hello', 'ell') AS d, contains('hello', 'xyz') AS e, starts_with('abc', '') AS f, contains(NULL, 'a') AS g` is executed
- **THEN** the row is `(true, false, true, true, false, true, NULL)`

### Requirement: Trimming and padding
`trim([BOTH | LEADING | TRAILING] [chars] FROM s)` SHALL remove from the
start (`LEADING`), the end (`TRAILING`) or both ends (`BOTH`, the default)
of `s` every character that occurs in `chars` (a space when `chars` is
left out); `trim(s)` SHALL equal `trim(BOTH FROM s)`. `btrim(s[, chars])`,
`ltrim(s[, chars])` and `rtrim(s[, chars])` SHALL equal the `BOTH`,
`LEADING` and `TRAILING` forms. `lpad(s, n[, fill])` and `rpad(s, n[,
fill])` SHALL fill `s` to `n` characters on the left or right by repeating
`fill` (a space when left out), and cut `s` to its first `n` characters
when it is longer; an empty `fill` or `n` below 1 SHALL return `s` cut to
`max(n, 0)` characters. `repeat(s, n)` SHALL return `s` repeated `n`
times, `''` for `n` below 1. A result longer than 1 GiB (1,073,741,824
bytes, PostgreSQL's limit for a text value) SHALL fail with category
`execution` and a message containing `too long`, before the memory is
allocated. All SHALL return NULL when an argument is NULL; text arguments
SHALL be `VARCHAR` or literals and counts integers or literals, another
type SHALL fail with category `type`.

#### Scenario: trim forms
- **WHEN** `SELECT trim('  a  ') || '|' AS a, trim(LEADING FROM '  a  ') || '|' AS b, trim(TRAILING 'ab' FROM 'xabba') AS c, trim('ab' FROM 'abxba') AS d, trim(BOTH FROM '  a  ') || '|' AS e, trim(NULL) AS f` is executed
- **THEN** the row is `('a|', 'a  |', 'x', 'x', 'a|', NULL)`

#### Scenario: btrim, ltrim and rtrim
- **WHEN** `SELECT btrim('xax', 'x') AS a, btrim('  a  ') AS b, ltrim('xyxa', 'xy') AS c, ltrim('  a') AS d, rtrim('axx', 'x') AS e, rtrim('a  ') || '|' AS f` is executed
- **THEN** the row is `('a', 'a', 'a', 'a', 'a', 'a|')`

#### Scenario: Padding
- **WHEN** `SELECT lpad('7', 3, '0') AS a, rpad('7', 3, '0') AS b, lpad('héllo', 7, 'ab') AS c, rpad('hi', 5, 'xy') AS d, lpad('hello', 3, '0') AS e, lpad('ab', 5) AS f, lpad('ab', 5, '') AS g, lpad('ab', -1, 'x') AS h` is executed
- **THEN** the row is `('007', '700', 'abhéllo', 'hixyx', 'hel', '   ab', 'ab', '')`

#### Scenario: repeat
- **WHEN** `SELECT repeat('ab', 3) AS a, repeat('é', 3) AS b, repeat('ab', 0) AS c, repeat('ab', -1) AS d, repeat(NULL, 2) AS e` is executed
- **THEN** the row is `('ababab', 'ééé', '', '', NULL)`

#### Scenario: Results that are too long
- **WHEN** `SELECT repeat('ab', 600000000)`, then `SELECT lpad('a', 2000000000, 'x')` is executed
- **THEN** each fails with category `execution` and a message containing `too long`

### Requirement: Building and changing strings
`concat(x1, ..., xn)` (at least one argument) SHALL join the value texts of
its non-NULL arguments of any type, as `||` writes them, and return `''`
when all are NULL. `concat_ws(sep, x1, ..., xn)` (at least two arguments)
SHALL join the non-NULL `xi` with `sep` between them, and return NULL when
`sep` is NULL. A list argument SHALL fail with category `type`, as `||`
does. `replace(s, from, to)` SHALL replace every occurrence of `from` in `s`
by `to` (an empty `from` replaces nothing). `translate(s, from, to)` SHALL
replace every character of `s` that occurs in `from` by the character at
the same position in `to`, or drop it when `to` is shorter. `reverse(s)`
SHALL reverse the characters of `s`. `initcap(s)` SHALL write the first
character of every word with `upper` and the others with `lower`, where a
word is a run of ASCII letters, ASCII digits and non-ASCII characters (so
`'o''neil'` becomes `'O''Neil'`). Except for `concat` and `concat_ws`, all
SHALL return NULL when an argument is NULL; their arguments SHALL be
`VARCHAR` or literals, and another type SHALL fail with category `type`.

#### Scenario: concat and concat_ws
- **WHEN** `SELECT concat('a', 1, NULL, true, 2.50) AS a, concat(NULL, NULL) AS b, concat_ws('-', 'a', NULL, 'b') AS c, concat_ws(',', 1, 2.5, true) AS d, concat_ws(NULL, 'a') AS e` is executed
- **THEN** the row is `('a1true2.50', '', 'a-b', '1,2.5,true', NULL)`

#### Scenario: concat needs arguments
- **WHEN** `SELECT concat()`, then `SELECT concat_ws(',')` is executed
- **THEN** the first fails with category `binding` containing `concat`, the second with category `binding` containing `concat_ws`

#### Scenario: replace and translate
- **WHEN** `SELECT replace('abab', 'b', 'c') AS a, replace('abc', '', 'x') AS b, replace('abc', 'b', NULL) AS c, translate('abc', 'ab', 'xy') AS d, translate('abcd', 'abc', 'x') AS e, translate('héllo', 'él', 'EL') AS f` is executed
- **THEN** the row is `('acac', 'abc', NULL, 'xyc', 'xd', 'hELLo')`

#### Scenario: reverse and initcap
- **WHEN** `SELECT reverse('a日b') AS a, reverse('') AS b, initcap('hELLO wORLD-foo_bar 1abc éTÉ') AS c, initcap('o''neil mcdonald') AS d, initcap(NULL) AS e` is executed
- **THEN** the row is `('b日a', '', 'Hello World-Foo_Bar 1abc Été', 'O''Neil Mcdonald', NULL)`

### Requirement: Character codes and lengths
`ascii(s)` SHALL return the code point of the first character of `s` as
`BIGINT`, 0 for `''`. `chr(n)` SHALL return the character with code point
`n`; 0, a negative number, a surrogate (U+D800 to U+DFFF) or a number above
U+10FFFF SHALL fail with category `execution` and a message containing
`chr`. `char_length(s)` and `character_length(s)` SHALL equal `length(s)`
for a `VARCHAR`. `octet_length(s)` SHALL return the number of bytes of a
`VARCHAR` (in UTF-8) or `BYTEA` as `BIGINT`. All SHALL return NULL for
NULL; another argument type SHALL fail with category `type`.

#### Scenario: Character codes
- **WHEN** `SELECT ascii('A') AS a, ascii('é') AS b, ascii('') AS c, chr(65) AS d, chr(233) AS e, chr(26085) AS f, ascii(NULL) AS g, chr(NULL) AS h` is executed
- **THEN** the row is `(65, 233, 0, 'A', 'é', '日', NULL, NULL)`

#### Scenario: Invalid code points
- **WHEN** `SELECT chr(0)`, then `SELECT chr(-1)`, then `SELECT chr(55296)`, then `SELECT chr(1114112)` is executed
- **THEN** each fails with category `execution` and a message containing `chr`

#### Scenario: Lengths in characters and bytes
- **WHEN** `SELECT char_length('héllo') AS a, character_length('日本') AS b, octet_length('héllo') AS c, octet_length(X'C3A9') AS d, char_length(NULL) AS e, typeof(octet_length('a')) AS f` is executed
- **THEN** the row is `(5, 2, 6, 2, NULL, 'BIGINT')`
