//! Dates and times (sql-types spec, "Date and time types", "Date and time
//! text", "Date and time arithmetic"; design D3, D4 of dates-and-times):
//! the proleptic Gregorian calendar, the range of years 1 to 9999, interval
//! arithmetic on timestamps, the fields of `EXTRACT` and the units of
//! `date_trunc`, and reading and writing the ISO text forms.
//!
//! `DATE` is days since 1970-01-01 (`i32`), `TIME` microseconds since
//! midnight (`i64`, 0 to `day_us`), `TIMESTAMP` microseconds since
//! 1970-01-01 00:00:00 (`i64`). Nothing here allocates.
const std = @import("std");
const interval = @import("interval.zig");
const Interval = interval.Interval;

pub const day_us = interval.day_us;
pub const hour_us = interval.hour_us;
pub const minute_us = interval.minute_us;
pub const second_us = interval.second_us;

/// `0001-01-01`.
pub const min_date: i32 = -719_162;
/// `9999-12-31`.
pub const max_date: i32 = 2_932_896;
/// `0001-01-01 00:00:00`.
pub const min_timestamp: i64 = @as(i64, min_date) * day_us;
/// `9999-12-31 23:59:59.999999`.
pub const max_timestamp: i64 = (@as(i64, max_date) + 1) * day_us - 1;
/// `24:00:00`, the latest time.
pub const max_time: i64 = day_us;

pub const OutOfRange = error{OutOfRange};

pub const Civil = struct { year: i64, month: u8, day: u8 };

