//! Glob patterns over local files (design D7 of zig-parquet-file-sets).
//!
//! A pattern is split at `/` into segments. The leading segments without
//! wildcards form the literal prefix, the directory where listing starts,
//! kept as written. Later segments are `**` (zero or more directories), or
//! matched against directory entries: `*` any run of characters, `?` one
//! character, `[abc]`, `[a-z]`, `[!a-z]` one character of a set or not in
//! it. There is no escape character; `[*]`, `[?]`, `[[]` match those
//! characters. Matching is case-sensitive. A wildcard segment does not match
//! names starting with `.` or `_` unless it starts with that character
//! itself; `**` does not enter such directories, nor symbolic links to
//! directories. Results are files, sorted by their paths byte by byte.
const std = @import("std");
const types = @import("../types.zig");
const Diagnostic = types.Diagnostic;
const Allocator = std.mem.Allocator;

pub const Error = error{ Sql, OutOfMemory };

/// Whether `path` is a pattern rather than one file's path.
pub fn isPattern(path: []const u8) bool {
    return std.mem.indexOfAny(u8, path, "*?[") != null;
}

pub const Segment = union(enum) {
    /// `**`: zero or more directories.
    any_dirs,
    /// Matched exactly.
    literal: []const u8,
    /// Contains `*`, `?` or `[`.
    wildcard: []const u8,
};

pub const Pattern = struct {
    /// The literal directory part as written, with its trailing `/`; empty
    /// when the first segment has wildcards.
    head: []const u8,
    /// The directory listing starts in.
    dir: []const u8,
    segments: []const Segment,
};

pub fn parse(a: Allocator, pattern: []const u8) Allocator.Error!Pattern {
    const first = std.mem.indexOfAny(u8, pattern, "*?[") orelse pattern.len;
    var head: []const u8 = "";
    var dir: []const u8 = ".";
    if (std.mem.lastIndexOfScalar(u8, pattern[0..first], '/')) |slash| {
        head = pattern[0 .. slash + 1];
        dir = if (slash == 0) "/" else pattern[0..slash];
    }
    var segments: std.ArrayList(Segment) = .empty;
    var it = std.mem.splitScalar(u8, pattern[head.len..], '/');
    while (it.next()) |s| {
        if (s.len == 0) continue;
        try segments.append(a, if (std.mem.eql(u8, s, "**"))
            .any_dirs
        else if (isPattern(s))
            .{ .wildcard = s }
        else
            .{ .literal = s });
    }
    return .{ .head = head, .dir = dir, .segments = segments.items };
}

fn hidden(name: []const u8) bool {
    return name.len > 0 and (name[0] == '.' or name[0] == '_');
}

/// Whether a wildcard segment matches a directory entry's name, with the
/// rule for names starting with `.` or `_`.
pub fn matchSegment(pattern: []const u8, name: []const u8) bool {
    if (hidden(name) and (pattern.len == 0 or pattern[0] != name[0])) return false;
    return match(pattern, name);
}

const Char = struct { cp: u21, len: usize };

/// The character at `s[i]`: a UTF-8 sequence, or one byte if invalid.
fn charAt(s: []const u8, i: usize) Char {
    const len = std.unicode.utf8ByteSequenceLength(s[i]) catch return .{ .cp = s[i], .len = 1 };
    if (len > s.len - i) return .{ .cp = s[i], .len = 1 };
    const cp = std.unicode.utf8Decode(s[i..][0..len]) catch return .{ .cp = s[i], .len = 1 };
    return .{ .cp = cp, .len = len };
}

const ClassMatch = struct { matched: bool, end: usize };

/// Matches `c` against the class starting with `[` at `p[start]`; null if
/// the class has no closing `]` (then `[` is an ordinary character). A `]`
/// right after `[` or `[!` belongs to the set.
fn class(p: []const u8, start: usize, c: u21) ?ClassMatch {
    var i = start + 1;
    var negate = false;
    if (i < p.len and p[i] == '!') {
        negate = true;
        i += 1;
    }
    var matched = false;
    var first = true;
    while (i < p.len) {
        if (p[i] == ']' and !first) return .{ .matched = matched != negate, .end = i + 1 };
        first = false;
        const lo = charAt(p, i);
        i += lo.len;
        if (i + 1 < p.len and p[i] == '-' and p[i + 1] != ']') {
            const hi = charAt(p, i + 1);
            i += 1 + hi.len;
            if (lo.cp <= c and c <= hi.cp) matched = true;
        } else if (lo.cp == c) matched = true;
    }
    return null;
}

