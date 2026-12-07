//! The line editor of the interactive shell (cli-shell spec, "Line editing
//! and history"): one line buffer with a cursor, editing keys, in-session
//! history and a full redraw after every key. It makes no system calls:
//! keys come from a `std.Io.Reader` and the screen is a `std.Io.Writer`;
//! `terminal.zig` puts the terminal into raw mode around each line.
const std = @import("std");
const shell = @import("shell.zig");
const session = @import("../session.zig");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Line = shell.Line;

/// History entries kept; older ones are dropped.
pub const max_history = 1000;

const Action = enum { none, left, right, home, end, up, down, delete };

pub const Editor = struct {
    gpa: std.mem.Allocator,
    /// UTF-8 bytes of the line being edited.
    buf: std.ArrayList(u8) = .empty,
    /// Byte offset; always at a character boundary. `buf` is always valid
    /// UTF-8, because `insert` replaces invalid input with U+FFFD.
    cursor: usize = 0,
    /// Owned lines, oldest first.
    history: std.ArrayList([]u8) = .empty,
    /// The history entry shown; `history.items.len` is the line being typed.
    index: usize = 0,
    /// The line being typed, kept while browsing the history.
    saved: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .gpa = gpa };
    }

    pub fn deinit(e: *Editor) void {
        for (e.history.items) |h| e.gpa.free(h);
        e.history.deinit(e.gpa);
        e.buf.deinit(e.gpa);
        e.saved.deinit(e.gpa);
    }

    /// Shows `prompt` and edits one line, reading keys from `in` and
    /// drawing on `out`, a terminal `width` columns wide. The returned line
    /// is valid until the next call.
    pub fn readLine(e: *Editor, in: *Reader, out: *Writer, prompt: []const u8, width: usize) shell.ReadError!Line {
        e.buf.clearRetainingCapacity();
        e.cursor = 0;
        e.index = e.history.items.len;
        e.saved.clearRetainingCapacity();
        try e.refresh(out, prompt, width);
        while (true) {
            const c = in.takeByte() catch {
                try out.writeAll("\r\n");
                try out.flush();
                return .eof;
            };
            var action: Action = .none;
            switch (c) {
                '\r', '\n' => {
                    try out.writeAll("\r\n");
                    try out.flush();
                    try e.addHistory(e.buf.items);
                    return .{ .line = e.buf.items };
                },
                0x03 => { // Ctrl-C
                    try out.writeAll("^C\r\n");
                    try out.flush();
                    return .interrupt;
                },
                0x04 => { // Ctrl-D
                    if (e.buf.items.len == 0) {
                        try out.writeAll("\r\n");
                        try out.flush();
                        return .eof;
                    }
                    action = .delete;
                },
                0x01 => action = .home, // Ctrl-A
                0x05 => action = .end, // Ctrl-E
                0x02 => action = .left, // Ctrl-B
                0x06 => action = .right, // Ctrl-F
                0x10 => action = .up, // Ctrl-P
                0x0e => action = .down, // Ctrl-N
                0x08, 0x7f => e.backspace(), // Ctrl-H, Backspace
                0x0b => e.buf.items.len = e.cursor, // Ctrl-K
                0x15 => { // Ctrl-U
                    e.remove(0, e.cursor);
                    e.cursor = 0;
                },
                0x17 => e.deleteWord(), // Ctrl-W
                0x0c => try out.writeAll("\x1b[H\x1b[2J"), // Ctrl-L
                0x1b => action = escape(in),
                else => if (c >= 0x20) try e.insert(in, c),
            }
            switch (action) {
                .none => {},
                .left => e.cursor = e.prevBoundary(e.cursor),
                .right => e.cursor = e.nextBoundary(e.cursor),
                .home => e.cursor = 0,
                .end => e.cursor = e.buf.items.len,
                .delete => if (e.cursor < e.buf.items.len) e.remove(e.cursor, e.nextBoundary(e.cursor)),
                .up => try e.historyUp(),
                .down => try e.historyDown(),
            }
            try e.refresh(out, prompt, width);
        }
    }

    /// Inserts the character starting with byte `c`, taking its UTF-8
    /// continuation bytes from `in`. Input that is not valid UTF-8 (a stray
    /// continuation byte, a cut-off or overlong sequence) is inserted as
    /// U+FFFD, so the buffer stays valid UTF-8.
    fn insert(e: *Editor, in: *Reader, c: u8) error{OutOfMemory}!void {
        var bytes: [4]u8 = .{ c, 0, 0, 0 };
        const n: usize = std.unicode.utf8ByteSequenceLength(c) catch 1;
        var len: usize = 1;
        while (len < n) : (len += 1) {
            const b = in.peekByte() catch break;
            if (!isContinuation(b)) break;
            bytes[len] = in.takeByte() catch break;
        }
        const char: []const u8 = if (std.unicode.utf8ValidateSlice(bytes[0..len])) bytes[0..len] else "\u{FFFD}";
        try e.buf.insertSlice(e.gpa, e.cursor, char);
        e.cursor += char.len;
    }

    fn backspace(e: *Editor) void {
        if (e.cursor == 0) return;
        const start = e.prevBoundary(e.cursor);
        e.remove(start, e.cursor);
        e.cursor = start;
    }

    /// Deletes spaces before the cursor, then the word before them.
    fn deleteWord(e: *Editor) void {
        var i = e.cursor;
        while (i > 0 and e.buf.items[i - 1] == ' ') i -= 1;
        while (i > 0 and e.buf.items[i - 1] != ' ') i -= 1;
        e.remove(i, e.cursor);
        e.cursor = i;
    }

    fn remove(e: *Editor, start: usize, end: usize) void {
        e.buf.replaceRangeAssumeCapacity(start, end - start, &.{});
    }

    fn prevBoundary(e: *const Editor, pos: usize) usize {
        if (pos == 0) return 0;
        var i = pos - 1;
        while (i > 0 and isContinuation(e.buf.items[i])) i -= 1;
        return i;
    }

    fn nextBoundary(e: *const Editor, pos: usize) usize {
        if (pos >= e.buf.items.len) return e.buf.items.len;
        var i = pos + 1;
        while (i < e.buf.items.len and isContinuation(e.buf.items[i])) i += 1;
        return i;
    }

    fn historyUp(e: *Editor) error{OutOfMemory}!void {
        if (e.index == 0) return;
        if (e.index == e.history.items.len) {
            e.saved.clearRetainingCapacity();
            try e.saved.appendSlice(e.gpa, e.buf.items);
        }
        e.index -= 1;
        try e.load(e.history.items[e.index]);
    }

    fn historyDown(e: *Editor) error{OutOfMemory}!void {
        if (e.index == e.history.items.len) return;
        e.index += 1;
        if (e.index == e.history.items.len) {
            try e.load(e.saved.items);
        } else {
            try e.load(e.history.items[e.index]);
        }
    }

    fn load(e: *Editor, text: []const u8) error{OutOfMemory}!void {
        e.buf.clearRetainingCapacity();
        try e.buf.appendSlice(e.gpa, text);
        e.cursor = e.buf.items.len;
    }

    fn addHistory(e: *Editor, line: []const u8) error{OutOfMemory}!void {
        if (line.len == 0) return;
        const items = e.history.items;
        if (items.len > 0 and std.mem.eql(u8, items[items.len - 1], line)) return;
        const copy = try e.gpa.dupe(u8, line);
        errdefer e.gpa.free(copy);
        try e.history.ensureUnusedCapacity(e.gpa, 1);
        if (items.len == max_history) e.gpa.free(e.history.orderedRemove(0));
        e.history.appendAssumeCapacity(copy);
    }

    /// Redraws prompt and line, scrolled horizontally so the cursor stays
    /// within `width` columns; every character counts as one column.
    fn refresh(e: *const Editor, out: *Writer, prompt: []const u8, width: usize) Writer.Error!void {
        const line = e.buf.items;
        const prompt_cols = countChars(prompt);
        const cols = @max(width, prompt_cols + 1);
        const pos = countChars(line[0..e.cursor]);
        const total = countChars(line);
        const first = if (prompt_cols + pos >= cols) prompt_cols + pos - cols + 1 else 0;
        const shown = @min(total - first, cols - prompt_cols);
        const from = charOffset(line, 0, first);
        const to = charOffset(line, from, shown);
        try out.writeAll("\r");
        try out.writeAll(prompt);
        try out.writeAll(line[from..to]);
        try out.writeAll("\x1b[0K\r");
        const column = prompt_cols + pos - first;
        if (column > 0) try out.print("\x1b[{d}C", .{column});
        try out.flush();
    }
};

