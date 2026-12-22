## Context

`current_setting(name)` is bound in `Binder.currentSetting`
(`src/plan/binder.zig`): the name must be a constant, the binder asks
`Env.Settings.value` (implemented by `session.settingValue`, which calls
`settings.View.value`) for the value as text and folds the call into a
`VARCHAR` constant. `View.value` is also what `SHOW` and
`information_schema.settings` show. Step 18.3 added list settings, whose
text is list text (`['/data', '/exports']`) that `::VARCHAR[]` turns into
a list. Step 18.4 (decided 2026-12-22, see the proposal) makes the folded
constant typed by the setting.

## Goals / Non-Goals

**Goals:**
- `current_setting` gives `BIGINT` for sizes (bytes), `threads` and
  `flight_port`, `VARCHAR[]` for the list settings, `VARCHAR` for the rest;
  NULL of that type when a setting has no value.
- The type is known at bind time and independent of the value.
- `SHOW` and `information_schema.settings` unchanged.

**Non-Goals:**
- `current_setting(name, missing_ok)`; typed `SHOW`; booleans (no boolean
  setting yet); a byte form of `max_temp_directory_size`.

## Decisions

### D1. The type is a property of the setting

`settings.Setting.sqlKind()` returns one of `text`, `bigint`, `list`
(a `switch` over every setting, so a new setting cannot be added without
choosing). The binder never decides by the value, so
`typeof(current_setting('flight_port'))` is `BIGINT` without a server.
Rejected: deriving the type from `Value`'s tag (`size`, `threads`, ...):
`max_temp_directory_size` is a size that stays text, and bootstrap
settings have no `Value` at all.

### D2. A typed value from the view

`View.typed(a, s)` returns `settings.Typed`:

```zig
pub const Typed = union(enum) {
    text: ?[]const u8,    // as View.value
    bigint: ?i64,
    list: []const []const u8, // the paths; empty list, never null
};
```

Sizes come from `checkpointThreshold()`/`memoryLimit()` (`u64`), cast
with `std.math.cast` to `i64`; both are refused beyond the `BIGINT` range
when set (`parseSize`), so the cast cannot fail for a value that was set,
but a failed cast still gives `maxInt(i64)` rather than a panic.
`threads` is `u32`, `flight_port` a `u16` or null. `View.value` stays for
`SHOW` and `information_schema`, and `max_temp_directory_size` and the
text settings go through it inside `typed`, so text is produced in one
place.

### D3. The binder interface

`binder.Env.Settings.value` changes its result from `?[]const u8` to
`binder.SettingValue`, a copy of `Typed`'s shape in `plan` (which cannot
import `session`); `session.settingValue` converts. The binder folds:

- `text` → a `VARCHAR` constant (NULL when null), as today;
- `bigint` → a `BIGINT` constant (`Value.int`);
- `list` → a constant list of `VARCHAR` of type `VARCHAR[]`
  (`types.registry.listOf(b.env.lists, ...)`).

The binder cannot build list vectors (Engine notes, item 3: a quoted
literal next to a list stays a cast of a `VARCHAR` constant), so a list
is bound as `list_value('<p1>', '<p2>', ...)` with each path a `VARCHAR`
constant, typed `VARCHAR[]`; the empty list as the cast of the constant
`'[]'` to `VARCHAR[]`, which gives a typed empty list (`list_value()`
without arguments is `NULL[]`). Rejected: casting the list text, as
`::VARCHAR[]` does today; it works, but it reparses paths that may hold
`'` and `,` and depends on `listText`/`splitList` agreeing, where
constants carry the paths as they are.

### D4. Spans and constant folding

Every node gets the call's span, as the `VARCHAR` constant does today, so
error messages quote `current_setting(...)`. The value is read once at
bind time, as now: within a statement it does not change (the
requirement "Typed setting values" keeps it a constant of the statement).
A `DEFAULT current_setting('TimeZone')` of a table (`table-storage`)
is bound per `INSERT`, unchanged; a default of a typed setting now needs
a column of a matching type (`DEFAULT current_setting('threads')` in a
`VARCHAR` column converts as any `BIGINT` assigned to `VARCHAR` does).

### D5. Breaking change

Text comparisons of size settings change: `current_setting(
'checkpoint_threshold') = '16.0 MiB'` adapts the literal to `BIGINT` and
fails with `type` ("'16.0 MiB' is not a valid BIGINT"). The tests that
read sizes and ports through `current_setting` are rewritten to the byte
values (`settings.slt`, `src/cli/run.zig`, `src/cli/serve.zig`,
`src/session/session.zig`), or to `SHOW` where they test the shown form.
The commit is `feat!:` with a `BREAKING CHANGE:` footer.

## Risks / Trade-offs

- [Clients that read `current_setting('memory_limit')` as text] → they
  get bytes; `SHOW memory_limit` keeps the text, and the change is called
  out in the commit and `README.md` if it shows `current_setting`.
- [Flight SQL result schemas] → a `BIGINT` column is sent as `Int64` and a
  `VARCHAR[]` as a list of `Utf8`, as any query's; nothing new in
  `server`.
- [Paths with `'` in a list] → bound as constants (D3), no quoting.

## Migration Plan

None beyond the breaking change: no stored format changes, saved settings
are text as before.
