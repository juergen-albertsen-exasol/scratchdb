//! `INTERVAL` values (sql-types spec, "Interval type", "Interval
//! literals"; design D4 of dates-and-times): months, days and microseconds
//! kept apart, compared by their length with a month of 30 days and a day
//! of 24 hours; checked arithmetic; the unit text parser and the value
//! text writer.
//!
//! Fractions carry down as PostgreSQL's `interval_mul` carries them: a
//! fraction of a month into days at 30 days per month, a fraction of a day
//! into microseconds at 24 hours per day, microseconds rounded half away
//! from zero.
const std = @import("std");

pub const day_us: i64 = 86_400_000_000;
pub const hour_us: i64 = 3_600_000_000;
pub const minute_us: i64 = 60_000_000;
pub const second_us: i64 = 1_000_000;
/// A month in microseconds, for comparisons (30 days).
pub const month_us: i64 = 30 * day_us;

/// Three signed parts, kept apart. 16 bytes, the layout of the vector
/// data (`Physical.interval`).
pub const Interval = extern struct {
    months: i32 = 0,
    days: i32 = 0,
    micros: i64 = 0,

    pub fn eqlParts(a: Interval, b: Interval) bool {
        return a.months == b.months and a.days == b.days and a.micros == b.micros;
    }
};

pub const Error = error{
    /// A part does not fit its range.
    Overflow,
};

pub const ParseError = error{
    /// The text is not an interval.
    InvalidText,
    /// A part does not fit its range.
    OutOfRange,
};

/// The length in microseconds, a month counting 30 days and a day 24
/// hours: the key for comparing, sorting and hashing.
pub fn normalized(i: Interval) i128 {
    return @as(i128, i.months) * month_us + @as(i128, i.days) * day_us + i.micros;
}

pub fn compare(a: Interval, b: Interval) std.math.Order {
    return std.math.order(normalized(a), normalized(b));
}

/// Checks that wide parts fit and builds the interval.
pub fn fromWide(months: i128, days: i128, micros: i128) Error!Interval {
    return .{
        .months = std.math.cast(i32, months) orelse return error.Overflow,
        .days = std.math.cast(i32, days) orelse return error.Overflow,
        .micros = std.math.cast(i64, micros) orelse return error.Overflow,
    };
}

pub fn add(a: Interval, b: Interval) Error!Interval {
    return fromWide(@as(i128, a.months) + b.months, @as(i128, a.days) + b.days, @as(i128, a.micros) + b.micros);
}

pub fn sub(a: Interval, b: Interval) Error!Interval {
    return fromWide(@as(i128, a.months) - b.months, @as(i128, a.days) - b.days, @as(i128, a.micros) - b.micros);
}

pub fn negate(a: Interval) Error!Interval {
    return fromWide(-@as(i128, a.months), -@as(i128, a.days), -@as(i128, a.micros));
}

/// Multiplies every part by an integer, exactly.
pub fn mulInt(a: Interval, n: i64) Error!Interval {
    return fromWide(@as(i128, a.months) * n, @as(i128, a.days) * n, @as(i128, a.micros) * n);
}

/// Rounds half away from zero to an integer, failing beyond `i128`'s
/// comfortable range or for non-finite values.
fn roundWide(x: f64) Error!i128 {
    if (!std.math.isFinite(x) or @abs(x) > 1e30) return error.Overflow;
    return @intFromFloat(@round(x));
}

fn truncWide(x: f64) Error!i128 {
    if (!std.math.isFinite(x) or @abs(x) > 1e30) return error.Overflow;
    return @intFromFloat(@trunc(x));
}

/// Multiplies by a factor, carrying fractions down as PostgreSQL does.
pub fn mulFloat(a: Interval, factor: f64) Error!Interval {
    const months_f = @as(f64, @floatFromInt(a.months)) * factor;
    const months = try truncWide(months_f);
    const month_rest_days = (months_f - @as(f64, @floatFromInt(months))) * 30;
    const month_rest_whole = try truncWide(month_rest_days);
    const days_f = @as(f64, @floatFromInt(a.days)) * factor;
    const days = try truncWide(days_f);
    const day_rest = (days_f - @as(f64, @floatFromInt(days))) + (month_rest_days - @as(f64, @floatFromInt(month_rest_whole)));
    const micros_f = @as(f64, @floatFromInt(a.micros)) * factor + day_rest * @as(f64, @floatFromInt(day_us));
    const micros = try roundWide(micros_f);
    return fromWide(months, days + month_rest_whole, micros);
}