/// Glob matching of one segment: iterative, one backtracking point for the
/// last `*`; O(pattern × name) at worst, no allocation.
pub fn match(p: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star: ?usize = null;
    var star_s: usize = 0;
    while (si < s.len) {
        if (pi < p.len) {
            switch (p[pi]) {
                '*' => {
                    star = pi;
                    pi += 1;
                    star_s = si;
                    continue;
                },
                '?' => {
                    pi += 1;
                    si += charAt(s, si).len;
                    continue;
                },
                '[' => {
                    const c = charAt(s, si);
                    if (class(p, pi, c.cp)) |m| {
                        if (m.matched) {
                            pi = m.end;
                            si += c.len;
                            continue;
                        }
                    } else if (s[si] == '[') {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                },
                else => |b| if (b == s[si]) {
                    pi += 1;
                    si += 1;
                    continue;
                },
            }
        }
        const sp = star orelse return false;
        pi = sp + 1;
        star_s += charAt(s, star_s).len;
        si = star_s;
    }
    while (pi < p.len and p[pi] == '*') pi += 1;
    return pi == p.len;
}

/// The files `pattern` matches, as written (head followed by the matched
/// names), sorted byte by byte; strings live in `a`. No match is an `io`
/// error naming the pattern.
pub fn expand(a: Allocator, io: std.Io, pattern: []const u8, d: *Diagnostic) Error![]const []const u8 {
    const p = try parse(a, pattern);
    var w: Walker = .{ .a = a, .io = io, .d = d };
    if (p.segments.len > 0) {
        if (std.Io.Dir.cwd().openDir(io, p.dir, .{ .iterate = true })) |dir_value| {
            var dir = dir_value;
            defer dir.close(io);
            try w.walk(dir, p.head, p.segments);
        } else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => return failDir(d, p.dir, err),
        }
    }
    const files = w.results.items;
    std.mem.sort([]const u8, files, {}, lessThan);
    var n: usize = 0;
    for (files) |f| {
        if (n > 0 and std.mem.eql(u8, files[n - 1], f)) continue;
        files[n] = f;
        n += 1;
    }
    if (n == 0) return d.fail(.io, "no files match \"{s}\"", .{pattern});
    return files[0..n];
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn failDir(d: *Diagnostic, path: []const u8, err: anyerror) Error {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => d.fail(.io, "could not list \"{s}\": permission denied", .{path}),
        error.OutOfMemory => error.OutOfMemory,
        else => d.fail(.io, "could not list \"{s}\": {s}", .{ path, @errorName(err) }),
    };
}

const Walker = struct {
    a: Allocator,
    io: std.Io,
    d: *Diagnostic,
    results: std.ArrayList([]const u8) = .empty,

    const Entry = struct { name: []const u8, kind: std.Io.File.Kind };

    /// The directory's entries; names in `a`.
    fn list(w: *Walker, dir: std.Io.Dir, written: []const u8) Error![]const Entry {
        var entries: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        while (it.next(w.io) catch |err| return failDir(w.d, if (written.len == 0) "." else written, err)) |e| {
            try entries.append(w.a, .{ .name = try w.a.dupe(u8, e.name), .kind = e.kind });
        }
        return entries.items;
    }

    /// The kind of an entry, following a symbolic link.
    fn target(w: *Walker, dir: std.Io.Dir, e: Entry) std.Io.File.Kind {
        if (e.kind != .sym_link and e.kind != .unknown) return e.kind;
        const st = dir.statFile(w.io, e.name, .{}) catch return .unknown;
        return st.kind;
    }

    fn walk(w: *Walker, dir: std.Io.Dir, written: []const u8, segments: []const Segment) Error!void {
        const seg = segments[0];
        const rest = segments[1..];
        const entries = try w.list(dir, written);
        if (seg == .any_dirs) {
            if (rest.len > 0) try w.walk(dir, written, rest);
            for (entries) |e| {
                // Not entering hidden directories, nor links to directories.
                if (e.kind != .directory or hidden(e.name)) continue;
                try w.descend(dir, written, e.name, segments);
            }
            return;
        }
        for (entries) |e| {
            const ok = switch (seg) {
                .literal => |l| std.mem.eql(u8, l, e.name),
                .wildcard => |p| matchSegment(p, e.name),
                .any_dirs => false,
            };
            if (!ok) continue;
            const kind = w.target(dir, e);
            if (rest.len == 0) {
                if (kind == .file) try w.results.append(w.a, try std.mem.concat(w.a, u8, &.{ written, e.name }));
            } else if (kind == .directory) {
                try w.descend(dir, written, e.name, rest);
            }
        }
    }

    fn descend(w: *Walker, dir: std.Io.Dir, written: []const u8, name: []const u8, segments: []const Segment) Error!void {
        const path = try std.mem.concat(w.a, u8, &.{ written, name, "/" });
        var sub = dir.openDir(w.io, name, .{ .iterate = true }) catch |err| switch (err) {
            // Removed while listing.
            error.FileNotFound, error.NotDir => return,
            else => return failDir(w.d, path[0 .. path.len - 1], err),
        };
        defer sub.close(w.io);
        try w.walk(sub, path, segments);
    }
};