pub fn isLeap(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

pub fn daysInMonth(year: i64, month: u8) u8 {
    return switch (month) {
        2 => if (isLeap(year)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// Days since 1970-01-01 of a civil date (Howard Hinnant's
/// `days_from_civil`), for any year that fits.
pub fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const mp = if (m > 2) m - 3 else m + 9;
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// The civil date of a day number (Howard Hinnant's `civil_from_days`).
pub fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return .{ .year = y, .month = @intCast(m), .day = @intCast(d) };
}

/// The day number of a date in range, or `OutOfRange` (also for a date
/// that does not exist).
pub fn dateFromCivil(year: i64, month: i64, day: i64) OutOfRange!i32 {
    if (year < 1 or year > 9999 or month < 1 or month > 12) return error.OutOfRange;
    if (day < 1 or day > daysInMonth(year, @intCast(month))) return error.OutOfRange;
    return @intCast(daysFromCivil(year, @intCast(month), @intCast(day)));
}

pub fn dateInRange(days: i64) bool {
    return days >= min_date and days <= max_date;
}

pub fn timestampInRange(us: i64) bool {
    return us >= min_timestamp and us <= max_timestamp;
}

/// A date's midnight as a timestamp.
pub fn dateToTimestamp(days: i32) i64 {
    return @as(i64, days) * day_us;
}

/// The date of a timestamp.
pub fn timestampDate(ts: i64) i32 {
    return @intCast(@divFloor(ts, day_us));
}

/// The time of day of a timestamp.
pub fn timestampTime(ts: i64) i64 {
    return @mod(ts, day_us);
}

/// Adds months, keeping the day of the month unless the month is shorter,
/// then the month's last day.
pub fn addMonths(days: i32, months: i64) OutOfRange!i32 {
    const c = civilFromDays(days);
    const total = c.year * 12 + (c.month - 1) + months;
    const year = @divFloor(total, 12);
    const month: u8 = @intCast(@mod(total, 12) + 1);
    if (year < 1 or year > 9999) return error.OutOfRange;
    const day = @min(c.day, daysInMonth(year, month));
    return @intCast(daysFromCivil(year, month, day));
}

/// `ts + i`: months first (by the calendar), then days, then
/// microseconds, each step checked against the range.
pub fn addInterval(ts: i64, i: Interval) OutOfRange!i64 {
    var t = ts;
    if (i.months != 0) {
        const d = try addMonths(timestampDate(t), i.months);
        t = dateToTimestamp(d) + timestampTime(t);
    }
    if (i.days != 0) {
        t = std.math.add(i64, t, std.math.mul(i64, i.days, day_us) catch return error.OutOfRange) catch return error.OutOfRange;
        if (!timestampInRange(t)) return error.OutOfRange;
    }
    if (i.micros != 0) {
        t = std.math.add(i64, t, i.micros) catch return error.OutOfRange;
    }
    if (!timestampInRange(t)) return error.OutOfRange;
    return t;
}

/// `a - b` as whole days of 24 hours and the remaining microseconds, both
/// with the sign of the difference. Never overflows within the range.
pub fn subtractTimestamps(a: i64, b: i64) Interval {
    const diff = a - b;
    return .{ .days = @intCast(@divTrunc(diff, day_us)), .micros = @rem(diff, day_us) };
}

/// `time ± interval`: only the microseconds count, wrapping around
/// midnight. `TIME '24:00:00'` plus nothing stays `24:00:00`.
pub fn addTimeInterval(time: i64, micros: i64) i64 {
    if (micros == 0) return time;
    return @intCast(@mod(@as(i128, time) + micros, day_us));
}

/// Day of the week, 0 (Sunday) to 6.
pub fn dayOfWeek(days: i64) i64 {
    return @mod(days + 4, 7);
}

/// ISO day of the week, 1 (Monday) to 7.
pub fn isoDayOfWeek(days: i64) i64 {
    const d = dayOfWeek(days);
    return if (d == 0) 7 else d;
}

pub const IsoWeek = struct { year: i64, week: i64 };

/// The ISO 8601 week-numbering year and week: the week of the Thursday.
pub fn isoWeek(days: i64) IsoWeek {
    const thursday = days - isoDayOfWeek(days) + 4;
    const year = civilFromDays(thursday).year;
    const jan1 = daysFromCivil(year, 1, 1);
    return .{ .year = year, .week = @divFloor(thursday - jan1, 7) + 1 };
}

/// The English names of the days of the week (from Sunday) and of the
/// months.
pub const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
pub const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

/// The last day of the month of `days`.
pub fn lastDayOfMonth(days: i32) i32 {
    const c = civilFromDays(days);
    return @intCast(daysFromCivil(c.year, c.month, daysInMonth(c.year, c.month)));
}

/// The position of `ts` on the scale of `unit`, for `date_diff`: calendar
/// counts for the units from `month` up, whole units since the epoch
/// (rounded down) below (design D1 of date-time-library). `week` counts
/// days; `date_diff` divides their difference.
pub fn unitPosition(ts: i64, unit: Field) i128 {
    const us: i128 = ts;
    return switch (unit) {
        .millennium, .century, .decade, .year => fieldOfTimestamp(ts, unit),
        .quarter => fieldOfTimestamp(ts, .year) * 4 + fieldOfTimestamp(ts, .quarter),
        .month => fieldOfTimestamp(ts, .year) * 12 + fieldOfTimestamp(ts, .month),
        .week, .day => @divFloor(us, day_us),
        .hour => @divFloor(us, hour_us),
        .minute => @divFloor(us, minute_us),
        .second => @divFloor(us, second_us),
        .millisecond => @divFloor(us, 1000),
        else => us,
    };
}

/// `date_diff(unit, a, b)`: the boundaries of `unit` from `a` to `b`.
pub fn unitDifference(a: i64, b: i64, unit: Field) i128 {
    const d = unitPosition(b, unit) - unitPosition(a, unit);
    return if (unit == .week) @divTrunc(d, 7) else d;
}

/// `age(end, start)` (design D2 of date-time-library, PostgreSQL's
/// `timestamp_age`): field differences, negative fields borrowing from
/// the next larger one, a day the length of the earlier value's month.
pub fn age(end: i64, start: i64) Interval {
    const Fields = struct {
        year: i64,
        month: i64,
        day: i64,
        micros: i64,
        fn of(ts: i64) @This() {
            const c = civilFromDays(timestampDate(ts));
            return .{ .year = c.year, .month = c.month, .day = c.day, .micros = timestampTime(ts) };
        }
    };
    const a = Fields.of(end);
    const b = Fields.of(start);
    const negative = end < start;
    const sign: i64 = if (negative) -1 else 1;
    var micros = sign * (a.micros - b.micros);
    var day = sign * (a.day - b.day);
    var month = sign * (a.month - b.month);
    var year = sign * (a.year - b.year);
    if (micros < 0) {
        micros += day_us;
        day -= 1;
    }
    while (day < 0) {
        // The month of the earlier value.
        const m = if (negative) a else b;
        day += daysInMonth(m.year, @intCast(m.month));
        month -= 1;
    }
    while (month < 0) {
        month += 12;
        year -= 1;
    }
    // Years 1 to 9999: every part fits.
    return .{ .months = @intCast(sign * (year * 12 + month)), .days = @intCast(sign * day), .micros = sign * micros };
}

/// The fields of `EXTRACT` and `date_part`, and (a subset) the units of
/// `date_trunc`.
pub const Field = enum {
    millennium,
    century,
    decade,
    year,
    quarter,
    month,
    week,
    day,
    isoyear,
    dow,
    isodow,
    doy,
    hour,
    minute,
    second,
    millisecond,
    microsecond,
    epoch,
    /// `TIMESTAMP WITH TIME ZONE` only: the offset in seconds east of UTC,
    /// its whole hours, its remaining minutes.
    timezone,
    timezone_hour,
    timezone_minute,

    /// The value's type: a scale for `DECIMAL`, or null for `BIGINT`.
    pub const Result = enum {
        bigint,
        /// `DECIMAL(8,6)`
        second,
        /// `DECIMAL(8,3)`
        millisecond,
        /// `DECIMAL(24,6)`
        epoch,
    };

    pub fn result(f: Field) Result {
        return switch (f) {
            .second => .second,
            .millisecond => .millisecond,
            .epoch => .epoch,
            else => .bigint,
        };
    }

    /// Whether `TIME` values have the field.
    pub fn ofTime(f: Field) bool {
        return switch (f) {
            .hour, .minute, .second, .millisecond, .microsecond, .epoch => true,
            else => false,
        };
    }

    /// Whether `INTERVAL` values have the field.
    pub fn ofInterval(f: Field) bool {
        return switch (f) {
            .isoyear, .week, .dow, .isodow, .doy, .timezone, .timezone_hour, .timezone_minute => false,
            else => true,
        };
    }

    /// Whether only `TIMESTAMP WITH TIME ZONE` values have the field.
    pub fn ofZone(f: Field) bool {
        return f == .timezone or f == .timezone_hour or f == .timezone_minute;
    }

    /// Whether `date_trunc` takes it as a unit.
    pub fn isUnit(f: Field) bool {
        return switch (f) {
            .isoyear, .dow, .isodow, .doy, .epoch, .timezone, .timezone_hour, .timezone_minute => false,
            else => true,
        };
    }
};

/// A field name, case-insensitive, singular or plural.
pub fn fieldFromName(name: []const u8) ?Field {
    if (std.ascii.eqlIgnoreCase(name, "centuries")) return .century;
    if (std.ascii.eqlIgnoreCase(name, "millennia")) return .millennium;
    inline for (@typeInfo(Field).@"enum".field_names, @typeInfo(Field).@"enum".field_values) |f, v| {
        if (std.ascii.eqlIgnoreCase(name, f)) return @fromBackingInt(@intCast(v));
        if (name.len == f.len + 1 and (name[name.len - 1] == 's' or name[name.len - 1] == 'S') and
            std.ascii.eqlIgnoreCase(name[0..f.len], f)) return @fromBackingInt(@intCast(v));
    }
    return null;
}

/// A field of a timestamp (a `DATE` passes its midnight). Decimal fields
/// are scaled integers: `second` at scale 6, `millisecond` at scale 3,
/// `epoch` at scale 6.
pub fn fieldOfTimestamp(ts: i64, f: Field) i128 {
    const days = @divFloor(ts, day_us);
    const tod = @mod(ts, day_us);
    switch (f) {
        .hour, .minute, .second, .millisecond, .microsecond => return fieldOfTime(tod, f),
        .epoch => return ts,
        else => {},
    }
    const c = civilFromDays(days);
    return switch (f) {
        .millennium => @divFloor(c.year + 999, 1000),
        .century => @divFloor(c.year + 99, 100),
        .decade => @divFloor(c.year, 10),
        .year => c.year,
        .quarter => @divFloor(c.month - 1, 3) + 1,
        .month => c.month,
        .day => c.day,
        .week => isoWeek(days).week,
        .isoyear => isoWeek(days).year,
        .dow => dayOfWeek(days),
        .isodow => isoDayOfWeek(days),
        .doy => days - daysFromCivil(c.year, 1, 1) + 1,
        // Returned above, or (zone fields) not fields of a local time.
        .hour, .minute, .second, .millisecond, .microsecond, .epoch, .timezone, .timezone_hour, .timezone_minute => 0,
    };
}

/// A zone field (`Field.ofZone`) of an offset in seconds east of UTC; the
/// hours and minutes keep the offset's sign.
pub fn fieldOfOffset(offset: i32, f: Field) i128 {
    return switch (f) {
        .timezone => offset,
        .timezone_hour => @divTrunc(offset, 3600),
        .timezone_minute => @rem(@divTrunc(offset, 60), 60),
        else => 0,
    };
}

/// A field of a time of day (`Field.ofTime`); other fields give 0.
pub fn fieldOfTime(t: i64, f: Field) i128 {
    return switch (f) {
        .hour => @divFloor(t, hour_us),
        .minute => @mod(@divFloor(t, minute_us), 60),
        // Microseconds within the minute, at the scale of the field.
        .second, .millisecond, .microsecond => @mod(t, minute_us),
        .epoch => t,
        else => 0,
    };
}

/// A field of an interval (`Field.ofInterval`), keeping the sign of its
/// part; other fields give 0.
pub fn fieldOfInterval(i: Interval, f: Field) i128 {
    const years = @divTrunc(i.months, 12);
    return switch (f) {
        .millennium => @divTrunc(years, 1000),
        .century => @divTrunc(years, 100),
        .decade => @divTrunc(years, 10),
        .year => years,
        .quarter => @divTrunc(@rem(i.months, 12), 3) + 1,
        .month => @rem(i.months, 12),
        .day => i.days,
        .hour => @divTrunc(i.micros, hour_us),
        .minute => @rem(@divTrunc(i.micros, minute_us), 60),
        .second, .millisecond, .microsecond => @rem(i.micros, minute_us),
        // A year of 365.25 days, the remaining months of 30 days.
        .epoch => @as(i128, years) * 31_557_600_000_000 + @as(i128, @rem(i.months, 12)) * 30 * day_us +
            @as(i128, i.days) * day_us + i.micros,
        else => 0,
    };
}

/// `date_trunc`: the timestamp with every part smaller than `unit` set to
/// its start (`Field.isUnit`). A century and a millennium start with their
/// year 1; a week with its Monday.
pub fn truncate(ts: i64, unit: Field) OutOfRange!i64 {
    const days = @divFloor(ts, day_us);
    const tod = @mod(ts, day_us);
    const unit_us: i64 = switch (unit) {
        .hour => hour_us,
        .minute => minute_us,
        .second => second_us,
        .millisecond => 1000,
        .microsecond => 1,
        else => 0,
    };
    if (unit_us != 0) return days * day_us + tod - @mod(tod, unit_us);
    if (unit == .day) return days * day_us;
    if (unit == .week) return (days - isoDayOfWeek(days) + 1) * day_us;
    const c = civilFromDays(days);
    var year = c.year;
    var month: u8 = 1;
    switch (unit) {
        .millennium => year = @divFloor(year - 1, 1000) * 1000 + 1,
        .century => year = @divFloor(year - 1, 100) * 100 + 1,
        .decade => year = @divFloor(year, 10) * 10,
        .year => {},
        .quarter => month = (c.month - 1) / 3 * 3 + 1,
        .month => month = c.month,
        // Not units (`Field.isUnit`); the binder refuses them.
        else => return error.OutOfRange,
    }
    if (year < 1) return error.OutOfRange;
    return daysFromCivil(year, month, 1) * day_us;
}

// ---------------------------------------------------------------------------
// Text

pub const ParseError = error{
    /// Not in an accepted form, or a date or time that does not exist.
    InvalidText,
    /// Outside the type's range.
    OutOfRange,
    /// A time zone after the time, in text of a type without one.
    TimeZone,
};

pub const Mode = enum {
    /// Typed literals, casts and adapted literals: surrounding whitespace,
    /// one- or two-digit month, day and time parts.
    normal,
    /// Hive partition values: four-two-two digit dates, two-digit time
    /// parts, nothing around them.
    partition,
};

const whitespace = " \t\r\n\x0b\x0c";

/// Reads `min..max` digits at `s[i.*..]`.
fn readDigits(s: []const u8, i: *usize, min: usize, max: usize) ?i64 {
    var j = i.*;
    var v: i64 = 0;
    while (j < s.len and j - i.* < max and std.ascii.isDigit(s[j])) : (j += 1) v = v * 10 + (s[j] - '0');
    if (j - i.* < min) return null;
    i.* = j;
    return v;
}

/// A date `YYYY-M-D` at `s[i.*..]`, as civil parts (not yet checked).
fn readDate(s: []const u8, i: *usize, mode: Mode) ParseError!Civil {
    const two_min: usize = if (mode == .partition) 2 else 1;
    const year = readDigits(s, i, 4, 4) orelse return error.InvalidText;
    if (i.* < s.len and std.ascii.isDigit(s[i.*])) {
        // More digits: a year beyond 9999 if a `-` follows them.
        var j = i.*;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        return if (j < s.len and s[j] == '-') error.OutOfRange else error.InvalidText;
    }
    if (i.* >= s.len or s[i.*] != '-') return error.InvalidText;
    i.* += 1;
    const month = readDigits(s, i, two_min, 2) orelse return error.InvalidText;
    if (i.* >= s.len or s[i.*] != '-') return error.InvalidText;
    i.* += 1;
    const day = readDigits(s, i, two_min, 2) orelse return error.InvalidText;
    if (month < 1 or month > 12 or day < 1 or day > daysInMonth(year, @intCast(month))) return error.InvalidText;
    if (year < 1) return error.OutOfRange;
    return .{ .year = year, .month = @intCast(month), .day = @intCast(day) };
}

/// A time `H:M[:S[.f]]` at `s[i.*..]`, in microseconds (0 to `day_us`),
/// the fraction rounded to microseconds.
fn readTime(s: []const u8, i: *usize, mode: Mode) ParseError!i64 {
    const two_min: usize = if (mode == .partition) 2 else 1;
    const hours = readDigits(s, i, two_min, 2) orelse return error.InvalidText;
    if (i.* >= s.len or s[i.*] != ':') return error.InvalidText;
    i.* += 1;
    const minutes = readDigits(s, i, two_min, 2) orelse return error.InvalidText;
    var seconds: i64 = 0;
    var micros: i64 = 0;
    if (i.* < s.len and s[i.*] == ':') {
        i.* += 1;
        seconds = readDigits(s, i, two_min, 2) orelse return error.InvalidText;
        if (i.* < s.len and s[i.*] == '.') {
            i.* += 1;
            const start = i.*;
            var digits: usize = 0;
            var round_up = false;
            while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) {
                if (digits < 6) {
                    micros = micros * 10 + (s[i.*] - '0');
                } else if (digits == 6) {
                    round_up = s[i.*] >= '5';
                }
                digits += 1;
            }
            if (i.* == start) return error.InvalidText;
            while (digits < 6) : (digits += 1) micros *= 10;
            if (round_up) micros += 1;
        }
    } else if (mode == .partition) return error.InvalidText;
    if (hours > 24 or minutes > 59 or seconds > 59) return error.InvalidText;
    const total = hours * hour_us + minutes * minute_us + seconds * second_us + micros;
    if (hours == 24 and total > day_us) return error.InvalidText;
    return total;
}

/// The zone part of `TIMESTAMP WITH TIME ZONE` text.
pub const ZoneText = union(enum) {
    /// `Z` or `z`.
    utc,
    /// An offset in seconds east of UTC.
    offset: i32,
    /// A time zone name, to be looked up.
    name: []const u8,
};

/// Timestamp text: its local time and the zone it names, if any.
pub const ParsedTimestamp = struct {
    local: i64,
    zone: ?ZoneText = null,
};

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c);
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '/' or c == '+' or c == '-';
}

