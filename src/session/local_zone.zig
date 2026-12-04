//! The operating system's time zone (sql-admin spec, "Session time zone";
//! design D4 of time-zones): what the binary, and later the server, open
//! their database with. The library itself never reads the process
//! environment; embedders choose.
const std = @import("std");
const types = @import("../types.zig");
const Zones = types.Zones;

/// Where the operating system names its zone.
pub const Sources = struct {
    /// The environment variable `TZ`.
    tz: ?[]const u8 = null,
    /// A symbolic link to the zone's file.
    localtime: []const u8 = "/etc/localtime",
    /// A file whose first line names the zone (Debian).
    timezone_file: []const u8 = "/etc/timezone",
};

/// The zoneinfo directory: `TZDIR` if set (glibc and macOS honor it too),
/// else `/usr/share/zoneinfo`.
pub fn zoneinfoDir(tzdir: ?[]const u8) []const u8 {
    if (tzdir) |d| if (d.len > 0) return d;
    return "/usr/share/zoneinfo";
}

/// The part of a path after its last `zoneinfo/`, or null.
fn afterZoneinfo(path: []const u8) ?[]const u8 {
    const marker = "zoneinfo/";
    const at = std.mem.lastIndexOf(u8, path, marker) orelse return null;
    const rest = path[at + marker.len ..];
    return if (rest.len > 0) rest else null;
}

/// The name of the operating system's zone, in order: `TZ` (a leading `:`
/// dropped; an absolute path reduced to the part after its last
/// `zoneinfo/`), the target of `/etc/localtime`, the first line of
/// `/etc/timezone`, else `UTC`. A candidate that names no zone in `zones`
/// moves on to the next. The name is copied into `buf`.
pub fn localZoneName(io: std.Io, zones: *Zones, sources: Sources, buf: *[256]u8) []const u8 {
    if (sources.tz) |raw| {
        var tz = raw;
        if (tz.len > 0 and tz[0] == ':') tz = tz[1..];
        if (tz.len > 0 and tz[0] == '/') tz = afterZoneinfo(tz) orelse "";
        if (accept(zones, tz, buf)) |name| return name;
    }
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.readLinkAbsolute(io, sources.localtime, &link_buf)) |n| {
        if (afterZoneinfo(link_buf[0..n])) |name| {
            if (accept(zones, name, buf)) |accepted| return accepted;
        }
    } else |_| {}
    var file_buf: [256]u8 = undefined;
    if (std.Io.Dir.cwd().readFile(io, sources.timezone_file, &file_buf)) |content| {
        const first = std.mem.sliceTo(content, '\n');
        if (accept(zones, std.mem.trim(u8, first, " \t\r"), buf)) |name| return name;
    } else |_| {}
    return "UTC";
}

fn accept(zones: *Zones, name: []const u8, buf: *[256]u8) ?[]const u8 {
    if (name.len == 0 or name.len > buf.len) return null;
    _ = zones.lookup(name) catch return null;
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

/// The options to open the binary's database with: the zoneinfo directory
/// of `TZDIR` and the operating system's zone (`localZoneName`).
pub fn databaseOptions(gpa: std.mem.Allocator, io: std.Io, tz: ?[]const u8, tzdir: ?[]const u8, buf: *[256]u8) @import("session.zig").Database.Options {
    const dir = zoneinfoDir(tzdir);
    var zones = Zones.init(gpa, io, dir);
    defer zones.deinit();
    return .{ .zoneinfo_dir = dir, .time_zone = localZoneName(io, &zones, .{ .tz = tz }, buf) };
}

const testing = std.testing;

test "the operating system's zone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "zoneinfo/Asia");
    try tmp.dir.writeFile(io, .{ .sub_path = "zoneinfo/Asia/Tokyo", .data = @embedFile("fixtures/zoneinfo/Asia/Kolkata") });
    try tmp.dir.writeFile(io, .{ .sub_path = "zoneinfo/UTC", .data = @embedFile("fixtures/zoneinfo/UTC") });
    try tmp.dir.writeFile(io, .{ .sub_path = "timezone", .data = "Asia/Tokyo\nignored\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad_timezone", .data = "Nowhere/City\n" });
    try tmp.dir.symLink(io, "zoneinfo/Asia/Tokyo", "localtime", .{});
    try tmp.dir.symLink(io, "nowhere/Nowhere/City", "bad_localtime", .{});

    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    var paths: [6][]const u8 = undefined;
    var path_bufs: [6][std.fs.max_path_bytes]u8 = undefined;
    const names = [_][]const u8{ "zoneinfo", "localtime", "timezone", "bad_localtime", "bad_timezone", "zoneinfo/Asia/Tokyo" };
    for (names, 0..) |n, i| paths[i] = try std.fmt.bufPrint(&path_bufs[i], "{s}/{s}/{s}", .{ cwd_buf[0..cwd_len], root, n });

    var zones = Zones.init(testing.allocator, io, paths[0]);
    defer zones.deinit();
    var buf: [256]u8 = undefined;
    // TZ first: a name, with a leading colon, or a path into zoneinfo.
    try testing.expectEqualStrings("Asia/Tokyo", localZoneName(io, &zones, .{ .tz = "Asia/Tokyo", .localtime = paths[3], .timezone_file = paths[4] }, &buf));
    try testing.expectEqualStrings("Asia/Tokyo", localZoneName(io, &zones, .{ .tz = ":Asia/Tokyo", .localtime = paths[3], .timezone_file = paths[4] }, &buf));
    try testing.expectEqualStrings("Asia/Tokyo", localZoneName(io, &zones, .{ .tz = paths[5], .localtime = paths[3], .timezone_file = paths[4] }, &buf));
    // A TZ that names no zone: the link of /etc/localtime, then /etc/timezone.
    try testing.expectEqualStrings("Asia/Tokyo", localZoneName(io, &zones, .{ .tz = "Nowhere/City", .localtime = paths[1], .timezone_file = paths[4] }, &buf));
    try testing.expectEqualStrings("Asia/Tokyo", localZoneName(io, &zones, .{ .tz = "Nowhere/City", .localtime = paths[3], .timezone_file = paths[2] }, &buf));
    // Nothing names a zone: UTC.
    try testing.expectEqualStrings("UTC", localZoneName(io, &zones, .{ .tz = "Nowhere/City", .localtime = paths[3], .timezone_file = paths[4] }, &buf));
    try testing.expectEqualStrings("UTC", localZoneName(io, &zones, .{ .localtime = "/no/such/localtime", .timezone_file = "/no/such/timezone" }, &buf));
    try testing.expectEqualStrings("/usr/share/zoneinfo", zoneinfoDir(null));
    try testing.expectEqualStrings("/usr/share/zoneinfo", zoneinfoDir(""));
    try testing.expectEqualStrings("/x", zoneinfoDir("/x"));
}