// Tests

const testing = std.testing;

test "isPattern and parse" {
    try testing.expect(isPattern("a/*.parquet"));
    try testing.expect(isPattern("a/[x].parquet"));
    try testing.expect(isPattern("?"));
    try testing.expect(!isPattern("a/b.parquet"));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const p = try parse(a, "data/sales/**/x/*.parquet");
    try testing.expectEqualStrings("data/sales/", p.head);
    try testing.expectEqualStrings("data/sales", p.dir);
    try testing.expectEqual(3, p.segments.len);
    try testing.expect(p.segments[0] == .any_dirs);
    try testing.expectEqualStrings("x", p.segments[1].literal);
    try testing.expectEqualStrings("*.parquet", p.segments[2].wildcard);

    const rel = try parse(a, "*.parquet");
    try testing.expectEqualStrings("", rel.head);
    try testing.expectEqualStrings(".", rel.dir);
    const abs = try parse(a, "/*.parquet");
    try testing.expectEqualStrings("/", abs.head);
    try testing.expectEqualStrings("/", abs.dir);
    // A wildcard in a directory segment ends the prefix there.
    const mid = try parse(a, "a/b*/c.parquet");
    try testing.expectEqualStrings("a/", mid.head);
    try testing.expectEqualStrings("b*", mid.segments[0].wildcard);
    // Empty segments are ignored after the prefix.
    try testing.expectEqual(2, (try parse(a, "a/*//b")).segments.len);
}

test "star and question mark stay within a segment's characters" {
    try testing.expect(match("*.parquet", "a.parquet"));
    try testing.expect(match("*.parquet", ".parquet"));
    try testing.expect(!match("*.parquet", "a.parquet.tmp"));
    try testing.expect(match("*", ""));
    try testing.expect(match("a*b*c", "aXbYbZc"));
    try testing.expect(!match("a*b*c", "aXbYbZ"));
    try testing.expect(match("?.parquet", "9.parquet"));
    try testing.expect(!match("?.parquet", "10.parquet"));
    // One character, not one byte.
    try testing.expect(match("?.parquet", "é.parquet"));
    try testing.expect(match("x?", "xé"));
    try testing.expect(!match("x??", "xé"));
}

test "character classes" {
    try testing.expect(match("[ab].parquet", "a.parquet"));
    try testing.expect(!match("[ab].parquet", "c.parquet"));
    try testing.expect(match("[!ab].parquet", "9.parquet"));
    try testing.expect(!match("[!ab].parquet", "a.parquet"));
    try testing.expect(match("[a-z]1", "q1"));
    try testing.expect(!match("[a-z]1", "Q1"));
    try testing.expect(match("[0-9]*", "10.parquet"));
    // `-` at the end, `]` first: ordinary members.
    try testing.expect(match("[a-]", "-"));
    try testing.expect(match("[]a]", "]"));
    try testing.expect(match("[!]a]", "b"));
    try testing.expect(!match("[!]a]", "]"));
    // Non-ASCII ranges compare code points.
    try testing.expect(match("[à-ü]", "é"));
    // `^` is an ordinary member (DuckDB, Python), not negation.
    try testing.expect(match("[^ab]", "^"));
    try testing.expect(match("[^ab]", "a"));
    try testing.expect(!match("[^ab]", "c"));
}

test "no escape character; special characters through classes" {
    try testing.expect(match("[[]x].parquet", "[x].parquet"));
    try testing.expect(!match("[x].parquet", "[x].parquet"));
    try testing.expect(match("[x].parquet", "x.parquet"));
    try testing.expect(match("a[*]", "a*"));
    try testing.expect(!match("a[*]", "ab"));
    try testing.expect(match("a[?]", "a?"));
    // Backslash is an ordinary character.
    try testing.expect(match("\\*", "\\x"));
    try testing.expect(!match("\\*", "x"));
    // An unclosed `[` is an ordinary character.
    try testing.expect(match("a[b", "a[b"));
    try testing.expect(match("a[*", "a[bc"));
}