/// Reads the rest of an escape sequence after ESC. Unknown sequences are
/// consumed and ignored; input ending inside one is left to the caller.
fn escape(in: *Reader) Action {
    const kind = in.takeByte() catch return .none;
    switch (kind) {
        '[' => {
            var number: usize = 0;
            var in_first = true;
            while (true) {
                const b = in.takeByte() catch return .none;
                switch (b) {
                    '0'...'9' => if (in_first) {
                        number = @min(number * 10 + (b - '0'), 1000);
                    },
                    ';' => in_first = false,
                    0x40...0x7e => return switch (b) {
                        'A' => .up,
                        'B' => .down,
                        'C' => .right,
                        'D' => .left,
                        'H' => .home,
                        'F' => .end,
                        '~' => switch (number) {
                            1, 7 => .home,
                            4, 8 => .end,
                            3 => .delete,
                            else => .none,
                        },
                        else => .none,
                    },
                    else => return .none,
                }
            }
        },
        'O' => {
            const b = in.takeByte() catch return .none;
            return switch (b) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                'H' => .home,
                'F' => .end,
                else => .none,
            };
        },
        else => return .none,
    }
}

fn isContinuation(b: u8) bool {
    return b & 0xc0 == 0x80;
}

/// Characters (code points) in valid UTF-8 `text`.
fn countChars(text: []const u8) usize {
    var n: usize = 0;
    for (text) |b| {
        if (!isContinuation(b)) n += 1;
    }
    return n;
}

