//! The TOML of a config file (sql-admin spec, "Config file"; design D1 of
//! config-file): TOML 1.0 as far as the settings need it. Read: comments,
//! bare, quoted and dotted keys, tables, single-line basic and literal
//! strings, integers, floats, booleans and arrays of these (design D11 of
//! file-access). Refused with "not supported in a config file":
//! multi-line strings, inline tables, arrays of tables, arrays inside
//! arrays and date-time values. The parser works line by line; only an
//! array reads on into the next lines. It allocates in the caller's arena and
//! reports the first error with its line and column.
const std = @import("std");

pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    /// Values of any kind but `array`.
    array: []const Value,
};

/// A key's value: the key's full path (table and dotted parts), its line.
pub const Entry = struct {
    key: []const []const u8,
    value: Value,
    line: u32,
};

/// The first error: a message, its line and column (both from 1).
pub const Failure = struct {
    line: u32 = 0,
    column: u32 = 0,
    message: []const u8 = "",
};

pub const Error = error{ Syntax, OutOfMemory };

/// The entries of `text`, in file order.
pub fn parse(a: std.mem.Allocator, text: []const u8, failure: *Failure) Error![]Entry {
    var p: Parser = .{ .a = a, .failure = failure };
    var body = text;
    if (std.mem.startsWith(u8, body, "\xEF\xBB\xBF")) body = body[3..];
    if (!std.unicode.utf8ValidateSlice(body)) {
        var line: u32 = 1;
        var i: usize = 0;
        while (i < body.len) {
            const n = std.unicode.utf8ByteSequenceLength(body[i]) catch break;
            if (i + n > body.len or !std.unicode.utf8ValidateSlice(body[i .. i + n])) break;
            if (body[i] == '\n') line += 1;
            i += n;
        }
        p.line = line;
        return p.failAt(1, "invalid UTF-8", .{});
    }
    p.lines = std.mem.splitScalar(u8, body, '\n');
    while (p.nextLine()) try p.parseLine();
    return p.entries.toOwnedSlice(a);
}

/// What a path names so far (TOML 1.0's rules for defining keys and
/// tables once).
const Kind = enum { value, table, dotted_table, implicit_table };