test "case-sensitive" {
    try testing.expect(!match("*.parquet", "C.PARQUET"));
    try testing.expect(match("*.PARQUET", "C.PARQUET"));
}

test "names starting with a dot or underscore" {
    try testing.expect(!matchSegment("*.parquet", ".hidden.parquet"));
    try testing.expect(matchSegment(".*.parquet", ".hidden.parquet"));
    try testing.expect(!matchSegment("*", "_tmp"));
    try testing.expect(!matchSegment("?tmp", "_tmp"));
    try testing.expect(matchSegment("_*", "_tmp"));
    try testing.expect(!matchSegment("_*", ".tmp"));
    try testing.expect(!matchSegment("[._]tmp", "_tmp"));
    try testing.expect(matchSegment("*", "a_b"));
}

/// A slow recursive reference matcher with its own class parser, for the
/// fuzz test.
fn refMatch(p: []const u8, s: []const u8) bool {
    if (p.len == 0) return s.len == 0;
    switch (p[0]) {
        '*' => {
            if (refMatch(p[1..], s)) return true;
            return s.len > 0 and refMatch(p, s[charAt(s, 0).len..]);
        },
        '?' => return s.len > 0 and refMatch(p[1..], s[charAt(s, 0).len..]),
        '[' => if (refClass(p)) |c| {
            if (s.len == 0) return false;
            const ch = charAt(s, 0);
            var in = false;
            for (c.items[0..c.n]) |r| {
                if (r[0] <= ch.cp and ch.cp <= r[1]) in = true;
            }
            return in != c.negate and refMatch(p[c.end..], s[ch.len..]);
        },
        else => {},
    }
    return s.len > 0 and s[0] == p[0] and refMatch(p[1..], s[1..]);
}

const RefClass = struct { items: [64][2]u21, n: usize, negate: bool, end: usize };

fn refClass(p: []const u8) ?RefClass {
    var c: RefClass = .{ .items = undefined, .n = 0, .negate = false, .end = 0 };
    var chars: [64]Char = undefined;
    var n: usize = 0;
    var i: usize = 1;
    if (i < p.len and p[i] == '!') {
        c.negate = true;
        i += 1;
    }
    // Collect characters up to the first `]` that is not the first member.
    const body_start = i;
    while (true) {
        if (i >= p.len) return null;
        if (p[i] == ']' and i > body_start) break;
        if (n == chars.len) return null;
        chars[n] = charAt(p, i);
        i += chars[n].len;
        n += 1;
    }
    c.end = i + 1;
    // Ranges: x - y, where the `-` is neither first nor last.
    var k: usize = 0;
    while (k < n) {
        if (k + 2 < n and chars[k + 1].cp == '-') {
            c.items[c.n] = .{ chars[k].cp, chars[k + 2].cp };
            k += 3;
        } else {
            c.items[c.n] = .{ chars[k].cp, chars[k].cp };
            k += 1;
        }
        c.n += 1;
    }
    return c;
}

test "the reference matcher agrees on the rules" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "*.parquet", "a.parquet" }, .{ "[!ab].parquet", "9.parquet" }, .{ "[]a]", "]" },
        .{ "[a-]", "-" },              .{ "a[b", "a[b" },
        .{ "x?", "xé" },
        .{ "[[]x]", "[x]" },           .{ "a*b*c", "aXbYbZ" },            .{ "[!]a]", "]" },
    };
    for (cases) |c| try testing.expectEqual(refMatch(c[0], c[1]), match(c[0], c[1]));
}

fn fuzzMatch(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [40]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    if (input.len == 0) return;
    // Byte 0 splits the input into a pattern and a name; bytes are mapped
    // onto a small alphabet so that matches are frequent.
    const alphabet = "ab*?[]!-.\\\xc3\xa9";
    var mapped: [40]u8 = undefined;
    for (input[1..], mapped[0 .. input.len - 1]) |b, *m| m.* = alphabet[b % alphabet.len];
    const all = mapped[0 .. input.len - 1];
    const split = @min(all.len, input[0] % 16);
    const p = all[0..split];
    const s = all[split..];
    try testing.expectEqual(refMatch(p, s), match(p, s));
}

test "fuzz: the segment matcher agrees with the reference matcher" {
    try testing.fuzz({}, fuzzMatch, .{ .corpus = &.{
        &.{ 3, 2, 0, 0, 1, 0 },
        &.{ 5, 4, 0, 6, 1, 5, 0 },
        &.{ 6, 4, 6, 1, 5, 7, 5, 1 },
        &.{ 4, 2, 3, 2, 10, 11, 0 },
    } });
}