/// The byte offset `chars` characters after `from`.
fn charOffset(text: []const u8, from: usize, chars: usize) usize {
    var i = from;
    var remaining = chars;
    while (remaining > 0 and i < text.len) : (remaining -= 1) {
        i += 1;
        while (i < text.len and isContinuation(text[i])) i += 1;
    }
    return i;
}

/// A `LineSource` over an editor and fixed streams (tests; the terminal
/// source in `terminal.zig` adds raw mode and the real width).
pub const Source = struct {
    editor: *Editor,
    in: *Reader,
    out: *Writer,
    width: usize = 80,

    pub fn source(s: *Source) shell.LineSource {
        return .{ .ctx = s, .readLineFn = readLineFn };
    }

    fn readLineFn(ctx: *anyopaque, prompt: []const u8) shell.ReadError!Line {
        const s: *Source = @ptrCast(@alignCast(ctx));
        return s.editor.readLine(s.in, s.out, prompt, s.width);
    }
};

// Tests ------------------------------------------------------------------

const testing = std.testing;

const left = "\x1b[D";
const right = "\x1b[C";
const up = "\x1b[A";
const down = "\x1b[B";
const enter = "\r";
const backspace_key = "\x7f";

/// `key` repeated `n` times.
fn times(comptime key: []const u8, comptime n: usize) []const u8 {
    comptime var s: []const u8 = "";
    inline for (0..n) |_| s = s ++ key;
    return s;
}

/// Feeds `keys` to a fresh editor and returns the lines it produced,
/// joined by `|`; `^C` and `EOF` stand for interrupt and end of input.
fn lines(keys: []const u8) ![]u8 {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed(keys);
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    var result: Writer.Allocating = .init(testing.allocator);
    errdefer result.deinit();
    var first = true;
    while (true) {
        const l = try e.readLine(&in, &screen.writer, "> ", 80);
        if (!first) try result.writer.writeByte('|');
        first = false;
        switch (l) {
            .line => |text| try result.writer.writeAll(text),
            .interrupt => try result.writer.writeAll("^C"),
            .eof => {
                try result.writer.writeAll("EOF");
                return result.toOwnedSlice();
            },
        }
    }
}

