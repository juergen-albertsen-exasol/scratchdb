//! Scalar conversions behind `CAST`, literal typing and literal adaptation
//! (query-execution spec, "Literals and their types", "Casts").
//!
//! Text input ignores surrounding whitespace and is read without locale.
//! `DOUBLE` to integer rounds half to even; decimals round half away from
//! zero. Conversions to `REAL` round once, to the nearest `f32` (design D5
//! of numeric-types). Errors say what went wrong; callers add the value to the message.
const std = @import("std");
const sql_type = @import("sql_type.zig");
const decimal = @import("decimal.zig");
const text = @import("text.zig");
const Decimal = sql_type.Decimal;

pub const Error = error{
    /// The text is not a value of the target type.
    InvalidText,
    /// The value does not fit the target type.
    OutOfRange,
};

const whitespace = " \t\r\n\x0b\x0c";

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, whitespace);
}

/// Text to an integer type: optional sign and decimal digits only.
pub fn parseInt(comptime T: type, input: []const u8) Error!T {
    const s = trim(input);
    if (s.len == 0) return error.InvalidText;
    var i: usize = 0;
    var negative = false;
    if (s[0] == '+' or s[0] == '-') {
        negative = s[0] == '-';
        i = 1;
    }
    if (i == s.len) return error.InvalidText;
    var v: i128 = 0;
    for (s[i..]) |c| {
        if (c < '0' or c > '9') return error.InvalidText;
        v = v * 10 + (c - '0');
        if (v > std.math.maxInt(T) + 1) return error.OutOfRange;
    }
    if (negative) v = -v;
    return std.math.cast(T, v) orelse error.OutOfRange;
}

/// A decimal number read from text, with the type its digits give it: s is
/// the number of digits after the point, p = s + the digits before it (at
/// least 1, leading zeros ignored). Accepts an exponent (`1.5e3`).
pub const ParsedDecimal = struct {
    value: i128,
    type: Decimal,
};

pub fn parseDecimal(input: []const u8) Error!ParsedDecimal {
    const s = trim(input);
    if (s.len == 0) return error.InvalidText;
    var i: usize = 0;
    var negative = false;
    if (s[0] == '+' or s[0] == '-') {
        negative = s[0] == '-';
        i = 1;
    }
    // Significant digits without leading zeros, and the digits after the point.
    var digits: [80]u8 = undefined;
    var n: usize = 0;
    var any_digit = false;
    var seen_point = false;
    var fraction_digits: i32 = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c >= '0' and c <= '9') {
            any_digit = true;
            if (seen_point) fraction_digits += 1;
            if (n == 0 and c == '0') {
                continue;
            }
            if (n == digits.len) return error.OutOfRange;
            digits[n] = c;
            n += 1;
        } else if (c == '.' and !seen_point) {
            seen_point = true;
        } else break;
    }
    if (!any_digit) return error.InvalidText;
    var exponent: i32 = 0;
    if (i < s.len) {
        if (s[i] != 'e' and s[i] != 'E') return error.InvalidText;
        exponent = std.fmt.parseInt(i32, s[i + 1 ..], 10) catch |err| switch (err) {
            error.Overflow => return error.OutOfRange,
            error.InvalidCharacter => return error.InvalidText,
        };
    }
    var scale: i32 = fraction_digits - exponent;
    var significant: []const u8 = digits[0..n];
    // A negative scale means trailing zeros: shift them into the digits.
    var padded: [120]u8 = undefined;
    if (scale < 0) {
        const zeros: usize = @intCast(-scale);
        if (n + zeros > padded.len) return error.OutOfRange;
        @memcpy(padded[0..n], significant);
        @memset(padded[n .. n + zeros], '0');
        significant = padded[0 .. n + zeros];
        scale = 0;
    }
    if (scale > sql_type.max_decimal_precision) return error.OutOfRange;
    const integer_digits: i32 = @max(1, @as(i32, @intCast(significant.len)) - scale);
    const precision = integer_digits + scale;
    if (precision > sql_type.max_decimal_precision) return error.OutOfRange;
    var v: i128 = 0;
    for (significant) |c| v = v * 10 + (c - '0');
    return .{
        .value = if (negative) -v else v,
        .type = .{ .precision = @intCast(precision), .scale = @intCast(scale) },
    };
}

