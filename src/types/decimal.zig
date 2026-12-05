//! Decimal arithmetic on scaled integers (design D8).
//!
//! A `DECIMAL(p,s)` value is an integer v standing for v / 10^s with
//! |v| < 10^p. Values travel as `i128` here, whatever their storage width.
//! Intermediate results use wider integers (`i256`, `i512` for division) so
//! no step overflows before the final range check. Rounding is half away
//! from zero.
const std = @import("std");
const sql_type = @import("sql_type.zig");
const Decimal = sql_type.Decimal;
const max_precision = sql_type.max_decimal_precision;

pub const Error = error{ Overflow, DivisionByZero };

/// 10^n for n ≤ 38, as `i128`.
pub fn pow10(n: u8) i128 {
    return pow10_table[n];
}

const pow10_table: [max_precision + 1]i128 = blk: {
    var t: [max_precision + 1]i128 = undefined;
    t[0] = 1;
    for (1..t.len) |i| t[i] = t[i - 1] * 10;
    break :blk t;
};

/// True if `v` has at most `precision` digits.
pub fn fits(v: anytype, precision: u8) bool {
    const limit: @TypeOf(v) = pow10(precision);
    return v < limit and v > -limit;
}

// Result types (query-execution spec, "Arithmetic").

pub fn addType(a: Decimal, b: Decimal) Decimal {
    const scale = @max(a.scale, b.scale);
    const precision = @max(a.integerDigits(), b.integerDigits()) + scale + 1;
    return .{ .precision = @min(max_precision, precision), .scale = scale };
}

pub fn mulType(a: Decimal, b: Decimal) error{ScaleTooLarge}!Decimal {
    const scale = @as(u16, a.scale) + b.scale;
    if (scale > max_precision) return error.ScaleTooLarge;
    const precision: u16 = @as(u16, a.precision) + b.precision;
    return .{ .precision = @intCast(@min(max_precision, precision)), .scale = @intCast(scale) };
}

pub fn divType(a: Decimal, b: Decimal) Decimal {
    const scale: u8 = @max(a.scale, @min(a.scale + 6, 12));
    const precision: u16 = @as(u16, a.integerDigits()) + b.scale + scale;
    return .{ .precision = @intCast(@max(@min(max_precision, precision), scale)), .scale = scale };
}

pub fn modType(a: Decimal, b: Decimal) Decimal {
    const scale = @max(a.scale, b.scale);
    const precision = @max(a.integerDigits(), b.integerDigits()) + scale;
    return .{ .precision = @max(@min(max_precision, precision), @max(scale, 1)), .scale = scale };
}

// Operations. Operands come with their scales; the result has the scale of
// `result` and must fit its precision.

/// Divides `v` by 10^`by`, rounding half away from zero.
fn divRound(comptime T: type, v: T, divisor: T) T {
    const q = @divTrunc(v, divisor);
    const r = @rem(v, divisor);
    const twice = if (r < 0) -2 * r else 2 * r;
    const abs_divisor = if (divisor < 0) -divisor else divisor;
    if (twice >= abs_divisor) return if ((v < 0) != (divisor < 0)) q - 1 else q + 1;
    return q;
}

/// Changes the scale of `v` from `from` to `to`, rounding when the scale
/// shrinks; the result must fit `precision`.
pub fn rescale(v: i128, from: u8, to: u8, precision: u8) Error!i128 {
    const wide = rescaleWide(v, from, to);
    if (!fits(wide, precision)) return error.Overflow;
    return @intCast(wide);
}

fn rescaleWide(v: i128, from: u8, to: u8) i256 {
    const w: i256 = v;
    if (to >= from) return w * @as(i256, pow10(to - from));
    return divRound(i256, w, pow10(from - to));
}

pub fn add(a: i128, a_scale: u8, b: i128, b_scale: u8, result: Decimal) Error!i128 {
    const sum = rescaleWide(a, a_scale, result.scale) + rescaleWide(b, b_scale, result.scale);
    if (!fits(sum, result.precision)) return error.Overflow;
    return @intCast(sum);
}

