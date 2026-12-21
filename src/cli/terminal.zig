//! The terminal under the interactive shell: whether line editing is
//! possible, raw mode while a line is edited, and the terminal width. This
//! is the only file in `src/cli/` with platform code: termios on macOS and
//! Linux.
const std = @import("std");
const shell = @import("shell.zig");
const editor = @import("editor.zig");
const history = @import("history.zig");
const complete = @import("complete.zig");
const posix = std.posix;
const File = std.Io.File;

/// Whether a terminal of type `term` (the `TERM` environment variable) can
/// edit lines.
pub fn editingSupported(term: ?[]const u8) bool {
    const t = term orelse return false;
    if (t.len == 0) return false;
    for ([_][]const u8{ "dumb", "cons25", "emacs" }) |unsupported| {
        if (std.ascii.eqlIgnoreCase(t, unsupported)) return false;
    }
    return true;
}

/// Whether the editor colors statements (cli-shell spec, "Syntax
/// highlighting"; design D3 of syntax-highlighting): unless `no_color`, the
/// `NO_COLOR` environment variable, is set and not empty.
pub fn colorsWanted(no_color: ?[]const u8) bool {
    const v = no_color orelse return true;
    return v.len == 0;
}

/// Terminal state saved while a line is edited in raw mode.
const Saved = posix.termios;

pub const Terminal = struct {
    io: std.Io,
    stdin: File,
    stdout: File,
    saved: ?Saved = null,

    /// Puts the terminal into raw mode; `restore` undoes it.
    pub fn enterRaw(t: *Terminal) error{NotATerminal}!void {
        if (t.saved != null) return;
        const saved = posix.tcgetattr(t.stdin.handle) catch return error.NotATerminal;
        var raw = saved;
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        raw.cc[@backingInt(posix.V.MIN)] = 1;
        raw.cc[@backingInt(posix.V.TIME)] = 0;
        // DRAIN, not FLUSH: FLUSH discards input that has arrived but is
        // not read yet, which cuts a pasted statement off after its first
        // lines.
        posix.tcsetattr(t.stdin.handle, .DRAIN, raw) catch return error.NotATerminal;
        t.saved = saved;
    }

    pub fn restore(t: *Terminal) void {
        const saved = t.saved orelse return;
        t.saved = null;
        posix.tcsetattr(t.stdin.handle, .DRAIN, saved) catch {};
    }

    /// Columns of the terminal; 80 when unknown.
    pub fn width(t: *Terminal) usize {
        const fallback = 80;
        var size: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const result = t.io.operate(.{ .device_io_control = .{
            .file = t.stdout,
            .code = posix.T.IOCGWINSZ,
            .arg = &size,
        } }) catch return fallback;
        if (result.device_io_control < 0 or size.col == 0) return fallback;
        return size.col;
    }
};