/// Divides by a divisor, as `mulFloat` by its inverse would, but dividing
/// each part so that `INTERVAL '1 day' / 3` is exactly 8 hours.
pub fn divFloat(a: Interval, divisor: f64) error{ Overflow, DivisionByZero }!Interval {
    return divWide(a.months, a.days, a.micros, divisor);
}

/// `divFloat` of parts that may exceed their ranges (the sums of `avg`);
/// only the result is checked.
pub fn divWide(months_in: i128, days_in: i128, micros_in: i128, divisor: f64) error{ Overflow, DivisionByZero }!Interval {
    if (divisor == 0) return error.DivisionByZero;
    const months_f = @as(f64, @floatFromInt(months_in)) / divisor;
    const months = try truncWide(months_f);
    const month_rest_days = (months_f - @as(f64, @floatFromInt(months))) * 30;
    const month_rest_whole = try truncWide(month_rest_days);
    const days_f = @as(f64, @floatFromInt(days_in)) / divisor;
    const days = try truncWide(days_f);
    const day_rest = (days_f - @as(f64, @floatFromInt(days))) + (month_rest_days - @as(f64, @floatFromInt(month_rest_whole)));
    const micros_f = @as(f64, @floatFromInt(micros_in)) / divisor + day_rest * @as(f64, @floatFromInt(day_us));
    const micros = try roundWide(micros_f);
    return fromWide(months, days + month_rest_whole, micros);
}

/// The units of interval text and of `INTERVAL '<n>' <unit>`.
pub const Unit = enum {
    microsecond,
    millisecond,
    second,
    minute,
    hour,
    day,
    week,
    month,
    quarter,
    year,
    decade,
    century,
    millennium,

    const Part = enum { months, days, micros };

    fn part(u: Unit) Part {
        return switch (u) {
            .microsecond, .millisecond, .second, .minute, .hour => .micros,
            .day, .week => .days,
            .month, .quarter, .year, .decade, .century, .millennium => .months,
        };
    }

    /// How many of the part's units one unit is.
    fn multiplier(u: Unit) i64 {
        return switch (u) {
            .microsecond => 1,
            .millisecond => 1000,
            .second => second_us,
            .minute => minute_us,
            .hour => hour_us,
            .day => 1,
            .week => 7,
            .month => 1,
            .quarter => 3,
            .year => 12,
            .decade => 120,
            .century => 1200,
            .millennium => 12000,
        };
    }
};

const text_units = [_]struct { []const u8, Unit }{
    .{ "microsecond", .microsecond }, .{ "microseconds", .microsecond }, .{ "us", .microsecond },
    .{ "millisecond", .millisecond }, .{ "milliseconds", .millisecond }, .{ "ms", .millisecond },
    .{ "second", .second },           .{ "seconds", .second },           .{ "sec", .second },
    .{ "secs", .second },             .{ "s", .second },                 .{ "minute", .minute },
    .{ "minutes", .minute },          .{ "min", .minute },               .{ "mins", .minute },
    .{ "m", .minute },                .{ "hour", .hour },                .{ "hours", .hour },
    .{ "hr", .hour },                 .{ "hrs", .hour },                 .{ "h", .hour },
    .{ "day", .day },                 .{ "days", .day },                 .{ "d", .day },
    .{ "week", .week },               .{ "weeks", .week },               .{ "w", .week },
    .{ "month", .month },             .{ "months", .month },             .{ "mon", .month },
    .{ "mons", .month },              .{ "year", .year },                .{ "years", .year },
    .{ "yr", .year },                 .{ "yrs", .year },                 .{ "y", .year },
    .{ "decade", .decade },           .{ "decades", .decade },           .{ "century", .century },
    .{ "centuries", .century },       .{ "millennium", .millennium },    .{ "millennia", .millennium },
};

const keyword_units = [_]struct { []const u8, Unit }{
    .{ "year", .year },               .{ "years", .year },
    .{ "quarter", .quarter },         .{ "quarters", .quarter },
    .{ "month", .month },             .{ "months", .month },
    .{ "week", .week },               .{ "weeks", .week },
    .{ "day", .day },                 .{ "days", .day },
    .{ "hour", .hour },               .{ "hours", .hour },
    .{ "minute", .minute },           .{ "minutes", .minute },
    .{ "second", .second },           .{ "seconds", .second },
    .{ "millisecond", .millisecond }, .{ "milliseconds", .millisecond },
    .{ "microsecond", .microsecond }, .{ "microseconds", .microsecond },
};