pub fn sub(a: i128, a_scale: u8, b: i128, b_scale: u8, result: Decimal) Error!i128 {
    const diff = rescaleWide(a, a_scale, result.scale) - rescaleWide(b, b_scale, result.scale);
    if (!fits(diff, result.precision)) return error.Overflow;
    return @intCast(diff);
}

/// The result scale must be the sum of the operand scales (`mulType`).
pub fn mul(a: i128, b: i128, result: Decimal) Error!i128 {
    const product = @as(i256, a) * @as(i256, b);
    if (!fits(product, result.precision)) return error.Overflow;
    return @intCast(product);
}

pub fn div(a: i128, a_scale: u8, b: i128, b_scale: u8, result: Decimal) Error!i128 {
    if (b == 0) return error.DivisionByZero;
    // a/10^sa ÷ b/10^sb, scaled by 10^s: a × 10^(s − sa + sb) ÷ b.
    const exponent = @as(u16, result.scale) + b_scale - a_scale;
    var numerator: i512 = a;
    var e = exponent;
    while (e > 0) {
        const step: u8 = @intCast(@min(e, max_precision));
        numerator *= pow10(step);
        e -= step;
    }
    const q = divRound(i512, numerator, b);
    if (!fits(q, result.precision)) return error.Overflow;
    return @intCast(q);
}

/// Remainder with the sign of the dividend, at the result scale.
pub fn mod(a: i128, a_scale: u8, b: i128, b_scale: u8, result: Decimal) Error!i128 {
    if (b == 0) return error.DivisionByZero;
    const r = @rem(rescaleWide(a, a_scale, result.scale), rescaleWide(b, b_scale, result.scale));
    if (!fits(r, result.precision)) return error.Overflow;
    return @intCast(r);
}

/// How `roundScaled` treats the digits it drops (query-execution spec,
/// "Rounding functions").
pub const RoundMode = enum {
    /// `round`: halfway values away from zero.
    half_away,
    /// `trunc`.
    toward_zero,
    /// `ceil`.
    up,
    /// `floor`.
    down,
};

/// `v` (at scale `scale`) rounded by `mode` to `places` decimal places
/// (negative: to tens, hundreds, ...), returned at scale `to`, which must
/// be at least `max(places, 0)`; the result must fit `precision`
/// (design D2 of math-functions). With `places` ≥ `scale` nothing is
/// dropped.
pub fn roundScaled(v: i128, scale: u8, places: i64, mode: RoundMode, to: u8, precision: u8) Error!i128 {
    const kept: i64 = @min(places, scale);
    // Clamped: beyond 38 digits only the direction matters.
    const drop: u64 = @intCast(@min(@as(i128, scale) - kept, 1000));
    const q: i256 = dropDigits(v, drop, mode);
    // q counts units of 10^-kept; the result counts units of 10^-to.
    const up: u64 = @intCast(@min(@as(i128, to) - kept, 1000));
    if (q == 0) return 0;
    if (up > 2 * max_precision) return error.Overflow;
    var r: i256 = q;
    var e = up;
    while (e > 0) {
        const step: u8 = @intCast(@min(e, max_precision));
        r = std.math.mul(i256, r, pow10(step)) catch return error.Overflow;
        e -= step;
    }
    if (!fits(r, precision)) return error.Overflow;
    return @intCast(r);
}

/// `v` divided by 10^`n`, rounded by `mode`. Every `i128` is below half of
/// 10^39, so beyond 38 digits only the direction is left.
pub fn dropDigits(v: i128, n: u64, mode: RoundMode) i128 {
    if (n == 0) return v;
    if (n > max_precision) return switch (mode) {
        .half_away, .toward_zero => 0,
        .up => @intFromBool(v > 0),
        .down => -@as(i128, @intFromBool(v < 0)),
    };
    const divisor = pow10(@intCast(n));
    const q = @divTrunc(v, divisor);
    const r = @rem(v, divisor);
    if (r == 0) return q;
    return switch (mode) {
        .toward_zero => q,
        .half_away => if (@abs(r) * 2 >= @abs(divisor)) (if (v < 0) q - 1 else q + 1) else q,
        .up => if (v > 0) q + 1 else q,
        .down => if (v < 0) q - 1 else q,
    };
}

const testing = std.testing;

