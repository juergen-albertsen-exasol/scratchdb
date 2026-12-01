//! The terminal under the interactive shell: whether line editing is
//! possible, raw mode while a line is edited, and the terminal width. This
//! is the only file in `src/cli/` with platform code: termios on macOS and
//! Linux, the console API on Windows (in virtual-terminal mode the console
//! sends the same escape sequences, so the editor has no Windows branch).
const std = @import("std");
const builtin = @import("builtin");
const shell = @import("shell.zig");
const editor = @import("editor.zig");
const posix = std.posix;
const File = std.Io.File;

const is_windows = builtin.os.tag == .windows;

/// Whether a terminal of type `term` (the `TERM` environment variable) can
/// edit lines. On Windows the console always can.
pub fn editingSupported(windows: bool, term: ?[]const u8) bool {
    if (windows) return true;
    const t = term orelse return false;
    if (t.len == 0) return false;
    for ([_][]const u8{ "dumb", "cons25", "emacs" }) |unsupported| {
        if (std.ascii.eqlIgnoreCase(t, unsupported)) return false;
    }
    return true;
}

/// Terminal state saved while a line is edited in raw mode.
const Saved = if (is_windows) struct {
    in_mode: u32,
    out_mode: u32,
    in_cp: u32,
    out_cp: u32,
} else posix.termios;

pub const Terminal = struct {
    io: std.Io,
    stdin: File,
    stdout: File,
    saved: ?Saved = null,

    /// Puts the terminal into raw mode; `restore` undoes it.
    pub fn enterRaw(t: *Terminal) error{NotATerminal}!void {
        if (t.saved != null) return;
        if (is_windows) {
            var in_mode: u32 = 0;
            var out_mode: u32 = 0;
            if (win.GetConsoleMode(t.stdin.handle, &in_mode) == 0) return error.NotATerminal;
            if (win.GetConsoleMode(t.stdout.handle, &out_mode) == 0) return error.NotATerminal;
            const saved: Saved = .{ .in_mode = in_mode, .out_mode = out_mode, .in_cp = win.GetConsoleCP(), .out_cp = win.GetConsoleOutputCP() };
            const raw_in = (in_mode & ~@as(u32, win.ENABLE_PROCESSED_INPUT | win.ENABLE_LINE_INPUT | win.ENABLE_ECHO_INPUT)) | win.ENABLE_VIRTUAL_TERMINAL_INPUT;
            if (win.SetConsoleMode(t.stdin.handle, raw_in) == 0) return error.NotATerminal;
            if (win.SetConsoleMode(t.stdout.handle, out_mode | win.ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) {
                _ = win.SetConsoleMode(t.stdin.handle, in_mode);
                return error.NotATerminal;
            }
            _ = win.SetConsoleCP(win.CP_UTF8);
            _ = win.SetConsoleOutputCP(win.CP_UTF8);
            t.saved = saved;
        } else {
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
            posix.tcsetattr(t.stdin.handle, .FLUSH, raw) catch return error.NotATerminal;
            t.saved = saved;
        }
    }

    pub fn restore(t: *Terminal) void {
        const saved = t.saved orelse return;
        t.saved = null;
        if (is_windows) {
            _ = win.SetConsoleMode(t.stdin.handle, saved.in_mode);
            _ = win.SetConsoleMode(t.stdout.handle, saved.out_mode);
            _ = win.SetConsoleCP(saved.in_cp);
            _ = win.SetConsoleOutputCP(saved.out_cp);
        } else {
            posix.tcsetattr(t.stdin.handle, .FLUSH, saved) catch {};
        }
    }

    /// Columns of the terminal; 80 when unknown.
    pub fn width(t: *Terminal) usize {
        const fallback = 80;
        if (is_windows) {
            var info: win.CONSOLE_SCREEN_BUFFER_INFO = undefined;
            if (win.GetConsoleScreenBufferInfo(t.stdout.handle, &info) == 0) return fallback;
            const cols = @as(i32, info.srWindow.Right) - info.srWindow.Left + 1;
            return if (cols > 0) @intCast(cols) else fallback;
        } else {
            var size: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
            const result = t.io.operate(.{ .device_io_control = .{
                .file = t.stdout,
                .code = posix.T.IOCGWINSZ,
                .arg = &size,
            } }) catch return fallback;
            if (result.device_io_control < 0 or size.col == 0) return fallback;
            return size.col;
        }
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
        const editing = (try stdout.isTty(io)) and editingSupported(is_windows, term);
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

/// The Windows console functions std does not export.
const win = struct {
    const HANDLE = std.os.windows.HANDLE;
    const BOOL = i32;

    const ENABLE_PROCESSED_INPUT: u32 = 0x0001;
    const ENABLE_LINE_INPUT: u32 = 0x0002;
    const ENABLE_ECHO_INPUT: u32 = 0x0004;
    const ENABLE_VIRTUAL_TERMINAL_INPUT: u32 = 0x0200;
    const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004;
    const CP_UTF8: u32 = 65001;

    const COORD = extern struct { X: i16, Y: i16 };
    const SMALL_RECT = extern struct { Left: i16, Top: i16, Right: i16, Bottom: i16 };
    const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
        dwSize: COORD,
        dwCursorPosition: COORD,
        wAttributes: u16,
        srWindow: SMALL_RECT,
        dwMaximumWindowSize: COORD,
    };

    extern "kernel32" fn GetConsoleMode(console: HANDLE, mode: *u32) callconv(.winapi) BOOL;
    extern "kernel32" fn SetConsoleMode(console: HANDLE, mode: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn GetConsoleCP() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleCP(code_page: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleOutputCP(code_page: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn GetConsoleScreenBufferInfo(console: HANDLE, info: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) BOOL;
};

test "line editing needs a capable terminal" {
    try std.testing.expect(!editingSupported(false, null));
    try std.testing.expect(!editingSupported(false, ""));
    try std.testing.expect(!editingSupported(false, "dumb"));
    try std.testing.expect(!editingSupported(false, "cons25"));
    try std.testing.expect(!editingSupported(false, "emacs"));
    try std.testing.expect(editingSupported(false, "xterm-256color"));
    try std.testing.expect(editingSupported(false, "screen"));
    try std.testing.expect(editingSupported(true, null));
}