/// What the shell reads lines from when stdin is a terminal: the line
/// editor in raw mode when the terminal supports it, otherwise (or when raw
/// mode cannot be entered) plain lines. The editor's history is loaded
/// from the history file at the first line it edits and saved there
/// (design D1 of saved-history).
pub const Interactive = struct {
    terminal: Terminal,
    editing: bool,
    editor: editor.Editor,
    file: history.File,
    loaded: bool = false,
    /// Tab completion's names, read through the shell's runner.
    names: complete.Names = undefined,
    plain: shell.PlainReader,
    in: *std.Io.Reader,
    out: *std.Io.Writer,

    /// Where the history file is and where its warnings go.
    pub const History = struct {
        /// `HOME` and `SCRATCHDB_HISTORY`.
        home: ?[]const u8 = null,
        variable: ?[]const u8 = null,
        warn: *std.Io.Writer,
    };

    /// Returns null when stdin is not a terminal. `term` and `no_color` are
    /// the values of the `TERM` and `NO_COLOR` environment variables.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, in: *std.Io.Reader, out: *std.Io.Writer, term: ?[]const u8, no_color: ?[]const u8, hist: History) (std.Io.Cancelable || error{OutOfMemory})!?Interactive {
        const stdin = File.stdin();
        const stdout = File.stdout();
        if (!try stdin.isTty(io)) return null;
        const editing = (try stdout.isTty(io)) and editingSupported(term);
        var e: editor.Editor = .init(gpa);
        e.colors = colorsWanted(no_color);
        return .{
            .terminal = .{ .io = io, .stdin = stdin, .stdout = stdout },
            .editing = editing,
            .editor = e,
            .file = .init(gpa, io, try history.pathOf(gpa, hist.home, hist.variable), hist.warn),
            .plain = .{ .gpa = gpa, .in = in, .out = out },
            .in = in,
            .out = out,
        };
    }

    pub fn deinit(i: *Interactive) void {
        i.terminal.restore();
        i.editor.deinit();
        i.file.deinit();
        i.plain.deinit();
    }

    pub fn source(i: *Interactive) shell.LineSource {
        return .{ .ctx = i, .readLineFn = readLine, .attachFn = attach };
    }

    fn attach(ctx: *anyopaque, runner: shell.Runner) void {
        const i: *Interactive = @ptrCast(@alignCast(ctx));
        i.names = .{ .runner = runner };
        i.editor.completer = i.names.completer();
    }

    /// Reads a password: echo off, the terminal's own line editing kept
    /// (design D7 of cli-client-mode).
    pub fn secretSource(i: *Interactive) shell.SecretSource {
        return .{ .ctx = i, .readFn = readSecret };
    }

    fn readSecret(ctx: *anyopaque, prompt: []const u8) shell.ReadError!?[]const u8 {
        const i: *Interactive = @ptrCast(@alignCast(ctx));
        const saved = posix.tcgetattr(i.terminal.stdin.handle) catch null;
        if (saved) |old| {
            var quiet = old;
            quiet.lflag.ECHO = false;
            posix.tcsetattr(i.terminal.stdin.handle, .DRAIN, quiet) catch {};
        }
        defer if (saved) |old| posix.tcsetattr(i.terminal.stdin.handle, .DRAIN, old) catch {};
        const read = try i.plain.source().readLine(prompt);
        // The line break the terminal did not echo.
        try i.out.writeByte('\n');
        try i.out.flush();
        return switch (read) {
            .line => |text| text,
            .eof, .interrupt => null,
        };
    }

    fn readLine(ctx: *anyopaque, prompt: []const u8) shell.ReadError!shell.Line {
        const i: *Interactive = @ptrCast(@alignCast(ctx));
        if (!i.editing) return i.plain.source().readLine(prompt);
        if (!i.loaded) {
            i.loaded = true;
            try connect(&i.editor, &i.file);
            i.file.flushWarning();
        }
        i.terminal.enterRaw() catch return i.plain.source().readLine(prompt);
        // Raw mode only while editing, so results and warnings print with
        // the terminal's normal output processing.
        defer {
            i.terminal.restore();
            i.file.flushWarning();
        }
        return i.editor.readLine(i.in, i.out, prompt, i.terminal.width());
    }
};

/// Loads the history file into `e`'s history and makes it the editor's
/// store. `file` must stay where it is while `e` edits.
pub fn connect(e: *editor.Editor, file: *history.File) error{OutOfMemory}!void {
    const entries = try file.load();
    defer file.gpa.free(entries);
    e.adopt(entries) catch |err| {
        for (entries) |entry| file.gpa.free(entry);
        return err;
    };
    e.store = .{ .ctx = file, .addFn = addToFile };
}

fn addToFile(ctx: *anyopaque, text: []const u8) error{OutOfMemory}!void {
    const file: *history.File = @ptrCast(@alignCast(ctx));
    return file.append(text);
}

test "NO_COLOR turns highlighting off" {
    try std.testing.expect(colorsWanted(null));
    try std.testing.expect(colorsWanted(""));
    try std.testing.expect(!colorsWanted("1"));
    try std.testing.expect(!colorsWanted("no"));
}

test "line editing needs a capable terminal" {
    try std.testing.expect(!editingSupported(null));
    try std.testing.expect(!editingSupported(""));
    try std.testing.expect(!editingSupported("dumb"));
    try std.testing.expect(!editingSupported("cons25"));
    try std.testing.expect(!editingSupported("emacs"));
    try std.testing.expect(editingSupported("xterm-256color"));
    try std.testing.expect(editingSupported("screen"));
}

// History file through the editor (cli-shell spec, "History file") ---------

const testing = std.testing;
const session = @import("../session.zig");

/// Runs a shell session on an editor connected to the history file
/// `where` (null: none), fed with `keys`, and returns stdout (CSV).
fn historySession(where: ?history.Where, keys: []const u8, warn: *std.Io.Writer) ![]u8 {
    var file: history.File = .init(testing.allocator, testing.io, where, warn);
    defer file.deinit();
    var e: editor.Editor = .init(testing.allocator);
    defer e.deinit();
    try connect(&e, &file);
    var in: std.Io.Reader = .fixed(keys);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var src: editor.Source = .{ .editor = &e, .in = &in, .out = &out.writer };
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    _ = try shell.run(testing.allocator, &db, src.source(), .csv, &out.writer, &err.writer);
    file.flushWarning();
    return out.toOwnedSlice();
}

