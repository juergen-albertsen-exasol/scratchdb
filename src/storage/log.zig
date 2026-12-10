//! The write-ahead log `scratchdb.wal` (design D6, D7, D8 of
//! data-directory): an 8-byte header (`SDBWAL` and the format version as
//! a little-endian `u16`), then one record per commit:
//!
//! ```
//! u64 payload length   u32 CRC-32 of the payload   payload
//! payload: u64 commit number (1, 2, ...), u32 change count, changes
//! ```
//!
//! `Log.append` streams the payload behind the end of the log, then writes
//! the record's header, then syncs; on any failure it cuts the file back
//! to where the record started. If that fails too, the log is broken and
//! refuses every later append until the database is opened again.
//!
//! `Records` walks the records of a log file for replay and tells a torn
//! tail (a record cut off by a crash: a header cut off or never written,
//! a record that runs past the end of the file, or a checksum mismatch in
//! the last record) from a damaged record (a checksum mismatch with more
//! bytes after it).
const std = @import("std");
const types = @import("../types.zig");
const encoding = @import("../exec.zig").encoding;
const changes = @import("changes.zig");
const Diagnostic = types.Diagnostic;

pub const file_name = "scratchdb.wal";
pub const magic = "SDBWAL";
/// The log's format version, in its header.
pub const format_version: u16 = 1;
pub const header_len = 8;
pub const record_header_len = 12;
/// The commit number and the change count.
pub const min_payload_len = 12;

/// The bytes a new log starts with.
pub fn fileHeader() [header_len]u8 {
    var h: [header_len]u8 = undefined;
    @memcpy(h[0..magic.len], magic);
    std.mem.writeInt(u16, h[magic.len..][0..2], format_version, .little);
    return h;
}

pub const Log = struct {
    io: std.Io,
    file: std.Io.File,
    /// The data directory as given, for messages.
    where: []const u8,
    /// Where the next record starts: the end of the last complete one.
    end: u64,
    /// The number of the next commit.
    next_commit: u64,
    /// A failed append could not be cut back: nothing is appended any more.
    broken: bool = false,
    /// For tests only: make the next append fail.
    fail_next: Failure = .none,

    pub const Failure = enum {
        none,
        /// The write fails; cutting back works.
        write,
        /// The write fails, and so does cutting back.
        write_and_cut_back,
    };

    /// Appends the record of one commit and syncs it (design D7). Fails
    /// with `io` (or runs out of memory) and leaves the log as it was, or
    /// broken.
    pub fn append(log: *Log, gpa: std.mem.Allocator, list: []const changes.Change, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        if (log.broken) return d.failHint(.io, "cannot write {s} in \"{s}\": an earlier write failed and could not be undone", .{ file_name, log.where }, "open the database again", .{});
        const start = log.end;
        const len = log.write(gpa, list) catch |err| {
            const failed = log.fail_next;
            log.fail_next = .none;
            log.cutBack(start, failed == .write_and_cut_back);
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.AddedType => d.fail(.internal, "a type added at runtime cannot be written to {s}", .{file_name}),
                error.ConstantVector => d.fail(.internal, "a table holds a constant vector", .{}),
                error.StoredRows => d.fail(.internal, "rows read from a table's files cannot be written to {s}", .{file_name}),
                else => |e| failWrite(d, log.where, e),
            };
        };
        log.end = start + record_header_len + len;
        log.next_commit += 1;
    }

    const WriteError = error{ OutOfMemory, AddedType, ConstantVector, StoredRows, InjectedFailure } || std.Io.File.Writer.Error || std.Io.File.WritePositionalError || std.Io.File.SyncError;

    /// Writes the record at `log.end` and syncs it; returns the payload's
    /// length.
    fn write(log: *Log, gpa: std.mem.Allocator, list: []const changes.Change) WriteError!u64 {
        const io = log.io;
        const buffer = try gpa.alloc(u8, 64 * 1024);
        defer gpa.free(buffer);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        var fw = log.file.writer(io, buffer);
        fw.pos = log.end + record_header_len;
        var e: encoding.Encoder = .{ .w = &fw.interface };
        e.int(u64, log.next_commit) catch |err| return fileError(&fw, err);
        e.int(u32, @intCast(list.len)) catch |err| return fileError(&fw, err);
        for (list) |c| {
            changes.write(&e, scratch.allocator(), c) catch |err| return fileError(&fw, err);
            _ = scratch.reset(.retain_capacity);
        }
        try fw.flush();
        if (log.fail_next != .none) return error.InjectedFailure;
        var header: [record_header_len]u8 = undefined;
        std.mem.writeInt(u64, header[0..8], e.len, .little);
        std.mem.writeInt(u32, header[8..12], e.crc.final(), .little);
        try log.file.writePositionalAll(io, &header, log.end);
        try log.file.sync(io);
        return e.len;
    }

    /// Empties the log after a checkpoint (design D6 of checkpoints):
    /// cut back to its header and synced. Commit numbers continue. If
    /// that fails the log is broken, as after a failed cut-back.
    pub fn truncate(log: *Log, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        log.file.setLength(log.io, header_len) catch |err| {
            log.broken = true;
            return failWrite(d, log.where, err);
        };
        log.file.sync(log.io) catch |err| {
            log.broken = true;
            return failWrite(d, log.where, err);
        };
        log.end = header_len;
    }

    /// Cuts the file back to `length`; marks the log broken if that fails
    /// (or `fail` says it does).
    fn cutBack(log: *Log, length: u64, fail: bool) void {
        if (fail) {
            log.broken = true;
            return;
        }
        log.file.setLength(log.io, length) catch {
            log.broken = true;
            return;
        };
        log.file.sync(log.io) catch {
            log.broken = true;
        };
    }
};

