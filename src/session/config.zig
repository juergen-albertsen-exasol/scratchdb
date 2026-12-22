//! The config file (sql-admin spec, "Config file"; cli-shell spec, "Config
//! file option"; design D2, D3 and D5 of config-file): read once at start,
//! parsed by `types.toml`, each key's dotted path a setting's name, each
//! value taken as `SET` takes it. Every problem is an error that names the
//! file and the line.
const std = @import("std");
const types = @import("../types.zig");
const settings = @import("settings.zig");
const listen_mod = @import("listen.zig");
const toml = types.toml;
const Diagnostic = types.Diagnostic;
const Setting = settings.Setting;

/// The largest file read.
pub const max_size = 1 << 20;

/// The name of the data directory's own config file.
pub const data_dir_file = "scratchdb.toml";

/// The data directory that means a database held in memory, wherever a
/// data directory is named (cli-shell spec, "Data directory option";
/// change memory-data-dir). Never resolved as a path.
pub const memory_dir = ":memory:";

/// How the file was named: by `--config`, by `SCRATCHDB_CONFIG`, or as
/// the data directory's `scratchdb.toml` (read only if it exists, and it
/// may not set `data_dir`).
pub const Origin = enum {
    command_line,
    environment,
    data_dir,

    pub fn source(o: Origin) settings.Source {
        return switch (o) {
            .command_line => .command_line,
            .environment => .environment,
            .data_dir => .default,
        };
    }
};

/// A file read: its absolute path and its values, allocated in the
/// arena `read` was given.
pub const Loaded = struct {
    path: []const u8,
    values: settings.Globals = .{},
    /// The data directory it names, absolute (relative values are taken
    /// relative to the file's directory).
    data_dir: ?[]const u8 = null,
    /// The listener list of `scratchdb serve` (key `listen`).
    listen: ?listen_mod.Listen = null,
    /// The certificate and key of TLS (keys `tls_cert`, `tls_key`),
    /// absolute: relative to the file's directory (change tls-serve).
    tls_cert: ?[]const u8 = null,
    tls_key: ?[]const u8 = null,
    /// Whether `scratchdb serve` may listen beyond localhost without TLS
    /// (key `allow_plaintext`, change listen-beyond-localhost).
    allow_plaintext: ?bool = null,
};

/// Reads and checks the file at `path`; null when `origin` is `data_dir`
/// and there is no such file.
pub fn read(a: std.mem.Allocator, io: std.Io, parsing: settings.Parsing, path: []const u8, origin: Origin, d: *Diagnostic) error{ Sql, OutOfMemory }!?Loaded {
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, path, a, .limited(max_size + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => if (origin == .data_dir) return null else return d.fail(.io, "config file \"{s}\" does not exist", .{path}),
        // A data directory that is a file: opening it says so.
        error.NotDir => if (origin == .data_dir) return null else return d.fail(.io, "cannot read config file \"{s}\": {s}", .{ path, @errorName(err) }),
        error.StreamTooLong => return d.fail(.io, "config file \"{s}\" is larger than 1 MiB", .{path}),
        else => return d.fail(.io, "cannot read config file \"{s}\": {s}", .{ path, @errorName(err) }),
    };
    const absolute = cwd.realPathFileAlloc(io, path, a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return d.fail(.io, "cannot read config file \"{s}\": {s}", .{ path, @errorName(err) }),
    };
    var loaded: Loaded = .{ .path = absolute };
    try apply(a, parsing, path, text, origin, &loaded, d);
    return loaded;
}

