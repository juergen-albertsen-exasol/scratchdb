//! Settings (sql-admin spec, "Setting scopes", "Session time zone",
//! "Checkpoint threshold setting", "Config file"; design D1, D2 of
//! settings, D4 of config-file): the table of named settings with their
//! scopes, the values a session sets for itself over the database-wide
//! values `SET GLOBAL` sets over the config file's over the defaults, and
//! the statements that read and change them (`SET`, `RESET`, `SHOW`,
//! `current_setting`). Saving database-wide values in a data directory is
//! the session's (design D4 of settings), reading the config file
//! `config.zig`'s.
const std = @import("std");
const types = @import("../types.zig");
const sql = @import("../sql.zig");
const ast = sql.ast;
const Zone = types.Zone;
const Zones = types.Zones;
const Diagnostic = types.Diagnostic;

pub const Scope = enum {
    /// `SET` for the session, `SET GLOBAL` for every session without its
    /// own value.
    session,
    /// One value per database: `SET GLOBAL` only.
    global,
    /// Set when the process starts; read-only.
    bootstrap,
};

pub const Setting = enum {
    checkpoint_threshold,
    config_file,
    data_dir,
    time_zone,

    /// Every setting, ordered by name ignoring case (`SHOW ALL`).
    pub const all = [_]Setting{ .checkpoint_threshold, .config_file, .data_dir, .time_zone };

    /// The name `SHOW` and messages use.
    pub fn name(s: Setting) []const u8 {
        return switch (s) {
            .time_zone => "TimeZone",
            .data_dir => "data_dir",
            .config_file => "config_file",
            .checkpoint_threshold => "checkpoint_threshold",
        };
    }

    pub fn scope(s: Setting) Scope {
        return switch (s) {
            .time_zone => .session,
            .data_dir, .config_file => .bootstrap,
            .checkpoint_threshold => .global,
        };
    }

    pub fn description(s: Setting) []const u8 {
        return switch (s) {
            .time_zone => "The time zone TIMESTAMP WITH TIME ZONE values are read, shown, cast and taken apart in",
            .data_dir => "The data directory of the database, or NULL for a database held in memory (--data-dir)",
            .config_file => "The config file read when the database was opened, or NULL (--config)",
            .checkpoint_threshold => "The size of the write-ahead log at which a commit is followed by a checkpoint",
        };
    }

    /// How the read-only message names its origin.
    fn bootstrapOption(s: Setting) []const u8 {
        return switch (s) {
            .data_dir => "--data-dir",
            .config_file => "--config",
            else => "",
        };
    }
};

/// The setting of a name, ASCII case-insensitive.
pub fn find(text: []const u8) ?Setting {
    for (Setting.all) |s| {
        if (std.ascii.eqlIgnoreCase(text, s.name())) return s;
    }
    return null;
}