fn d(p: u8, s: u8) Decimal {
    return .{ .precision = p, .scale = s };
}

test "result types" {
    try testing.expect(addType(d(2, 1), d(2, 1)).eql(d(3, 1)));
    try testing.expect(addType(d(3, 2), d(19, 0)).eql(d(22, 2)));
    try testing.expect(addType(d(38, 0), d(1, 0)).eql(d(38, 0)));
    try testing.expect((try mulType(d(2, 1), d(3, 2))).eql(d(5, 3)));
    try testing.expect((try mulType(d(30, 10), d(30, 10))).eql(d(38, 20)));
    try testing.expectError(error.ScaleTooLarge, mulType(d(38, 20), d(38, 20)));
    try testing.expect(divType(d(19, 0), d(19, 0)).eql(d(25, 6)));
    try testing.expect(divType(d(2, 1), d(19, 0)).eql(d(8, 7)));
    try testing.expect(divType(d(10, 10), d(1, 0)).eql(d(12, 12)));
    try testing.expect(divType(d(30, 20), d(1, 0)).eql(d(30, 20)));
    try testing.expect(modType(d(2, 1), d(19, 0)).eql(d(20, 1)));
}

test "rescale rounds half away from zero" {
    try testing.expectEqual(13, try rescale(125, 2, 1, 3)); // 1.25 → 1.3
    try testing.expectEqual(-13, try rescale(-125, 2, 1, 3));
    try testing.expectEqual(12, try rescale(124, 2, 1, 3));
    try testing.expectEqual(3, try rescale(25, 1, 0, 1)); // 2.5 → 3
    try testing.expectEqual(-3, try rescale(-25, 1, 0, 1));
    try testing.expectEqual(1500, try rescale(15, 1, 3, 4));
    try testing.expectError(error.Overflow, rescale(15, 1, 3, 3));
}

test "add, sub, mul" {
    // 0.1 + 0.2 = 0.3
    try testing.expectEqual(3, try add(1, 1, 2, 1, addType(d(2, 1), d(2, 1))));
    // 1.50 + 1 = 2.50
    try testing.expectEqual(250, try add(150, 2, 1, 0, addType(d(3, 2), d(19, 0))));
    try testing.expectEqual(-50, try sub(100, 2, 15, 1, d(4, 2)));
    // 1.5 * 2.25 = 3.375
    try testing.expectEqual(3375, try mul(15, 225, try mulType(d(2, 1), d(3, 2))));
    const big = pow10(38) - 1;
    try testing.expectError(error.Overflow, add(big, 0, 1, 0, d(38, 0)));
    try testing.expectError(error.Overflow, mul(big, 10, d(38, 0)));
    try testing.expectEqual(big, try add(big - 1, 0, 1, 0, d(38, 0)));
    // the boundary between i64 and i128 storage
    try testing.expectEqual(pow10(18), try add(pow10(18) - 1, 0, 1, 0, d(19, 0)));
    try testing.expectError(error.Overflow, add(pow10(18) - 1, 0, 1, 0, d(18, 0)));
}

test "division" {
    // 7 / 2 = 3.500000
    try testing.expectEqual(3500000, try div(7, 0, 2, 0, divType(d(19, 0), d(19, 0))));
    // 7.0 / 2 = 3.5000000
    try testing.expectEqual(35000000, try div(70, 1, 2, 0, divType(d(2, 1), d(19, 0))));
    // 1.0 / 3 = 0.3333333, 2.0 / 3 = 0.6666667, -2.0 / 3 = -0.6666667
    try testing.expectEqual(3333333, try div(10, 1, 3, 0, divType(d(2, 1), d(19, 0))));
    try testing.expectEqual(6666667, try div(20, 1, 3, 0, divType(d(2, 1), d(19, 0))));
    try testing.expectEqual(-6666667, try div(-20, 1, 3, 0, divType(d(2, 1), d(19, 0))));
    try testing.expectEqual(-6666667, try div(20, 1, -3, 0, divType(d(2, 1), d(19, 0))));
    // 0.3 / 3 = 0.1000000
    try testing.expectEqual(1000000, try div(3, 1, 3, 0, divType(d(2, 1), d(19, 0))));
    // dividing by a decimal with a large scale needs a wide intermediate
    try testing.expectEqual(pow10(37) * 2, try div(2, 0, 1, 37, d(38, 0)));
    try testing.expectError(error.DivisionByZero, div(1, 0, 0, 0, d(25, 6)));
    try testing.expectError(error.Overflow, div(pow10(38) - 1, 0, 1, 1, d(38, 0)));
}