/// Text to `DECIMAL(p,s)`, rounding to the scale.
pub fn parseDecimalAs(input: []const u8, target: Decimal) Error!i128 {
    const parsed = try parseDecimal(input);
    return decimal.rescale(parsed.value, parsed.type.scale, target.scale, target.precision) catch error.OutOfRange;
}

/// Text to `DOUBLE`: decimal or exponent notation. `NaN` and `Infinity` are
/// not accepted (no step 1.1 operation produces them).
pub fn parseDouble(input: []const u8) Error!f64 {
    const s = trim(input);
    if (s.len == 0) return error.InvalidText;
    for (s) |c| switch (c) {
        '0'...'9', '.', '+', '-', 'e', 'E' => {},
        else => return error.InvalidText,
    };
    const v = std.fmt.parseFloat(f64, s) catch return error.InvalidText;
    if (std.math.isInf(v)) return error.OutOfRange;
    return v;
}

/// Text to `REAL`, parsed as `f32` directly (through `f64` it would round
/// twice). A finite text beyond the range is out of range.
pub fn parseReal(input: []const u8) Error!f32 {
    const s = trim(input);
    if (s.len == 0) return error.InvalidText;
    for (s) |c| switch (c) {
        '0'...'9', '.', '+', '-', 'e', 'E' => {},
        else => return error.InvalidText,
    };
    const v = std.fmt.parseFloat(f32, s) catch return error.InvalidText;
    if (std.math.isInf(v)) return error.OutOfRange;
    return v;
}

/// `DOUBLE` to `REAL`, rounding to nearest. A finite value that becomes
/// infinite is out of range; NaN and infinities stay what they are.
pub fn doubleToReal(x: f64) Error!f32 {
    const r: f32 = @floatCast(x);
    if (std.math.isInf(r) and !std.math.isInf(x)) return error.OutOfRange;
    return r;
}

/// A decimal to `REAL` through its text, so it rounds once.
pub fn decimalToReal(v: i128, scale: u8) Error!f32 {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    text.writeDecimal(&w, v, scale) catch return error.OutOfRange;
    const r = std.fmt.parseFloat(f32, w.buffered()) catch return error.InvalidText;
    if (std.math.isInf(r)) return error.OutOfRange;
    return r;
}

/// An integer to `REAL`, rounding to nearest even.
pub fn intToReal(v: i64) f32 {
    return @floatFromInt(v);
}

/// Whether an integer fits the integer type `t` (`TINYINT` to `BIGINT`).
pub fn intFits(t: sql_type.SqlType, v: i64) bool {
    return switch (t) {
        .tinyint => std.math.cast(i8, v) != null,
        .smallint => std.math.cast(i16, v) != null,
        .integer => std.math.cast(i32, v) != null,
        else => true,
    };
}

/// Text to `BOOLEAN`: true/false, t/f, yes/no, on/off, 1/0 in any case.
pub fn parseBool(input: []const u8) Error!bool {
    const s = trim(input);
    const words = [_]struct { []const u8, bool }{
        .{ "true", true },   .{ "t", true },  .{ "yes", true }, .{ "on", true },   .{ "1", true },
        .{ "false", false }, .{ "f", false }, .{ "no", false }, .{ "off", false }, .{ "0", false },
    };
    for (words) |word| {
        if (std.ascii.eqlIgnoreCase(s, word[0])) return word[1];
    }
    return error.InvalidText;
}

/// `DOUBLE` to an integer type, rounding half to even.
pub fn doubleToInt(comptime T: type, x: f64) Error!T {
    if (std.math.isNan(x)) return error.OutOfRange;
    var r = @round(x);
    if (@abs(x - @trunc(x)) == 0.5) r = 2 * @round(x / 2);
    const lo: f64 = @floatFromInt(std.math.minInt(T));
    const hi = -lo; // 2^(bits-1), exactly representable
    if (!(r >= lo and r < hi)) return error.OutOfRange;
    return @intFromFloat(r);
}

