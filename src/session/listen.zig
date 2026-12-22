//! The listener list of `scratchdb serve` (server spec, "Listener
//! selection" and "Listen addresses"; design D10 and D11 of
//! flight-sql-server, D2 to D4 of listen-beyond-localhost): `parse` reads
//! `--listen`, `SCRATCHDB_LISTEN` and the config key `listen` alike into
//! up to 16 entries, each a protocol and an IP address with its port;
//! `isLocal` says whether an address is loopback (TLS optional there),
//! `normal` gives the form the setting `listen` shows. Here rather than in
//! the server because the config file (`config.zig`) reads the key, and
//! `session` cannot import `server`.
const std = @import("std");
const types = @import("../types.zig");
const Diagnostic = types.Diagnostic;
const IpAddress = std.Io.net.IpAddress;

pub const default_flight_port: u16 = 50051;

/// The host of an entry that names none.
pub const default_host = "127.0.0.1";

/// The most entries a list may have.
pub const max_entries = 16;

pub const Protocol = enum {
    flight,

    pub fn name(p: Protocol) []const u8 {
        return @tagName(p);
    }
};

/// One listener: a protocol on an address (the port as given; 0: a free
/// port).
pub const Entry = struct {
    protocol: Protocol,
    address: IpAddress,
};

/// The listeners in the order given; a value, so that it copies without
/// an allocator.
pub const Listen = struct {
    items: [max_entries]Entry = undefined,
    len: u8 = 0,

    /// Without a list: Flight SQL on 127.0.0.1:50051.
    pub const default: Listen = blk: {
        var l: Listen = .{};
        l.items[0] = .{ .protocol = .flight, .address = .{ .ip4 = .loopback(default_flight_port) } };
        l.len = 1;
        break :blk l;
    };

    pub fn entries(l: *const Listen) []const Entry {
        return l.items[0..l.len];
    }
};

/// Reads a list of `name[=[host:]port]`, `name=host` and `name=off`
/// entries. Failures are `binding` failures whose messages name the
/// fault; callers prefix where it came from.
pub fn parse(text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!Listen {
    if (text.len == 0) return d.failHint(.binding, "the listener list is empty", .{}, "e.g. flight=0 for a free port, or flight=50051", .{});
    var out: Listen = .{};
    var off: [std.enums.values(Protocol).len]bool = @splat(false);
    var on: [std.enums.values(Protocol).len]bool = @splat(false);
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " ");
        if (entry.len == 0) return d.failHint(.binding, "the listener list \"{s}\" has an empty entry", .{text}, "entries are separated by single commas, e.g. flight=0", .{});
        count += 1;
        if (count > max_entries) return d.fail(.binding, "the listener list has more than {d} entries", .{max_entries});
        const eq = std.mem.indexOfScalar(u8, entry, '=');
        const name = entry[0 .. eq orelse entry.len];
        const protocol = std.meta.stringToEnum(Protocol, name) orelse
            return d.failHint(.binding, "unknown protocol \"{s}\" in the listener list", .{name}, "the only protocol is flight", .{});
        const index = @backingInt(protocol);
        const value: []const u8 = if (eq) |e| entry[e + 1 ..] else "";
        if (eq != null and std.mem.eql(u8, value, "off")) {
            if (on[index] or off[index]) return offTogether(name, d);
            off[index] = true;
            continue;
        }
        if (off[index]) return offTogether(name, d);
        const address = if (eq == null) IpAddress{ .ip4 = .loopback(default_flight_port) } else try addressOf(entry, value, d);
        for (out.entries()) |earlier| {
            if (earlier.protocol == protocol and address.getPort() != 0 and earlier.address.eql(&address))
                return d.failHint(.binding, "\"{s}\" is given twice in the listener list \"{s}\"", .{ entry, text }, "each address and port listens once", .{});
        }
        on[index] = true;
        out.items[out.len] = .{ .protocol = protocol, .address = address };
        out.len += 1;
    }
    if (out.len == 0) return d.failHint(.binding, "the listener list \"{s}\" turns every protocol off", .{text}, "at least one protocol must be on, e.g. flight=0", .{});
    return out;
}

fn offTogether(name: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return d.failHint(.binding, "{s}=off cannot stand next to other {s} entries in the listener list", .{ name, name }, "leave out the entries of a protocol that is off", .{});
}

