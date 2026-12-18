//! The listener list of `scratchdb serve` (server spec, "Listener
//! selection" and "Listen on localhost only"; design D10 and D11 of
//! flight-sql-server): `parse` reads `--listen`, `SCRATCHDB_LISTEN` and the
//! config key `listen` alike, `normal` gives the form the setting `listen`
//! shows. Here rather than in the server because the config file
//! (`config.zig`) reads the key, and `session` cannot import `server`.
const std = @import("std");
const types = @import("../types.zig");
const Diagnostic = types.Diagnostic;

pub const default_flight_port: u16 = 50051;

/// The only host a listener may name until users exist (step 18).
pub const host = "127.0.0.1";

/// The protocols and their ports; null: off.
pub const Listen = struct {
    flight: ?u16 = default_flight_port,
};

const protocols = [_][]const u8{"flight"};

/// Reads a list of `name[=[host:]port]` and `name=off` entries. Failures
/// are `binding` failures whose messages name the fault; callers prefix
/// where it came from.
pub fn parse(text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!Listen {
    if (text.len == 0) return d.failHint(.binding, "the listener list is empty", .{}, "e.g. flight=0 for a free port, or flight=50051", .{});
    var out: Listen = .{ .flight = null };
    var seen: [protocols.len]bool = @splat(false);
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " ");
        if (entry.len == 0) return d.failHint(.binding, "the listener list \"{s}\" has an empty entry", .{text}, "entries are separated by single commas, e.g. flight=0", .{});
        const eq = std.mem.indexOfScalar(u8, entry, '=');
        const name = entry[0 .. eq orelse entry.len];
        const index = for (protocols, 0..) |p, i| {
            if (std.mem.eql(u8, p, name)) break i;
        } else return d.failHint(.binding, "unknown protocol \"{s}\" in the listener list", .{name}, "the only protocol is flight", .{});
        if (seen[index]) return d.fail(.binding, "protocol {s} is given twice in the listener list \"{s}\"", .{ name, text });
        seen[index] = true;
        const port: ?u16 = if (eq) |e| try portOf(entry, entry[e + 1 ..], d) else default_flight_port;
        out.flight = port;
    }
    if (out.flight == null) return d.failHint(.binding, "the listener list \"{s}\" turns every protocol off", .{text}, "at least one protocol must be on, e.g. flight=0", .{});
    return out;
}

fn portOf(entry: []const u8, value: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!?u16 {
    if (std.mem.eql(u8, value, "off")) return null;
    var port_text = value;
    if (std.mem.lastIndexOfScalar(u8, value, ':')) |colon| {
        const h = value[0..colon];
        if (!std.mem.eql(u8, h, host)) return d.failHint(.binding, "\"{s}\": the server listens on {s} only", .{ entry, host }, "omit the host, or write {s}", .{host});
        port_text = value[colon + 1 ..];
    }
    if (port_text.len == 0 or port_text.len > 5) return badPort(entry, d);
    for (port_text) |c| if (!std.ascii.isDigit(c)) return badPort(entry, d);
    const n = std.fmt.parseInt(u32, port_text, 10) catch return badPort(entry, d);
    if (n > 65535) return badPort(entry, d);
    return @intCast(n);
}

fn badPort(entry: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return d.failHint(.binding, "bad port in \"{s}\"", .{entry}, "a port is an integer from 0 to 65535 (0: a free port), or off", .{});
}

/// The normal form (`flight=127.0.0.1:<port>`; ports as given), in `a`.
pub fn normal(a: std.mem.Allocator, l: Listen) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "flight={s}:{d}", .{ host, l.flight.? });
}

const testing = std.testing;

fn expectFail(text: []const u8, fragments: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    try testing.expectError(error.Sql, parse(text, &d));
    try testing.expectEqual(types.Category.binding, d.category);
    var all: std.ArrayList(u8) = .empty;
    try all.appendSlice(arena_state.allocator(), d.message);
    if (d.hint) |h| try all.appendSlice(arena_state.allocator(), h);
    for (fragments) |frag| {
        if (std.mem.indexOf(u8, all.items, frag) == null) {
            std.debug.print("\"{s}\" lacks \"{s}\"\n", .{ all.items, frag });
            return error.TestExpectedEqual;
        }
    }
}

test "listener lists" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    try testing.expectEqual(@as(?u16, 50051), (try parse("flight", &d)).flight);
    try testing.expectEqual(@as(?u16, 0), (try parse("flight=0", &d)).flight);
    try testing.expectEqual(@as(?u16, 6000), (try parse("flight=127.0.0.1:6000", &d)).flight);
    try testing.expectEqual(@as(?u16, 65535), (try parse(" flight=65535 ", &d)).flight);
    try testing.expectEqualStrings("flight=127.0.0.1:0", try normal(a, try parse("flight=0", &d)));
    try testing.expectEqualStrings("flight=127.0.0.1:50051", try normal(a, .{}));

    try expectFail("", &.{"empty"});
    try expectFail("flight=0,", &.{"empty entry"});
    try expectFail("pg=5433", &.{ "pg", "flight" });
    try expectFail("flight=0,flight=off", &.{"flight"});
    try expectFail("flight=70000", &.{"flight=70000"});
    try expectFail("flight=abc", &.{"flight=abc"});
    try expectFail("flight=", &.{"flight="});
    try expectFail("flight=-1", &.{"flight=-1"});
    try expectFail("flight=off", &.{"at least one"});
    try expectFail("flight=0.0.0.0:50051", &.{"127.0.0.1"});
    try expectFail("flight=localhost:0", &.{"127.0.0.1"});
    try expectFail("flight=[::1]:0", &.{"127.0.0.1"});
}
