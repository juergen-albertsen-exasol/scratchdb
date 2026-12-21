//! The interactive shell (cli-shell spec, "Interactive shell"): start-up
//! line, prompts, input collected across lines until a statement ends with
//! `;`, meta commands, Ctrl-C and Ctrl-D. Lines come from a `LineSource`
//! (the line editor, the plain reader, or a script in tests), so the loop
//! itself makes no system calls.
const std = @import("std");
const session = @import("../session.zig");
const output = @import("output.zig");
const root = @import("../root.zig");
const Writer = std.Io.Writer;

pub const prompt = "scratchdb> ";
pub const continuation_prompt = "     -> ";

pub const help =
    \\.help     show this help
    \\.quit     exit the shell (Ctrl-D does the same)
    \\
    \\Statements end with ";" and may span several lines; Ctrl-C discards
    \\the statement being typed, Ctrl-R searches earlier statements, Tab
    \\completes keywords and names. Statements are kept in
    \\~/.scratchdb/history unless typed with a leading space.
    \\Everything that inspects or changes the database is SQL: SHOW TABLES,
    \\DESCRIBE <table>, SHOW ALL.
    \\
;

/// One read from a line source.
pub const Line = union(enum) {
    /// The text of the line without its line break; valid until the next read.
    line: []const u8,
    /// Ctrl-C: discard the input.
    interrupt,
    /// End of input (Ctrl-D).
    eof,
};

pub const ReadError = error{ OutOfMemory, WriteFailed };

pub const LineSource = struct {
    ctx: *anyopaque,
    /// Shows `prompt` and reads one line.
    readLineFn: *const fn (ctx: *anyopaque, prompt: []const u8) ReadError!Line,
    /// Gets the runner of the shell's statements before the first line
    /// is read: Tab completion reads names through it (design D7 of
    /// tab-completion).
    attachFn: ?*const fn (ctx: *anyopaque, runner: Runner) void = null,

    pub fn readLine(s: LineSource, p: []const u8) ReadError!Line {
        return s.readLineFn(s.ctx, p);
    }

    pub fn attach(s: LineSource, runner: Runner) void {
        if (s.attachFn) |f| f(s.ctx, runner);
    }
};

/// Shows a prompt and reads one line without echoing it (a password;
/// design D7 of cli-client-mode); null at end of input. The line is valid
/// until the next read.
pub const SecretSource = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, prompt: []const u8) ReadError!?[]const u8,

    pub fn read(s: SecretSource, text: []const u8) ReadError!?[]const u8 {
        return s.readFn(s.ctx, text);
    }
};

/// Reads lines without editing: the terminal's own line discipline (or no
/// terminal at all) handles echo and Backspace.
pub const PlainReader = struct {
    gpa: std.mem.Allocator,
    in: *std.Io.Reader,
    out: *Writer,
    buf: std.ArrayList(u8) = .empty,

    pub fn deinit(p: *PlainReader) void {
        p.buf.deinit(p.gpa);
    }

    pub fn source(p: *PlainReader) LineSource {
        return .{ .ctx = p, .readLineFn = readLine };
    }

    fn readLine(ctx: *anyopaque, text: []const u8) ReadError!Line {
        const p: *PlainReader = @ptrCast(@alignCast(ctx));
        try p.out.writeAll(text);
        try p.out.flush();
        p.buf.clearRetainingCapacity();
        while (true) {
            const byte = p.in.takeByte() catch {
                if (p.buf.items.len == 0) return .eof;
                break;
            };
            if (byte == '\n') break;
            try p.buf.append(p.gpa, byte);
        }
        if (std.mem.endsWith(u8, p.buf.items, "\r")) p.buf.items.len -= 1;
        return .{ .line = p.buf.items };
    }
};