/// After a date or time: the end of the text, or a zone. `Z`, `z` and
/// offsets may follow directly (`after_time`) or after one space; a name
/// follows one space.
fn readZone(s: []const u8, i: usize, after_time: bool) ParseError!?ZoneText {
    if (i == s.len) return null;
    var j = i;
    if (s[j] == ' ') {
        j += 1;
        if (j == s.len) return error.InvalidText;
    } else if (!after_time) return error.InvalidText;
    const rest = s[j..];
    if (rest.len == 1 and (rest[0] == 'Z' or rest[0] == 'z')) return .utc;
    if (rest[0] == '+' or rest[0] == '-') {
        // `+hh`, `+hhmm`, `+hh:mm`, `+hh:mm:ss`; anything else is invalid.
        const offset = parseOffset(rest) orelse return error.InvalidText;
        return .{ .offset = offset };
    }
    if (j == i) return error.InvalidText;
    if (!isNameStart(rest[0])) return error.InvalidText;
    for (rest) |c| if (!isNameChar(c)) return error.InvalidText;
    return .{ .name = rest };
}

/// An offset in text: `[+-]hh[[:]mm[:ss]]` (seconds only after `:mm`),
/// hours up to 15, minutes and seconds up to 59, `+` east of UTC.
pub fn parseOffset(text: []const u8) ?i32 {
    if (text.len < 3 or (text[0] != '+' and text[0] != '-')) return null;
    var i: usize = 1;
    const hours = readDigits(text, &i, 2, 2) orelse return null;
    var minutes: i64 = 0;
    var seconds: i64 = 0;
    if (i < text.len) {
        const colon = text[i] == ':';
        if (colon) i += 1;
        minutes = readDigits(text, &i, 2, 2) orelse return null;
        if (i < text.len) {
            if (!colon or text[i] != ':') return null;
            i += 1;
            seconds = readDigits(text, &i, 2, 2) orelse return null;
        }
    }
    if (i != text.len or hours > 15 or minutes > 59 or seconds > 59) return null;
    const total = hours * 3600 + minutes * 60 + seconds;
    return @intCast(if (text[0] == '-') -total else total);
}