/// Builds the tree of the spec's glob fixtures (empty files suffice) in a
/// temporary directory; returns its path relative to the working directory.
fn globTree(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    const files = [_][]const u8{
        "a.parquet",          "b.parquet",      "9.parquet",      "10.parquet",          "C.PARQUET",
        ".hidden.parquet",    "_tmp/t.parquet", ".dir/d.parquet", "special/[x].parquet", "sub/s.parquet",
        "sub/deep/x.parquet",
    };
    for (files) |f| {
        if (std.fs.path.dirname(f)) |dir| try tmp.dir.createDirPath(testing.io, dir);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = f, .data = "" });
    }
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}/", .{tmp.sub_path});
}

fn expectExpand(root: []const u8, pattern: []const u8, expected: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const full = try std.mem.concat(a, u8, &.{ root, pattern });
    const files = expand(a, testing.io, full, &d) catch |err| {
        if (err == error.Sql and expected.len == 0) {
            try testing.expectEqual(types.Category.io, d.category);
            try testing.expect(std.mem.indexOf(u8, d.message, full) != null);
            return;
        }
        std.debug.print("{s}: {s}\n", .{ pattern, d.message });
        return err;
    };
    errdefer for (files) |f| std.debug.print("got {s}\n", .{f});
    try testing.expectEqual(expected.len, files.len);
    for (files, expected) |f, e| {
        try testing.expect(std.mem.startsWith(u8, f, root));
        try testing.expectEqualStrings(e, f[root.len..]);
    }
}

test "expansion over a directory tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const root = try globTree(&tmp, &buf);
    try expectExpand(root, "*.parquet", &.{ "10.parquet", "9.parquet", "a.parquet", "b.parquet" });
    try expectExpand(root, "**/*.parquet", &.{ "10.parquet", "9.parquet", "a.parquet", "b.parquet", "special/[x].parquet", "sub/deep/x.parquet", "sub/s.parquet" });
    try expectExpand(root, "?.parquet", &.{ "9.parquet", "a.parquet", "b.parquet" });
    try expectExpand(root, "[ab].parquet", &.{ "a.parquet", "b.parquet" });
    try expectExpand(root, "[!ab].parquet", &.{"9.parquet"});
    try expectExpand(root, "*.PARQUET", &.{"C.PARQUET"});
    try expectExpand(root, "_tmp/*.parquet", &.{"_tmp/t.parquet"});
    try expectExpand(root, ".*.parquet", &.{".hidden.parquet"});
    try expectExpand(root, ".dir/*.parquet", &.{".dir/d.parquet"});
    try expectExpand(root, "*/*.parquet", &.{ "special/[x].parquet", "sub/s.parquet" });
    try expectExpand(root, "special/[[]x].parquet", &.{"special/[x].parquet"});
    try expectExpand(root, "sub/**/*.parquet", &.{ "sub/deep/x.parquet", "sub/s.parquet" });
    // `**` twice finds each file once.
    try expectExpand(root, "**/**/x.parquet", &.{"sub/deep/x.parquet"});
    // Literal segments after a wildcard match exactly, case-sensitively.
    try expectExpand(root, "s*/deep/x.parquet", &.{"sub/deep/x.parquet"});
    try expectExpand(root, "s*/DEEP/x.parquet", &.{});
    // Directories are not results.
    try expectExpand(root, "s*", &.{});
    // No match, a missing prefix, a backslash: "no files", naming the pattern.
    try expectExpand(root, "special/[x].parquet", &.{});
    try expectExpand(root, "nothing/*.parquet", &.{});
    try expectExpand(root, "\\*.parquet", &.{});
}

test "links: to files followed, to directories only when spelled out" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const root = try globTree(&tmp, &buf);
    try tmp.dir.symLink(testing.io, "a.parquet", "link.parquet", .{});
    try tmp.dir.symLink(testing.io, "sub", "linked", .{ .is_directory = true });
    // A cycle that `**` must not follow.
    try tmp.dir.symLink(testing.io, "..", "sub/up", .{ .is_directory = true });
    try expectExpand(root, "l*.parquet", &.{"link.parquet"});
    try expectExpand(root, "linked/*.parquet", &.{"linked/s.parquet"});
    try expectExpand(root, "l*/*.parquet", &.{"linked/s.parquet"});
    try expectExpand(root, "**/x.parquet", &.{"sub/deep/x.parquet"});
}