const HistoryDir = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,

    fn init() !HistoryDir {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator) };
    }

    fn deinit(h: *HistoryDir) void {
        testing.allocator.free(h.root);
        h.tmp.cleanup();
    }

    /// The default file with `HOME` set to this directory.
    fn home(h: *const HistoryDir) !?history.Where {
        return history.pathOf(testing.allocator, h.root, null);
    }

    fn read(h: *const HistoryDir, name: []const u8) ![]u8 {
        return h.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
    }
};

fn expectHas(haystack: []const u8, needle: []const u8, n: usize) !void {
    try testing.expectEqual(n, std.mem.count(u8, haystack, needle));
}

test "statements survive the session" {
    var h: HistoryDir = try .init();
    defer h.deinit();
    var warn: std.Io.Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    const first = try historySession(try h.home(), "SELECT 1 AS a;\r", &warn.writer);
    defer testing.allocator.free(first);
    const second = try historySession(try h.home(), "\x1b[A\r", &warn.writer);
    defer testing.allocator.free(second);
    try expectHas(second, "a\n1\n", 1);
    const text = try h.read(".scratchdb/history");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("SELECT 1 AS a;\n", text);
    try testing.expectEqualStrings("", warn.written());
}

test "a multi-line statement is one line of the file" {
    var h: HistoryDir = try .init();
    defer h.deinit();
    var warn: std.Io.Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    const first = try historySession(try h.home(), "SELECT 'a\\b\nc' AS s;\r", &warn.writer);
    defer testing.allocator.free(first);
    const text = try h.read(".scratchdb/history");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("SELECT 'a\\\\b\\nc' AS s;\n", text);
    const second = try historySession(try h.home(), "\x1b[A\r", &warn.writer);
    defer testing.allocator.free(second);
    try expectHas(second, "s\n\"a\\b\nc\"\n", 1);
}

test "SCRATCHDB_HISTORY names the file or turns it off" {
    var h: HistoryDir = try .init();
    defer h.deinit();
    var warn: std.Io.Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    const path = try std.fs.path.join(testing.allocator, &.{ h.root, "h.txt" });
    defer testing.allocator.free(path);
    const named = try historySession(try history.pathOf(testing.allocator, "/nonexistent", path), "SELECT 1;\r", &warn.writer);
    defer testing.allocator.free(named);
    const text = try h.read("h.txt");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("SELECT 1;\n", text);
    // Empty: no file, nothing created under HOME.
    try testing.expectEqual(null, try history.pathOf(testing.allocator, h.root, ""));
    const off = try historySession(try history.pathOf(testing.allocator, h.root, ""), "SELECT 2;\r", &warn.writer);
    defer testing.allocator.free(off);
    try testing.expectError(error.FileNotFound, h.tmp.dir.statFile(testing.io, ".scratchdb", .{}));
    try testing.expectEqualStrings("", warn.written());
}

test "statements with secrets are not saved" {
    var h: HistoryDir = try .init();
    defer h.deinit();
    var warn: std.Io.Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    const out = try historySession(try h.home(), "create user bob with password 'x';\rCREATE OR REPLACE SECRET s (TYPE s3);\rSELECT 'password' AS p;\r", &warn.writer);
    defer testing.allocator.free(out);
    const text = try h.read(".scratchdb/history");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("SELECT 'password' AS p;\n", text);
}

test "a history file that cannot be written warns once" {
    var h: HistoryDir = try .init();
    defer h.deinit();
    var warn: std.Io.Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    const path = try std.fs.path.join(testing.allocator, &.{ h.root, "missing", "h" });
    defer testing.allocator.free(path);
    const out = try historySession(try history.pathOf(testing.allocator, null, path), "SELECT 1 AS a;\rSELECT 2 AS b;\r", &warn.writer);
    defer testing.allocator.free(out);
    try expectHas(out, "a\n1\n", 1);
    try expectHas(out, "b\n2\n", 1);
    try expectHas(warn.written(), "\n", 1);
    try testing.expect(std.mem.startsWith(u8, warn.written(), "warning: history file "));
    try testing.expect(std.mem.indexOf(u8, warn.written(), path) != null);
}
