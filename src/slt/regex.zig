//! A small backtracking regex matcher for SQL logic test error expectations.
//!
//! Supports what the `.slt` files use: literals, escapes (`\[`, `\.`, ...,
//! plus `\d`, `\s`, `\w`), `.`, `*`, `+`, `?`, character classes with ranges
//! and negation, groups `(...)` and `(?:...)`, alternation `|`, anchors `^`
//! and `$`, and the case-insensitive flag as `(?i)` (rest of the group) and
//! `(?i:...)`. Matching works on bytes; `search` finds a match anywhere in the
//! text, like sqllogictest-rs. Backtracking is exponential in the worst case,
//! which is fine for test patterns.
const std = @import("std");

pub const Error = error{ InvalidPattern, OutOfMemory };

const Set = std.StaticBitSet(256);

const Atom = union(enum) {
    set: Set,
    group: []const []const Item,
    bol,
    eol,
};

const Quant = enum { one, opt, star };

const Item = struct {
    atom: Atom,
    quant: Quant,
};

pub const Regex = struct {
    arena: std.heap.ArenaAllocator,
    alternatives: []const []const Item,

    pub fn compile(gpa: std.mem.Allocator, pattern: []const u8) Error!Regex {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        var c: Compiler = .{ .a = arena.allocator(), .p = pattern };
        const alternatives = try c.alternation(false);
        if (c.i != pattern.len) return error.InvalidPattern;
        return .{ .arena = arena, .alternatives = alternatives };
    }

    pub fn deinit(re: *Regex) void {
        re.arena.deinit();
    }

    /// True if the pattern matches anywhere in `text`.
    pub fn search(re: *const Regex, text: []const u8) bool {
        var start: usize = 0;
        while (start <= text.len) : (start += 1) {
            for (re.alternatives) |seq| {
                if (matchItems(text, seq, start, null)) return true;
            }
        }
        return false;
    }
};