/// After a time where no zone may follow: the end of the text, else a
/// zone (`error.TimeZone`, so the message can point to `TIMESTAMPTZ`) or
/// invalid text.
fn expectEnd(s: []const u8, i: usize) ParseError!void {
    if (try readZone(s, i, true) != null) return error.TimeZone;
}

fn trimmed(input: []const u8, mode: Mode) []const u8 {
    return if (mode == .normal) std.mem.trim(u8, input, whitespace) else input;
}

/// Timestamp text with an optional zone: a date, optionally followed by
/// one space or `T` and a time, then optionally a zone (see `readZone`).
/// The local time is in range; the zone is not looked up.
pub fn parseTimestampZone(input: []const u8, mode: Mode) ParseError!ParsedTimestamp {
    const s = trimmed(input, mode);
    var i: usize = 0;
    const c = try readDate(s, &i, mode);
    var ts = daysFromCivil(c.year, c.month, c.day) * day_us;
    var zone: ?ZoneText = null;
    const has_time = i < s.len and (s[i] == 'T' or s[i] == 't' or
        (s[i] == ' ' and i + 1 < s.len and std.ascii.isDigit(s[i + 1])));
    if (has_time) {
        i += 1;
        ts += try readTime(s, &i, mode);
        zone = try readZone(s, i, true);
    } else {
        zone = try readZone(s, i, false);
        // Only a name may follow a date alone.
        if (zone != null and zone.? != .name) return error.InvalidText;
    }
    if (mode == .partition and zone != null) return error.TimeZone;
    if (!timestampInRange(ts)) return error.OutOfRange;
    return .{ .local = ts, .zone = zone };
}

/// `TIMESTAMP` text: a date, optionally followed by one space or `T` and a
/// time. A zone is `error.TimeZone`.
pub fn parseTimestamp(input: []const u8, mode: Mode) ParseError!i64 {
    const p = try parseTimestampZone(input, mode);
    if (p.zone != null) return error.TimeZone;
    return p.local;
}

/// Whether timestamp text has a time (for Hive inference).
pub fn hasTime(input: []const u8) bool {
    return input.len > 10;
}

/// `DATE` text: a date, optionally followed by a time as in `TIMESTAMP`
/// text, which is checked and dropped.
pub fn parseDate(input: []const u8, mode: Mode) ParseError!i32 {
    const s = trimmed(input, mode);
    var i: usize = 0;
    const c = try readDate(s, &i, mode);
    if (i < s.len) {
        if (mode == .partition) return error.InvalidText;
        const has_time = s[i] == 'T' or s[i] == 't' or (s[i] == ' ' and i + 1 < s.len and std.ascii.isDigit(s[i + 1]));
        if (!has_time) {
            if (try readZone(s, i, false) != null) return error.TimeZone;
        } else {
            i += 1;
            _ = try readTime(s, &i, mode);
            try expectEnd(s, i);
        }
    }
    return @intCast(daysFromCivil(c.year, c.month, c.day));
}