/// Checks the entries of `text` and puts their values into `loaded`;
/// `shown` is the path as messages give it.
pub fn apply(a: std.mem.Allocator, parsing: settings.Parsing, shown: []const u8, text: []const u8, origin: Origin, loaded: *Loaded, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    var failure: toml.Failure = .{};
    const entries = toml.parse(a, text, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => return d.fail(.syntax, "{s}:{d}:{d}: {s}", .{ shown, failure.line, failure.column, failure.message }),
    };
    // The line that set each setting, to refuse a second one.
    var lines: [Setting.all.len]u32 = @splat(0);
    for (entries) |e| {
        const name = try std.mem.join(a, ".", e.key);
        const s = settings.find(name) orelse {
            if (nearest(name)) |near| return d.failHint(.binding, "{s}:{d}: unknown setting \"{s}\"", .{ shown, e.line, name }, "did you mean \"{s}\"?", .{near.name()});
            return d.failHint(.binding, "{s}:{d}: unknown setting \"{s}\"", .{ shown, e.line, name }, "SHOW ALL lists the settings", .{});
        };
        const slot = &lines[@backingInt(s)];
        if (slot.* != 0) return d.fail(.binding, "{s}:{d}: {s} is set twice, in lines {d} and {d}", .{ shown, e.line, s.name(), slot.*, e.line });
        slot.* = e.line;
        switch (s) {
            .config_file => return d.failHint(.binding, "{s}:{d}: config_file cannot be set in a config file", .{ shown, e.line }, "it is the path of the file read (--config)", .{}),
            .flight_port => return d.failHint(.binding, "{s}:{d}: flight_port cannot be set in a config file", .{ shown, e.line }, "choose the port with listen, e.g. listen = \"flight=6000\"", .{}),
            .listen => {
                if (e.value != .string) return d.failHint(.binding, "{s}:{d}: listen takes a string", .{ shown, e.line }, "e.g. listen = \"flight=0\"", .{});
                loaded.listen = listen_mod.parse(e.value.string, d) catch |err| {
                    if (err == error.Sql) try d.prefix("{s}:{d}: ", .{ shown, e.line });
                    return err;
                };
            },
            .allow_plaintext => {
                if (e.value != .boolean) return d.failHint(.binding, "{s}:{d}: allow_plaintext takes true or false", .{ shown, e.line }, "e.g. allow_plaintext = true", .{});
                loaded.allow_plaintext = e.value.boolean;
            },
            .tls_cert, .tls_key => {
                if (e.value != .string or e.value.string.len == 0) return d.failHint(.binding, "{s}:{d}: {s} takes the path of a file", .{ shown, e.line, s.name() }, "e.g. {s} = \"{s}\"", .{ s.name(), if (s == .tls_cert) "server.pem" else "server.key" });
                const base = std.fs.path.dirname(loaded.path) orelse ".";
                const path = try std.fs.path.resolve(a, &.{ base, e.value.string });
                if (s == .tls_cert) loaded.tls_cert = path else loaded.tls_key = path;
            },
            .data_dir => {
                if (origin == .data_dir) return d.failHint(.binding, "{s}:{d}: data_dir cannot be set in the data directory's {s}", .{ shown, e.line, data_dir_file }, "set it with --data-dir or SCRATCHDB_DATA_DIR", .{});
                if (e.value != .string) return d.failHint(.binding, "{s}:{d}: data_dir takes a string", .{ shown, e.line }, "e.g. data_dir = \"/var/lib/scratchdb\"", .{});
                const base = std.fs.path.dirname(loaded.path) orelse ".";
                loaded.data_dir = if (std.mem.eql(u8, e.value.string, memory_dir))
                    memory_dir
                else
                    try std.fs.path.resolve(a, &.{ base, e.value.string });
            },
            .temp_directory => {
                if (e.value != .string) return notString(s, shown, e.line, d);
                // Relative to the file's directory (design D2 of sort-spills).
                var p = parsing;
                p.base_dir = std.fs.path.dirname(loaded.path) orelse ".";
                const v = settings.parseText(p, s, e.value.string, d) catch |err| {
                    if (err == error.Sql) try d.prefix("{s}:{d}: ", .{ shown, e.line });
                    return err;
                };
                loaded.values.put(s, v);
            },
            .file_read_directories, .file_write_directories => {
                // An array of strings or one string, relative to the
                // file's directory (design D11 of file-access).
                const items: []const []const u8 = switch (e.value) {
                    .string => |t| try a.dupe([]const u8, &.{t}),
                    .array => |values| blk: {
                        const items = try a.alloc([]const u8, values.len);
                        for (items, values) |*o, v| o.* = switch (v) {
                            .string => |t| t,
                            else => return d.failHint(.binding, "{s}:{d}: {s} takes a list of paths", .{ shown, e.line, s.name() }, "e.g. {s} = [\"/data\", \"/exports\"]", .{s.name()}),
                        };
                        break :blk items;
                    },
                    else => return d.failHint(.binding, "{s}:{d}: {s} takes a list of paths", .{ shown, e.line, s.name() }, "e.g. {s} = [\"/data\", \"/exports\"]", .{s.name()}),
                };
                var p = parsing;
                p.base_dir = std.fs.path.dirname(loaded.path) orelse ".";
                const v = settings.parseList(p, s, items, d) catch |err| {
                    if (err == error.Sql) try d.prefix("{s}:{d}: ", .{ shown, e.line });
                    return err;
                };
                loaded.values.put(s, v);
            },
            .time_zone, .checkpoint_threshold, .memory_limit, .max_temp_directory_size, .threads, .statement_timeout, .ticket_timeout, .stream_timeout, .idle_session_timeout, .max_sessions => {
                const value_text: []const u8 = switch (e.value) {
                    .string => |t| t,
                    .integer => |n| if (s.takesInteger()) try std.fmt.allocPrint(a, "{d}", .{n}) else return notString(s, shown, e.line, d),
                    else => return notString(s, shown, e.line, d),
                };
                const v = settings.parseText(parsing, s, value_text, d) catch |err| {
                    if (err == error.Sql) try d.prefix("{s}:{d}: ", .{ shown, e.line });
                    return err;
                };
                loaded.values.put(s, v);
            },
        }
    }
}