/// The file writer's error behind an encoder's `WriteFailed`.
fn fileError(fw: *std.Io.File.Writer, err: changes.WriteError) Log.WriteError {
    return switch (err) {
        error.WriteFailed => fw.err orelse error.InputOutput,
        else => |e| e,
    };
}

fn failWrite(d: *Diagnostic, where: []const u8, err: anyerror) error{ Sql, OutOfMemory } {
    const reason = switch (err) {
        error.NoSpaceLeft => "no space left on the device",
        error.DiskQuota => "disk quota exceeded",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.InputOutput => "input/output error",
        error.InjectedFailure => "the write failed (test)",
        else => @errorName(err),
    };
    return d.fail(.io, "cannot write {s} in \"{s}\": {s}", .{ file_name, where, reason });
}

/// Walks a log file's records (design D8).
pub const Records = struct {
    io: std.Io,
    file: std.Io.File,
    size: u64,
    /// Where the next record starts.
    pos: u64 = header_len,
    /// For reading payloads to check their checksums.
    buffer: []u8,

    pub const Next = union(enum) {
        /// A complete record whose payload is `len` bytes at `at`.
        record: struct { at: u64, len: u64 },
        /// The end of the log.
        end,
        /// A record cut off by a crash starts at `pos`.
        torn,
        /// The record at `pos` is damaged: why.
        damaged: []const u8,
    };

    pub const Error = std.Io.File.ReadPositionalError;

    /// Checks the file's header: null if it is a log of our format, else
    /// what is wrong.
    pub fn checkHeader(r: *Records) Error!?[]const u8 {
        var h: [header_len]u8 = undefined;
        if (r.size < header_len or try r.file.readPositionalAll(r.io, &h, 0) != header_len) return "its header is cut off";
        if (!std.mem.eql(u8, h[0..magic.len], magic)) return "it does not start with " ++ magic;
        const v = std.mem.readInt(u16, h[magic.len..][0..2], .little);
        if (v != format_version) return "its header names an unknown format version";
        return null;
    }

    pub fn next(r: *Records) Error!Next {
        const left = r.size - r.pos;
        if (left == 0) return .end;
        if (left < record_header_len) return .torn;
        var h: [record_header_len]u8 = undefined;
        if (try r.file.readPositionalAll(r.io, &h, r.pos) != record_header_len) return .torn;
        const len = std.mem.readInt(u64, h[0..8], .little);
        const crc = std.mem.readInt(u32, h[8..12], .little);
        // A header never written: the payload is written first.
        if (len == 0 and crc == 0) return .torn;
        if (len > left - record_header_len) return .torn;
        const at = r.pos + record_header_len;
        const ends_file = at + len == r.size;
        if (len < min_payload_len) return if (ends_file) .torn else .{ .damaged = "its length is too small" };
        var hash: std.hash.Crc32 = .init();
        var done: u64 = 0;
        while (done < len) {
            const want: usize = @intCast(@min(r.buffer.len, len - done));
            const got = try r.file.readPositionalAll(r.io, r.buffer[0..want], at + done);
            if (got != want) return .torn;
            hash.update(r.buffer[0..want]);
            done += want;
        }
        if (hash.final() != crc) return if (ends_file) .torn else .{ .damaged = "its checksum does not match" };
        r.pos = at + len;
        return .{ .record = .{ .at = at, .len = len } };
    }
};

// Tests ------------------------------------------------------------------

const testing = std.testing;