const Parser = struct {
    a: std.mem.Allocator,
    failure: *Failure,
    lines: std.mem.SplitIterator(u8, .scalar) = undefined,
    line: u32 = 0,
    text: []const u8 = "",
    pos: usize = 0,
    /// The current table's path.
    table: []const []const u8 = &.{},
    entries: std.ArrayList(Entry) = .empty,
    /// Every path defined, joined by 0x1f (a control character, which
    /// keys cannot hold).
    defined: std.StringHashMapUnmanaged(Kind) = .empty,

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        return p.failAt(@intCast(p.pos + 1), fmt, args);
    }

    fn failAt(p: *Parser, column: u32, comptime fmt: []const u8, args: anytype) Error {
        p.failure.* = .{ .line = p.line, .column = column, .message = try std.fmt.allocPrint(p.a, fmt, args) };
        return error.Syntax;
    }

    fn unsupported(p: *Parser, what: []const u8) Error {
        return p.fail("{s} are not supported in a config file", .{what});
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.text.len) p.text[p.pos] else null;
    }

    fn startsWith(p: *const Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, p.text[p.pos..], s);
    }

    fn skipSpace(p: *Parser) void {
        while (p.peek()) |c| {
            if (c != ' ' and c != '\t') break;
            p.pos += 1;
        }
    }

    /// Moves to the next line; false at the end of the text.
    fn nextLine(p: *Parser) bool {
        const raw = p.lines.next() orelse return false;
        p.line += 1;
        p.text = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        p.pos = 0;
        return true;
    }

    fn parseLine(p: *Parser) Error!void {
        p.skipSpace();
        const c = p.peek() orelse return;
        if (c == '#') return p.comment();
        if (c == '[') {
            if (p.startsWith("[[")) return p.unsupported("arrays of tables");
            p.pos += 1;
            p.skipSpace();
            const path = try p.key();
            if (p.peek() != ']') return p.fail("expected \"]\" after the table name", .{});
            p.pos += 1;
            try p.defineTable(path);
            p.table = path;
            return p.lineEnd();
        }
        const start: u32 = @intCast(p.pos + 1);
        const key_line = p.line;
        const parts = try p.key();
        if (p.peek() != '=') return p.fail("expected \"=\" after the key", .{});
        p.pos += 1;
        p.skipSpace();
        const full = try p.a.alloc([]const u8, p.table.len + parts.len);
        @memcpy(full[0..p.table.len], p.table);
        @memcpy(full[p.table.len..], parts);
        try p.defineValue(full, p.table.len, start);
        const v = try p.value();
        try p.entries.append(p.a, .{ .key = full, .value = v, .line = key_line });
        try p.lineEnd();
    }

    /// After a value or a table header: spaces, then a comment or nothing.
    fn lineEnd(p: *Parser) Error!void {
        p.skipSpace();
        const c = p.peek() orelse return;
        if (c == '#') return p.comment();
        return p.fail("unexpected text after the value", .{});
    }

    fn comment(p: *Parser) Error!void {
        while (p.peek()) |c| : (p.pos += 1) {
            if (isControl(c)) return p.fail("a control character in a comment", .{});
        }
    }

    /// A key of one or more parts joined by dots, followed by spaces.
    fn key(p: *Parser) Error![]const []const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        while (true) {
            const c = p.peek() orelse return p.fail("expected a key", .{});
            const part = switch (c) {
                '"' => blk: {
                    if (p.startsWith("\"\"\"")) return p.unsupported("multi-line strings");
                    break :blk try p.basicString();
                },
                '\'' => blk: {
                    if (p.startsWith("'''")) return p.unsupported("multi-line strings");
                    break :blk try p.literalString();
                },
                else => blk: {
                    const start = p.pos;
                    while (p.peek()) |b| {
                        if (!isBareKey(b)) break;
                        p.pos += 1;
                    }
                    if (p.pos == start) return p.fail("expected a key", .{});
                    break :blk p.text[start..p.pos];
                },
            };
            try parts.append(p.a, part);
            p.skipSpace();
            if (p.peek() != '.') break;
            p.pos += 1;
            p.skipSpace();
        }
        return parts.toOwnedSlice(p.a);
    }

    fn joined(p: *Parser, path: []const []const u8) Error![]const u8 {
        return std.mem.join(p.a, "\x1f", path);
    }

    /// A value at `path`, whose parts after `table_len` came from a dotted
    /// key: those parts' prefixes become (or already are) dotted tables.
    fn defineValue(p: *Parser, path: []const []const u8, table_len: usize, column: u32) Error!void {
        for (table_len + 1..path.len) |n| {
            const prefix = try p.joined(path[0..n]);
            const entry = try p.defined.getOrPut(p.a, prefix);
            if (!entry.found_existing) {
                entry.value_ptr.* = .dotted_table;
            } else if (entry.value_ptr.* != .dotted_table) {
                return p.failAt(column, "\"{s}\" is already defined", .{try dotted(p.a, path[0..n])});
            }
        }
        const entry = try p.defined.getOrPut(p.a, try p.joined(path));
        if (entry.found_existing) return p.failAt(column, "\"{s}\" is defined twice", .{try dotted(p.a, path)});
        entry.value_ptr.* = .value;
    }

    fn defineTable(p: *Parser, path: []const []const u8) Error!void {
        for (1..path.len) |n| {
            const entry = try p.defined.getOrPut(p.a, try p.joined(path[0..n]));
            if (!entry.found_existing) {
                entry.value_ptr.* = .implicit_table;
            } else if (entry.value_ptr.* == .value) {
                return p.failAt(1, "\"{s}\" is a key, not a table", .{try dotted(p.a, path[0..n])});
            }
        }
        const entry = try p.defined.getOrPut(p.a, try p.joined(path));
        if (entry.found_existing) switch (entry.value_ptr.*) {
            .implicit_table => {},
            .value => return p.failAt(1, "\"{s}\" is a key, not a table", .{try dotted(p.a, path)}),
            .table, .dotted_table => return p.failAt(1, "table \"{s}\" is defined twice", .{try dotted(p.a, path)}),
        };
        entry.value_ptr.* = .table;
    }

    fn value(p: *Parser) Error!Value {
        const c = p.peek() orelse return p.fail("expected a value", .{});
        switch (c) {
            '"' => {
                if (p.startsWith("\"\"\"")) return p.unsupported("multi-line strings");
                return .{ .string = try p.basicString() };
            },
            '\'' => {
                if (p.startsWith("'''")) return p.unsupported("multi-line strings");
                return .{ .string = try p.literalString() };
            },
            '[' => return p.array(),
            '{' => return p.unsupported("inline tables"),
            else => {},
        }
        const start = p.pos;
        while (p.peek()) |b| {
            if (!(std.ascii.isAlphanumeric(b) or b == '_' or b == '+' or b == '-' or b == '.' or b == ':')) break;
            p.pos += 1;
        }
        const token = p.text[start..p.pos];
        if (token.len == 0) return p.failAt(@intCast(start + 1), "expected a value", .{});
        if (std.mem.eql(u8, token, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, token, "false")) return .{ .boolean = false };
        if (isDate(token)) return p.failAt(@intCast(start + 1), "dates and times are not supported in a config file", .{});
        return number(token) orelse p.failAt(@intCast(start + 1), "invalid value \"{s}\"", .{token});
    }

    /// An array at `pos` (its `[`): values separated by commas, with
    /// spaces, comments and line ends between them and a comma allowed
    /// after the last.
    fn array(p: *Parser) Error!Value {
        p.pos += 1;
        var items: std.ArrayList(Value) = .empty;
        while (true) {
            try p.arraySpace();
            if (p.peek() == ']') break;
            if (p.peek() == '[') return p.unsupported("arrays inside arrays");
            try items.append(p.a, try p.value());
            try p.arraySpace();
            const c = p.peek() orelse return p.fail("expected a value", .{});
            if (c == ']') break;
            if (c != ',') return p.fail("expected \",\" or \"]\" in an array", .{});
            p.pos += 1;
        }
        p.pos += 1;
        return .{ .array = try items.toOwnedSlice(p.a) };
    }

    /// Spaces, comments and line ends inside an array, up to the next
    /// character; fails at the end of the text.
    fn arraySpace(p: *Parser) Error!void {
        while (true) {
            p.skipSpace();
            if (p.peek()) |c| {
                if (c != '#') return;
                try p.comment();
            }
            if (!p.nextLine()) return p.fail("an array without its closing \"]\"", .{});
        }
    }

    /// A basic string at `pos` (its opening quote), escapes decoded.
    fn basicString(p: *Parser) Error![]const u8 {
        p.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            const c = p.peek() orelse return p.fail("a string without its closing quote", .{});
            switch (c) {
                '"' => {
                    p.pos += 1;
                    return out.toOwnedSlice(p.a);
                },
                '\\' => {
                    p.pos += 1;
                    const e = p.peek() orelse return p.fail("a string without its closing quote", .{});
                    p.pos += 1;
                    switch (e) {
                        'b' => try out.append(p.a, 0x08),
                        't' => try out.append(p.a, '\t'),
                        'n' => try out.append(p.a, '\n'),
                        'f' => try out.append(p.a, 0x0c),
                        'r' => try out.append(p.a, '\r'),
                        '"' => try out.append(p.a, '"'),
                        '\\' => try out.append(p.a, '\\'),
                        'u', 'U' => {
                            const n: usize = if (e == 'u') 4 else 8;
                            if (p.pos + n > p.text.len) return p.fail("an escape \\{c} needs {d} hex digits", .{ e, n });
                            const code = std.fmt.parseInt(u32, p.text[p.pos .. p.pos + n], 16) catch return p.fail("an escape \\{c} needs {d} hex digits", .{ e, n });
                            for (p.text[p.pos .. p.pos + n]) |h| if (!std.ascii.isHex(h)) return p.fail("an escape \\{c} needs {d} hex digits", .{ e, n });
                            const cp = std.math.cast(u21, code) orelse return p.fail("an escape for no Unicode character", .{});
                            var buf: [4]u8 = undefined;
                            const len = std.unicode.utf8Encode(cp, &buf) catch return p.fail("an escape for no Unicode character", .{});
                            try out.appendSlice(p.a, buf[0..len]);
                            p.pos += n;
                        },
                        else => {
                            p.pos -= 1;
                            return p.fail("unknown escape \"\\{c}\"", .{e});
                        },
                    }
                },
                else => {
                    if (isControl(c)) return p.fail("a control character in a string", .{});
                    try out.append(p.a, c);
                    p.pos += 1;
                },
            }
        }
    }

    fn literalString(p: *Parser) Error![]const u8 {
        p.pos += 1;
        const start = p.pos;
        while (true) {
            const c = p.peek() orelse return p.fail("a string without its closing quote", .{});
            if (c == '\'') {
                p.pos += 1;
                return p.text[start .. p.pos - 1];
            }
            if (isControl(c)) return p.fail("a control character in a string", .{});
            p.pos += 1;
        }
    }
};