fn expectLines(keys: []const u8, expected: []const u8) !void {
    const got = try lines(keys);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

/// Runs the shell on an editor fed with `keys` and returns stdout.
fn shellOutput(keys: []const u8) ![]u8 {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed(keys);
    var out: Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var src: Source = .{ .editor = &e, .in = &in, .out = &out.writer };
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    _ = try shell.run(testing.allocator, &db, src.source(), .csv, &out.writer, &err.writer);
    return out.toOwnedSlice();
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn count(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

test "insert and delete in the middle of a line" {
    const out = try shellOutput("SELECT 13 AS x" ++ (comptime times(left, 5)) ++ backspace_key ++ "2" ++ enter ++ ";" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "x\n12\n"));
}

test "kill to the start and end of the line" {
    const out = try shellOutput("SELECT 1 AS a;\x15SELECT 2 AS b;\x01\x0bSELECT 3 AS c;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "c\n3\n"));
    try testing.expect(!contains(out, "a\n1\n"));
    try testing.expect(!contains(out, "b\n2\n"));
}

test "delete a word" {
    const out = try shellOutput("SELECT 1 AS wrong\x17a;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "a\n1\n"));
}

test "recall a line from history" {
    const out = try shellOutput("SELECT 1 AS a;" ++ enter ++ up ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(2, count(out, "a\n1\n"));
}

test "Down returns to the line being typed" {
    const out = try shellOutput("SELECT 1 AS a;" ++ enter ++ "SELECT 2 AS b;" ++ up ++ down ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(1, count(out, "a\n1\n"));
    try testing.expectEqual(1, count(out, "b\n2\n"));
}

test "multi-byte characters" {
    const out = try shellOutput("SELECT 'hé' AS s;" ++ (comptime times(left, 7)) ++ backspace_key ++ "e" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "s\nhe\n"));
}

test "cursor keys in both escape forms" {
    try expectLines("bc\x1b[Ha" ++ enter, "abc|EOF");
    try expectLines("bc\x1bOHa" ++ enter, "abc|EOF");
    try expectLines("bc\x1b[1~a" ++ enter, "abc|EOF");
    try expectLines("bc\x1b[7~a" ++ enter, "abc|EOF");
    try expectLines("ab\x01\x1b[Fc" ++ enter, "abc|EOF");
    try expectLines("ab\x01\x1bOFc" ++ enter, "abc|EOF");
    try expectLines("ab\x01\x1b[4~c" ++ enter, "abc|EOF");
    try expectLines("ab\x01\x1b[8~c" ++ enter, "abc|EOF");
    try expectLines("ab\x01\x05c" ++ enter, "abc|EOF");
    try expectLines("ac\x02b" ++ enter, "abc|EOF");
    try expectLines("ac\x1bODb" ++ enter, "abc|EOF");
    try expectLines("bc\x01\x06\x02a" ++ enter, "abc|EOF");
    try expectLines("ac" ++ left ++ left ++ right ++ "b" ++ enter, "abc|EOF");
    try expectLines("ab" ++ (comptime times(left, 5)) ++ (comptime times(right, 5)) ++ "c" ++ enter, "abc|EOF");
    // Modifiers (Ctrl-Left is ESC [1;5D) are read as the plain key.
    try expectLines("ac\x1b[1;5Db" ++ enter, "abc|EOF");
}

test "deleting keys" {
    try expectLines("abx\x08c" ++ enter, "abc|EOF");
    try expectLines("abxc" ++ left ++ backspace_key ++ enter, "abc|EOF");
    try expectLines("axbc\x01\x06\x1b[3~" ++ enter, "abc|EOF");
    try expectLines("axbc\x01\x06\x04" ++ enter, "abc|EOF");
    try expectLines("abc\x1b[3~\x04" ++ enter, "abc|EOF");
    try expectLines(backspace_key ++ "abc" ++ enter, "abc|EOF");
    try expectLines("abcxyz" ++ (comptime times(left, 3)) ++ "\x0b" ++ enter, "abc|EOF");
    try expectLines("xyzabc" ++ (comptime times(left, 3)) ++ "\x15" ++ enter, "abc|EOF");
    try expectLines("one two  \x17\x17" ++ enter, "|EOF");
    try expectLines("one two  \x17" ++ enter, "one |EOF");
}

test "history keys" {
    // Ctrl-P / Ctrl-N like Up / Down; Up at the oldest entry stays there.
    try expectLines("a" ++ enter ++ "b" ++ enter ++ "\x10\x10\x10\x0e" ++ enter, "a|b|b|EOF");
    // Down without browsing does nothing; an edited recalled line is entered as edited.
    try expectLines("a" ++ enter ++ "x" ++ down ++ enter ++ up ++ up ++ "b" ++ enter, "a|x|ab|EOF");
    // Empty lines and repeats are not added.
    try expectLines("a" ++ enter ++ enter ++ "a" ++ enter ++ up ++ up ++ enter, "a||a|a|EOF");
}

test "history keeps the latest entries" {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    var keys: Writer.Allocating = .init(testing.allocator);
    defer keys.deinit();
    for (0..max_history + 5) |i| try keys.writer.print("{d}\r", .{i});
    var in: Reader = .fixed(keys.written());
    for (0..max_history + 5) |_| _ = try e.readLine(&in, &screen.writer, "> ", 80);
    try testing.expectEqual(max_history, e.history.items.len);
    try testing.expectEqualStrings("5", e.history.items[0]);
    try testing.expectEqualStrings("1004", e.history.items[max_history - 1]);
}

test "Ctrl-C, Ctrl-D and end of input" {
    try expectLines("abc\x03def" ++ enter, "^C|def|EOF");
    try expectLines("\x04", "EOF");
    try expectLines("abc", "EOF");
    try expectLines("abc\x1b[", "EOF");
}

test "unknown keys and sequences are ignored" {
    try expectLines("a\x1b[2~\x1b[99Zb\x1bxc\x1bOZ\x09\x00d" ++ enter, "abcd|EOF");
}

test "pasted lines arrive one by one" {
    try expectLines("SELECT 1\rAS a;\r", "SELECT 1|AS a;|EOF");
    try expectLines("a\nb\n", "a|b|EOF");
}

test "invalid UTF-8 becomes U+FFFD" {
    try expectLines("a\xffb" ++ enter, "a\u{FFFD}b|EOF");
    try expectLines("a\xffb" ++ left ++ backspace_key ++ enter, "ab|EOF");
    // A stray continuation byte, then a sequence cut off by a plain character.
    try expectLines("\x80\xe2\x82x" ++ enter, "\u{FFFD}\u{FFFD}x|EOF");
    try expectLines("\x80\x01_" ++ enter, "_\u{FFFD}|EOF");
    // Overlong encoding of "/".
    try expectLines("\xc0\xaf" ++ enter, "\u{FFFD}|EOF");
}

/// The screen output of the last redraw after typing `keys`.
fn lastRedraw(keys: []const u8, width: usize) ![]u8 {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed(keys);
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    _ = try e.readLine(&in, &screen.writer, "> ", width);
    const all = screen.written();
    // Drop the final line break of end of input, then take the last redraw.
    const body = all[0 .. all.len - 2];
    const start = std.mem.lastIndexOf(u8, body, "\r> ").?;
    return testing.allocator.dupe(u8, body[start..]);
}

fn expectRedraw(keys: []const u8, width: usize, expected: []const u8) !void {
    const got = try lastRedraw(keys, width);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "redraw puts the cursor in its column" {
    try expectRedraw("", 80, "\r> \x1b[0K\r\x1b[2C");
    try expectRedraw("abc", 80, "\r> abc\x1b[0K\r\x1b[5C");
    try expectRedraw("abc" ++ left, 80, "\r> abc\x1b[0K\r\x1b[4C");
    try expectRedraw("hé" ++ left, 80, "\r> hé\x1b[0K\r\x1b[3C");
}

test "long lines scroll horizontally" {
    try expectRedraw("abcdefghijkl", 10, "\r> fghijkl\x1b[0K\r\x1b[9C");
    try expectRedraw("abcdefghijkl\x01", 10, "\r> abcdefgh\x1b[0K\r\x1b[2C");
    try expectRedraw("abcdefghijkl" ++ (comptime times(left, 3)), 10, "\r> cdefghij\x1b[0K\r\x1b[9C");
    // A terminal narrower than the prompt still shows the cursor.
    try expectRedraw("abc", 1, "\r> \x1b[0K\r\x1b[2C");
}

test "Ctrl-L clears the screen and redraws" {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed("ab\x0c");
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    _ = try e.readLine(&in, &screen.writer, "> ", 80);
    try testing.expect(contains(screen.written(), "\x1b[H\x1b[2J\r> ab\x1b[0K\r\x1b[4C"));
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed(input);
    var screen: Writer.Discarding = .init(&.{});
    while (true) {
        const l = try e.readLine(&in, &screen.writer, "> ", 20);
        try expectValid(&e);
        if (l == .eof) break;
    }
    // Keys leave a valid buffer and the cursor on a character boundary:
    // replay 4 prefixes of the input, which end the runs at different keys
    // (more prefixes make long fuzz runs impractically slow).
    var e2: Editor = .init(testing.allocator);
    defer e2.deinit();
    for (1..5) |k| {
        var in2: Reader = .fixed(input[0 .. input.len * k / 4]);
        while (true) {
            const l = try e2.readLine(&in2, &screen.writer, "> ", 20);
            try expectValid(&e2);
            if (l == .eof) break;
        }
    }
}

fn expectValid(e: *const Editor) !void {
    const c = e.cursor;
    try testing.expect(c <= e.buf.items.len);
    try testing.expect(std.unicode.utf8ValidateSlice(e.buf.items));
    try testing.expect(c == e.buf.items.len or !isContinuation(e.buf.items[c]));
}

test "fuzz: editing arbitrary keys never panics or leaks" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        "SELECT 1\x1b[D\x1b[D\x7fx\r",
        "a\rb\r\x1b[A\x1b[A\x1b[B\x0b\x15\x17\r",
        "h\xc3\xa9\xe2\x82\xac\x1b[D\x7f\x1b[3~\xff\x80\r",
        "\x1b[1;5C\x1bOH\x1b[4~\x04\x03\x0c",
    } });
}