/// The address of `value`: `port`, `host`, `host:port`, `[ipv6]` or
/// `[ipv6]:port`.
fn addressOf(entry: []const u8, value: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!IpAddress {
    if (value.len == 0) return badPort(entry, d);
    if (value[0] == '[') {
        const close = std.mem.indexOfScalar(u8, value, ']') orelse
            return d.failHint(.binding, "\"{s}\": an IPv6 address lacks its \"]\"", .{entry}, "write IPv6 addresses in brackets, e.g. flight=[::1]:6000", .{});
        const inside = value[1..close];
        const rest = value[close + 1 ..];
        const port = if (rest.len == 0) default_flight_port else if (rest[0] == ':') try portOf(entry, rest[1..], d) else return badPort(entry, d);
        if (std.mem.indexOfScalar(u8, inside, '%') != null)
            return d.failHint(.binding, "\"{s}\": IPv6 addresses with a zone are not accepted", .{entry}, "name an address without a zone (%...), or [::] for every IPv6 address", .{});
        return IpAddress.parseIp6(inside, port) catch
            d.failHint(.binding, "\"{s}\": \"{s}\" is not an IPv6 address", .{ entry, inside }, "e.g. flight=[::1]:6000, or flight=[::]:6000 for every IPv6 address", .{});
    }
    const colons = std.mem.count(u8, value, ":");
    if (colons > 1) return d.failHint(.binding, "\"{s}\": an IPv6 address must be written in brackets", .{entry}, "e.g. flight=[::1]:6000", .{});
    var host: []const u8 = default_host;
    var port: u16 = default_flight_port;
    if (std.mem.indexOfScalar(u8, value, ':')) |colon| {
        host = value[0..colon];
        port = try portOf(entry, value[colon + 1 ..], d);
    } else if (isPortText(value)) {
        port = try portOf(entry, value, d);
    } else {
        host = value;
    }
    if (host.len == 0) return d.failHint(.binding, "\"{s}\" has no host before its port", .{entry}, "omit the colon, e.g. flight=6000, or name an address, e.g. flight=0.0.0.0:6000", .{});
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return .{ .ip4 = .loopback(port) };
    return IpAddress.parseIp4(host, port) catch
        d.failHint(.binding, "\"{s}\": \"{s}\" is not an IP address", .{ entry, host }, "host names other than localhost are not accepted; write an IP address, e.g. 0.0.0.0 for every IPv4 address or [::] for every IPv6 address", .{});
}

/// Digits (or a sign) only: a port, not a host.
fn isPortText(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c) and c != '-' and c != '+') return false;
    return true;
}

fn portOf(entry: []const u8, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!u16 {
    if (text.len == 0 or text.len > 5) return badPort(entry, d);
    for (text) |c| if (!std.ascii.isDigit(c)) return badPort(entry, d);
    const n = std.fmt.parseInt(u32, text, 10) catch return badPort(entry, d);
    if (n > 65535) return badPort(entry, d);
    return @intCast(n);
}

fn badPort(entry: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return d.failHint(.binding, "bad port in \"{s}\"", .{entry}, "a port is an integer from 0 to 65535 (0: a free port), or off", .{});
}

/// A loopback address: 127.0.0.0/8, ::1, or IPv4-mapped loopback (design
/// D3). Wildcards are not local.
pub fn isLocal(a: IpAddress) bool {
    return switch (a) {
        .ip4 => |x| x.bytes[0] == 127,
        .ip6 => |x| std.mem.eql(u8, &x.bytes, &std.Io.net.Ip6Address.loopback(0).bytes) or
            (std.mem.eql(u8, x.bytes[0..12], &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff }) and x.bytes[12] == 127),
    };
}

/// `0.0.0.0` or `::`.
pub fn isWildcard(a: IpAddress) bool {
    return switch (a) {
        .ip4 => |x| std.mem.allEqual(u8, &x.bytes, 0),
        .ip6 => |x| std.mem.allEqual(u8, &x.bytes, 0),
    };
}

/// The address a client on this machine reaches `a` at: a wildcard's
/// loopback address of its family, else `a` (the startup hint, and
/// `Server.stop` waking `accept`).
pub fn reachable(a: IpAddress) IpAddress {
    if (!isWildcard(a)) return a;
    return switch (a) {
        .ip4 => |x| .{ .ip4 = .loopback(x.port) },
        .ip6 => |x| .{ .ip6 = .loopback(x.port) },
    };
}