/// Control characters TOML allows nowhere but as escapes (tab is fine).
fn isControl(c: u8) bool {
    return (c < 0x20 and c != '\t') or c == 0x7f;
}

fn isBareKey(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// `1979-05-27`, `07:32:00` and the forms starting with them.
fn isDate(token: []const u8) bool {
    if (token.len >= 5 and allDigits(token[0..4]) and token[4] == '-') return true;
    if (token.len >= 3 and allDigits(token[0..2]) and token[2] == ':') return true;
    return false;
}

fn allDigits(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn dotted(a: std.mem.Allocator, path: []const []const u8) Error![]const u8 {
    return std.mem.join(a, ".", path);
}

/// An integer or a float as TOML writes them; null when `token` is
/// neither.
fn number(token: []const u8) ?Value {
    var s = token;
    var negative = false;
    var signed = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        negative = s[0] == '-';
        signed = true;
        s = s[1..];
    }
    if (std.mem.eql(u8, s, "inf")) return .{ .float = if (negative) -std.math.inf(f64) else std.math.inf(f64) };
    if (std.mem.eql(u8, s, "nan")) return .{ .float = std.math.nan(f64) };
    if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'o' or s[1] == 'b')) {
        if (signed) return null;
        const base: u8 = switch (s[1]) {
            'x' => 16,
            'o' => 8,
            else => 2,
        };
        const digits = s[2..];
        if (!underscoresBetween(digits, base)) return null;
        var n: u64 = 0;
        for (digits) |c| {
            if (c == '_') continue;
            const d = std.fmt.charToDigit(c, base) catch return null;
            n = std.math.mul(u64, n, base) catch return null;
            n = std.math.add(u64, n, d) catch return null;
        }
        return .{ .integer = std.math.cast(i64, n) orelse return null };
    }
    // Decimal: an integer part, then an optional fraction and exponent.
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '_')) i += 1;
    const int_part = s[0..i];
    if (int_part.len == 0 or !underscoresBetween(int_part, 10)) return null;
    if (int_part.len > 1 and int_part[0] == '0') return null;
    var is_float = false;
    if (i < s.len and s[i] == '.') {
        is_float = true;
        const start = i + 1;
        i = start;
        while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '_')) i += 1;
        if (!underscoresBetween(s[start..i], 10)) return null;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        is_float = true;
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const start = i;
        while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '_')) i += 1;
        if (!underscoresBetween(s[start..i], 10)) return null;
    }
    if (i != s.len) return null;
    var buf: [128]u8 = undefined;
    var len: usize = 0;
    if (negative) {
        buf[0] = '-';
        len = 1;
    }
    for (s) |c| {
        if (c == '_') continue;
        if (len == buf.len) return null;
        buf[len] = c;
        len += 1;
    }
    const clean = buf[0..len];
    if (is_float) return .{ .float = std.fmt.parseFloat(f64, clean) catch return null };
    return .{ .integer = std.fmt.parseInt(i64, clean, 10) catch return null };
}