/// A decimal to an integer type, rounding half away from zero.
pub fn decimalToInt(comptime T: type, v: i128, scale: u8) Error!T {
    const whole = decimal.rescale(v, scale, 0, sql_type.max_decimal_precision) catch return error.OutOfRange;
    return std.math.cast(T, whole) orelse error.OutOfRange;
}

/// An integer to `DECIMAL(p,s)`.
pub fn intToDecimal(v: i64, target: Decimal) Error!i128 {
    return decimal.rescale(v, 0, target.scale, target.precision) catch error.OutOfRange;
}

/// `DOUBLE` to `DECIMAL(p,s)` through its shortest text, so 0.1 becomes
/// exactly 0.1 (as PostgreSQL does), rounding half away from zero.
pub fn doubleToDecimal(x: f64, target: Decimal) Error!i128 {
    if (std.math.isNan(x) or std.math.isInf(x)) return error.OutOfRange;
    var buf: [64]u8 = undefined;
    const s = std.fmt.float.render(&buf, x, .{ .mode = .scientific }) catch return error.OutOfRange;
    return parseDecimalAs(s, target);
}

/// A decimal to `DOUBLE`, correctly rounded.
pub fn decimalToDouble(v: i128, scale: u8) f64 {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    text.writeDecimal(&w, v, scale) catch unreachable;
    return std.fmt.parseFloat(f64, w.buffered()) catch unreachable;
}

const testing = std.testing;

test "parseInt" {
    try testing.expectEqual(42, try parseInt(i32, " 42 "));
    try testing.expectEqual(-7, try parseInt(i64, "-7"));
    try testing.expectEqual(5, try parseInt(i64, "+5"));
    try testing.expectEqual(std.math.minInt(i64), try parseInt(i64, "-9223372036854775808"));
    try testing.expectError(error.OutOfRange, parseInt(i64, "9223372036854775808"));
    try testing.expectError(error.OutOfRange, parseInt(i32, "3000000000"));
    try testing.expectError(error.OutOfRange, parseInt(i64, "99999999999999999999999999999999999999999"));
    try testing.expectError(error.InvalidText, parseInt(i32, "abc"));
    try testing.expectError(error.InvalidText, parseInt(i32, "1.0"));
    try testing.expectError(error.InvalidText, parseInt(i32, ""));
    try testing.expectError(error.InvalidText, parseInt(i32, "-"));
}

test "parseDecimal gives the literal's type" {
    const cases = [_]struct { s: []const u8, v: i128, p: u8, sc: u8 }{
        .{ .s = "1.5", .v = 15, .p = 2, .sc = 1 },
        .{ .s = "0.3", .v = 3, .p = 2, .sc = 1 },
        .{ .s = "123.456", .v = 123456, .p = 6, .sc = 3 },
        .{ .s = "00012.5", .v = 125, .p = 3, .sc = 1 },
        .{ .s = ".5", .v = 5, .p = 2, .sc = 1 },
        .{ .s = "-1.50", .v = -150, .p = 3, .sc = 2 },
        .{ .s = "9223372036854775808", .v = 9223372036854775808, .p = 19, .sc = 0 },
        .{ .s = "1e3", .v = 1000, .p = 4, .sc = 0 },
        .{ .s = "1.5e-2", .v = 15, .p = 4, .sc = 3 },
        .{ .s = "0.0", .v = 0, .p = 2, .sc = 1 },
    };
    for (cases) |case| {
        const got = try parseDecimal(case.s);
        try testing.expectEqual(case.v, got.value);
        try testing.expectEqual(case.p, got.type.precision);
        try testing.expectEqual(case.sc, got.type.scale);
    }
    try testing.expectError(error.OutOfRange, parseDecimal("123456789012345678901234567890123456789"));
    try testing.expectError(error.InvalidText, parseDecimal("1.2.3"));
    try testing.expectError(error.InvalidText, parseDecimal("abc"));
    try testing.expectError(error.InvalidText, parseDecimal("."));
}