/// A log file in a temporary directory, made of `records` (payloads).
const TestLog = struct {
    tmp: testing.TmpDir,
    file: std.Io.File,

    fn init(records: []const []const u8) !TestLog {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const file = try tmp.dir.createFile(testing.io, file_name, .{ .read = true });
        var pos: u64 = 0;
        const h = fileHeader();
        try file.writePositionalAll(testing.io, &h, pos);
        pos += h.len;
        for (records) |p| {
            var rh: [record_header_len]u8 = undefined;
            std.mem.writeInt(u64, rh[0..8], p.len, .little);
            std.mem.writeInt(u32, rh[8..12], std.hash.Crc32.hash(p), .little);
            try file.writePositionalAll(testing.io, &rh, pos);
            try file.writePositionalAll(testing.io, p, pos + rh.len);
            pos += rh.len + p.len;
        }
        return .{ .tmp = tmp, .file = file };
    }

    fn deinit(t: *TestLog) void {
        t.file.close(testing.io);
        t.tmp.cleanup();
    }

    fn size(t: *TestLog) !u64 {
        return t.file.length(testing.io);
    }

    /// Every step of a walk, as text.
    fn walk(t: *TestLog, a: std.mem.Allocator) ![]const u8 {
        var buffer: [16]u8 = undefined;
        var r: Records = .{ .io = testing.io, .file = t.file, .size = try t.size(), .buffer = &buffer };
        if (try r.checkHeader()) |problem| return problem;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            switch (try r.next()) {
                .record => |rec| try out.print(a, "record {d}+{d} ", .{ rec.at, rec.len }),
                .end => return out.items,
                .torn => {
                    try out.print(a, "torn at {d}", .{r.pos});
                    return out.items;
                },
                .damaged => |why| {
                    try out.print(a, "damaged at {d}: {s}", .{ r.pos, why });
                    return out.items;
                },
            }
        }
    }

    fn flip(t: *TestLog, at: u64) !void {
        var b: [1]u8 = undefined;
        _ = try t.file.readPositionalAll(testing.io, &b, at);
        b[0] ^= 0x40;
        try t.file.writePositionalAll(testing.io, &b, at);
    }
};

const p1 = "0123456789abcdefghij";
const p2 = "the second payload, longer than the buffer";

test "records, the end, a torn tail and a damaged record" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        var t = try TestLog.init(&.{ p1, p2 });
        defer t.deinit();
        try testing.expectEqualStrings("record 20+20 record 52+42 ", try t.walk(a));
        // Cut 5 bytes off: the last record runs past the end.
        try t.file.setLength(testing.io, try t.size() - 5);
        try testing.expectEqualStrings("record 20+20 torn at 40", try t.walk(a));
        // Cut inside the second record's header.
        try t.file.setLength(testing.io, 40 + 7);
        try testing.expectEqualStrings("record 20+20 torn at 40", try t.walk(a));
    }
    {
        // A checksum mismatch in the last record is a torn tail; in the
        // first of two, damage.
        var t = try TestLog.init(&.{ p1, p2 });
        defer t.deinit();
        try t.flip(60);
        try testing.expectEqualStrings("record 20+20 torn at 40", try t.walk(a));
        try t.flip(60);
        try t.flip(25);
        try testing.expectEqualStrings("damaged at 8: its checksum does not match", try t.walk(a));
    }
    {
        // A header never written (zeros, the payload behind it).
        var t = try TestLog.init(&.{p1});
        defer t.deinit();
        const zeros: [record_header_len]u8 = @splat(0);
        try t.file.writePositionalAll(testing.io, &zeros, 40);
        try t.file.writePositionalAll(testing.io, p2, 52);
        try testing.expectEqualStrings("record 20+20 torn at 40", try t.walk(a));
    }
    {
        // An empty log, and headers that are not ours.
        var t = try TestLog.init(&.{});
        defer t.deinit();
        try testing.expectEqualStrings("", try t.walk(a));
        try t.file.writePositionalAll(testing.io, "SDBWAL\x02\x00", 0);
        try testing.expectEqualStrings("its header names an unknown format version", try t.walk(a));
        try t.file.writePositionalAll(testing.io, "PAR1", 0);
        try testing.expectEqualStrings("it does not start with SDBWAL", try t.walk(a));
        try t.file.setLength(testing.io, 3);
        try testing.expectEqualStrings("its header is cut off", try t.walk(a));
    }
}

test "append writes a record, a failed append leaves the log as it was" {
    var t = try TestLog.init(&.{});
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    var log: Log = .{ .io = testing.io, .file = t.file, .where = "dir", .end = header_len, .next_commit = 1 };
    try log.append(testing.allocator, &.{.{ .drop_schema = 7 }}, &d);
    try testing.expectEqual(header_len + record_header_len + 12 + 9, try t.size());
    try testing.expectEqual(2, log.next_commit);
    const good = try t.size();

    log.fail_next = .write;
    try testing.expectError(error.Sql, log.append(testing.allocator, &.{.{ .drop_schema = 8 }}, &d));
    try testing.expectEqual(types.Category.io, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, file_name) != null);
    try testing.expectEqual(good, try t.size());
    try testing.expect(!log.broken);
    try log.append(testing.allocator, &.{.{ .drop_schema = 9 }}, &d);
    try testing.expectEqual(3, log.next_commit);
    const walked = try t.walk(arena_state.allocator());
    try testing.expectEqualStrings("record 20+21 record 53+21 ", walked);

    // Cutting back fails too: the log is broken.
    log.fail_next = .write_and_cut_back;
    try testing.expectError(error.Sql, log.append(testing.allocator, &.{.{ .drop_schema = 10 }}, &d));
    try testing.expect(log.broken);
    try testing.expectError(error.Sql, log.append(testing.allocator, &.{.{ .drop_schema = 11 }}, &d));
    try testing.expectEqual(types.Category.io, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, file_name) != null);
}