/// Digits of `base` with each `_` between two digits; not empty.
fn underscoresBetween(s: []const u8, base: u8) bool {
    if (s.len == 0) return false;
    for (s, 0..) |c, i| {
        if (c == '_') {
            if (i == 0 or i == s.len - 1 or s[i - 1] == '_') return false;
        } else {
            _ = std.fmt.charToDigit(c, base) catch return false;
        }
    }
    return true;
}

const testing = std.testing;

fn parseOk(a: std.mem.Allocator, text: []const u8) ![]Entry {
    var failure: Failure = .{};
    return parse(a, text, &failure) catch |err| {
        std.debug.print("{d}:{d}: {s}\n", .{ failure.line, failure.column, failure.message });
        return err;
    };
}

fn expectFailure(text: []const u8, line: u32, fragment: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var failure: Failure = .{};
    if (parse(arena_state.allocator(), text, &failure)) |_| {
        std.debug.print("parsed: {s}\n", .{text});
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.Syntax, err);
    try testing.expectEqual(line, failure.line);
    if (std.mem.indexOf(u8, failure.message, fragment) == null) {
        std.debug.print("\"{s}\": no \"{s}\"\n", .{ failure.message, fragment });
        return error.TestUnexpectedResult;
    }
}

test "keys, tables, comments and line ends" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const entries = try parseOk(a,
        \\# a comment
        \\top = 1 # after a value
        \\
        \\  "quoted key" = 2
        \\'literal.key' = 3
        \\dotted . part="x"
        \\[table]
        \\inner-key_1 = true
        \\[ table . sub ]
        \\x = false
        \\[a.b]
        \\[a]
        \\c = 4
    ++ "\r\nlast = 5\r\n");
    const want = [_]struct { key: []const u8, line: u32 }{
        .{ .key = "top", .line = 2 },
        .{ .key = "quoted key", .line = 4 },
        .{ .key = "literal.key", .line = 5 },
        .{ .key = "dotted/part", .line = 6 },
        .{ .key = "table/inner-key_1", .line = 8 },
        .{ .key = "table/sub/x", .line = 10 },
        .{ .key = "a/c", .line = 13 },
        .{ .key = "a/last", .line = 14 },
    };
    try testing.expectEqual(want.len, entries.len);
    for (want, entries) |w, e| {
        try testing.expectEqualStrings(w.key, try std.mem.join(a, "/", e.key));
        try testing.expectEqual(w.line, e.line);
    }
    try testing.expectEqualStrings("x", entries[3].value.string);
    try testing.expect(entries[4].value.boolean);
    try testing.expectEqual(0, (try parseOk(a, "")).len);
    try testing.expectEqual(1, (try parseOk(a, "\xEF\xBB\xBFk = 1")).len);
}