fn notString(s: Setting, shown: []const u8, line: u32, d: *Diagnostic) error{ Sql, OutOfMemory } {
    return switch (s) {
        .time_zone => d.failHint(.binding, "{s}:{d}: {s} takes a string", .{ shown, line, s.name() }, "e.g. TimeZone = \"Europe/Berlin\"", .{}),
        .temp_directory => d.failHint(.binding, "{s}:{d}: {s} takes a string", .{ shown, line, s.name() }, "e.g. temp_directory = \"/var/tmp/scratchdb\"", .{}),
        .statement_timeout, .ticket_timeout, .stream_timeout, .idle_session_timeout => d.failHint(.binding, "{s}:{d}: {s} takes a string or a number of milliseconds", .{ shown, line, s.name() }, "e.g. {s} = \"30s\"", .{s.name()}),
        .max_sessions => d.failHint(.binding, "{s}:{d}: {s} takes a number of sessions", .{ shown, line, s.name() }, "e.g. max_sessions = 100", .{}),
        else => d.failHint(.binding, "{s}:{d}: {s} takes a string or a number of bytes", .{ shown, line, s.name() }, "e.g. {s} = \"64MiB\"", .{s.name()}),
    };
}

/// The setting whose name is fewest edits away from `name` (ignoring
/// case), if any is at most two away.
fn nearest(name: []const u8) ?Setting {
    var best: ?Setting = null;
    var best_distance: usize = 3;
    for (Setting.all) |s| {
        const n = distance(name, s.name()) orelse continue;
        if (n < best_distance) {
            best = s;
            best_distance = n;
        }
    }
    return best;
}

/// The Levenshtein distance ignoring ASCII case; null for names longer
/// than any setting's could be near.
fn distance(x: []const u8, y: []const u8) ?usize {
    const max = 64;
    if (x.len >= max or y.len >= max) return null;
    var row: [max]usize = undefined;
    for (0..y.len + 1) |j| row[j] = j;
    for (x, 0..) |cx, i| {
        var diagonal = row[0];
        row[0] = i + 1;
        for (y, 0..) |cy, j| {
            const above = row[j + 1];
            const cost: usize = if (std.ascii.toLower(cx) == std.ascii.toLower(cy)) 0 else 1;
            row[j + 1] = @min(@min(above + 1, row[j] + 1), diagonal + cost);
            diagonal = above;
        }
    }
    return row[y.len];
}

const testing = std.testing;

test "near misses" {
    try testing.expectEqual(Setting.checkpoint_threshold, nearest("checkpoint_treshold").?);
    try testing.expectEqual(Setting.checkpoint_threshold, nearest("Checkpoint.Threshold").?);
    try testing.expectEqual(Setting.time_zone, nearest("time_zone").?);
    try testing.expectEqual(Setting.data_dir, nearest("datadir").?);
    try testing.expectEqual(Setting.memory_limit, nearest("memory_limt").?);
    try testing.expect(nearest("work_mem") == null);
    try testing.expectEqual(0, distance("TimeZone", "timezone").?);
}

test "data_dir: :memory: is no path, a relative directory is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diagnostic = .{ .arena = a };
    var zones = types.Zones.init(std.testing.allocator, std.testing.io, "/usr/share/zoneinfo");
    defer zones.deinit();
    const parsing: settings.Parsing = .{ .zones = &zones };
    var loaded: Loaded = .{ .path = "/etc/scratchdb/s.toml" };
    try apply(a, parsing, "s.toml", "data_dir = \":memory:\"\n", .command_line, &loaded, &d);
    try std.testing.expectEqualStrings(memory_dir, loaded.data_dir.?);
    loaded = .{ .path = "/etc/scratchdb/s.toml" };
    try apply(a, parsing, "s.toml", "data_dir = \"db\"\n", .command_line, &loaded, &d);
    try std.testing.expectEqualStrings("/etc/scratchdb/db", loaded.data_dir.?);
    // Only the exact text.
    loaded = .{ .path = "/etc/scratchdb/s.toml" };
    try apply(a, parsing, "s.toml", "data_dir = \":MEMORY:\"\n", .command_line, &loaded, &d);
    try std.testing.expectEqualStrings("/etc/scratchdb/:MEMORY:", loaded.data_dir.?);
}
