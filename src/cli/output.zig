//! Result output formats (cli-shell spec, "Output formats"): a bordered
//! table, CSV (RFC 4180) and JSON. Values are written as their value text.
const std = @import("std");
const session = @import("../session.zig");
const types = @import("../types.zig");
const Result = session.Result;
const Value = types.Value;
const Writer = std.Io.Writer;

pub const Format = enum { table, csv, json };

pub const Error = Writer.Error || error{OutOfMemory};

/// Writes `r` in `format`. A result without columns (`LOAD`) writes nothing,
/// in every format.
pub fn write(gpa: std.mem.Allocator, w: *Writer, r: *const Result, format: Format) Error!void {
    if (!prints(r)) return;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    switch (format) {
        .table => try writeTable(a, w, r),
        .csv => try writeCsv(a, w, r),
        .json => try writeJson(a, w, r),
    }
}

/// Whether `write` writes anything for `r`: not for a result without columns.
pub fn prints(r: *const Result) bool {
    return r.columns.len > 0;
}

/// Value text, or null for NULL; instants in the result's zone.
fn cellText(a: std.mem.Allocator, v: Value, t: types.SqlType, zone: types.Zone) error{OutOfMemory}!?[]const u8 {
    if (v == .null) return null;
    return try types.value.toText(a, v, t, zone);
}

fn isNumeric(t: types.SqlType) bool {
    return t.family() == .numeric;
}

/// Display columns of `s` (wide characters 2, combining marks 0).
fn displayWidth(s: []const u8) usize {
    return types.width.of(s);
}

fn writeTable(a: std.mem.Allocator, w: *Writer, r: *const Result) Error!void {
    const n = r.columns.len;
    const cells = try a.alloc([]const u8, r.row_count * n);
    const widths = try a.alloc(usize, n);
    for (r.columns, widths) |c, *width| width.* = displayWidth(c.name);
    var it = r.rows();
    var row: usize = 0;
    while (it.next()) : (row += 1) {
        for (r.columns, 0..) |c, ci| {
            const text = (try cellText(a, it.value(ci), c.type, r.time_zone)) orelse "NULL";
            cells[row * n + ci] = text;
            widths[ci] = @max(widths[ci], displayWidth(text));
        }
    }
    try border(w, widths);
    try line(w, r, widths, blk: {
        const names = try a.alloc([]const u8, n);
        for (names, r.columns) |*name, c| name.* = c.name;
        break :blk names;
    });
    try border(w, widths);
    for (0..r.row_count) |ri| try line(w, r, widths, cells[ri * n .. (ri + 1) * n]);
    try border(w, widths);
}

fn border(w: *Writer, widths: []const usize) Writer.Error!void {
    for (widths) |width| {
        try w.writeByte('+');
        try w.splatByteAll('-', width + 2);
    }
    try w.writeAll("+\n");
}

fn line(w: *Writer, r: *const Result, widths: []const usize, texts: []const []const u8) Writer.Error!void {
    for (texts, widths, r.columns) |text, width, c| {
        const pad = width - displayWidth(text);
        try w.writeAll("| ");
        if (isNumeric(c.type)) try w.splatByteAll(' ', pad);
        try w.writeAll(text);
        if (!isNumeric(c.type)) try w.splatByteAll(' ', pad);
        try w.writeByte(' ');
    }
    try w.writeAll("|\n");
}

fn writeCsvField(w: *Writer, text: []const u8) Writer.Error!void {
    return types.text_formats.writeCsvField(w, text, ',');
}

fn writeCsv(a: std.mem.Allocator, w: *Writer, r: *const Result) Error!void {
    for (r.columns, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try writeCsvField(w, c.name);
    }
    try w.writeByte('\n');
    var it = r.rows();
    while (it.next()) {
        for (r.columns, 0..) |c, i| {
            if (i > 0) try w.writeByte(',');
            // NULL is an empty field; an empty string is written as "".
            if (try cellText(a, it.value(i), c.type, r.time_zone)) |text| try writeCsvField(w, text);
        }
        try w.writeByte('\n');
    }
}

const writeJsonString = types.text_formats.writeJsonString;

fn writeJson(a: std.mem.Allocator, w: *Writer, r: *const Result) Error!void {
    try w.writeByte('[');
    var it = r.rows();
    var first_row = true;
    while (it.next()) {
        if (!first_row) try w.writeByte(',');
        first_row = false;
        try w.writeByte('{');
        for (r.columns, 0..) |c, i| {
            if (i > 0) try w.writeByte(',');
            try writeJsonString(w, c.name);
            try w.writeByte(':');
            try writeJsonValue(a, w, it.value(i), c.type, r.time_zone);
        }
        try w.writeByte('}');
    }
    try w.writeAll("]\n");
}

/// A value as JSON: `null`; numbers and booleans as their value text;
/// lists as arrays of their elements and structs as objects of their
/// fields, as DuckDB 2.0.1 writes them; every other value as a string of its value text.
fn writeJsonValue(a: std.mem.Allocator, w: *Writer, v: Value, t: types.SqlType, zone: types.Zone) Error!void {
    switch (v) {
        .null => try w.writeAll("null"),
        // A map as an object named by its keys' text (design D7 of maps).
        .list => |l| if (t == .map) {
            try w.writeByte('{');
            for (0..l.len) |i| {
                if (i > 0) try w.writeByte(',');
                const entry = l.element(@intCast(i)).@"struct";
                try writeJsonString(w, (try cellText(a, entry.field(0), t.map.key, zone)) orelse "NULL");
                try w.writeByte(':');
                try writeJsonValue(a, w, entry.field(1), t.map.value, zone);
            }
            try w.writeByte('}');
        } else {
            try w.writeByte('[');
            for (0..l.len) |i| {
                if (i > 0) try w.writeByte(',');
                try writeJsonValue(a, w, l.element(@intCast(i)), t.elementType(), zone);
            }
            try w.writeByte(']');
        },
        .@"struct" => |s| {
            try w.writeByte('{');
            for (t.@"struct".fields, 0..) |f, i| {
                if (i > 0) try w.writeByte(',');
                try writeJsonString(w, f.name);
                try w.writeByte(':');
                try writeJsonValue(a, w, s.field(@intCast(i)), f.type, zone);
            }
            try w.writeByte('}');
        },
        else => {
            const text = (try cellText(a, v, t, zone)).?;
            switch (t.family()) {
                // Numbers (decimals with their exact digits) and booleans
                // as their value text, which is valid JSON.
                .numeric, .boolean => try w.writeAll(text),
                // Text, binary strings, dates, times and intervals as
                // strings of their value text, as DuckDB writes them.
                else => try writeJsonString(w, text),
            }
        },
    }
}

// Tests

test "a result without columns writes nothing, in every format" {
    const r: Result = .{ .arena = .init(std.testing.allocator), .columns = &.{}, .batches = &.{}, .row_count = 0 };
    for ([_]Format{ .table, .csv, .json }) |format| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try write(std.testing.allocator, &out.writer, &r, format);
        try std.testing.expectEqualStrings("", out.written());
    }
    try std.testing.expect(!prints(&r));
}