test "strings, numbers and booleans" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const entries = try parseOk(a,
        \\s1 = "tab\there \"q\" back\\slash \u00e9 \U0001F600 \b\f\r\n"
        \\s2 = 'C:\path\no escapes'
        \\s3 = ""
        \\i1 = 42
        \\i2 = -17
        \\i3 = +1_000_000
        \\i4 = 0
        \\i5 = 0xDEAD_beef
        \\i6 = 0o755
        \\i7 = 0b1101
        \\i8 = 9223372036854775807
        \\i9 = -9223372036854775808
        \\f1 = 3.14
        \\f2 = -2e-3
        \\f3 = 6.626E+34
        \\f4 = 1_000.5
        \\f5 = inf
        \\f6 = -inf
        \\f7 = nan
        \\b1 = true
    );
    try testing.expectEqualStrings("tab\there \"q\" back\\slash \u{e9} \u{1F600} \x08\x0c\r\n", entries[0].value.string);
    try testing.expectEqualStrings("C:\\path\\no escapes", entries[1].value.string);
    try testing.expectEqualStrings("", entries[2].value.string);
    const ints = [_]i64{ 42, -17, 1_000_000, 0, 0xdeadbeef, 0o755, 0b1101, std.math.maxInt(i64), std.math.minInt(i64) };
    for (ints, entries[3..12]) |want, e| try testing.expectEqual(want, e.value.integer);
    try testing.expectEqual(3.14, entries[12].value.float);
    try testing.expectEqual(-2e-3, entries[13].value.float);
    try testing.expectEqual(6.626e34, entries[14].value.float);
    try testing.expectEqual(1000.5, entries[15].value.float);
    try testing.expect(std.math.isPositiveInf(entries[16].value.float));
    try testing.expect(std.math.isNegativeInf(entries[17].value.float));
    try testing.expect(std.math.isNan(entries[18].value.float));
    try testing.expect(entries[19].value.boolean);
}

