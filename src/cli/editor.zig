//! The line editor of the interactive shell (cli-shell spec, "Line editing
//! and history"; change multi-line-editor): one buffer holds the whole
//! statement over its lines, Enter hands it to the shell once it is
//! finished (`shell.finished`) and inserts a line break before, long lines
//! wrap onto the next screen row, characters take their display width
//! (`types.width`), and the history keeps whole statements for the session.
//! It makes no system calls: keys come from a `std.Io.Reader` and the
//! screen is a `std.Io.Writer`; `terminal.zig` puts the terminal into raw
//! mode around each statement.
const std = @import("std");
const shell = @import("shell.zig");
const session = @import("../session.zig");
const types = @import("../types.zig");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Line = shell.Line;

/// History entries kept; older ones are dropped.
pub const max_history = 1000;

/// Whether a buffer is finished, so Enter hands it to the shell.
pub const Finished = *const fn (gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool;

const Action = enum { none, left, right, home, end, up, down, delete, newline };

/// A place on the screen: the row counted from the statement's first row,
/// and the column.
const Pos = struct { row: usize, col: usize };

/// The prompts and the terminal width a statement is drawn with.
const View = struct {
    prompt: []const u8,
    /// Columns of `prompt` and of the continuation prompt.
    first: usize,
    cont: usize,
    /// Columns of a screen row.
    cols: usize,

    fn init(prompt: []const u8, width: usize) View {
        const first = types.width.of(prompt);
        const cont = types.width.of(shell.continuation_prompt);
        // Room for a wide character after either prompt, however narrow
        // the terminal says it is.
        return .{ .prompt = prompt, .first = first, .cont = cont, .cols = @max(width, @max(first, cont) + 2) };
    }
};

/// Walks the buffer character by character, giving each byte offset its
/// place on the screen (design D2 of multi-line-editor): a line starts
/// after its prompt, a character that does not fit on the row starts the
/// next one, and a place at the end of a full row belongs to the next row.
const Layout = struct {
    text: []const u8,
    view: View,
    /// Offset of the next character.
    i: usize = 0,
    pos: Pos,

    fn init(text: []const u8, view: View) Layout {
        return .{ .text = text, .view = view, .pos = .{ .row = 0, .col = view.first } };
    }

    /// Moves to the next row when the character at `i` (or the end) does
    /// not fit on this one; returns whether it did. A zero-width character
    /// stays with the one before it.
    fn settle(l: *Layout) bool {
        const wrap = if (l.i >= l.text.len or l.text[l.i] == '\n')
            l.pos.col >= l.view.cols
        else blk: {
            const w = charWidth(l.text, l.i);
            break :blk w > 0 and l.pos.col + w > l.view.cols;
        };
        if (wrap) l.pos = .{ .row = l.pos.row + 1, .col = 0 };
        return wrap;
    }

    /// Steps over the character at `i` (`i < text.len`), after `settle`.
    fn step(l: *Layout) void {
        if (l.text[l.i] == '\n') {
            l.pos = .{ .row = l.pos.row + 1, .col = l.view.cont };
            l.i += 1;
        } else {
            l.pos.col += charWidth(l.text, l.i);
            l.i += types.utf8.next(l.text, l.i).len;
        }
    }
};

pub const Editor = struct {
    gpa: std.mem.Allocator,
    /// UTF-8 bytes of the statement being edited, lines separated by `\n`.
    buf: std.ArrayList(u8) = .empty,
    /// Byte offset; always at a character boundary. `buf` is always valid
    /// UTF-8, because `insert` replaces invalid input with U+FFFD.
    cursor: usize = 0,
    /// Owned statements, oldest first.
    history: std.ArrayList([]u8) = .empty,
    /// The history entry shown; `history.items.len` is the buffer being typed.
    index: usize = 0,
    /// The buffer being typed, kept while browsing the history.
    saved: std.ArrayList(u8) = .empty,
    finished: Finished = shell.finished,
    /// Where the last redraw left the cursor, and where the buffer ends.
    drawn: Pos = .{ .row = 0, .col = 0 },
    end: Pos = .{ .row = 0, .col = 0 },

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .gpa = gpa };
    }

    pub fn deinit(e: *Editor) void {
        for (e.history.items) |h| e.gpa.free(h);
        e.history.deinit(e.gpa);
        e.buf.deinit(e.gpa);
        e.saved.deinit(e.gpa);
    }

    /// Shows `prompt` and edits one statement, reading keys from `in` and
    /// drawing on `out`, a terminal `width` columns wide; further lines get
    /// the continuation prompt. The returned text (lines separated by
    /// `\n`) is valid until the next call.
    pub fn readLine(e: *Editor, in: *Reader, out: *Writer, prompt: []const u8, width: usize) shell.ReadError!Line {
        e.buf.clearRetainingCapacity();
        e.cursor = 0;
        e.index = e.history.items.len;
        e.saved.clearRetainingCapacity();
        e.drawn = .{ .row = 0, .col = 0 };
        const view: View = .init(prompt, width);
        try e.refresh(out, view);
        while (true) {
            const c = in.takeByte() catch {
                try e.leave(out, "\r\n");
                return .eof;
            };
            var action: Action = .none;
            switch (c) {
                '\r' => {
                    if (try e.finished(e.gpa, e.buf.items)) {
                        try e.leave(out, "\r\n");
                        try e.addHistory(e.buf.items);
                        return .{ .line = e.buf.items };
                    }
                    action = .newline;
                },
                '\n' => action = .newline, // Ctrl-J
                0x03 => { // Ctrl-C
                    try e.leave(out, "^C\r\n");
                    return .interrupt;
                },
                0x04 => { // Ctrl-D
                    const text = e.buf.items;
                    if (text.len == 0 or (e.cursor == text.len and text[text.len - 1] == '\n')) {
                        try e.leave(out, "\r\n");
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
                0x0b => e.killToEnd(), // Ctrl-K
                0x15 => e.killToStart(), // Ctrl-U
                0x17 => e.deleteWord(), // Ctrl-W
                0x0c => { // Ctrl-L
                    try out.writeAll("\x1b[H\x1b[2J");
                    e.drawn = .{ .row = 0, .col = 0 };
                },
                0x1b => action = escape(in),
                else => if (c >= 0x20) try e.insert(in, c),
            }
            switch (action) {
                .none => {},
                .left => e.cursor = e.prevUnit(e.cursor),
                .right => e.cursor = e.nextUnit(e.cursor),
                .home => e.cursor = e.lineStart(e.cursor),
                .end => e.cursor = e.lineEnd(e.cursor),
                .delete => if (e.cursor < e.buf.items.len) e.remove(e.cursor, e.nextUnit(e.cursor)),
                .up => {
                    const at = e.place(view, e.cursor);
                    if (at.row == 0) {
                        try e.historyUp();
                    } else {
                        e.cursor = e.offsetAt(view, at.row - 1, at.col);
                    }
                },
                .down => {
                    const at = e.place(view, e.cursor);
                    if (at.row >= e.place(view, e.buf.items.len).row) {
                        try e.historyDown();
                    } else {
                        e.cursor = e.offsetAt(view, at.row + 1, at.col);
                    }
                },
                .newline => {
                    try e.buf.insert(e.gpa, e.cursor, '\n');
                    e.cursor += 1;
                },
            }
            try e.refresh(out, view);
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
        const start = e.prevUnit(e.cursor);
        e.remove(start, e.cursor);
        e.cursor = start;
    }

    /// Deletes to the end of the cursor's line, or the line break at its end.
    fn killToEnd(e: *Editor) void {
        const end = e.lineEnd(e.cursor);
        if (end > e.cursor) {
            e.remove(e.cursor, end);
        } else if (end < e.buf.items.len) {
            e.remove(end, end + 1);
        }
    }

    /// Deletes to the start of the cursor's line, or the line break before it.
    fn killToStart(e: *Editor) void {
        const start = e.lineStart(e.cursor);
        if (start < e.cursor) {
            e.remove(start, e.cursor);
            e.cursor = start;
        } else if (start > 0) {
            e.remove(start - 1, start);
            e.cursor = start - 1;
        }
    }

    /// Deletes blanks and line breaks before the cursor, then the word
    /// before them.
    fn deleteWord(e: *Editor) void {
        const text = e.buf.items;
        var i = e.cursor;
        while (i > 0 and isBlank(text[i - 1])) i -= 1;
        while (i > 0 and !isBlank(text[i - 1])) i -= 1;
        e.remove(i, e.cursor);
        e.cursor = i;
    }

    fn remove(e: *Editor, start: usize, end: usize) void {
        e.buf.replaceRangeAssumeCapacity(start, end - start, &.{});
    }

    /// The start of the character before `pos`, together with the
    /// zero-width characters that follow it (a letter and its accents move
    /// and are deleted as one unit; a line break never joins one).
    fn prevUnit(e: *const Editor, pos: usize) usize {
        const text = e.buf.items;
        if (pos == 0) return 0;
        var i = prevChar(text, pos);
        while (i > 0 and text[i - 1] != '\n' and text[i] != '\n' and charWidth(text, i) == 0) i = prevChar(text, i);
        return i;
    }

    /// The end of the unit that starts at `pos` (see `prevUnit`).
    fn nextUnit(e: *const Editor, pos: usize) usize {
        const text = e.buf.items;
        if (pos >= text.len) return text.len;
        if (text[pos] == '\n') return pos + 1;
        var i = pos + types.utf8.next(text, pos).len;
        while (i < text.len and text[i] != '\n' and charWidth(text, i) == 0) i += types.utf8.next(text, i).len;
        return i;
    }

    fn lineStart(e: *const Editor, pos: usize) usize {
        const start = std.mem.lastIndexOfScalar(u8, e.buf.items[0..pos], '\n') orelse return 0;
        return start + 1;
    }

    fn lineEnd(e: *const Editor, pos: usize) usize {
        return std.mem.indexOfScalarPos(u8, e.buf.items, pos, '\n') orelse e.buf.items.len;
    }

    /// Where the character at `target` (or the end) is drawn.
    fn place(e: *const Editor, view: View, target: usize) Pos {
        var l: Layout = .init(e.buf.items, view);
        while (l.i < target) {
            _ = l.settle();
            l.step();
        }
        _ = l.settle();
        return l.pos;
    }

    /// The offset on screen row `row` whose column is the largest not
    /// beyond `col`; the row's first offset when every one lies beyond it.
    fn offsetAt(e: *const Editor, view: View, row: usize, col: usize) usize {
        var l: Layout = .init(e.buf.items, view);
        var first: ?usize = null;
        var best: ?usize = null;
        while (true) {
            _ = l.settle();
            if (l.pos.row > row) break;
            if (l.pos.row == row) {
                if (first == null) first = l.i;
                if (l.pos.col <= col) best = l.i;
            }
            if (l.i >= l.text.len) break;
            l.step();
        }
        return best orelse first orelse e.buf.items.len;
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

    fn addHistory(e: *Editor, text: []const u8) error{OutOfMemory}!void {
        if (text.len == 0) return;
        const items = e.history.items;
        if (items.len > 0 and std.mem.eql(u8, items[items.len - 1], text)) return;
        const copy = try e.gpa.dupe(u8, text);
        errdefer e.gpa.free(copy);
        try e.history.ensureUnusedCapacity(e.gpa, 1);
        if (items.len == max_history) e.gpa.free(e.history.orderedRemove(0));
        e.history.appendAssumeCapacity(copy);
    }

    /// Redraws prompt and buffer (design D3 of multi-line-editor): up to the
    /// statement's first row, clear to the end of the screen, every row
    /// written with its own line break, then the cursor moved into place.
    fn refresh(e: *Editor, out: *Writer, view: View) Writer.Error!void {
        const text = e.buf.items;
        if (e.drawn.row > 0) try out.print("\x1b[{d}A", .{e.drawn.row});
        try out.writeAll("\r\x1b[J");
        try out.writeAll(view.prompt);
        var l: Layout = .init(text, view);
        var cursor = l.pos;
        while (true) {
            if (l.settle()) try out.writeAll("\r\n");
            if (l.i == e.cursor) cursor = l.pos;
            if (l.i >= text.len) break;
            if (text[l.i] == '\n') {
                try out.writeAll("\r\n" ++ shell.continuation_prompt);
            } else {
                try out.writeAll(text[l.i..][0..types.utf8.next(text, l.i).len]);
            }
            l.step();
        }
        e.end = l.pos;
        if (e.end.row > cursor.row) try out.print("\x1b[{d}A", .{e.end.row - cursor.row});
        try out.writeAll("\r");
        if (cursor.col > 0) try out.print("\x1b[{d}C", .{cursor.col});
        e.drawn = cursor;
        try out.flush();
    }

    /// Moves the cursor to the end of the buffer, so what comes next shows
    /// below the statement, and writes `text`.
    fn leave(e: *Editor, out: *Writer, text: []const u8) Writer.Error!void {
        if (e.end.row > e.drawn.row) try out.print("\x1b[{d}B", .{e.end.row - e.drawn.row});
        try out.writeAll("\r");
        if (e.end.col > 0) try out.print("\x1b[{d}C", .{e.end.col});
        try out.writeAll(text);
        try out.flush();
    }
};

/// Reads the rest of an escape sequence after ESC. Unknown sequences are
/// consumed and ignored; input ending inside one is left to the caller.
fn escape(in: *Reader) Action {
    const kind = in.takeByte() catch return .none;
    switch (kind) {
        '\r', '\n' => return .newline, // Alt-Enter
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

fn isBlank(b: u8) bool {
    return b == ' ' or b == '\n';
}

/// The start of the character before `pos` (`pos > 0`).
fn prevChar(text: []const u8, pos: usize) usize {
    var i = pos - 1;
    while (i > 0 and isContinuation(text[i])) i -= 1;
    return i;
}

/// Display columns of the character at `i`.
fn charWidth(text: []const u8, i: usize) usize {
    const c = types.utf8.next(text, i);
    return if (c.cp) |cp| types.width.codepoint(cp) else 1;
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
const end_key = "\x1b[F";
const home_key = "\x1b[H";
const enter = "\r";
const alt_enter = "\x1b\r";
const ctrl_j = "\n";
const backspace_key = "\x7f";

/// `key` repeated `n` times.
fn times(comptime key: []const u8, comptime n: usize) []const u8 {
    comptime var s: []const u8 = "";
    inline for (0..n) |_| s = s ++ key;
    return s;
}

/// Every buffer is finished: Enter hands over each line, as the editor of
/// step 1.2 did, for tests of single keys.
fn always(_: std.mem.Allocator, _: []const u8) error{OutOfMemory}!bool {
    return true;
}

/// Feeds `keys` to a fresh editor and returns the buffers it produced,
/// joined by `|`; `^C` and `EOF` stand for interrupt and end of input.
fn buffers(keys: []const u8, finished: Finished) ![]u8 {
    var e: Editor = .init(testing.allocator);
    e.finished = finished;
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

/// `buffers` with every buffer finished.
fn expectLines(keys: []const u8, expected: []const u8) !void {
    const got = try buffers(keys, always);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

/// `buffers` with the shell's test of finished statements.
fn expectBuffers(keys: []const u8, expected: []const u8) !void {
    const got = try buffers(keys, shell.finished);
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
    const out = try shellOutput("SELECT 13 AS x" ++ (comptime times(left, 5)) ++ backspace_key ++ "2" ++ end_key ++ ";" ++ enter);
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

test "recall a statement from history" {
    const out = try shellOutput("SELECT 1 AS a;" ++ enter ++ up ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(2, count(out, "a\n1\n"));
}

test "Down returns to the buffer being typed" {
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

test "with line editing, a buffer runs when it is finished" {
    const out = try shellOutput("SELECT 1 AS a; SELECT 2" ++ enter ++ "AS b;" ++ enter);
    defer testing.allocator.free(out);
    const cont = std.mem.indexOf(u8, out, shell.continuation_prompt) orelse return error.TestUnexpectedResult;
    const a = std.mem.indexOf(u8, out, "a\n1\n") orelse return error.TestUnexpectedResult;
    const b = std.mem.indexOf(u8, out, "b\n2\n") orelse return error.TestUnexpectedResult;
    try testing.expect(cont < a);
    try testing.expect(a < b);
}

test "edit an earlier line of the statement" {
    const out = try shellOutput("SELECT 1 AS a," ++ enter ++ "2 AS b;" ++ up ++ end_key ++ (comptime times(backspace_key, 2)) ++ "x," ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, shell.continuation_prompt));
    try testing.expect(contains(out, "x,b\n1,2\n"));
}

test "Enter runs a finished statement wherever the cursor is" {
    const out = try shellOutput("SELECT 1" ++ alt_enter ++ "AS a;\x01" ++ up ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "a\n1\n"));
}

test "line breaks on request" {
    const out = try shellOutput("SELECT 'x" ++ ctrl_j ++ "y' AS s;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "s\n\"x\ny\"\n"));
    // Alt-Enter and Ctrl-J insert a line break even into a finished buffer.
    try expectBuffers("a;\x01" ++ ctrl_j ++ enter, "\na;|EOF");
    try expectBuffers("a;\x01" ++ alt_enter ++ enter, "\na;|EOF");
    try expectBuffers("a;\x01\x1b\n" ++ enter, "\na;|EOF");
}

test "a statement is one history entry" {
    const out = try shellOutput("SELECT 1" ++ enter ++ "AS a;" ++ enter ++ "SELECT 2 AS b;" ++ enter ++ up ++ up ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(2, count(out, "a\n1\n"));
    try testing.expectEqual(1, count(out, "b\n2\n"));
    try expectBuffers("SELECT 1" ++ enter ++ "AS a;" ++ enter ++ up ++ enter, "SELECT 1\nAS a;|SELECT 1\nAS a;|EOF");
}

test "Up moves between lines before reaching the history" {
    const out = try shellOutput("SELECT 7 AS a;" ++ enter ++ "SELECT 1" ++ enter ++ "AS b;" ++ up ++ up ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(2, count(out, "a\n7\n"));
    try testing.expect(!contains(out, "b\n"));
    // A recalled statement shows with the cursor at its end: Up walks up
    // its rows first, then reaches the entry before it.
    try expectBuffers("x;" ++ enter ++ "SELECT 1" ++ enter ++ "AS a;" ++ enter ++ up ++ up ++ up ++ enter, "x;|SELECT 1\nAS a;|x;|EOF");
    // Down from the first row moves to the second (to its start: column 4
    // lies inside the continuation prompt), not into the history.
    try expectBuffers("x;" ++ enter ++ "ab" ++ enter ++ "cd" ++ up ++ down ++ "e" ++ end_key ++ ";" ++ enter, "x;|ab\necd;|EOF");
}

test "joining lines" {
    const out = try shellOutput("SELECT 1" ++ enter ++ "AS a;" ++ home_key ++ backspace_key ++ " " ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "a\n1\n"));
    // Delete at a line's end, Ctrl-K at its end and Ctrl-U at its start
    // delete the line break.
    try expectBuffers("SELECT 1" ++ enter ++ "AS a;" ++ up ++ "\x05\x1b[3~" ++ enter, "SELECT 1AS a;|EOF");
    try expectBuffers("SELECT 1" ++ enter ++ "AS a;" ++ up ++ "\x05\x0b" ++ enter, "SELECT 1AS a;|EOF");
    try expectBuffers("SELECT 1" ++ enter ++ "AS a;\x01\x15" ++ enter, "SELECT 1AS a;|EOF");
    // Ctrl-K and Ctrl-U inside a line keep the other lines.
    try expectBuffers("SELECT 1" ++ enter ++ "AS a;xyz" ++ (comptime times(left, 3)) ++ "\x0b" ++ enter, "SELECT 1\nAS a;|EOF");
    try expectBuffers("SELECT 1" ++ enter ++ "xyzAS a;" ++ (comptime times(left, 5)) ++ "\x15" ++ enter, "SELECT 1\nAS a;|EOF");
    // Ctrl-W takes line breaks before the word too.
    try expectBuffers("a; b" ++ enter ++ "\x17" ++ enter, "a; |EOF");
}

test "Ctrl-C discards the whole buffer" {
    const out = try shellOutput("SELECT 1" ++ enter ++ "AS a\x03SELECT 2 AS b;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(!contains(out, "a\n1\n"));
    try testing.expect(contains(out, "b\n2\n"));
}

test "Ctrl-D ends input on an empty last line, deletes elsewhere" {
    try expectBuffers("SELECT 1" ++ enter ++ "\x04", "EOF");
    try expectBuffers("SELECT 1" ++ enter ++ "x\x01\x04;" ++ enter, "SELECT 1\n;|EOF");
    // On a non-empty last line it deletes (nothing at the end).
    try expectBuffers("SELECT 1;\x04" ++ enter, "SELECT 1;|EOF");
}

test "what Enter hands over" {
    // A meta command and an empty buffer are finished.
    try expectBuffers(".help" ++ enter ++ enter ++ "  -- note" ++ enter, ".help||  -- note|EOF");
    // Pasted statements, their lines separated by CR, arrive one by one.
    try expectBuffers("SELECT 1;\rSELECT 2;\r", "SELECT 1;|SELECT 2;|EOF");
    try expectBuffers("SELECT 1\rAS a;\r", "SELECT 1\nAS a;|EOF");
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
    // Left and Right cross line breaks.
    try expectBuffers("a" ++ enter ++ "b;" ++ (comptime times(left, 3)) ++ "x" ++ right ++ right ++ "y" ++ enter, "ax\nby;|EOF");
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

test "a letter and its combining marks are one unit" {
    try expectLines("ae\u{301}" ++ backspace_key ++ enter, "a|EOF");
    try expectLines("e\u{301}\u{302}" ++ left ++ "x" ++ enter, "xe\u{301}\u{302}|EOF");
    try expectLines("e\u{301}b\x01\x1b[3~" ++ enter, "b|EOF");
    try expectLines("e\u{301}b\x01" ++ right ++ "x" ++ enter, "e\u{301}xb|EOF");
    // A mark at the start of a line stands alone.
    try expectBuffers("a" ++ enter ++ "\u{301}b;" ++ (comptime times(left, 3)) ++ backspace_key ++ enter, "a\u{301}b;|EOF");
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
    e.finished = always;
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

test "invalid UTF-8 becomes U+FFFD" {
    try expectLines("a\xffb" ++ enter, "a\u{FFFD}b|EOF");
    try expectLines("a\xffb" ++ left ++ backspace_key ++ enter, "ab|EOF");
    // A stray continuation byte, then a sequence cut off by a plain character.
    try expectLines("\x80\xe2\x82x" ++ enter, "\u{FFFD}\u{FFFD}x|EOF");
    try expectLines("\x80\x01_" ++ enter, "_\u{FFFD}|EOF");
    // Overlong encoding of "/".
    try expectLines("\xc0\xaf" ++ enter, "\u{FFFD}|EOF");
}

/// The screen output of the last redraw after typing `keys` after
/// `prompt` on a terminal `width` columns wide.
fn lastRedraw(keys: []const u8, prompt: []const u8, width: usize) ![]u8 {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed(keys);
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    _ = try e.readLine(&in, &screen.writer, prompt, width);
    const all = screen.written();
    const start = std.mem.lastIndexOf(u8, all, "\r\x1b[J") orelse return error.TestUnexpectedResult;
    return testing.allocator.dupe(u8, redrawOf(all[start..]));
}

/// The first redraw in `s` (which starts with one): up to and including the
/// cursor move that ends it.
fn redrawOf(s: []const u8) []const u8 {
    // A redraw ends with `\r`, optionally followed by `ESC [ n C`, after
    // the last written row; anything after that belongs to `leave`.
    var i: usize = 4; // past "\r\x1b[J"
    var last_cr: usize = s.len;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\r' and (i + 1 >= s.len or s[i + 1] != '\n')) {
            last_cr = i;
            break;
        }
    }
    var j = last_cr + 1;
    if (j + 1 < s.len and s[j] == 0x1b and s[j + 1] == '[') {
        j += 2;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        if (j < s.len and s[j] == 'C') j += 1 else j = last_cr + 1;
    }
    return s[0..@min(j, s.len)];
}

fn expectRedraw(keys: []const u8, prompt: []const u8, width: usize, expected: []const u8) !void {
    const got = try lastRedraw(keys, prompt, width);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "redraw puts the cursor in its column" {
    try expectRedraw("", "> ", 80, "\r\x1b[J> \r\x1b[2C");
    try expectRedraw("abc", "> ", 80, "\r\x1b[J> abc\r\x1b[5C");
    try expectRedraw("abc" ++ left, "> ", 80, "\r\x1b[J> abc\r\x1b[4C");
    try expectRedraw("hé" ++ left, "> ", 80, "\r\x1b[J> hé\r\x1b[3C");
}

test "long lines wrap" {
    try expectRedraw("SELECT 123456789 AS x", shell.prompt, 20, "\r\x1b[Jscratchdb> SELECT 12\r\n3456789 AS x\r\x1b[12C");
    try expectRedraw("abcdefghijkl", "> ", 10, "\r\x1b[J> abcdefgh\r\nijkl\r\x1b[4C");
    try expectRedraw("abcdefghijkl\x01", "> ", 10, "\r\x1b[J> abcdefgh\r\nijkl\x1b[1A\r\x1b[2C");
    // A row filled exactly, the cursor at its end: on the next row.
    try expectRedraw("abcdefgh", "> ", 10, "\r\x1b[J> abcdefgh\r\n\r");
    // A terminal narrower than the prompts is drawn as if wide enough for
    // them and a wide character.
    try expectRedraw("abc", "> ", 1, "\r\x1b[J> abc\r\x1b[5C");
}

test "wide characters take two columns" {
    try expectRedraw("漢字" ++ left, shell.prompt, 80, "\r\x1b[Jscratchdb> 漢字\r\x1b[13C");
    try expectRedraw("e\u{301}x" ++ left, shell.prompt, 80, "\r\x1b[Jscratchdb> e\u{301}x\r\x1b[12C");
}

test "a wide character that does not fit starts the next row" {
    try expectRedraw("abcdefgh漢", shell.prompt, 20, "\r\x1b[Jscratchdb> abcdefgh\r\n漢\r\x1b[2C");
}

test "a statement of two lines with the cursor on the first" {
    try expectRedraw("ab" ++ enter ++ "cd" ++ up, "> ", 80, "\r\x1b[J> ab\r\n" ++ shell.continuation_prompt ++ "cd\x1b[1A\r\x1b[4C");
}

test "Up and Down keep the column across rows" {
    // On a 10-column terminal "> abcdefgh" and "ijkl" are two rows; Up
    // from after "ij" (column 2) lands on column 2 of the first row, right
    // after the prompt, and Down from there returns to column 2 of the
    // second row (before "k", since "x" moved the rest).
    var e: Editor = .init(testing.allocator);
    e.finished = always;
    defer e.deinit();
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    var in: Reader = .fixed("abcdefghijkl" ++ left ++ left ++ up ++ "x" ++ down ++ "y" ++ enter);
    const l = try e.readLine(&in, &screen.writer, "> ", 10);
    try testing.expectEqualStrings("xabcdefghijykl", l.line);
}

test "Ctrl-L clears the screen and redraws" {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed("ab\x0c");
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    _ = try e.readLine(&in, &screen.writer, "> ", 80);
    try testing.expect(contains(screen.written(), "\x1b[H\x1b[2J\r\x1b[J> ab\r\x1b[4C"));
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
        "SELECT 1\rAS a\n\x1b\r\x1b[A\x1b[A\x05\x0b\x01\x15;\r",
        "abcdefghijklmnopqrstuvwxyz\xe6\xbc\xa2\xe5\xad\x97e\xcc\x81\x1b[A\x1b[B\x1b[D\x7f\r",
    } });
}