fn lookupUnit(table: anytype, name: []const u8) ?Unit {
    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(entry[0], name)) return entry[1];
    }
    return null;
}

/// The unit after `INTERVAL '<n>'` or `INTERVAL <expr>` (`YEAR` to
/// `MICROSECOND` and their plurals), or null.
pub fn keywordUnit(name: []const u8) ?Unit {
    return lookupUnit(keyword_units, name);
}

/// Parts being summed while reading text; checked against the parts'
/// ranges at the end.
const Accumulator = struct {
    months: i128 = 0,
    days: i128 = 0,
    micros: i128 = 0,

    fn finish(acc: Accumulator) ParseError!Interval {
        return fromWide(acc.months, acc.days, acc.micros) catch error.OutOfRange;
    }

    /// Adds `whole + numerator / 10^scale` (both carrying the number's
    /// sign) of `unit`, carrying fractions down.
    fn addNumber(acc: *Accumulator, n: Number, unit: Unit) ParseError!void {
        const mult = unit.multiplier();
        const whole = std.math.mul(i128, n.whole, mult) catch return error.OutOfRange;
        // The fraction in the part's units, as a numerator over 10^scale.
        const frac = n.numerator * mult;
        const denom = pow10(n.scale);
        switch (unit.part()) {
            .micros => {
                acc.micros += whole + roundDiv(frac, denom);
            },
            .days => {
                acc.days += whole + @divTrunc(frac, denom);
                acc.micros += roundDiv(@rem(frac, denom) * day_us, denom);
            },
            .months => {
                acc.months += whole + @divTrunc(frac, denom);
                const days_num = @rem(frac, denom) * 30;
                acc.days += @divTrunc(days_num, denom);
                acc.micros += roundDiv(@rem(days_num, denom) * day_us, denom);
            },
        }
        if (@abs(acc.months) > 1 << 64 or @abs(acc.days) > 1 << 64 or @abs(acc.micros) > 1 << 80) return error.OutOfRange;
    }
};

fn pow10(n: u8) i128 {
    var r: i128 = 1;
    for (0..n) |_| r *= 10;
    return r;
}

/// `a / b` rounded half away from zero (`b` > 0).
fn roundDiv(a: i128, b: i128) i128 {
    const q = @divTrunc(a, b);
    const r = @rem(a, b);
    if (2 * @abs(r) >= b) return if (a < 0) q - 1 else q + 1;
    return q;
}

/// A signed decimal number: `whole + numerator / 10^scale`, both parts
/// with the number's sign. Fraction digits beyond 18 are ignored.
const Number = struct {
    whole: i128,
    numerator: i128,
    scale: u8,
};

const max_fraction_digits = 18;

/// Reads `[+-]digits[.digits]` or `[+-].digits` at `s[i.*..]`; null if no
/// digit is there.
fn readNumber(s: []const u8, i: *usize) ParseError!?Number {
    var j = i.*;
    var negative = false;
    if (j < s.len and (s[j] == '+' or s[j] == '-')) {
        negative = s[j] == '-';
        j += 1;
    }
    var whole: i128 = 0;
    var any = false;
    while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) {
        whole = whole * 10 + (s[j] - '0');
        if (whole > std.math.maxInt(i64)) return error.OutOfRange;
        any = true;
    }
    var numerator: i128 = 0;
    var scale: u8 = 0;
    if (j < s.len and s[j] == '.') {
        j += 1;
        while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) {
            any = true;
            if (scale < max_fraction_digits) {
                numerator = numerator * 10 + (s[j] - '0');
                scale += 1;
            }
        }
    }
    if (!any) return null;
    i.* = j;
    return .{
        .whole = if (negative) -whole else whole,
        .numerator = if (negative) -numerator else numerator,
        .scale = scale,
    };
}

/// Reads one or two digits.
fn readTwoDigits(s: []const u8, i: *usize) ?i64 {
    var j = i.*;
    var v: i64 = 0;
    while (j < s.len and j - i.* < 2 and std.ascii.isDigit(s[j])) : (j += 1) v = v * 10 + (s[j] - '0');
    if (j == i.*) return null;
    i.* = j;
    return v;
}