test "forms a config file does not support" {
    try expectFailure("a = 1\nb = [1, [2]]", 2, "arrays inside arrays are not supported in a config file");
    try expectFailure("b = [{ x = 1 }]", 1, "inline tables are not supported");
    try expectFailure("b = { x = 1 }", 1, "inline tables are not supported");
    try expectFailure("[[t]]", 1, "arrays of tables are not supported");
    try expectFailure("s = \"\"\"x\"\"\"", 1, "multi-line strings are not supported");
    try expectFailure("s = '''x'''", 1, "multi-line strings are not supported");
    try expectFailure("d = 1979-05-27", 1, "dates and times are not supported");
    try expectFailure("d = 1979-05-27T07:32:00Z", 1, "dates and times are not supported");
    try expectFailure("t = 07:32:00", 1, "dates and times are not supported");
}

test "arrays" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var failure: Failure = .{};
    const entries = try parse(a,
        \\e = []
        \\one = ["/data"]
        \\mixed = [1, 2.5, true, 'x', "y",]
        \\long = [ # opens
        \\  "/a",   # first
        \\
        \\  '/b',
        \\]
        \\after = 1
    , &failure);
    try testing.expectEqual(5, entries.len);
    try testing.expectEqual(0, entries[0].value.array.len);
    try testing.expectEqualStrings("/data", entries[1].value.array[0].string);
    const mixed = entries[2].value.array;
    try testing.expectEqual(5, mixed.len);
    try testing.expectEqual(1, mixed[0].integer);
    try testing.expectEqual(2.5, mixed[1].float);
    try testing.expect(mixed[2].boolean);
    try testing.expectEqualStrings("x", mixed[3].string);
    try testing.expectEqualStrings("y", mixed[4].string);
    try testing.expectEqual(4, entries[3].line);
    try testing.expectEqual(2, entries[3].value.array.len);
    try testing.expectEqualStrings("/b", entries[3].value.array[1].string);
    try testing.expectEqual(9, entries[4].line);
}

test "errors inside arrays" {
    try expectFailure("a = [\n  \"/a\"\n", 3, "an array without its closing \"]\"");
    try expectFailure("a = [\"/a\" \"/b\"]", 1, "expected \",\" or \"]\"");
    try expectFailure("a = [\n1,\n,]", 3, "expected a value");
    try expectFailure("a = [\n\"/a\", 12x]", 2, "invalid value");
    try expectFailure("a = [1]\na = [2]", 2, "\"a\" is defined twice");
    try expectFailure("a = [1] b", 1, "unexpected text after the value");
}