test "modulo takes the sign of the dividend" {
    // 7.5 % 2 = 1.5, -7 % 2 = -1
    try testing.expectEqual(15, try mod(75, 1, 2, 0, modType(d(2, 1), d(19, 0))));
    try testing.expectEqual(-1, try mod(-7, 0, 2, 0, d(19, 0)));
    try testing.expectEqual(1, try mod(7, 0, -2, 0, d(19, 0)));
    try testing.expectError(error.DivisionByZero, mod(5, 0, 0, 0, d(19, 0)));
}

test "property: add and mul agree with i256 reference" {
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    for (0..2000) |_| {
        const a = random.intRangeAtMost(i128, -pow10(18), pow10(18));
        const b = random.intRangeAtMost(i128, -pow10(18), pow10(18));
        const sa = random.intRangeAtMost(u8, 0, 10);
        const sb = random.intRangeAtMost(u8, 0, 10);
        const t = addType(d(19 + sa, sa), d(19 + sb, sb));
        const s = @max(sa, sb);
        const want: i256 = @as(i256, a) * pow10(s - sa) + @as(i256, b) * pow10(s - sb);
        try testing.expectEqual(want, @as(i256, try add(a, sa, b, sb, t)));
        const product = try mul(a, b, d(38, sa + sb));
        try testing.expectEqual(@as(i256, a) * b, @as(i256, product));
    }
}

test "roundScaled" {
    // 1.2345 to 2 places at scale 2; kept at scale 4.
    try testing.expectEqual(@as(i128, 123), try roundScaled(12345, 4, 2, .half_away, 2, 4));
    try testing.expectEqual(@as(i128, 12300), try roundScaled(12345, 4, 2, .toward_zero, 4, 6));
    // Halfway away from zero, both signs; a carry into a new digit.
    try testing.expectEqual(@as(i128, 3), try roundScaled(25, 1, 0, .half_away, 0, 2));
    try testing.expectEqual(@as(i128, -3), try roundScaled(-25, 1, 0, .half_away, 0, 2));
    try testing.expectEqual(@as(i128, 100), try roundScaled(999, 2, 1, .half_away, 1, 3));
    // Negative places: 1234.5 to hundreds.
    try testing.expectEqual(@as(i128, 1200), try roundScaled(12345, 1, -2, .half_away, 0, 5));
    try testing.expectEqual(@as(i128, 1300), try roundScaled(1250, 0, -2, .half_away, 0, 5));
    // ceil and floor.
    try testing.expectEqual(@as(i128, 2), try roundScaled(12, 1, 0, .up, 0, 2));
    try testing.expectEqual(@as(i128, -1), try roundScaled(-12, 1, 0, .up, 0, 2));
    try testing.expectEqual(@as(i128, -2), try roundScaled(-12, 1, 0, .down, 0, 2));
    // More places than the scale change nothing; far beyond 38 digits.
    try testing.expectEqual(@as(i128, 12345), try roundScaled(12345, 4, 9, .half_away, 4, 5));
    try testing.expectEqual(@as(i128, 0), try roundScaled(12345, 2, -40, .half_away, 0, 4));
    try testing.expectEqual(@as(i128, 0), try roundScaled(12345, 2, std.math.minInt(i64) + 100, .half_away, 0, 4));
    // A carry beyond the precision.
    const nines = pow10(38) - 1;
    try testing.expectError(error.Overflow, roundScaled(nines, 0, -1, .half_away, 0, 38));
    try testing.expectError(error.Overflow, roundScaled(-nines, 0, -1, .half_away, 0, 38));
    try testing.expectEqual(@as(i128, 0), dropDigits(nines, 39, .half_away));
    try testing.expectEqual(@as(i128, 1), dropDigits(nines, 39, .up));
    try testing.expectEqual(@as(i128, -1), dropDigits(-nines, 39, .down));
}