/// `TIME` text.
pub fn parseTime(input: []const u8) ParseError!i64 {
    const s = trimmed(input, .normal);
    var i: usize = 0;
    const t = try readTime(s, &i, .normal);
    try expectEnd(s, i);
    return t;
}

/// `YYYY-MM-DD`, the year with four digits.
pub fn writeDate(w: *std.Io.Writer, days: i64) std.Io.Writer.Error!void {
    const c = civilFromDays(days);
    if (c.year < 0) try w.writeByte('-');
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @abs(c.year), c.month, c.day });
}

/// `HH:MM:SS` and the fraction without trailing zeros.
pub fn writeTime(w: *std.Io.Writer, t: i64) std.Io.Writer.Error!void {
    const m: u64 = @abs(t);
    const h: u64 = hour_us;
    const mi: u64 = minute_us;
    const sec: u64 = second_us;
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ m / h, (m / mi) % 60, (m / sec) % 60 });
    try interval.writeFraction(w, m % sec);
}

/// The date, a space and the time.
pub fn writeTimestamp(w: *std.Io.Writer, ts: i64) std.Io.Writer.Error!void {
    try writeDate(w, @divFloor(ts, day_us));
    try w.writeByte(' ');
    try writeTime(w, @mod(ts, day_us));
}

const testing = std.testing;

test "range constants" {
    try testing.expectEqual(min_date, daysFromCivil(1, 1, 1));
    try testing.expectEqual(max_date, daysFromCivil(9999, 12, 31));
    try testing.expectEqual(0, daysFromCivil(1970, 1, 1));
}

test "every day from 0001-01-01 to 9999-12-31 round-trips" {
    var dow: i64 = 1; // 0001-01-01 was a Monday
    var expected: Civil = .{ .year = 1, .month = 1, .day = 1 };
    var d: i64 = min_date;
    while (d <= max_date) : (d += 1) {
        const c = civilFromDays(d);
        try testing.expectEqual(expected, c);
        try testing.expectEqual(d, daysFromCivil(c.year, c.month, c.day));
        try testing.expectEqual(dow, dayOfWeek(d));
        dow = @mod(dow + 1, 7);
        // The next civil date, counted by hand.
        if (expected.day < daysInMonth(expected.year, expected.month)) {
            expected.day += 1;
        } else if (expected.month < 12) {
            expected.month += 1;
            expected.day = 1;
        } else {
            expected = .{ .year = expected.year + 1, .month = 1, .day = 1 };
        }
    }
}

test "leap years and month lengths" {
    try testing.expect(isLeap(2024) and isLeap(2000) and !isLeap(1900) and !isLeap(2023));
    try testing.expectEqual(29, daysInMonth(2024, 2));
    try testing.expectEqual(28, daysInMonth(2023, 2));
    try testing.expectEqual(30, daysInMonth(2024, 4));
    try testing.expectEqual(31, daysInMonth(2024, 12));
}

fn mkDate(y: i64, m: u8, d: u8) i32 {
    return @intCast(daysFromCivil(y, m, d));
}

fn mkTs(y: i64, m: u8, d: u8, h: i64, mi: i64, s: i64) i64 {
    return daysFromCivil(y, m, d) * day_us + h * hour_us + mi * minute_us + s * second_us;
}

test "adding months clamps to the month's last day" {
    try testing.expectEqual(mkDate(2024, 2, 29), try addMonths(mkDate(2024, 1, 31), 1));
    try testing.expectEqual(mkDate(2023, 2, 28), try addMonths(mkDate(2023, 1, 31), 1));
    try testing.expectEqual(mkDate(2024, 2, 29), try addMonths(mkDate(2024, 3, 31), -1));
    try testing.expectEqual(mkDate(2025, 2, 28), try addMonths(mkDate(2024, 2, 29), 12));
    try testing.expectEqual(mkDate(2023, 12, 15), try addMonths(mkDate(2024, 1, 15), -1));
    try testing.expectError(error.OutOfRange, addMonths(mkDate(9999, 12, 1), 1));
    try testing.expectError(error.OutOfRange, addMonths(mkDate(1, 1, 1), -1));
    try testing.expectError(error.OutOfRange, addMonths(mkDate(2024, 1, 1), std.math.maxInt(i32)));
}

test "adding intervals" {
    try testing.expectEqual(mkTs(2024, 3, 1, 10, 0, 0), try addInterval(mkTs(2024, 1, 31, 10, 0, 0), .{ .months = 1, .days = 1 }));
    try testing.expectEqual(mkTs(2024, 1, 2, 10, 0, 0), try addInterval(mkTs(2024, 1, 1, 10, 0, 0), .{ .days = 1 }));
    try testing.expectEqual(mkTs(2023, 12, 31, 23, 0, 0), try addInterval(mkTs(2024, 1, 1, 0, 0, 0), .{ .micros = -hour_us }));
    try testing.expectError(error.OutOfRange, addInterval(min_timestamp, .{ .micros = -1 }));
    try testing.expectError(error.OutOfRange, addInterval(max_timestamp, .{ .micros = 1 }));
    try testing.expectError(error.OutOfRange, addInterval(max_timestamp, .{ .micros = std.math.maxInt(i64) }));
    try testing.expectError(error.OutOfRange, addInterval(0, .{ .days = std.math.maxInt(i32) }));
}

test "differences of timestamps" {
    try testing.expectEqual(Interval{ .days = 1, .micros = hour_us }, subtractTimestamps(mkTs(2024, 1, 2, 1, 0, 0), mkTs(2024, 1, 1, 0, 0, 0)));
    try testing.expectEqual(Interval{ .days = -1, .micros = -hour_us - 500_000 }, subtractTimestamps(mkTs(2024, 1, 1, 0, 0, 0), mkTs(2024, 1, 2, 1, 0, 0) + 500_000));
    _ = subtractTimestamps(max_timestamp, min_timestamp);
    _ = subtractTimestamps(min_timestamp, max_timestamp);
}