test "parseDecimalAs rounds to the target scale" {
    try testing.expectEqual(250, try parseDecimalAs("2.50", .{ .precision = 4, .scale = 2 }));
    try testing.expectEqual(13, try parseDecimalAs(" 1.25 ", .{ .precision = 3, .scale = 1 }));
    try testing.expectError(error.OutOfRange, parseDecimalAs("123.4", .{ .precision = 3, .scale = 1 }));
}

test "parseDouble and parseBool" {
    try testing.expectEqual(1000, try parseDouble("1e3"));
    try testing.expectEqual(-0.25, try parseDouble(" -.25 "));
    try testing.expectError(error.InvalidText, parseDouble("NaN"));
    try testing.expectError(error.InvalidText, parseDouble("inf"));
    try testing.expectError(error.InvalidText, parseDouble("0x10"));
    try testing.expectError(error.OutOfRange, parseDouble("1e999"));
    try testing.expect(try parseBool("Yes"));
    try testing.expect(try parseBool(" TRUE "));
    try testing.expect(!try parseBool("off"));
    try testing.expect(!try parseBool("0"));
    try testing.expectError(error.InvalidText, parseBool("maybe"));
}

test "conversions to REAL round once" {
    try testing.expectEqual(@as(f32, 1.1), try parseReal(" 1.1 "));
    // 1.00000005960464477539 is exactly halfway between two f32 values
    // after rounding to f64 first; parsed directly it rounds up.
    try testing.expectEqual(@as(f32, 1.00000011920928955078125), try parseReal("1.000000059604644775390625001"));
    try testing.expectError(error.OutOfRange, parseReal("1e39"));
    try testing.expectError(error.InvalidText, parseReal("NaN"));
    try testing.expectEqual(@as(f32, 16777216), intToReal(16777217));
    try testing.expectEqual(@as(f32, 1.1), try decimalToReal(11, 1));
    try testing.expectEqual(@as(f32, 1.00000011920928955078125), try decimalToReal(1000000059604644775390625001, 27));
    try testing.expectEqual(@as(f32, 0.5), try doubleToReal(0.5));
    try testing.expectError(error.OutOfRange, doubleToReal(1e300));
    try testing.expect(std.math.isNan(try doubleToReal(std.math.nan(f64))));
    try testing.expect(std.math.isInf(try doubleToReal(std.math.inf(f64))));
    try testing.expect(intFits(.tinyint, -128) and !intFits(.tinyint, 128));
    try testing.expect(intFits(.smallint, 32767) and !intFits(.smallint, -32769));
    try testing.expect(intFits(.bigint, std.math.maxInt(i64)));
}

test "rounding conversions" {
    try testing.expectEqual(2, try doubleToInt(i32, 2.5));
    try testing.expectEqual(4, try doubleToInt(i32, 3.5));
    try testing.expectEqual(-2, try doubleToInt(i32, -2.5));
    try testing.expectEqual(3, try doubleToInt(i32, 2.6));
    try testing.expectError(error.OutOfRange, doubleToInt(i32, 3e9));
    try testing.expectError(error.OutOfRange, doubleToInt(i64, 9.3e18));
    try testing.expectError(error.OutOfRange, doubleToInt(i64, std.math.nan(f64)));
    try testing.expectEqual(3, try decimalToInt(i32, 25, 1));
    try testing.expectEqual(-3, try decimalToInt(i32, -25, 1));
    try testing.expectError(error.OutOfRange, decimalToInt(i32, 3000000000, 0));
    try testing.expectEqual(500, try intToDecimal(5, .{ .precision = 4, .scale = 2 }));
    try testing.expectError(error.OutOfRange, intToDecimal(500, .{ .precision = 4, .scale = 2 }));
    try testing.expectEqual(1, try doubleToDecimal(0.1, .{ .precision = 18, .scale = 1 }));
    try testing.expectEqual(13, try doubleToDecimal(1.25, .{ .precision = 3, .scale = 1 }));
    try testing.expectEqual(0.1, decimalToDouble(1, 1));
    try testing.expectEqual(1234.5, decimalToDouble(12345, 1));
}