const Compiler = struct {
    a: std.mem.Allocator,
    p: []const u8,
    i: usize = 0,
    ci: bool = false,

    fn peek(c: *Compiler) ?u8 {
        return if (c.i < c.p.len) c.p[c.i] else null;
    }

    fn alternation(c: *Compiler, in_group: bool) Error![]const []const Item {
        const saved_ci = c.ci;
        defer c.ci = saved_ci;
        var alts: std.ArrayList([]const Item) = .empty;
        while (true) {
            try alts.append(c.a, try c.sequence());
            if (c.peek() == '|') {
                c.i += 1;
                continue;
            }
            break;
        }
        if (in_group) {
            if (c.peek() != ')') return error.InvalidPattern;
            c.i += 1;
        }
        return alts.toOwnedSlice(c.a);
    }

    fn sequence(c: *Compiler) Error![]const Item {
        var items: std.ArrayList(Item) = .empty;
        while (c.peek()) |ch| {
            if (ch == '|' or ch == ')') break;
            // Inline flag `(?i)` applies to the rest of the enclosing group.
            if (std.mem.startsWith(u8, c.p[c.i..], "(?i)")) {
                c.i += 4;
                c.ci = true;
                continue;
            }
            const a = try c.atom();
            var quant: Quant = .one;
            if (c.peek()) |q| switch (q) {
                '*' => quant = .star,
                '?' => quant = .opt,
                '+' => {
                    // x+ is x followed by x*.
                    c.i += 1;
                    try items.append(c.a, .{ .atom = a, .quant = .one });
                    try items.append(c.a, .{ .atom = a, .quant = .star });
                    continue;
                },
                else => {},
            };
            if (quant != .one) c.i += 1;
            try items.append(c.a, .{ .atom = a, .quant = quant });
        }
        return items.toOwnedSlice(c.a);
    }

    fn atom(c: *Compiler) Error!Atom {
        const ch = c.p[c.i];
        c.i += 1;
        switch (ch) {
            '.' => {
                var s = Set.full;
                s.unset('\n');
                return .{ .set = s };
            },
            '^' => return .bol,
            '$' => return .eol,
            '[' => return .{ .set = try c.class() },
            '(' => {
                const saved_ci = c.ci;
                defer c.ci = saved_ci;
                if (std.mem.startsWith(u8, c.p[c.i..], "?:")) {
                    c.i += 2;
                } else if (std.mem.startsWith(u8, c.p[c.i..], "?i:")) {
                    c.i += 3;
                    c.ci = true;
                } else if (c.peek() == '?') {
                    return error.InvalidPattern;
                }
                return .{ .group = try c.alternation(true) };
            },
            '*', '+', '?', ')' => return error.InvalidPattern,
            '\\' => return .{ .set = try c.escape() },
            else => return .{ .set = c.literal(ch) },
        }
    }

    fn literal(c: *Compiler, ch: u8) Set {
        var s = Set.empty;
        s.set(ch);
        if (c.ci) {
            s.set(std.ascii.toLower(ch));
            s.set(std.ascii.toUpper(ch));
        }
        return s;
    }

    fn escape(c: *Compiler) Error!Set {
        const ch = c.peek() orelse return error.InvalidPattern;
        c.i += 1;
        var s = Set.empty;
        switch (ch) {
            'd' => for ('0'..'9' + 1) |b| s.set(b),
            's' => for (" \t\n\r\x0b\x0c") |b| s.set(b),
            'w' => for (0..256) |b| {
                const byte: u8 = @intCast(b);
                if (std.ascii.isAlphanumeric(byte) or byte == '_') s.set(b);
            },
            'n' => s.set('\n'),
            't' => s.set('\t'),
            else => return c.literal(ch),
        }
        return s;
    }

    fn class(c: *Compiler) Error!Set {
        var s = Set.empty;
        var negated = false;
        if (c.peek() == '^') {
            negated = true;
            c.i += 1;
        }
        var first = true;
        while (true) {
            const ch = c.peek() orelse return error.InvalidPattern;
            if (ch == ']' and !first) {
                c.i += 1;
                break;
            }
            first = false;
            c.i += 1;
            var lo_set: Set = undefined;
            var lo: ?u8 = ch;
            if (ch == '\\') {
                lo_set = try c.escape();
                lo = if (lo_set.count() == 1 or (c.ci and lo_set.count() <= 2)) c.p[c.i - 1] else null;
            } else {
                lo_set = c.literal(ch);
            }
            if (lo != null and c.peek() == '-' and c.i + 1 < c.p.len and c.p[c.i + 1] != ']') {
                c.i += 1;
                var hi = c.p[c.i];
                c.i += 1;
                if (hi == '\\') {
                    hi = c.p[c.i];
                    c.i += 1;
                }
                if (hi < lo.?) return error.InvalidPattern;
                for (lo.?..@as(usize, hi) + 1) |b| s.setUnion(c.literal(@intCast(b)));
            } else {
                s.setUnion(lo_set);
            }
        }
        if (negated) s.toggleAll();
        return s;
    }
};

/// Where to continue after an atom matched. `min_pos` makes a `*` loop fail
/// unless the iteration consumed input, which rules out endless empty loops.
const Cont = struct {
    items: []const Item,
    next: ?*const Cont,
    min_pos: usize = 0,
};

fn resumeAt(text: []const u8, k: ?*const Cont, pos: usize) bool {
    const c = k orelse return true;
    if (pos < c.min_pos) return false;
    return matchItems(text, c.items, pos, c.next);
}

fn matchItems(text: []const u8, items: []const Item, pos: usize, k: ?*const Cont) bool {
    if (items.len == 0) return resumeAt(text, k, pos);
    const item = items[0];
    const rest: Cont = .{ .items = items[1..], .next = k };
    switch (item.quant) {
        .one => return matchAtom(text, item.atom, pos, &rest),
        .opt => return matchAtom(text, item.atom, pos, &rest) or matchItems(text, items[1..], pos, k),
        .star => {
            // One more iteration, then the star again; it must make progress.
            const again: Cont = .{ .items = items, .next = k, .min_pos = pos + 1 };
            return matchAtom(text, item.atom, pos, &again) or matchItems(text, items[1..], pos, k);
        },
    }
}