test "times wrap around midnight" {
    try testing.expectEqual(1 * hour_us, addTimeInterval(10 * hour_us, 15 * hour_us));
    try testing.expectEqual(23 * hour_us, addTimeInterval(10 * hour_us, -11 * hour_us));
    try testing.expectEqual(day_us, addTimeInterval(day_us, 0));
    try testing.expectEqual(0, addTimeInterval(day_us, day_us));
    try testing.expectEqual(day_us - 1, addTimeInterval(0, -1));
    _ = addTimeInterval(day_us, std.math.minInt(i64));
}

test "ISO weeks and days of the week" {
    const d1 = mkDate(2024, 12, 29);
    try testing.expectEqual(IsoWeek{ .year = 2024, .week = 52 }, isoWeek(d1));
    try testing.expectEqual(0, dayOfWeek(d1));
    try testing.expectEqual(7, isoDayOfWeek(d1));
    const d2 = mkDate(2024, 12, 30);
    try testing.expectEqual(IsoWeek{ .year = 2025, .week = 1 }, isoWeek(d2));
    try testing.expectEqual(1, dayOfWeek(d2));
    try testing.expectEqual(IsoWeek{ .year = 2020, .week = 53 }, isoWeek(mkDate(2021, 1, 3)));
    try testing.expectEqual(IsoWeek{ .year = 1, .week = 1 }, isoWeek(mkDate(1, 1, 1)));
    try testing.expectEqual(IsoWeek{ .year = 9999, .week = 52 }, isoWeek(mkDate(9999, 12, 31)));
}

test "fields" {
    const t = mkTs(2024, 1, 1, 10, 20, 30) + 500_000;
    try testing.expectEqual(10, fieldOfTimestamp(t, .hour));
    try testing.expectEqual(20, fieldOfTimestamp(t, .minute));
    try testing.expectEqual(30_500_000, fieldOfTimestamp(t, .second));
    try testing.expectEqual(1704104430_500000, fieldOfTimestamp(t, .epoch));
    const d = dateToTimestamp(mkDate(2024, 12, 29));
    try testing.expectEqual(2024, fieldOfTimestamp(d, .year));
    try testing.expectEqual(4, fieldOfTimestamp(d, .quarter));
    try testing.expectEqual(12, fieldOfTimestamp(d, .month));
    try testing.expectEqual(29, fieldOfTimestamp(d, .day));
    try testing.expectEqual(364, fieldOfTimestamp(d, .doy));
    try testing.expectEqual(20, fieldOfTimestamp(dateToTimestamp(mkDate(2000, 12, 31)), .century));
    try testing.expectEqual(21, fieldOfTimestamp(dateToTimestamp(mkDate(2001, 1, 1)), .century));
    try testing.expectEqual(3, fieldOfTimestamp(dateToTimestamp(mkDate(2024, 1, 1)), .millennium));
    try testing.expectEqual(202, fieldOfTimestamp(dateToTimestamp(mkDate(2024, 1, 1)), .decade));
    try testing.expectEqual(-86400_000000, fieldOfTimestamp(dateToTimestamp(mkDate(1969, 12, 31)), .epoch));
    try testing.expectEqual(24, fieldOfTime(day_us, .hour));
    try testing.expectEqual(1_250_000, fieldOfTime(10 * hour_us + 1_250_000, .second));
    try testing.expectEqual(1, fieldOfInterval(.{ .months = 14 }, .year));
    try testing.expectEqual(2, fieldOfInterval(.{ .months = 14 }, .month));
    try testing.expectEqual(1, fieldOfInterval(.{ .months = 14 }, .quarter));
    try testing.expectEqual(-25, fieldOfInterval(.{ .micros = -25 * hour_us }, .hour));
    try testing.expectEqual(2678400_000000, fieldOfInterval(.{ .months = 1, .days = 1 }, .epoch));
    try testing.expectEqual(31557600_000000, fieldOfInterval(.{ .months = 12 }, .epoch));
}

test "field names" {
    try testing.expectEqual(Field.year, fieldFromName("YEAR").?);
    try testing.expectEqual(Field.day, fieldFromName("days").?);
    try testing.expectEqual(Field.microsecond, fieldFromName("microseconds").?);
    try testing.expectEqual(Field.century, fieldFromName("centuries").?);
    try testing.expectEqual(Field.millennium, fieldFromName("millennia").?);
    try testing.expectEqual(Field.dow, fieldFromName("DOW").?);
    try testing.expect(fieldFromName("fortnight") == null);
    try testing.expect(fieldFromName("yearss") == null);
    try testing.expect(fieldFromName("") == null);
}

test "truncation" {
    const t = mkTs(2024, 5, 6, 10, 30, 15) + 123_456;
    try testing.expectEqual(mkTs(2024, 5, 1, 0, 0, 0), try truncate(t, .month));
    try testing.expectEqual(mkTs(2024, 5, 6, 10, 0, 0), try truncate(t, .hour));
    try testing.expectEqual(mkTs(2024, 5, 6, 0, 0, 0), try truncate(mkTs(2024, 5, 8, 0, 0, 0), .week));
    try testing.expectEqual(mkTs(2024, 4, 1, 0, 0, 0), try truncate(t, .quarter));
    try testing.expectEqual(mkTs(2024, 1, 1, 0, 0, 0), try truncate(t, .year));
    try testing.expectEqual(mkTs(2020, 1, 1, 0, 0, 0), try truncate(t, .decade));
    try testing.expectEqual(mkTs(2001, 1, 1, 0, 0, 0), try truncate(t, .century));
    try testing.expectEqual(mkTs(2001, 1, 1, 0, 0, 0), try truncate(t, .millennium));
    try testing.expectEqual(mkTs(2024, 5, 6, 10, 30, 15) + 123_000, try truncate(t, .millisecond));
    try testing.expectEqual(mkTs(2024, 5, 6, 10, 30, 15), try truncate(t, .second));
    try testing.expectEqual(mkTs(1, 1, 1, 0, 0, 0), try truncate(mkTs(1, 1, 3, 0, 0, 0), .week));
    try testing.expectError(error.OutOfRange, truncate(mkTs(5, 1, 1, 0, 0, 0), .decade));
    try testing.expectEqual(mkTs(1969, 12, 31, 23, 0, 0), try truncate(-1, .hour));
}

fn expectTimestampText(expected: []const u8, input: []const u8) !void {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeTimestamp(&w, try parseTimestamp(input, .normal));
    try testing.expectEqualStrings(expected, w.buffered());
}