/// Whether the line editor's buffer `text` is finished, so Enter hands it
/// to the shell (cli-shell spec, "Line editing and history"; design D1 of
/// multi-line-editor): a meta command (first non-blank character `.`), or
/// nothing but blanks and comments after its last complete statement, the
/// test `runWith` uses to drop what follows the statements it ran.
pub fn finished(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool {
    const start = std.mem.trimStart(u8, text, blanks);
    if (start.len > 0 and start[0] == '.') return true;
    const end = session.completeScript(text);
    const statements = try session.splitScript(gpa, std.mem.trimStart(u8, text[end..], blanks));
    defer gpa.free(statements);
    return statements.len == 0;
}

const blanks = " \t\r\n";

/// What runs the statements: a session of the CLI's own database, or the
/// client of a server (design D6 of cli-client-mode).
pub const Runner = struct {
    ctx: *anyopaque,
    executeFn: *const fn (ctx: *anyopaque, text: []const u8) error{OutOfMemory}!session.Outcome,

    pub fn execute(r: Runner, text: []const u8) error{OutOfMemory}!session.Outcome {
        return r.executeFn(r.ctx, text);
    }

    /// Statements run in `s`.
    pub fn local(s: *session.Session) Runner {
        return .{ .ctx = s, .executeFn = executeLocal };
    }

    fn executeLocal(ctx: *anyopaque, text: []const u8) error{OutOfMemory}!session.Outcome {
        const s: *session.Session = @ptrCast(@alignCast(ctx));
        return s.execute(text);
    }
};

/// Runs the shell until `.quit` or end of input and returns the exit code
/// (always 0: failed statements do not end an interactive session).
/// `db` is opened by the caller (`openDatabase` in `run.zig`).
pub fn run(gpa: std.mem.Allocator, db: *session.Database, lines: LineSource, format: output.Format, out: *Writer, err: *Writer) !u8 {
    var s = db.session();
    defer s.deinit();
    return runWith(gpa, .local(&s), null, lines, format, out, err);
}

/// `run` over `runner`; `connected` (a server's `grpc://` address in
/// client mode) is named in the first line.
pub fn runWith(gpa: std.mem.Allocator, runner: Runner, connected: ?[]const u8, lines: LineSource, format: output.Format, out: *Writer, err: *Writer) !u8 {
    if (connected) |uri| {
        try out.print("scratchdb {s} (connected to {s})\nEnter \".help\" for usage hints.\n", .{ root.version, uri });
    } else {
        try out.print("scratchdb {s}\nEnter \".help\" for usage hints.\n", .{root.version});
    }

    lines.attach(runner);
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(gpa);
    while (true) {
        try out.flush();
        try err.flush();
        const read = try lines.readLine(if (pending.items.len == 0) prompt else continuation_prompt);
        const line = switch (read) {
            .eof => return 0,
            .interrupt => {
                pending.clearRetainingCapacity();
                continue;
            },
            .line => |text| text,
        };

        if (pending.items.len == 0) {
            const trimmed = std.mem.trim(u8, line, blanks);
            if (trimmed.len > 0 and trimmed[0] == '.') {
                if (std.mem.eql(u8, trimmed, ".quit")) return 0;
                if (std.mem.eql(u8, trimmed, ".help")) {
                    try out.writeAll(help);
                } else {
                    try err.print("unknown command \"{s}\"; enter \".help\" for the list of commands\n", .{trimmed});
                }
                continue;
            }
        } else {
            try pending.append(gpa, '\n');
        }
        try pending.appendSlice(gpa, line);

        const end = session.completeScript(pending.items);
        if (end > 0) try runStatements(gpa, runner, pending.items[0..end], format, out, err);

        // Keep what follows the last complete statement, unless it holds
        // nothing but blanks and comments.
        const rest = std.mem.trimStart(u8, pending.items[end..], blanks);
        const statements = try session.splitScript(gpa, rest);
        const empty = statements.len == 0;
        gpa.free(statements);
        if (empty) {
            pending.clearRetainingCapacity();
        } else {
            std.mem.copyForwards(u8, pending.items, rest);
            pending.items.len = rest.len;
        }
    }
}

/// Runs the statements of `text` in order; stops at the first failure.
fn runStatements(gpa: std.mem.Allocator, runner: Runner, text: []const u8, format: output.Format, out: *Writer, err: *Writer) !void {
    const statements = try session.splitScript(gpa, text);
    defer gpa.free(statements);
    for (statements) |statement| {
        var outcome = try runner.execute(statement.text(text));
        defer outcome.deinit();
        switch (outcome) {
            .failure => |*f| {
                try err.print("{f}\n", .{f});
                return;
            },
            .result => |*r| {
                if (!output.prints(r)) continue;
                try output.write(gpa, out, r, format);
                try out.writeByte('\n');
            },
        }
    }
}

// Tests ------------------------------------------------------------------

const testing = std.testing;

/// Replays a fixed list of reads and writes each prompt to `out`, so tests
/// see prompts and output in order.
pub const Script = struct {
    reads: []const Line,
    out: *Writer,
    next: usize = 0,

    pub fn source(sc: *Script) LineSource {
        return .{ .ctx = sc, .readLineFn = readLine };
    }

    fn readLine(ctx: *anyopaque, p: []const u8) ReadError!Line {
        const sc: *Script = @ptrCast(@alignCast(ctx));
        try sc.out.writeAll(p);
        if (sc.next == sc.reads.len) return .eof;
        sc.next += 1;
        return sc.reads[sc.next - 1];
    }
};

const Session = struct {
    code: u8,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,

    fn deinit(r: *Session) void {
        r.out.deinit();
        r.err.deinit();
    }

    /// stdout after the start-up lines.
    fn shown(r: *Session) []const u8 {
        const all = r.out.written();
        const second = std.mem.indexOfScalar(u8, all, '\n').? + 1;
        const third = std.mem.indexOfScalarPos(u8, all, second, '\n').? + 1;
        return all[third..];
    }
};

/// `run` over a database in memory.
fn runInMemory(lines: LineSource, format: output.Format, out: *Writer, err: *Writer) !u8 {
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    return run(testing.allocator, &db, lines, format, out, err);
}

fn runScript(reads: []const Line, format: output.Format) !Session {
    var r: Session = .{ .code = 0, .out = .init(testing.allocator), .err = .init(testing.allocator) };
    errdefer r.deinit();
    var sc: Script = .{ .reads = reads, .out = &r.out.writer };
    r.code = try runInMemory(sc.source(), format, &r.out.writer, &r.err.writer);
    return r;
}

fn l(text: []const u8) Line {
    return .{ .line = text };
}

fn expectShown(reads: []const Line, format: output.Format, expected: []const u8) !void {
    var r = try runScript(reads, format);
    defer r.deinit();
    try testing.expectEqualStrings(expected, r.shown());
    try testing.expectEqual(0, r.code);
}

test "start-up line" {
    var r = try runScript(&.{}, .csv);
    defer r.deinit();
    try testing.expectEqualStrings("scratchdb " ++ root.version ++ "\nEnter \".help\" for usage hints.\nscratchdb> ", r.out.written());
    try testing.expectEqual(0, r.code);
}

test "single-line statement" {
    try expectShown(&.{l("SELECT 1 AS a;")}, .csv, "scratchdb> a\n1\n\nscratchdb> ");
}

test "multi-line statement" {
    try expectShown(&.{ l("SELECT 1"), l("AS a;") }, .csv, "scratchdb>      -> a\n1\n\nscratchdb> ");
}

test "semicolon inside a string continues the statement" {
    try expectShown(&.{ l("SELECT 'x;"), l("y' AS s;") }, .csv, "scratchdb>      -> s\n\"x;\ny\"\n\nscratchdb> ");
}

test "several statements on one line" {
    try expectShown(&.{l("SELECT 1 AS a; SELECT 2 AS b;")}, .csv, "scratchdb> a\n1\n\nb\n2\n\nscratchdb> ");
}

test "text after the last semicolon starts the next statement" {
    try expectShown(&.{ l("SELECT 1 AS a; SELECT 2"), l("AS b;") }, .csv, "scratchdb> a\n1\n\n     -> b\n2\n\nscratchdb> ");
}

test "empty line" {
    try expectShown(&.{ l(""), l("-- just a comment"), l("   ") }, .csv, "scratchdb> scratchdb> scratchdb> scratchdb> ");
    // A comment after a statement does not leave a continuation behind.
    try expectShown(&.{l("SELECT 1 AS a; -- done")}, .csv, "scratchdb> a\n1\n\nscratchdb> ");
}

test "error does not end the session" {
    var r = try runScript(&.{ l("SELEC 1;"), l("SELECT 2 AS b;") }, .csv);
    defer r.deinit();
    try testing.expect(std.mem.startsWith(u8, r.err.written(), "Error [syntax]:"));
    try testing.expectEqualStrings("scratchdb> scratchdb> b\n2\n\nscratchdb> ", r.shown());
    try testing.expectEqual(0, r.code);
}

test "error skips the rest of its input" {
    var r = try runScript(&.{ l("SELECT 1 / 0; SELECT 2 AS b;"), l("SELECT 3 AS c;") }, .csv);
    defer r.deinit();
    try testing.expect(std.mem.startsWith(u8, r.err.written(), "Error [execution]:"));
    try testing.expect(std.mem.indexOf(u8, r.err.written(), "division by zero") != null);
    try testing.expectEqualStrings("scratchdb> scratchdb> c\n3\n\nscratchdb> ", r.shown());
}

test "help and quit" {
    var r = try runScript(&.{ l(".help"), l(".quit"), l("SELECT 1 AS a;") }, .csv);
    defer r.deinit();
    try testing.expectEqualStrings("scratchdb> " ++ help ++ "scratchdb> ", r.shown());
    for ([_][]const u8{ ".help", ".quit", "SHOW TABLES" }) |word| try testing.expect(std.mem.indexOf(u8, help, word) != null);
    try testing.expectEqual(0, r.code);
}

test "unknown meta command" {
    var r = try runScript(&.{ l("  .nope"), l("SELECT 1 AS a;") }, .csv);
    defer r.deinit();
    const msg = r.err.written();
    try testing.expect(std.mem.indexOf(u8, msg, ".nope") != null);
    try testing.expect(std.mem.indexOf(u8, msg, ".help") != null);
    try testing.expectEqualStrings("scratchdb> scratchdb> a\n1\n\nscratchdb> ", r.shown());
}

test "a dot inside a statement is not a meta command" {
    try expectShown(&.{ l("SELECT"), l(".5 AS x;") }, .csv, "scratchdb>      -> x\n0.5\n\n" ++ prompt);
}

test "end of input discards an incomplete statement" {
    try expectShown(&.{ l("SELECT 1"), .eof, l("AS a;") }, .csv, "scratchdb>      -> ");
}

test "Ctrl-C discards the input" {
    try expectShown(&.{ l("SELECT 1 AS a"), .interrupt, l("SELECT 2 AS b;") }, .csv, "scratchdb>      -> scratchdb> b\n2\n\nscratchdb> ");
}

test "exit code after errors" {
    var r = try runScript(&.{ l("SELEC 1;"), l(".quit") }, .csv);
    defer r.deinit();
    try testing.expectEqual(0, r.code);
}

test "finished buffers" {
    const cases = [_]struct { []const u8, bool }{
        .{ "", true },
        .{ "  \n -- note\n", true },
        .{ "SELECT 1;", true },
        .{ "SELECT 1; -- done", true },
        .{ "SELECT 1\nAS a;\n", true },
        .{ "SELECT 1 AS a; SELECT 2", false },
        .{ "SELECT 'x;", false },
        .{ "SELECT 1", false },
        .{ ".help", true },
        .{ "\n  .quit", true },
        .{ "SELECT\n.5 AS x", false },
    };
    for (cases) |c| try testing.expectEqual(c[1], try finished(testing.allocator, c[0]));
}

test "plain reader" {
    var in: std.Io.Reader = .fixed("SELECT 1 AS a;\r\n.quit\n");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var p: PlainReader = .{ .gpa = testing.allocator, .in = &in, .out = &out.writer };
    defer p.deinit();
    try testing.expectEqual(0, try runInMemory(p.source(), .csv, &out.writer, &err.writer));
    try testing.expect(std.mem.endsWith(u8, out.written(), "scratchdb> a\n1\n\nscratchdb> "));

    // A last line without a line break is still read; then end of input.
    var in2: std.Io.Reader = .fixed("SELECT 2 AS b;");
    var p2: PlainReader = .{ .gpa = testing.allocator, .in = &in2, .out = &out.writer };
    defer p2.deinit();
    out.clearRetainingCapacity();
    try testing.expectEqual(0, try runInMemory(p2.source(), .csv, &out.writer, &err.writer));
    try testing.expect(std.mem.endsWith(u8, out.written(), "scratchdb> b\n2\n\nscratchdb> "));

    // A terminal without line editing gets no colors (cli-shell spec,
    // "Syntax highlighting").
    var in3: std.Io.Reader = .fixed("SELECT 'a' AS s; -- c\n");
    var p3: PlainReader = .{ .gpa = testing.allocator, .in = &in3, .out = &out.writer };
    defer p3.deinit();
    out.clearRetainingCapacity();
    try testing.expectEqual(0, try runInMemory(p3.source(), .csv, &out.writer, &err.writer));
    try testing.expect(std.mem.indexOfScalar(u8, out.written(), 0x1b) == null);
}
