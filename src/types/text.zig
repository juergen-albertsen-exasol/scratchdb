//! Value text: how values are written wherever they are shown as text
//! (query-execution spec, "Value text"). `CAST(... AS VARCHAR)`, `||`, the
//! CLI formats and the SLT runner all use these functions.
const std = @import("std");

pub const Writer = std.Io.Writer;

pub fn writeBool(w: *Writer, v: bool) Writer.Error!void {
    try w.writeAll(if (v) "true" else "false");
}

pub fn writeInt(w: *Writer, v: anytype) Writer.Error!void {
    try w.print("{d}", .{v});
}

/// A decimal with exactly `scale` digits after the point and at least one
/// digit before it: 150 at scale 2 is `1.50`, -5 at scale 1 is `-0.5`.
pub fn writeDecimal(w: *Writer, v: i128, scale: u8) Writer.Error!void {
    if (v < 0) try w.writeByte('-');
    const magnitude: u128 = @abs(v);
    var digits_buf: [40]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{magnitude}) catch unreachable;
    if (scale == 0) return w.writeAll(digits);
    if (digits.len <= scale) {
        try w.writeAll("0.");
        try w.splatByteAll('0', scale - digits.len);
        return w.writeAll(digits);
    }
    try w.writeAll(digits[0 .. digits.len - scale]);
    try w.writeByte('.');
    try w.writeAll(digits[digits.len - scale ..]);
}

/// A `DOUBLE`: `writeFloat(f64, ...)`.
pub fn writeDouble(w: *Writer, x: f64) Writer.Error!void {
    return writeFloat(f64, w, x);
}

/// The shortest digits that read back to the same value of type `F` (`f32`
/// for `REAL`, `f64` for `DOUBLE`); plain notation with at least one
/// fractional digit when 1e-4 ≤ |x| < 1e16, otherwise exponent notation
/// with a sign and at least two exponent digits.
pub fn writeFloat(comptime F: type, w: *Writer, x: F) Writer.Error!void {
    if (std.math.isNan(x)) return w.writeAll("NaN");
    if (std.math.isInf(x)) return w.writeAll(if (x < 0) "-Infinity" else "Infinity");
    var buf: [64]u8 = undefined;
    // Shortest round-trip digits as "d.ddde<exp>".
    const sci = std.fmt.float.render(&buf, x, .{ .mode = .scientific }) catch unreachable;
    var rest = sci;
    if (rest[0] == '-') {
        try w.writeByte('-');
        rest = rest[1..];
    }
    const e_at = std.mem.indexOfScalar(u8, rest, 'e').?;
    const exponent = std.fmt.parseInt(i32, rest[e_at + 1 ..], 10) catch unreachable;
    var digits_buf: [32]u8 = undefined;
    var n: usize = 0;
    for (rest[0..e_at]) |c| {
        if (c != '.') {
            digits_buf[n] = c;
            n += 1;
        }
    }
    const digits = digits_buf[0..n];

    if (digits.len == 1 and digits[0] == '0') return w.writeAll("0.0");

    if (exponent >= -4 and exponent < 16) {
        if (exponent < 0) {
            try w.writeAll("0.");
            try w.splatByteAll('0', @intCast(-exponent - 1));
            return w.writeAll(digits);
        }
        const int_len: usize = @intCast(exponent + 1);
        if (digits.len <= int_len) {
            try w.writeAll(digits);
            try w.splatByteAll('0', int_len - digits.len);
            return w.writeAll(".0");
        }
        try w.writeAll(digits[0..int_len]);
        try w.writeByte('.');
        return w.writeAll(digits[int_len..]);
    }
    try w.writeByte(digits[0]);
    if (digits.len > 1) {
        try w.writeByte('.');
        try w.writeAll(digits[1..]);
    }
    try w.writeAll(if (exponent < 0) "e-" else "e+");
    const abs_exp: u32 = @abs(exponent);
    if (abs_exp < 10) try w.writeByte('0');
    try w.print("{d}", .{abs_exp});
}