/// Reads the rest of a time `H:MM[:SS[.f]]` after its hours and `:`;
/// returns its microseconds (unsigned).
fn readTimeRest(s: []const u8, i: *usize, hours: i128) ParseError!i128 {
    const minutes = readTwoDigits(s, i) orelse return error.InvalidText;
    if (minutes > 59) return error.InvalidText;
    var micros: i128 = hours * hour_us + @as(i128, minutes) * minute_us;
    if (i.* < s.len and s[i.*] == ':') {
        i.* += 1;
        const seconds = readTwoDigits(s, i) orelse return error.InvalidText;
        if (seconds > 59) return error.InvalidText;
        micros += @as(i128, seconds) * second_us;
        if (i.* < s.len and s[i.*] == '.') {
            i.* += 1;
            var numerator: i128 = 0;
            var scale: u8 = 0;
            const start = i.*;
            while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) {
                if (scale < max_fraction_digits) {
                    numerator = numerator * 10 + (s[i.*] - '0');
                    scale += 1;
                }
            }
            if (i.* == start) return error.InvalidText;
            micros += roundDiv(numerator * second_us, pow10(scale));
        }
    }
    return micros;
}

/// Reads interval unit text (sql-types spec, "Interval literals"): numbers
/// followed by units, a time `[-]H:MM[:SS[.f]]`, a number alone meaning
/// seconds. Parts written more than once add up.
pub fn parse(input: []const u8) ParseError!Interval {
    const s = std.mem.trim(u8, input, " \t\r\n");
    if (s.len == 0) return error.InvalidText;
    var acc: Accumulator = .{};
    var i: usize = 0;
    while (true) {
        while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        if (i == s.len) break;
        const negative = s[i] == '-';
        const n = (try readNumber(s, &i)) orelse return error.InvalidText;
        if (i < s.len and s[i] == ':') {
            // A time: the number was its hours.
            if (n.scale != 0) return error.InvalidText;
            i += 1;
            const micros = try readTimeRest(s, &i, @intCast(@abs(n.whole)));
            acc.micros += if (negative) -micros else micros;
            if (i < s.len and !std.ascii.isWhitespace(s[i])) return error.InvalidText;
            continue;
        }
        while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        const word_start = i;
        while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
        const word = s[word_start..i];
        const unit: Unit = if (word.len == 0) .second else lookupUnit(text_units, word) orelse return error.InvalidText;
        if (i < s.len and !std.ascii.isWhitespace(s[i])) return error.InvalidText;
        try acc.addNumber(n, unit);
    }
    return acc.finish();
}

/// `INTERVAL '<n>' <unit>`: `n` is a signed number with an optional
/// fraction.
pub fn fromText(input: []const u8, unit: Unit) ParseError!Interval {
    const s = std.mem.trim(u8, input, " \t\r\n");
    var i: usize = 0;
    const n = (try readNumber(s, &i)) orelse return error.InvalidText;
    if (i != s.len) return error.InvalidText;
    var acc: Accumulator = .{};
    try acc.addNumber(n, unit);
    return acc.finish();
}

/// One `unit` as an interval (`INTERVAL expr unit` multiplies it).
pub fn ofUnit(unit: Unit) Interval {
    const mult = unit.multiplier();
    return switch (unit.part()) {
        .micros => .{ .micros = mult },
        .days => .{ .days = @intCast(mult) },
        .months => .{ .months = @intCast(mult) },
    };
}

fn writeCount(w: *std.Io.Writer, wrote: *bool, n: i64, comptime singular: []const u8) std.Io.Writer.Error!void {
    if (n == 0) return;
    if (wrote.*) try w.writeByte(' ');
    try w.print("{d} " ++ singular, .{n});
    if (n != 1 and n != -1) try w.writeByte('s');
    wrote.* = true;
}

/// Writes the fraction of a second (`micros` < 1,000,000) as `.` and its
/// digits without trailing zeros; nothing when zero.
pub fn writeFraction(w: *std.Io.Writer, micros: u64) std.Io.Writer.Error!void {
    if (micros == 0) return;
    var digits: [6]u8 = undefined;
    var v = micros;
    var k: usize = 6;
    while (k > 0) {
        k -= 1;
        digits[k] = @intCast('0' + v % 10);
        v /= 10;
    }
    var end: usize = 6;
    while (digits[end - 1] == '0') end -= 1;
    try w.writeByte('.');
    try w.writeAll(digits[0..end]);
}