fn expectDateText(expected: []const u8, input: []const u8) !void {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeDate(&w, try parseDate(input, .normal));
    try testing.expectEqualStrings(expected, w.buffered());
}

fn expectTimeText(expected: []const u8, input: []const u8) !void {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeTime(&w, try parseTime(input));
    try testing.expectEqualStrings(expected, w.buffered());
}

test "accepted text" {
    try expectDateText("2024-01-05", "2024-1-5");
    try expectDateText("2024-01-05", " 2024-01-05 10:30 ");
    try expectDateText("2024-02-29", "2024-02-29");
    try expectDateText("0001-01-01", "0001-01-01");
    try expectDateText("9999-12-31", "9999-12-31");
    try expectDateText("0099-01-05", "0099-01-05");
    try expectTimestampText("2024-01-05 00:00:00", "2024-01-05");
    try expectTimestampText("2024-01-05 10:30:00", "2024-01-05T10:30");
    try expectTimestampText("2024-01-05 10:30:00.25", "2024-01-05 10:30:00.250");
    try expectTimestampText("9999-12-31 23:59:59.999999", "9999-12-31 23:59:59.999999");
    try expectTimestampText("2024-01-06 00:00:00", "2024-01-05 24:00:00");
    try expectTimeText("07:05:00", "7:05");
    try expectTimeText("24:00:00", "24:00:00");
    try expectTimeText("00:00:00", "00:00:00");
    try expectTimeText("00:00:00.000001", "00:00:00.000001");
    try expectTimeText("10:00:01.5", "10:00:01.50");
}

test "digits beyond microseconds are rounded" {
    try expectTimestampText("2024-01-01 12:00:01", "2024-01-01 12:00:00.9999995");
    try expectTimestampText("2025-01-01 00:00:00", "2024-12-31 23:59:59.9999999");
    try expectTimeText("10:00:00", "10:00:00.0000004");
    try expectTimeText("24:00:00", "23:59:59.9999999");
    try expectTimestampText("2024-01-01 00:00:00.123457", "2024-01-01 00:00:00.1234565");
    try expectTimestampText("2024-01-01 00:00:00.123456", "2024-01-01 00:00:00.12345649999");
}

test "refused text" {
    for ([_][]const u8{ "2023-02-29", "2024-04-31", "01/05/2024", "20240105", "now", "infinity", "-infinity", "", "2024-01-05x", "2024-01-05  10:00", "2024-13-01", "2024-00-01", "24-01-01", "2024-01-01 10", "2024-01-01 10:", "2024-01-01 10:00:00.", "January 5, 2024" }) |s| {
        try testing.expectError(error.InvalidText, parseTimestamp(s, .normal));
    }
    try testing.expectError(error.InvalidText, parseTimestamp("2024-01-01 10:60", .normal));
    try testing.expectError(error.InvalidText, parseTime("25:00"));
    try testing.expectError(error.InvalidText, parseTime("24:00:00.000001"));
    try testing.expectError(error.InvalidText, parseTime("24:01"));
    try testing.expectError(error.InvalidText, parseTime("2024-01-05"));
    try testing.expectError(error.OutOfRange, parseDate("10000-01-01", .normal));
    try testing.expectError(error.OutOfRange, parseDate("0000-12-31", .normal));
    try testing.expectError(error.OutOfRange, parseTimestamp("9999-12-31 23:59:59.9999999", .normal));
    try testing.expectError(error.OutOfRange, parseTimestamp("9999-12-31 24:00", .normal));
}

test "time zones are refused" {
    try testing.expectError(error.TimeZone, parseTimestamp("2024-01-01 12:00:00+02", .normal));
    try testing.expectError(error.TimeZone, parseTimestamp("2024-01-01T12:00:00Z", .normal));
    try testing.expectError(error.TimeZone, parseTimestamp("2024-01-01 12:00-05:30", .normal));
    try testing.expectError(error.TimeZone, parseTimestamp("2024-01-01 12:00 +0200", .normal));
    try testing.expectError(error.TimeZone, parseTime("10:00Z"));
    try testing.expectError(error.TimeZone, parseDate("2024-01-01 10:00Z", .normal));
}

test "timestamp text with a zone" {
    const P = ParsedTimestamp;
    const t = mkTs(2024, 7, 1, 12, 0, 0);
    try testing.expectEqual(P{ .local = t, .zone = .{ .offset = 7200 } }, try parseTimestampZone("2024-07-01 12:00:00+02", .normal));
    try testing.expectEqual(P{ .local = t, .zone = .utc }, try parseTimestampZone("2024-07-01T12:00:00Z", .normal));
    try testing.expectEqual(P{ .local = t, .zone = .utc }, try parseTimestampZone(" 2024-07-01 12:00 z ", .normal));
    try testing.expectEqual(P{ .local = t, .zone = null }, try parseTimestampZone("2024-07-01 12:00", .normal));
    try testing.expectEqual(P{ .local = t + 500_000, .zone = .{ .offset = -19800 } }, try parseTimestampZone("2024-07-01 12:00:00.5 -05:30", .normal));
    try testing.expectEqual(P{ .local = t, .zone = .{ .offset = 19800 } }, try parseTimestampZone("2024-07-01 12:00+0530", .normal));
    try testing.expectEqual(P{ .local = t, .zone = .{ .offset = -17762 } }, try parseTimestampZone("2024-07-01 12:00-04:56:02", .normal));
    const named = try parseTimestampZone("2024-07-01 12:00 Europe/Berlin", .normal);
    try testing.expectEqualStrings("Europe/Berlin", named.zone.?.name);
    const date_only = try parseTimestampZone("2024-07-01 America/New_York", .normal);
    try testing.expectEqual(mkTs(2024, 7, 1, 0, 0, 0), date_only.local);
    try testing.expectEqualStrings("America/New_York", date_only.zone.?.name);
    for ([_][]const u8{ "2024-07-01 12:00+16", "2024-07-01 12:00+02:60", "2024-07-01 12:00+2", "2024-07-01 12:00Europe/Berlin", "2024-07-01 12:00  Europe/Berlin", "2024-07-01 12:00+02 Europe/Berlin", "2024-07-01 12:00 Europe Berlin", "2024-07-01+02", "2024-07-01 12:00 +02:00:00x", "2024-07-01 12:00+0200:00", "2024-07-01 12:00 " ++ "\x00" }) |bad| {
        try testing.expectError(error.InvalidText, parseTimestampZone(bad, .normal));
    }
    try testing.expectError(error.TimeZone, parseTimestamp("2024-01-01 12:00 Europe/Berlin", .normal));
    try testing.expectError(error.TimeZone, parseDate("2024-01-01 Europe/Berlin", .normal));
    try testing.expectError(error.TimeZone, parseTime("10:00 +02"));
    try testing.expectError(error.TimeZone, parseTimestamp("2024-01-15 10:30:00Z", .partition));
}