/// The normal form, `flight=<address>:<port>` per entry joined by `,`
/// (ports as given), in `a`.
pub fn normal(a: std.mem.Allocator, l: Listen) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    for (l.entries(), 0..) |e, i| {
        out.writer.print("{s}{s}={f}", .{ if (i > 0) "," else "", e.protocol.name(), e.address }) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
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

fn expectNormal(text: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const l = parse(text, &d) catch |err| {
        std.debug.print("{s}: {s}\n", .{ text, d.message });
        return err;
    };
    try testing.expectEqualStrings(expected, try normal(a, l));
}

test "listener lists" {
    try expectNormal("flight", "flight=127.0.0.1:50051");
    try expectNormal("flight=0", "flight=127.0.0.1:0");
    try expectNormal("flight=127.0.0.1:6000", "flight=127.0.0.1:6000");
    try expectNormal(" flight=65535 ", "flight=127.0.0.1:65535");
    try expectNormal("flight=LOCALHOST:0", "flight=127.0.0.1:0");
    try expectNormal("flight=localhost", "flight=127.0.0.1:50051");
    try expectNormal("flight=0.0.0.0", "flight=0.0.0.0:50051");
    try expectNormal("flight=10.0.0.5:7", "flight=10.0.0.5:7");
    try expectNormal("flight=[::1]", "flight=[::1]:50051");
    try expectNormal("flight=[::]:6000", "flight=[::]:6000");
    try expectNormal("flight=[0:0:0:0:0:0:0:1]:0", "flight=[::1]:0");
    try expectNormal("flight=[FD00:0::5]:1", "flight=[fd00::5]:1");
    try expectNormal("flight=0,flight=[::1]:0,flight=0.0.0.0:9", "flight=127.0.0.1:0,flight=[::1]:0,flight=0.0.0.0:9");
    // Two free ports on one address are two listeners.
    try expectNormal("flight=0,flight=0", "flight=127.0.0.1:0,flight=127.0.0.1:0");
    // The same port on different addresses.
    try expectNormal("flight=6000,flight=[::1]:6000", "flight=127.0.0.1:6000,flight=[::1]:6000");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("flight=127.0.0.1:50051", try normal(a, .default));
    var sixteen: std.ArrayList(u8) = .empty;
    for (0..max_entries) |i| try sixteen.appendSlice(a, if (i == 0) "flight=0" else ",flight=0");
    var d: Diagnostic = .{ .arena = a };
    try testing.expectEqual(@as(u8, max_entries), (try parse(sixteen.items, &d)).len);
    try sixteen.appendSlice(a, ",flight=0");
    try expectFail(sixteen.items, &.{"16"});

    try expectFail("", &.{"empty"});
    try expectFail("flight=0,", &.{"empty entry"});
    try expectFail("pg=5433", &.{ "pg", "flight" });
    try expectFail("flight=0,flight=off", &.{ "flight", "off" });
    try expectFail("flight=off,flight=0", &.{ "flight", "off" });
    try expectFail("flight=6000,flight=127.0.0.1:6000", &.{ "twice", "flight=127.0.0.1:6000" });
    try expectFail("flight=localhost:6001,flight=6001", &.{ "twice", "flight=6001" });
    try expectFail("flight,flight=127.0.0.1:50051", &.{"twice"});
    try expectFail("flight=70000", &.{"flight=70000"});
    try expectFail("flight=abc", &.{ "abc", "IP address" });
    try expectFail("flight=", &.{"flight="});
    try expectFail("flight=-1", &.{"flight=-1"});
    try expectFail("flight=1.2.3.4:", &.{"flight=1.2.3.4:"});
    try expectFail("flight=:6000", &.{ "flight=:6000", "host" });
    try expectFail("flight=off", &.{"at least one"});
    try expectFail("flight=db.example.com:6000", &.{ "db.example.com", "IP address", "localhost" });
    try expectFail("flight=::1:6000", &.{ "flight=::1:6000", "[" });
    try expectFail("flight=[::1", &.{ "flight=[::1", "]" });
    try expectFail("flight=[::1]6000", &.{"flight=[::1]6000"});
    try expectFail("flight=[fe80::1%en0]:6000", &.{"zone"});
    try expectFail("flight=[1.2.3.4]:1", &.{ "1.2.3.4", "IPv6" });
    try expectFail("flight=256.0.0.1:1", &.{ "256.0.0.1", "IP address" });
}

test "local addresses" {
    const local = [_][]const u8{ "127.0.0.1", "127.1.2.3", "::1", "::ffff:127.0.0.1" };
    for (local) |t| try testing.expect(isLocal(try IpAddress.parse(t, 1)));
    const remote = [_][]const u8{ "0.0.0.0", "::", "10.0.0.5", "fd00::5", "128.0.0.1", "::ffff:10.0.0.1" };
    for (remote) |t| try testing.expect(!isLocal(try IpAddress.parse(t, 1)));
    try testing.expect(isWildcard(try IpAddress.parse("0.0.0.0", 1)));
    try testing.expect(isWildcard(try IpAddress.parse("::", 1)));
    try testing.expect(!isWildcard(try IpAddress.parse("::1", 1)));
    const r4 = reachable(try IpAddress.parse("0.0.0.0", 7));
    try testing.expect(r4.eql(&.{ .ip4 = .loopback(7) }));
    const r6 = reachable(try IpAddress.parse("::", 7));
    try testing.expect(r6.eql(&.{ .ip6 = .loopback(7) }));
    const same = try IpAddress.parse("10.0.0.5", 7);
    try testing.expect(reachable(same).eql(&same));
}