/// The value text (sql-types spec, "Interval type"), DuckDB's style:
/// `1 year 2 months 3 days 04:05:06.5`.
pub fn write(w: *std.Io.Writer, i: Interval) std.Io.Writer.Error!void {
    var wrote = false;
    try writeCount(w, &wrote, @divTrunc(i.months, 12), "year");
    try writeCount(w, &wrote, @rem(i.months, 12), "month");
    try writeCount(w, &wrote, i.days, "day");
    if (i.micros == 0 and wrote) return;
    if (wrote) try w.writeByte(' ');
    if (i.micros < 0) try w.writeByte('-');
    const m: u64 = @abs(i.micros);
    const h: u64 = hour_us;
    const mi: u64 = minute_us;
    const sec: u64 = second_us;
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ m / h, (m / mi) % 60, (m / sec) % 60 });
    try writeFraction(w, m % sec);
}

const testing = std.testing;

fn expectText(expected: []const u8, i: Interval) !void {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write(&w, i);
    try testing.expectEqualStrings(expected, w.buffered());
}

fn expectParsed(expected: []const u8, input: []const u8) !void {
    try expectText(expected, try parse(input));
}

test "value text" {
    try expectText("1 year 2 months", .{ .months = 14 });
    try expectText("-1 year -2 months", .{ .months = -14 });
    try expectText("1 month -2 days -03:00:00", .{ .months = 1, .days = -2, .micros = -3 * hour_us });
    try expectText("00:00:00", .{});
    try expectText("100:00:00.5", .{ .micros = 100 * hour_us + 500_000 });
    try expectText("1 day", .{ .days = 1 });
    try expectText("-1 day", .{ .days = -1 });
    try expectText("-01:00:00", .{ .micros = -hour_us });
    try expectText("00:00:00.000001", .{ .micros = 1 });
    try expectText("2 years", .{ .months = 24 });
    try expectText("-1 day -01:00:00.5", .{ .days = -1, .micros = -hour_us - 500_000 });
    try expectText("-178956970 years -8 months -2147483648 days -2562047788:00:54.775808", .{
        .months = std.math.minInt(i32),
        .days = std.math.minInt(i32),
        .micros = std.math.minInt(i64),
    });
}

test "unit text" {
    try expectParsed("1 year 2 months 3 days 04:05:06.5", "1 year 2 months 3 days 04:05:06.5");
    try expectParsed("1 month 02:03:04", "1 mon 2 hrs 3 mins 4 secs");
    try expectParsed("14 days", "2 weeks");
    try expectParsed("10 years", "1 decade");
    try expectParsed("01:30:00", "1:30");
    try expectParsed("00:00:05", "5");
    try expectParsed("-01:30:00", "-1:30");
    try expectParsed("00:00:00.001001", "1 millisecond 1 microsecond");
    try expectParsed("2 days", "1 DAY 1 day");
    try expectParsed("40 days", "40 days");
    try expectParsed("25:00:00", "25 hours");
    try expectParsed("1 month 40 days 25:00:00", "1 month 40 days 25 hours");
    try expectParsed("1 month -2 days -03:00:00", "1 month -2 days -03:00:00");
    try expectParsed("100 years", "1 century");
    try expectParsed("200 years", "2 centuries");
    try expectParsed("1000 years", "1 millennium");
    try expectParsed("2000 years", "2 millennia");
    try expectParsed("1 year", "1 y");
    try expectParsed("1 year", "1 yr");
    try expectParsed("2 years", "2 yrs");
    try expectParsed("7 days", "1 w");
    try expectParsed("1 day", "1 d");
    try expectParsed("01:00:00", "1 h");
    try expectParsed("00:01:00", "1 m");
    try expectParsed("00:00:01", "1 s");
    try expectParsed("00:00:00.001", "1 ms");
    try expectParsed("00:00:00.000001", "1 us");
    try expectParsed("1 day", "1day");
    try expectParsed("01:30:00.25", "1:30:00.25");
    try expectParsed("1 day 02:00:00", " 1 day 2 hours ");
}

test "fractions carry down" {
    try expectParsed("1 year 6 months", "1.5 years");
    try expectParsed("1 month 15 days", "1.5 months");
    try expectParsed("1 day 12:00:00", "1.5 days");
    try expectParsed("00:00:00.000001", "0.0000005 seconds");
    try expectParsed("-00:00:00.000001", "-0.0000005 seconds");
    try expectParsed("01:30:00", "1.5 hours");
    try expectParsed("10 days 12:00:00", "1.5 weeks");
    try expectParsed("1 month 3 days", "1.1 months");
    try expectText("01:30:00", try fromText("1.5", .hour));
    try expectText("3 months", try fromText("1", .quarter));
    try expectText("-2 years", try fromText("-2", .year));
    try expectText("01:30:00", try fromText("90", .minute));
}