test "partition mode is strict" {
    try testing.expectEqual(mkDate(2024, 1, 15), try parseDate("2024-01-15", .partition));
    try testing.expectError(error.InvalidText, parseDate("2024-1-5", .partition));
    try testing.expectError(error.InvalidText, parseDate(" 2024-01-15", .partition));
    try testing.expectError(error.InvalidText, parseDate("2024-01-15 10:00:00", .partition));
    try testing.expectError(error.InvalidText, parseDate("2024-02-30", .partition));
    try testing.expectEqual(mkTs(2024, 1, 15, 10, 30, 0), try parseTimestamp("2024-01-15 10:30:00", .partition));
    try testing.expectEqual(mkTs(2024, 1, 15, 10, 30, 0) + 500_000, try parseTimestamp("2024-01-15T10:30:00.5", .partition));
    try testing.expectError(error.InvalidText, parseTimestamp("2024-01-15 10:30", .partition));
    try testing.expectError(error.InvalidText, parseTimestamp("2024-01-15 1:30:00", .partition));
}

fn fuzzText(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [64]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var out: [64]u8 = undefined;
    if (parseTimestamp(input, .normal)) |t| {
        try testing.expect(timestampInRange(t));
        var w: std.Io.Writer = .fixed(&out);
        try writeTimestamp(&w, t);
        try testing.expectEqual(t, try parseTimestamp(w.buffered(), .partition));
    } else |_| {}
    if (parseDate(input, .normal)) |d| {
        try testing.expect(dateInRange(d));
        var w: std.Io.Writer = .fixed(&out);
        try writeDate(&w, d);
        try testing.expectEqual(d, try parseDate(w.buffered(), .partition));
    } else |_| {}
    if (parseTimestampZone(input, .normal)) |p| {
        try testing.expect(timestampInRange(p.local));
        if (p.zone) |z| switch (z) {
            .offset => |o| try testing.expect(@abs(o) < 16 * 3600),
            .name => |n| try testing.expect(n.len > 0 and isNameStart(n[0])),
            .utc => {},
        };
    } else |_| {}
    if (parseTime(input)) |t| {
        try testing.expect(t >= 0 and t <= max_time);
        var w: std.Io.Writer = .fixed(&out);
        try writeTime(&w, t);
        try testing.expectEqual(t, try parseTime(w.buffered()));
    } else |_| {}
}

test "fuzz date and time text" {
    try testing.fuzz({}, fuzzText, .{ .corpus = &.{
        "2024-01-05 10:30:00.250",
        " 2024-1-5T7:05 ",
        "9999-12-31 23:59:59.9999995",
        "23:59:59.9999999",
        "2024-01-01 12:00:00+02",
        "2024-07-01 12:00:00.5 -05:30",
        "2024-07-01 12:00 Europe/Berlin",
        "2024-07-01T12:00:00-04:56:02",
        "0001-01-01",
    } });
}

test "age borrows like PostgreSQL" {
    const ts = struct {
        fn f(y: i64, m: i64, d: i64, h: i64) i64 {
            return dateToTimestamp(dateFromCivil(y, m, d) catch unreachable) + h * hour_us;
        }
    }.f;
    // 1 year 1 month 30 days 22:00:00
    try std.testing.expectEqual(Interval{ .months = 13, .days = 30, .micros = 22 * hour_us }, age(ts(2024, 3, 31, 10), ts(2023, 1, 31, 12)));
    try std.testing.expectEqual(Interval{ .months = 0, .days = 29, .micros = 0 }, age(ts(2024, 2, 29, 0), ts(2024, 1, 31, 0)));
    try std.testing.expectEqual(Interval{ .months = -14, .days = -14, .micros = 0 }, age(ts(2023, 1, 1, 0), ts(2024, 3, 15, 0)));
    try std.testing.expectEqual(Interval{ .months = 1, .days = 1, .micros = 0 }, age(ts(2024, 3, 1, 0), ts(2024, 1, 31, 0)));
    try std.testing.expectEqual(Interval{ .months = -1, .days = -1, .micros = 0 }, age(ts(2024, 1, 31, 0), ts(2024, 3, 1, 0)));
    try std.testing.expectEqual(Interval{}, age(ts(2024, 1, 1, 0), ts(2024, 1, 1, 0)));
}

test "unitDifference counts boundaries" {
    const d = struct {
        fn f(y: i64, m: i64, day: i64) i64 {
            return dateToTimestamp(dateFromCivil(y, m, day) catch unreachable);
        }
    }.f;
    try std.testing.expectEqual(@as(i128, 1), unitDifference(d(2024, 1, 31), d(2024, 2, 1), .month));
    try std.testing.expectEqual(@as(i128, -1), unitDifference(d(2024, 12, 31), d(2023, 1, 1), .year));
    try std.testing.expectEqual(@as(i128, 0), unitDifference(d(2024, 1, 6), d(2024, 1, 8), .week));
    try std.testing.expectEqual(@as(i128, -2), unitDifference(d(2024, 1, 15), d(2024, 1, 1), .week));
    try std.testing.expectEqual(@as(i128, 1), unitDifference(d(2024, 3, 31), d(2024, 4, 1), .quarter));
    try std.testing.expectEqual(@as(i128, 1), unitDifference(d(2000, 6, 1), d(2001, 6, 1), .century));
    try std.testing.expectEqual(@as(i128, 1), unitDifference(d(2019, 12, 31), d(2020, 1, 1), .decade));
    try std.testing.expectEqual(@as(i128, 1), unitDifference(-1, 0, .microsecond));
    try std.testing.expectEqual(@as(i128, 1), unitDifference(-1, 0, .day));
    try std.testing.expectEqual(@as(i32, 19782), lastDayOfMonth(19760));
}
