//! Session settings (sql-admin spec, "Session time zone"; design D4, D8 of
//! time-zones): the values a session keeps between statements and the
//! statements that read and change them, `SET`, `RESET`, `SHOW` and
//! `current_setting`. `TimeZone` is the only setting; step 11 turns
//! `Settings` into a table of named settings, and the functions here
//! already address them by name.
const std = @import("std");
const types = @import("../types.zig");
const sql = @import("../sql.zig");
const ast = sql.ast;
const Zone = types.Zone;
const Zones = types.Zones;
const Diagnostic = types.Diagnostic;

pub const Settings = struct {
    /// The zone `TIMESTAMP WITH TIME ZONE` values are read, shown, cast
    /// and taken apart in.
    time_zone: Zone,
};

pub const Setting = enum {
    time_zone,

    /// The name `SHOW` and messages use.
    pub fn name(s: Setting) []const u8 {
        return switch (s) {
            .time_zone => "TimeZone",
        };
    }
};

/// The setting of a name, case-insensitive.
pub fn find(text: []const u8) ?Setting {
    if (std.ascii.eqlIgnoreCase(text, "timezone")) return .time_zone;
    return null;
}

/// The setting `text` names, or a `binding` failure naming it.
pub fn findOrFail(text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!Setting {
    return find(text) orelse d.fail(.binding, "setting \"{s}\" does not exist", .{text});
}

/// A setting's value as text, allocated in `a` if it needs to be.
pub fn value(a: std.mem.Allocator, settings: *const Settings, s: Setting) error{OutOfMemory}![]const u8 {
    switch (s) {
        .time_zone => {
            var buf: [64]u8 = undefined;
            return a.dupe(u8, settings.time_zone.name(&buf));
        },
    }
}

/// Runs `SET`: the value must be a string literal naming a zone; on any
/// failure the setting stays unchanged.
pub fn set(zones: *Zones, settings: *Settings, default: *const Settings, statement: ast.Set, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    const s = try findOrFail(statement.name, d);
    if (statement.global) return d.fail(.binding, "{s} is not a global setting: SET {s} without GLOBAL sets it for the session", .{ s.name(), s.name() });
    switch (statement.value) {
        .default, .local => settings.* = default.*,
        .expr => |e| {
            if (e.kind != .string) return d.failHint(.binding, "SET {s} takes a string literal", .{s.name()}, "e.g. SET {s} = 'Europe/Berlin'", .{s.name()});
            const text = e.kind.string;
            settings.time_zone = zones.lookup(text) catch |err| return zones.fail(d, .binding, err, text);
        },
    }
}

/// Runs `RESET`: the database's default.
pub fn reset(settings: *Settings, default: *const Settings, name: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    switch (try findOrFail(name, d)) {
        .time_zone => settings.time_zone = default.time_zone,
    }
}

const testing = std.testing;

test "names match case-insensitively" {
    try testing.expectEqual(Setting.time_zone, find("TimeZone").?);
    try testing.expectEqual(Setting.time_zone, find("TIMEZONE").?);
    try testing.expect(find("time_zone") == null);
    try testing.expectEqualStrings("TimeZone", Setting.time_zone.name());
}