fn matchAtom(text: []const u8, atom: Atom, pos: usize, k: *const Cont) bool {
    switch (atom) {
        .set => |s| return pos < text.len and s.isSet(text[pos]) and resumeAt(text, k, pos + 1),
        .bol => return pos == 0 and resumeAt(text, k, pos),
        .eol => return pos == text.len and resumeAt(text, k, pos),
        .group => |alts| {
            for (alts) |seq| {
                if (matchItems(text, seq, pos, k)) return true;
            }
            return false;
        },
    }
}

fn expectSearch(pattern: []const u8, text: []const u8, expected: bool) !void {
    var re = try Regex.compile(std.testing.allocator, pattern);
    defer re.deinit();
    if (re.search(text) != expected) {
        std.debug.print("pattern {s} on {s}: expected {}\n", .{ pattern, text, expected });
        return error.TestUnexpectedResult;
    }
}

test "literals and escapes" {
    try expectSearch("abc", "xxabcxx", true);
    try expectSearch("abd", "xxabcxx", false);
    try expectSearch("Error \\[syntax\\]:", "Error [syntax]: unexpected", true);
    try expectSearch("Error \\[syntax\\]:", "Error [binding]: x", false);
    try expectSearch("a\\.b", "a.b", true);
    try expectSearch("a\\.b", "axb", false);
    try expectSearch("2\\*3", "2*3", true);
    try expectSearch("\\d+", "abc 42", true);
    try expectSearch("\\d", "abc", false);
}

test "dot and quantifiers" {
    try expectSearch("a.c", "abc", true);
    try expectSearch("a.c", "a\nc", false);
    try expectSearch("ab*c", "ac", true);
    try expectSearch("ab*c", "abbbc", true);
    try expectSearch("ab+c", "ac", false);
    try expectSearch("ab+c", "abbc", true);
    try expectSearch("ab?c", "abc", true);
    try expectSearch("ab?c", "abbc", false);
    try expectSearch("Error \\[binding\\]: .*foo", "Error [binding]: column foo not found", true);
    try expectSearch("Error \\[binding\\]: .*foo", "Error [binding]: column bar", false);
}

test "classes" {
    try expectSearch("[abc]x", "bx", true);
    try expectSearch("[a-c]x", "dx", false);
    try expectSearch("[^a-c]x", "dx", true);
    try expectSearch("[^a-c]x", "ax", false);
    try expectSearch("[\\]]", "]", true);
    try expectSearch("[0-9]+%", "50%", true);
}

test "groups and alternation" {
    try expectSearch("(cat|dog)s", "dogs", true);
    try expectSearch("(cat|dog)s", "cows", false);
    try expectSearch("(?:ab)*c", "ababc", true);
    try expectSearch("x(ab)*y", "xy", true);
    try expectSearch("x(ab)*y", "xaby", true);
    try expectSearch("x(ab)*y", "xay", false);
    try expectSearch("x(a*)*y", "xaay", true);
    try expectSearch("a|b", "b", true);
}

test "anchors" {
    try expectSearch("^abc", "abcd", true);
    try expectSearch("^abc", "xabc", false);
    try expectSearch("abc$", "xabc", true);
    try expectSearch("abc$", "abcx", false);
}

test "case-insensitive flags" {
    try expectSearch("(?i)zero", "Division by ZERO", true);
    try expectSearch(".*(?i:zero)", "Division by Zero", true);
    try expectSearch("(?i:zero)", "Division by Zer0", false);
    try expectSearch("a(?i:b)c", "aBc", true);
    try expectSearch("a(?i:b)c", "aBC", false);
    try expectSearch("(?i)[a-c]x", "BX", true);
}

test "patterns from tests/slt" {
    try expectSearch("Error \\[execution\\]: .*(?i:zero)", "Error [execution]: division by zero in x / 0", true);
    try expectSearch("Error \\[binding\\]: .*pg_port.*read-only.*--listen", "Error [binding]: pg_port is read-only; set it with --listen", true);
    try expectSearch("Error \\[io\\]: .*(?i:parquet)", "Error [io]: not a Parquet file", true);
}

test "invalid patterns" {
    const bad = [_][]const u8{ "(ab", "ab)", "[ab", "*a", "a**", "(?x)" };
    for (bad) |pattern| {
        try std.testing.expectError(error.InvalidPattern, Regex.compile(std.testing.allocator, pattern));
    }
}
