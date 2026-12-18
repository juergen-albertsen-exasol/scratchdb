//! The terminal under the interactive shell: whether line editing is
//! possible, raw mode while a line is edited, and the terminal width. This
//! is the only file in `src/cli/` with platform code: termios on macOS and
//! Linux.
const std = @import("std");
const shell = @import("shell.zig");
const editor = @import("editor.zig");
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
/// mode cannot be entered) plain lines.
pub const Interactive = struct {
    terminal: Terminal,
    editing: bool,
    editor: editor.Editor,
    plain: shell.PlainReader,
    in: *std.Io.Reader,
    out: *std.Io.Writer,

    /// Returns null when stdin is not a terminal. `term` is the value of
    /// the `TERM` environment variable.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, in: *std.Io.Reader, out: *std.Io.Writer, term: ?[]const u8) std.Io.Cancelable!?Interactive {
        const stdin = File.stdin();
        const stdout = File.stdout();
        if (!try stdin.isTty(io)) return null;
        const editing = (try stdout.isTty(io)) and editingSupported(term);
        return .{
            .terminal = .{ .io = io, .stdin = stdin, .stdout = stdout },
            .editing = editing,
            .editor = .init(gpa),
            .plain = .{ .gpa = gpa, .in = in, .out = out },
            .in = in,
            .out = out,
        };
    }

    pub fn deinit(i: *Interactive) void {
        i.terminal.restore();
        i.editor.deinit();
        i.plain.deinit();
    }

    pub fn source(i: *Interactive) shell.LineSource {
        return .{ .ctx = i, .readLineFn = readLine };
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
        i.terminal.enterRaw() catch return i.plain.source().readLine(prompt);
        // Raw mode only while editing, so results print with the
        // terminal's normal output processing.
        defer i.terminal.restore();
        return i.editor.readLine(i.in, i.out, prompt, i.terminal.width());
    }
};

test "line editing needs a capable terminal" {
    try std.testing.expect(!editingSupported(null));
    try std.testing.expect(!editingSupported(""));
    try std.testing.expect(!editingSupported("dumb"));
    try std.testing.expect(!editingSupported("cons25"));
    try std.testing.expect(!editingSupported("emacs"));
    try std.testing.expect(editingSupported("xterm-256color"));
    try std.testing.expect(editingSupported("screen"));
}