/// The setting `text` names, or a `binding` failure naming it.
pub fn findOrFail(text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!Setting {
    return find(text) orelse d.fail(.binding, "setting \"{s}\" does not exist", .{text});
}

/// A value of a setting that can be set.
pub const Value = union(enum) {
    zone: Zone,
    size: u64,
};

/// The values a session set for itself (`SET`); null: none.
pub const Settings = struct {
    time_zone: ?Zone = null,
};

/// The database-wide values (`SET GLOBAL`), also those of the config file;
/// null: none.
pub const Globals = struct {
    time_zone: ?Zone = null,
    checkpoint_threshold: ?u64 = null,

    /// Sets (or, for null, drops) the value of a session or global setting.
    pub fn put(g: *Globals, s: Setting, v: ?Value) void {
        switch (s) {
            .time_zone => g.time_zone = if (v) |x| x.zone else null,
            .checkpoint_threshold => g.checkpoint_threshold = if (v) |x| x.size else null,
            .data_dir, .config_file => {},
        }
    }

    fn has(g: *const Globals, s: Setting) bool {
        return switch (s) {
            .time_zone => g.time_zone != null,
            .checkpoint_threshold => g.checkpoint_threshold != null,
            .data_dir, .config_file => false,
        };
    }
};

/// The built-in defaults of a database.
pub const Defaults = struct {
    time_zone: Zone,
    checkpoint_threshold: u64 = 16 << 20,
};

/// Where a value comes from (design D3).
pub const Source = enum {
    default,
    set,
    set_global,
    command_line,
    environment,
    config_file,

    pub fn text(s: Source) []const u8 {
        return switch (s) {
            .default => "default",
            .set => "SET",
            .set_global => "SET GLOBAL",
            .command_line => "command line",
            .environment => "environment",
            .config_file => "config file",
        };
    }
};

/// Everything a setting's value depends on, for one session.
pub const View = struct {
    own: *const Settings,
    globals: *const Globals,
    /// The config file's values (design D4 of config-file).
    file: *const Globals,
    defaults: *const Defaults,
    data_dir: ?[]const u8,
    data_dir_source: Source,
    /// The absolute path of the config file read, if any.
    config_file: ?[]const u8,
    config_source: Source,

    /// The zone the session uses: its own, else the database's, else the
    /// config file's.
    pub fn timeZone(v: View) Zone {
        return v.own.time_zone orelse v.globals.time_zone orelse v.file.time_zone orelse v.defaults.time_zone;
    }

    pub fn checkpointThreshold(v: View) u64 {
        return v.globals.checkpoint_threshold orelse v.file.checkpoint_threshold orelse v.defaults.checkpoint_threshold;
    }

    /// A setting's value as text, allocated in `a`; null is SQL NULL.
    pub fn value(v: View, a: std.mem.Allocator, s: Setting) error{OutOfMemory}!?[]const u8 {
        return switch (s) {
            .time_zone => try zoneText(a, v.timeZone()),
            .data_dir => if (v.data_dir) |path| try a.dupe(u8, path) else null,
            .config_file => if (v.config_file) |path| try a.dupe(u8, path) else null,
            .checkpoint_threshold => try formatSize(a, v.checkpointThreshold()),
        };
    }

    /// The file a value came from (`source_file`): the config file's path
    /// when it gave the value.
    pub fn sourceFile(v: View, s: Setting) ?[]const u8 {
        return if (v.source(s) == .config_file) v.config_file else null;
    }

    pub fn source(v: View, s: Setting) Source {
        return switch (s) {
            .data_dir => if (v.data_dir == null) .default else v.data_dir_source,
            .config_file => if (v.config_file == null) .default else v.config_source,
            .time_zone => if (v.own.time_zone != null) .set else v.globalSource(s),
            .checkpoint_threshold => v.globalSource(s),
        };
    }

    fn globalSource(v: View, s: Setting) Source {
        return if (v.globals.has(s)) .set_global else if (v.file.has(s)) .config_file else .default;
    }
};

fn zoneText(a: std.mem.Allocator, z: Zone) error{OutOfMemory}![]const u8 {
    var buf: [64]u8 = undefined;
    return a.dupe(u8, z.name(&buf));
}

/// A database-wide change that `SET GLOBAL` or `RESET GLOBAL` asks for:
/// the session saves it (with a data directory) and then applies it.
pub const GlobalChange = struct {
    setting: Setting,
    /// Null: back to the default.
    value: ?Value,
    /// The value as text that `parseText` reads back (null with `value`).
    text: ?[]const u8,
};

/// The failure of changing a read-only setting.
fn readOnly(s: Setting, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return d.fail(.binding, "{s} is read-only: it is set when scratchdb starts ({s})", .{ s.name(), s.bootstrapOption() });
}

/// Runs `SET`: a session setting changes at once; a global one, and any
/// `SET GLOBAL`, is returned for the session to save and apply. On any
/// failure nothing changes.
pub fn set(a: std.mem.Allocator, zones: *Zones, own: *Settings, statement: ast.Set, d: *Diagnostic) error{ Sql, OutOfMemory }!?GlobalChange {
    const s = try findOrFail(statement.name, d);
    switch (s.scope()) {
        .bootstrap => return readOnly(s, d),
        .global => if (!statement.global) return d.failHint(.binding, "{s} is a global setting: use SET GLOBAL", .{s.name()}, "SET GLOBAL {s} = ...", .{s.name()}),
        .session => {},
    }
    const v: ?Value = switch (statement.value) {
        .default, .local => null,
        .expr => |e| try parseExpr(a, zones, s, e, d),
    };
    if (statement.global) return .{ .setting = s, .value = v, .text = if (v) |x| try canonical(a, x) else null };
    switch (s) {
        .time_zone => own.time_zone = if (v) |x| x.zone else null,
        .data_dir, .config_file, .checkpoint_threshold => return d.fail(.internal, "{s} is not a session setting", .{s.name()}),
    }
    return null;
}

/// Runs `RESET [GLOBAL]`: as `set` with `DEFAULT`.
pub fn reset(own: *Settings, statement: ast.SettingName, d: *Diagnostic) error{ Sql, OutOfMemory }!?GlobalChange {
    const s = try findOrFail(statement.name, d);
    switch (s.scope()) {
        .bootstrap => return readOnly(s, d),
        .global => if (!statement.global) return d.failHint(.binding, "{s} is a global setting: use RESET GLOBAL", .{s.name()}, "RESET GLOBAL {s}", .{s.name()}),
        .session => {},
    }
    if (statement.global) return .{ .setting = s, .value = null, .text = null };
    switch (s) {
        .time_zone => own.time_zone = null,
        .data_dir, .config_file, .checkpoint_threshold => return d.fail(.internal, "{s} is not a session setting", .{s.name()}),
    }
    return null;
}

/// The value an expression of `SET` gives: a string literal, or for sizes
/// an integer literal (bytes); `-n` is read as text, and fails.
fn parseExpr(a: std.mem.Allocator, zones: *Zones, s: Setting, e: *const ast.Expr, d: *Diagnostic) error{ Sql, OutOfMemory }!Value {
    const text: []const u8 = switch (e.kind) {
        .string => |t| t,
        .integer => |t| if (s == .checkpoint_threshold) t else return notString(s, d),
        .unary => |u| if (s == .checkpoint_threshold and u.op == .neg and u.operand.kind == .integer) try std.fmt.allocPrint(a, "-{s}", .{u.operand.kind.integer}) else return notString(s, d),
        else => return notString(s, d),
    };
    return parseText(zones, s, text, d);
}

fn notString(s: Setting, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return switch (s) {
        .time_zone => d.failHint(.binding, "SET {s} takes a string literal", .{s.name()}, "e.g. SET {s} = 'Europe/Berlin'", .{s.name()}),
        else => d.failHint(.binding, "SET {s} takes a string literal", .{s.name()}, "e.g. SET GLOBAL {s} = '64MiB'", .{s.name()}),
    };
}

/// A setting's value from its text (a `SET` literal or a saved value).
pub fn parseText(zones: *Zones, s: Setting, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!Value {
    return switch (s) {
        .time_zone => .{ .zone = zones.lookup(text) catch |err| return zones.fail(d, .binding, err, text) },
        .checkpoint_threshold => .{ .size = parseSize(text) orelse return d.failHint(.type, "invalid value for {s}: \"{s}\"", .{ s.name(), text }, "a size such as '64MiB', '1GB' or a number of bytes", .{}) },
        .data_dir, .config_file => readOnly(s, d),
    };
}

/// The text `parseText` reads back as `v`.
fn canonical(a: std.mem.Allocator, v: Value) error{OutOfMemory}![]const u8 {
    return switch (v) {
        .zone => |z| zoneText(a, z),
        .size => |n| std.fmt.allocPrint(a, "{d}", .{n}),
    };
}

/// A size: a number (fractions allowed) with an optional unit, `B`, `KB`
/// ... `TB` (powers of 1000) or `KiB` ... `TiB` (powers of 1024), case
/// insensitive, an optional space between; fractions of a byte dropped.
/// Null when it is none, negative, or beyond `BIGINT`.
pub fn parseSize(text: []const u8) ?u64 {
    const t = std.mem.trim(u8, text, " ");
    var end: usize = 0;
    while (end < t.len and (std.ascii.isDigit(t[end]) or t[end] == '.')) end += 1;
    if (end == 0) return null;
    const number = t[0..end];
    const unit = std.mem.trim(u8, t[end..], " ");
    const units = [_]struct { []const u8, f64 }{
        .{ "", 1 },          .{ "b", 1 },
        .{ "kb", 1e3 },      .{ "mb", 1e6 },
        .{ "gb", 1e9 },      .{ "tb", 1e12 },
        .{ "kib", 1 << 10 }, .{ "mib", 1 << 20 },
        .{ "gib", 1 << 30 }, .{ "tib", 1 << 40 },
    };
    const factor = for (units) |u| {
        if (std.ascii.eqlIgnoreCase(unit, u[0])) break u[1];
    } else return null;
    // Whole numbers stay exact.
    if (std.mem.indexOfScalar(u8, number, '.') == null) {
        const n = std.fmt.parseInt(u64, number, 10) catch return null;
        const f: u64 = @intFromFloat(factor);
        const bytes = std.math.mul(u64, n, f) catch return null;
        return if (bytes > std.math.maxInt(i64)) null else bytes;
    }
    const x = std.fmt.parseFloat(f64, number) catch return null;
    const bytes = @floor(x * factor);
    if (!(bytes >= 0) or bytes > @as(f64, @floatFromInt(std.math.maxInt(i64)))) return null;
    return @intFromFloat(bytes);
}

/// A size as DuckDB shows it: below 1 KiB `<n> bytes`, otherwise one
/// decimal, truncated, in the largest binary unit that keeps it at least 1.
pub fn formatSize(a: std.mem.Allocator, bytes: u64) error{OutOfMemory}![]const u8 {
    if (bytes < 1024) return std.fmt.allocPrint(a, "{d} bytes", .{bytes});
    const names = [_][]const u8{ "KiB", "MiB", "GiB", "TiB", "PiB", "EiB" };
    var unit: usize = 0;
    var div: u64 = 1024;
    while (unit + 1 < names.len and bytes / div >= 1024) {
        div *= 1024;
        unit += 1;
    }
    // Tenths, truncated, in integers: exact for every u64.
    const tenths = @as(u128, bytes) * 10 / div;
    return std.fmt.allocPrint(a, "{d}.{d} {s}", .{ tenths / 10, tenths % 10, names[unit] });
}

const testing = std.testing;

test "names match case-insensitively" {
    try testing.expectEqual(Setting.time_zone, find("TimeZone").?);
    try testing.expectEqual(Setting.time_zone, find("TIMEZONE").?);
    try testing.expect(find("time_zone") == null);
    try testing.expectEqualStrings("TimeZone", Setting.time_zone.name());
    try testing.expectEqual(Setting.data_dir, find("DATA_DIR").?);
    try testing.expectEqual(Setting.checkpoint_threshold, find("Checkpoint_Threshold").?);
}

test "the setting list is ordered by name ignoring case" {
    for (Setting.all[1..], 0..) |s, i| {
        try testing.expect(std.ascii.lessThanIgnoreCase(Setting.all[i].name(), s.name()));
    }
}

test "sizes" {
    try testing.expectEqual(64 << 20, parseSize("64MiB").?);
    try testing.expectEqual(3 << 29, parseSize("1.5 gib").?);
    try testing.expectEqual(10_000, parseSize("10KB").?);
    try testing.expectEqual(512, parseSize("512").?);
    try testing.expectEqual(1, parseSize("1.9").?);
    try testing.expectEqual(0, parseSize("0B").?);
    try testing.expect(parseSize("-1MiB") == null);
    try testing.expect(parseSize("1 parsec") == null);
    try testing.expect(parseSize("lots") == null);
    try testing.expect(parseSize("") == null);
    try testing.expect(parseSize("99999999 TiB") == null);
    try testing.expect(parseSize("99999999999999999999") == null);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("16.0 MiB", try formatSize(a, 16 << 20));
    try testing.expectEqualStrings("953.6 MiB", try formatSize(a, 1_000_000_000));
    try testing.expectEqualStrings("9.7 KiB", try formatSize(a, 10_000));
    try testing.expectEqualStrings("512 bytes", try formatSize(a, 512));
    try testing.expectEqualStrings("1023 bytes", try formatSize(a, 1023));
    try testing.expectEqualStrings("1.0 KiB", try formatSize(a, 1024));
    try testing.expectEqualStrings("7.9 EiB", try formatSize(a, std.math.maxInt(i64)));
}