const testing = std.testing;

fn expectText(expected: []const u8, comptime f: anytype, args: anytype) !void {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try @call(.auto, f, .{&w} ++ args);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "integers and booleans" {
    try expectText("0", writeInt, .{@as(i64, 0)});
    try expectText("-9223372036854775808", writeInt, .{@as(i64, std.math.minInt(i64))});
    try expectText("true", writeBool, .{true});
    try expectText("false", writeBool, .{false});
}

test "decimals keep their scale" {
    try expectText("1.50", writeDecimal, .{ 150, 2 });
    try expectText("-0.5", writeDecimal, .{ -5, 1 });
    try expectText("0.50", writeDecimal, .{ 50, 2 });
    try expectText("3.500000", writeDecimal, .{ 3500000, 6 });
    try expectText("0.0000001", writeDecimal, .{ 1, 7 });
    try expectText("0.000", writeDecimal, .{ 0, 3 });
    try expectText("42", writeDecimal, .{ 42, 0 });
    try expectText("-99999999999999999999999999999999999999", writeDecimal, .{ -(std.math.pow(i128, 10, 38) - 1), 0 });
}

test "doubles: shortest digits and notation thresholds" {
    var a: f64 = 0.1;
    _ = &a;
    try expectText("0.30000000000000004", writeDouble, .{a + 0.2});
    try expectText("3.0", writeDouble, .{@as(f64, 3)});
    try expectText("-2.5", writeDouble, .{@as(f64, -2.5)});
    try expectText("0.25", writeDouble, .{@as(f64, 0.25)});
    try expectText("0.0", writeDouble, .{@as(f64, 0)});
    try expectText("1000000000000000.0", writeDouble, .{@as(f64, 1e15)});
    try expectText("1e+16", writeDouble, .{@as(f64, 1e16)});
    try expectText("1.2345678901234568e+17", writeDouble, .{@as(f64, 123456789012345678.0)});
    try expectText("1e+20", writeDouble, .{@as(f64, 1e20)});
    try expectText("0.0001", writeDouble, .{@as(f64, 1e-4)});
    try expectText("1e-05", writeDouble, .{@as(f64, 1e-5)});
    try expectText("1e-07", writeDouble, .{@as(f64, 1e-7)});
    try expectText("1.5e-100", writeDouble, .{@as(f64, 1.5e-100)});
    try expectText("1.7976931348623157e+308", writeDouble, .{std.math.floatMax(f64)});
    try expectText("0.3333333333333333", writeDouble, .{@as(f64, 1.0 / 3.0)});
}

fn writeReal(w: *Writer, x: f32) Writer.Error!void {
    return writeFloat(f32, w, x);
}

test "reals: shortest digits of the f32" {
    try expectText("1.1", writeReal, .{@as(f32, 1.1)});
    try expectText("3.0", writeReal, .{@as(f32, 3)});
    try expectText("16777216.0", writeReal, .{@as(f32, 16777216)});
    try expectText("1e-05", writeReal, .{@as(f32, 1e-5)});
    try expectText("1e+16", writeReal, .{@as(f32, 1e16)});
    try expectText("-3.4028235e+38", writeReal, .{-std.math.floatMax(f32)});
    try expectText("0.0", writeReal, .{@as(f32, 0)});
    try expectText("-0.5", writeReal, .{@as(f32, -0.5)});
    try expectText("0.1", writeReal, .{@as(f32, 0.1)});
    try expectText("NaN", writeReal, .{std.math.nan(f32)});
    try expectText("Infinity", writeReal, .{std.math.inf(f32)});
    try expectText("-Infinity", writeReal, .{-std.math.inf(f32)});
    // The same value as a DOUBLE has more digits.
    try expectText("1.100000023841858", writeDouble, .{@as(f64, @as(f32, 1.1))});
}