test "invalid and out of range text" {
    for ([_][]const u8{ "1 fortnight", "P1D", "abc", "", "1 day ago", "1:60", "1:30:60", "1.5:30", "--1 day", "1 day,", "." }) |s| {
        try testing.expectError(error.InvalidText, parse(s));
    }
    try testing.expectError(error.OutOfRange, parse("2147483648 days"));
    try testing.expectError(error.OutOfRange, parse("2147483648 months"));
    try testing.expectError(error.OutOfRange, parse("178956971 years"));
    try testing.expectError(error.OutOfRange, parse("99999999999999999999 hours"));
    try testing.expectError(error.InvalidText, fromText("abc", .day));
    try testing.expectError(error.InvalidText, fromText("1 day", .day));
    try testing.expectEqual(Interval{ .days = std.math.maxInt(i32) }, try parse("2147483647 days"));
    try testing.expectEqual(Interval{ .days = std.math.minInt(i32) }, try parse("-2147483648 days"));
}

test "comparison by length" {
    try testing.expectEqual(std.math.Order.eq, compare(.{ .months = 1 }, .{ .days = 30 }));
    try testing.expectEqual(std.math.Order.eq, compare(.{ .days = 1 }, .{ .micros = 24 * hour_us }));
    try testing.expectEqual(std.math.Order.lt, compare(.{ .months = 1 }, .{ .days = 31 }));
    try testing.expectEqual(std.math.Order.lt, compare(.{ .days = -1 }, .{}));
    try testing.expectEqual(std.math.Order.gt, compare(.{ .months = 12 }, .{ .days = 359 }));
    try testing.expectEqual(std.math.Order.lt, compare(.{ .months = 12 }, .{ .days = 364 }));
}

test "arithmetic" {
    try expectText("1 day 01:00:00", try add(.{ .days = 1 }, .{ .micros = hour_us }));
    try expectText("-1 month -1 day", try negate(.{ .months = 1, .days = 1 }));
    try expectText("1 month 15 days", try mulFloat(.{ .months = 1 }, 1.5));
    try expectText("08:00:00", try divFloat(.{ .days = 1 }, 3));
    try expectText("03:00:00", try mulInt(.{ .micros = hour_us + 30 * minute_us }, 2));
    try expectText("1 month -1 day", try sub(.{ .months = 1 }, .{ .days = 1 }));
    try expectText("2 months", try divFloat(.{ .months = 1 }, 0.5));
    try expectText("10 days 08:40:00", try divFloat(.{ .months = 1, .days = 1, .micros = 2 * hour_us }, 3));
    try expectText("1 day 12:00:00", try mulFloat(.{ .days = 1 }, 1.5));
    try testing.expectError(error.Overflow, add(.{ .months = std.math.maxInt(i32) }, .{ .months = 1 }));
    try testing.expectError(error.Overflow, negate(.{ .days = std.math.minInt(i32) }));
    try testing.expectError(error.Overflow, mulInt(.{ .micros = std.math.maxInt(i64) }, 2));
    try testing.expectError(error.Overflow, mulFloat(.{ .days = 1 }, std.math.inf(f64)));
    try testing.expectError(error.Overflow, mulFloat(.{ .days = 1 }, std.math.nan(f64)));
    try testing.expectError(error.DivisionByZero, divFloat(.{ .days = 1 }, 0));
}

test "keyword units" {
    try testing.expectEqual(Unit.quarter, keywordUnit("QUARTER").?);
    try testing.expectEqual(Unit.day, keywordUnit("days").?);
    try testing.expect(keywordUnit("FORTNIGHT") == null);
    try testing.expect(keywordUnit("mon") == null);
    try testing.expectEqual(Interval{ .months = 3 }, ofUnit(.quarter));
    try testing.expectEqual(Interval{ .micros = hour_us }, ofUnit(.hour));
}

fn fuzzParse(_: void, smith: *std.testing.Smith) anyerror!void {
    var input_buf: [128]u8 = undefined;
    const input = input_buf[0..smith.slice(&input_buf)];
    const i = parse(input) catch return;
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write(&w, i);
    // The value text reads back to the same parts.
    const again = try parse(w.buffered());
    try testing.expect(i.eqlParts(again));
}

test "fuzz interval text" {
    try testing.fuzz({}, fuzzParse, .{ .corpus = &.{
        "1 year 2 months 3 days 04:05:06.5",
        "-1:30",
        "1.5 months",
        "0.0000005 seconds",
        "2147483647 days",
        "1 mon 2 hrs 3 mins 4 secs",
        "100:00:00.5",
    } });
}