test "TOML errors name the line" {
    try expectFailure("a = 1\na = 2", 2, "\"a\" is defined twice");
    try expectFailure("[t]\n[t]", 2, "table \"t\" is defined twice");
    try expectFailure("t = 1\n[t]", 2, "\"t\" is a key, not a table");
    try expectFailure("t = 1\n[t.u]", 2, "\"t\" is a key, not a table");
    try expectFailure("a.b = 1\na.b.c = 2", 2, "\"a.b\" is already defined");
    try expectFailure("a.b = 1\n[a]", 2, "table \"a\" is defined twice");
    try expectFailure("[x]\ny = 1\n[x.y]", 3, "\"x.y\" is a key, not a table");
    try expectFailure("n = 012", 1, "invalid value");
    try expectFailure("n = 9223372036854775808", 1, "invalid value");
    try expectFailure("n = 0x8000000000000000", 1, "invalid value");
    try expectFailure("n = 1__0", 1, "invalid value");
    try expectFailure("n = _1", 1, "invalid value");
    try expectFailure("n = 1_", 1, "invalid value");
    try expectFailure("n = -0x1", 1, "invalid value");
    try expectFailure("n = 1.", 1, "invalid value");
    try expectFailure("n = .5", 1, "invalid value");
    try expectFailure("n = 1e", 1, "invalid value");
    try expectFailure("b = True", 1, "invalid value");
    try expectFailure("x = 1 2", 1, "unexpected text after the value");
    try expectFailure("x = \"a\" b", 1, "unexpected text after the value");
    try expectFailure("x 1", 1, "expected \"=\"");
    try expectFailure("= 1", 1, "expected a key");
    try expectFailure("x =", 1, "expected a value");
    try expectFailure("[t", 1, "expected \"]\"");
    try expectFailure("[t] x", 1, "unexpected text");
    try expectFailure("s = \"open", 1, "closing quote");
    try expectFailure("s = 'open", 1, "closing quote");
    try expectFailure("s = \"\\q\"", 1, "unknown escape");
    try expectFailure("s = \"\\u12\"", 1, "hex digits");
    try expectFailure("s = \"\\uD800\"", 1, "no Unicode character");
    try expectFailure("s = \"\\U00110000\"", 1, "no Unicode character");
    try expectFailure("s = \"a\x01b\"", 1, "control character");
    try expectFailure("s = 'a\rb'", 1, "control character");
    try expectFailure("# \x7f", 1, "control character");
    try expectFailure("a = 1\nb = \"\xff\"", 2, "invalid UTF-8");
}

test "the column of an error" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var failure: Failure = .{};
    try testing.expectError(error.Syntax, parse(arena_state.allocator(), "key = {}", &failure));
    try testing.expectEqual(7, failure.column);
}

fn fuzzParse(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var failure: Failure = .{};
    _ = parse(arena_state.allocator(), input, &failure) catch |err| switch (err) {
        error.Syntax => {
            if (failure.line == 0 or failure.message.len == 0) return error.TestUnexpectedResult;
            return;
        },
        error.OutOfMemory => return err,
    };
}

test "fuzz: config files parse or fail with a position" {
    try testing.fuzz({}, fuzzParse, .{ .corpus = &.{
        "TimeZone = \"Europe/Berlin\"\ncheckpoint_threshold = \"64MiB\"\n",
        "# c\n[t]\na.b = 0x1F # x\n'q' = 'v'\n",
        "n = -1_000.5e+3\nb = true\ns = \"\\u00e9\\U0001F600\"\n",
        "[a.b]\n[a]\nc = inf\n",
        "x = [1]\n",
        "a = [\n  \"/a\", # c\n  '/b',\n]\nb = 2\n",
        "a = 1\na = 2\n",
    } });
}
