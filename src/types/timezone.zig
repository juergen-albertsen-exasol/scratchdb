//! Time zones (sql-types spec, "Time zone names", "Timestamps with time
//! zone"; design D2, D3 of time-zones): zone names, the TZif reader, the
//! POSIX rules of a TZif footer, conversions between instants (UTC
//! microseconds) and local times, and the cache of loaded zones a
//! `Database` owns.
//!
//! Zones come from the operating system's zoneinfo directory and are read
//! by scratchdb's own TZif reader; nothing about zones is built in but
//! `UTC` and fixed ISO 8601 offsets. Loaded rules never change or go away
//! while their `Zones` lives, so a `Zone` is held by value anywhere.
const std = @import("std");
const datetime = @import("datetime.zig");
const diagnostic = @import("diagnostic.zig");

const second_us = datetime.second_us;
const day_s: i64 = 86_400;

/// The largest offset a zone may have, in seconds (±26 hours).
pub const max_offset: i32 = 26 * 3600;

/// A time zone: a fixed offset or the rules of a TZif file.
pub const Zone = union(enum) {
    /// Seconds east of UTC; `fixed 0` is UTC.
    fixed: i32,
    rules: *const Rules,

    pub const utc: Zone = .{ .fixed = 0 };

    pub fn eql(a: Zone, b: Zone) bool {
        return switch (a) {
            .fixed => |o| b == .fixed and b.fixed == o,
            .rules => |r| b == .rules and b.rules == r,
        };
    }

    /// The offset in seconds east of UTC at the instant `utc_us`.
    pub fn offsetAt(z: Zone, utc_us: i64) i32 {
        return switch (z) {
            .fixed => |o| o,
            .rules => |r| r.offsetAt(@divFloor(utc_us, second_us)).offset,
        };
    }

    /// The local time of the instant `utc_us`.
    pub fn toLocal(z: Zone, utc_us: i64) i64 {
        return utc_us + @as(i64, z.offsetAt(utc_us)) * second_us;
    }

    /// The instant of the local time `local_us`: a local time the zone
    /// skips moves forward by the gap, one it repeats is the later instant
    /// (the smaller offset), as PostgreSQL and DuckDB do.
    pub fn toUtc(z: Zone, local_us: i64) i64 {
        var cursor: Cursor = .{ .zone = z };
        return cursor.toUtc(local_us);
    }

    /// The name the zone is shown with: the rules' name, `UTC` for a fixed
    /// zero offset, else `+hh:mm`.
    pub fn name(z: Zone, buf: *[64]u8) []const u8 {
        switch (z) {
            .rules => |r| return r.name,
            .fixed => |o| {
                if (o == 0) return "UTC";
                const a: u32 = @abs(o);
                return std.fmt.bufPrint(buf, "{c}{d:0>2}:{d:0>2}", .{ @as(u8, if (o < 0) '-' else '+'), a / 3600, a / 60 % 60 }) catch "UTC";
            },
        }
    }
};

/// Writes an offset as value text shows it: `+hh`, `:mm` if not zero,
/// `:ss` if not zero (`+02`, `+05:30`, `-04:56:02`).
pub fn writeOffset(w: *std.Io.Writer, offset: i32) std.Io.Writer.Error!void {
    const a: u32 = @abs(offset);
    try w.print("{c}{d:0>2}", .{ @as(u8, if (offset < 0) '-' else '+'), a / 3600 });
    const m = a / 60 % 60;
    const s = a % 60;
    if (m != 0 or s != 0) try w.print(":{d:0>2}", .{m});
    if (s != 0) try w.print(":{d:0>2}", .{s});
}

/// The value text of an instant in `zone`: its local time as `TIMESTAMP`
/// text, then the offset (`2024-07-01 14:00:00+02`). A local time outside
/// the years 1 to 9999 keeps its year as is (`0000-12-31 19:00:00-05`).
pub fn writeTimestampTz(w: *std.Io.Writer, utc_us: i64, zone: Zone) std.Io.Writer.Error!void {
    const offset = zone.offsetAt(utc_us);
    try datetime.writeTimestamp(w, utc_us + @as(i64, offset) * second_us);
    try writeOffset(w, offset);
}

/// What converting values needs to know about time zones: the zone local
/// times are read and shown in, and the zones to look names in text up in
/// (none: only `UTC`, `Z` and offsets).
pub const Context = struct {
    zone: Zone = .utc,
    zones: ?*Zones = null,

    /// The zone a name in text stands for.
    pub fn lookup(c: Context, text: []const u8) LookupError!Zone {
        if (c.zones) |z| return z.lookup(text);
        return fixedZone(text) orelse error.UnknownZone;
    }
};

/// A local time type of a TZif file.
pub const Offset = struct {
    /// Seconds east of UTC.
    utoff: i32,
    dst: bool,
};

/// The rules of a zone, read from a TZif file.
pub const Rules = struct {
    /// The database's spelling, e.g. `Europe/Berlin`.
    name: []const u8,
    /// UTC seconds, strictly ascending.
    transitions: []const i64,
    /// Index into `offsets` for each transition.
    kinds: []const u8,
    offsets: []const Offset,
    /// The offset before the first transition.
    initial: u8,
    /// The rule for instants after the last transition.
    footer: ?Posix,

    /// An offset and the interval `[start, end)` of UTC seconds around the
    /// instant in which it holds.
    pub const Span = struct { offset: i32, start: i64, end: i64 };

    pub fn offsetAt(r: *const Rules, t: i64) Span {
        const ts = r.transitions;
        if (ts.len == 0) {
            if (r.footer) |f| return f.spanAt(t);
            return .{ .offset = r.offsets[r.initial].utoff, .start = std.math.minInt(i64), .end = std.math.maxInt(i64) };
        }
        if (t < ts[0]) return .{ .offset = r.offsets[r.initial].utoff, .start = std.math.minInt(i64), .end = ts[0] };
        // The last transition at or before t.
        var lo: usize = 0;
        var hi: usize = ts.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (ts[mid] <= t) lo = mid else hi = mid;
        }
        if (lo == ts.len - 1) {
            if (r.footer) |f| {
                var span = f.spanAt(t);
                span.start = @max(span.start, ts[lo]);
                return span;
            }
            return .{ .offset = r.offsets[r.kinds[lo]].utoff, .start = ts[lo], .end = std.math.maxInt(i64) };
        }
        return .{ .offset = r.offsets[r.kinds[lo]].utoff, .start = ts[lo], .end = ts[lo + 1] };
    }
};

/// Converts runs of nearby instants or local times with one zone, keeping
/// the last interval found, so neighbors cost a comparison each.
pub const Cursor = struct {
    zone: Zone,
    start: i64 = 1,
    end: i64 = 0,
    offset: i32 = 0,

    /// The offset at the instant `utc_us`.
    pub fn offsetAt(c: *Cursor, utc_us: i64) i32 {
        switch (c.zone) {
            .fixed => |o| return o,
            .rules => |r| {
                const t = @divFloor(utc_us, second_us);
                if (t >= c.start and t < c.end) return c.offset;
                const span = r.offsetAt(t);
                c.start = span.start;
                c.end = span.end;
                c.offset = span.offset;
                return span.offset;
            },
        }
    }

    pub fn toLocal(c: *Cursor, utc_us: i64) i64 {
        return utc_us + @as(i64, c.offsetAt(utc_us)) * second_us;
    }

    /// See `Zone.toUtc`. The candidate offsets are those in effect a day
    /// before, at and a day after the local time read as UTC (zones change
    /// by less than a day); a candidate `o` is valid if the instant
    /// `local - o` has offset `o`. Of the valid ones the smaller wins (the
    /// later instant of a repeated time); with none, the local time is in a
    /// gap, and the smaller candidate (the offset before the gap) moves it
    /// forward by the gap.
    pub fn toUtc(c: *Cursor, local_us: i64) i64 {
        if (c.zone == .fixed) return local_us - @as(i64, c.zone.fixed) * second_us;
        const day_us = datetime.day_us;
        const candidates = [3]i32{ c.offsetAt(local_us -| day_us), c.offsetAt(local_us), c.offsetAt(local_us +| day_us) };
        var best_valid: ?i32 = null;
        var smallest: i32 = candidates[0];
        for (candidates) |o| {
            smallest = @min(smallest, o);
            if (c.offsetAt(local_us -| @as(i64, o) * second_us) == o) {
                best_valid = if (best_valid) |b| @min(b, o) else o;
            }
        }
        return local_us -| @as(i64, best_valid orelse smallest) * second_us;
    }
};

/// `utc + i` for a `TIMESTAMP WITH TIME ZONE` (sql-types spec, "Time zone
/// arithmetic"; design D9 of time-zones): the months and then the days are
/// added on the local calendar of the cursor's zone, the local result made
/// an instant (`toUtc`), then the microseconds added as elapsed time. Each
/// step is checked against the range.
pub fn addInterval(c: *Cursor, utc: i64, i: @import("interval.zig").Interval) datetime.OutOfRange!i64 {
    var t = utc;
    if (i.months != 0 or i.days != 0) {
        var local = c.toLocal(utc);
        if (i.months != 0) {
            const d = try datetime.addMonths(datetime.timestampDate(local), i.months);
            local = datetime.dateToTimestamp(d) + datetime.timestampTime(local);
        }
        if (i.days != 0) {
            const days = std.math.mul(i64, i.days, datetime.day_us) catch return error.OutOfRange;
            local = std.math.add(i64, local, days) catch return error.OutOfRange;
            // A local time a day beyond the range is no instant in range.
            if (local < datetime.min_timestamp - datetime.day_us or local > datetime.max_timestamp + datetime.day_us) return error.OutOfRange;
        }
        t = c.toUtc(local);
    }
    if (i.micros != 0) t = std.math.add(i64, t, i.micros) catch return error.OutOfRange;
    if (!datetime.timestampInRange(t)) return error.OutOfRange;
    return t;
}

// ---------------------------------------------------------------------------
// POSIX TZ rules (the footer of a TZif file)

/// A POSIX TZ rule as `zic` writes it in a TZif footer: a standard offset,
/// optionally a daylight-saving offset with the rules of its start and end.
/// Offsets here are seconds east of UTC (POSIX writes them west-positive).
pub const Posix = struct {
    std_offset: i32,
    dst: ?Dst = null,

    pub const Dst = struct {
        offset: i32,
        start: Rule,
        end: Rule,
    };

    /// A day of the year and a local time on it.
    pub const Rule = struct {
        kind: enum { julian_no_leap, julian_zero, month_week_day },
        /// `Jn`: 1–365; `n`: 0–365.
        day: u16 = 0,
        month: u8 = 0,
        /// 1–5, 5 meaning the last.
        week: u8 = 0,
        /// 0 (Sunday) to 6.
        weekday: u8 = 0,
        /// Seconds after local midnight, -167 to 167 hours.
        time: i32 = 7200,

        /// The day number (days since 1970-01-01) of the rule in `year`.
        fn dayIn(rule: Rule, year: i64) i64 {
            const jan1 = datetime.daysFromCivil(year, 1, 1);
            switch (rule.kind) {
                .julian_zero => return jan1 + rule.day,
                .julian_no_leap => {
                    const leap_shift: i64 = if (datetime.isLeap(year) and rule.day >= 60) 1 else 0;
                    return jan1 + rule.day - 1 + leap_shift;
                },
                .month_week_day => {
                    const first = datetime.daysFromCivil(year, rule.month, 1);
                    const first_weekday = datetime.dayOfWeek(first);
                    var day = first + @mod(@as(i64, rule.weekday) - first_weekday, 7) + (@as(i64, rule.week) - 1) * 7;
                    const last = first + datetime.daysInMonth(year, rule.month) - 1;
                    while (day > last) day -= 7;
                    return day;
                },
            }
        }
    };

    /// The offset at UTC second `t`, and the interval around `t` in which
    /// it holds (within `t`'s year of standard local time).
    pub fn spanAt(p: Posix, t: i64) Rules.Span {
        const year = datetime.civilFromDays(@divFloor(t + p.std_offset, day_s)).year;
        const year_start = datetime.daysFromCivil(year, 1, 1) * day_s - p.std_offset;
        const year_end = datetime.daysFromCivil(year + 1, 1, 1) * day_s - p.std_offset;
        const dst = p.dst orelse return .{ .offset = p.std_offset, .start = std.math.minInt(i64), .end = std.math.maxInt(i64) };
        // The start happens in standard time, the end in daylight-saving time.
        const start = dst.start.dayIn(year) * day_s + dst.start.time - p.std_offset;
        const end = dst.end.dayIn(year) * day_s + dst.end.time - dst.offset;
        const in_dst = if (start < end) t >= start and t < end else !(t >= end and t < start);
        // The interval: the year cut at the two changes.
        var lo = year_start;
        var hi = year_end;
        for ([2]i64{ start, end }) |point| {
            if (point <= t and point > lo) lo = point;
            if (point > t and point < hi) hi = point;
        }
        return .{ .offset = if (in_dst) dst.offset else p.std_offset, .start = lo, .end = hi };
    }

    pub const RuleError = error{InvalidRule};

    /// Parses a footer rule: `std offset [dst [offset] ,start[/time],end[/time]]`.
    pub fn parse(s: []const u8) RuleError!Posix {
        var i: usize = 0;
        try skipName(s, &i);
        const std_west = try readOffset(s, &i, 24);
        var p: Posix = .{ .std_offset = -std_west };
        if (i == s.len) return p;
        try skipName(s, &i);
        var dst_offset = p.std_offset + 3600;
        if (i < s.len and s[i] != ',') dst_offset = -(try readOffset(s, &i, 24));
        if (i == s.len or s[i] != ',') return error.InvalidRule;
        i += 1;
        const start = try readRule(s, &i);
        if (i == s.len or s[i] != ',') return error.InvalidRule;
        i += 1;
        const end = try readRule(s, &i);
        if (i != s.len) return error.InvalidRule;
        if (@abs(p.std_offset) > max_offset or @abs(dst_offset) > max_offset) return error.InvalidRule;
        p.dst = .{ .offset = dst_offset, .start = start, .end = end };
        return p;
    }

    /// A zone abbreviation: three or more letters, or `<...>` of letters,
    /// digits, `+` and `-`.
    fn skipName(s: []const u8, i: *usize) RuleError!void {
        const begin = i.*;
        if (i.* < s.len and s[i.*] == '<') {
            i.* += 1;
            while (i.* < s.len and (std.ascii.isAlphanumeric(s[i.*]) or s[i.*] == '+' or s[i.*] == '-')) i.* += 1;
            if (i.* == s.len or s[i.*] != '>' or i.* - begin < 4) return error.InvalidRule;
            i.* += 1;
            return;
        }
        while (i.* < s.len and std.ascii.isAlphabetic(s[i.*])) i.* += 1;
        if (i.* - begin < 3) return error.InvalidRule;
    }

    /// `[+-]h[h[h]][:mm[:ss]]` in seconds, POSIX sign (west positive for
    /// offsets), hours up to `max_hours`.
    fn readOffset(s: []const u8, i: *usize, max_hours: i64) RuleError!i32 {
        var sign: i64 = 1;
        if (i.* < s.len and (s[i.*] == '+' or s[i.*] == '-')) {
            if (s[i.*] == '-') sign = -1;
            i.* += 1;
        }
        const hours = digits(s, i, 1, 3) orelse return error.InvalidRule;
        var total = hours * 3600;
        if (i.* < s.len and s[i.*] == ':') {
            i.* += 1;
            const minutes = digits(s, i, 2, 2) orelse return error.InvalidRule;
            if (minutes > 59) return error.InvalidRule;
            total += minutes * 60;
            if (i.* < s.len and s[i.*] == ':') {
                i.* += 1;
                const seconds = digits(s, i, 2, 2) orelse return error.InvalidRule;
                if (seconds > 59) return error.InvalidRule;
                total += seconds;
            }
        }
        if (hours > max_hours) return error.InvalidRule;
        return @intCast(sign * total);
    }

    fn readRule(s: []const u8, i: *usize) RuleError!Rule {
        var rule: Rule = undefined;
        if (i.* < s.len and s[i.*] == 'J') {
            i.* += 1;
            const n = digits(s, i, 1, 3) orelse return error.InvalidRule;
            if (n < 1 or n > 365) return error.InvalidRule;
            rule = .{ .kind = .julian_no_leap, .day = @intCast(n) };
        } else if (i.* < s.len and s[i.*] == 'M') {
            i.* += 1;
            const m = digits(s, i, 1, 2) orelse return error.InvalidRule;
            if (i.* == s.len or s[i.*] != '.') return error.InvalidRule;
            i.* += 1;
            const w = digits(s, i, 1, 1) orelse return error.InvalidRule;
            if (i.* == s.len or s[i.*] != '.') return error.InvalidRule;
            i.* += 1;
            const d = digits(s, i, 1, 1) orelse return error.InvalidRule;
            if (m < 1 or m > 12 or w < 1 or w > 5 or d > 6) return error.InvalidRule;
            rule = .{ .kind = .month_week_day, .month = @intCast(m), .week = @intCast(w), .weekday = @intCast(d) };
        } else {
            const n = digits(s, i, 1, 3) orelse return error.InvalidRule;
            if (n > 365) return error.InvalidRule;
            rule = .{ .kind = .julian_zero, .day = @intCast(n) };
        }
        if (i.* < s.len and s[i.*] == '/') {
            i.* += 1;
            rule.time = try readOffset(s, i, 167);
        }
        return rule;
    }
};

fn digits(s: []const u8, i: *usize, min: usize, max: usize) ?i64 {
    var j = i.*;
    var v: i64 = 0;
    while (j < s.len and j - i.* < max and std.ascii.isDigit(s[j])) : (j += 1) v = v * 10 + (s[j] - '0');
    if (j - i.* < min) return null;
    i.* = j;
    return v;
}

// ---------------------------------------------------------------------------
// TZif files (RFC 8536)

pub const ParseError = error{ InvalidFile, OutOfMemory };

/// The largest file read; real files are under 4 KiB.
pub const max_file_size = 256 * 1024;

const Header = struct {
    version: u8,
    isutcnt: usize,
    isstdcnt: usize,
    leapcnt: usize,
    timecnt: usize,
    typecnt: usize,
    charcnt: usize,

    fn read(bytes: []const u8, at: usize) ParseError!Header {
        if (bytes.len < at + 44 or !std.mem.eql(u8, bytes[at..][0..4], "TZif")) return error.InvalidFile;
        const count = struct {
            fn get(b: []const u8, pos: usize) usize {
                return std.mem.readInt(u32, b[pos..][0..4], .big);
            }
        }.get;
        return .{
            .version = bytes[at + 4],
            .isutcnt = count(bytes, at + 20),
            .isstdcnt = count(bytes, at + 24),
            .leapcnt = count(bytes, at + 28),
            .timecnt = count(bytes, at + 32),
            .typecnt = count(bytes, at + 36),
            .charcnt = count(bytes, at + 40),
        };
    }

    /// The length of the data block after the header, with times of
    /// `time_size` bytes; null if it overflows.
    fn dataLen(h: Header, time_size: usize) ?usize {
        var n: usize = 0;
        const parts = [_][2]usize{
            .{ h.timecnt, time_size + 1 }, .{ h.typecnt, 6 },  .{ h.charcnt, 1 },
            .{ h.leapcnt, time_size + 4 }, .{ h.isstdcnt, 1 }, .{ h.isutcnt, 1 },
        };
        for (parts) |p| n = std.math.add(usize, n, std.math.mul(usize, p[0], p[1]) catch return null) catch return null;
        return n;
    }
};

/// Reads a TZif file (versions 1 to 4): the 64-bit block and footer of
/// version 2 and later, the 32-bit block of version 1. Leap seconds are
/// skipped. Every count is checked against the bytes before anything is
/// allocated; a file that fails a check is `InvalidFile`.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8, name: []const u8) ParseError!Rules {
    const first = try Header.read(bytes, 0);
    var h = first;
    var at: usize = 44;
    var time_size: usize = 4;
    if (first.version != 0) {
        if (first.version < '2') return error.InvalidFile;
        const skip = first.dataLen(4) orelse return error.InvalidFile;
        at = std.math.add(usize, at, skip) catch return error.InvalidFile;
        h = try Header.read(bytes, at);
        at += 44;
        time_size = 8;
    }
    const len = h.dataLen(time_size) orelse return error.InvalidFile;
    if (bytes.len - at < len) return error.InvalidFile;
    if (h.typecnt == 0 or h.typecnt > 256) return error.InvalidFile;
    if ((h.isstdcnt != 0 and h.isstdcnt != h.typecnt) or (h.isutcnt != 0 and h.isutcnt != h.typecnt)) return error.InvalidFile;

    const transitions = try arena.alloc(i64, h.timecnt);
    for (transitions, 0..) |*t, i| {
        const pos = at + i * time_size;
        t.* = if (time_size == 8) std.mem.readInt(i64, bytes[pos..][0..8], .big) else std.mem.readInt(i32, bytes[pos..][0..4], .big);
        if (i > 0 and t.* <= transitions[i - 1]) return error.InvalidFile;
    }
    at += h.timecnt * time_size;
    const kinds = try arena.dupe(u8, bytes[at..][0..h.timecnt]);
    for (kinds) |k| if (k >= h.typecnt) return error.InvalidFile;
    at += h.timecnt;
    const offsets = try arena.alloc(Offset, h.typecnt);
    for (offsets, 0..) |*o, i| {
        const pos = at + i * 6;
        const utoff = std.mem.readInt(i32, bytes[pos..][0..4], .big);
        if (utoff == std.math.minInt(i32) or @abs(utoff) > max_offset) return error.InvalidFile;
        if (bytes[pos + 4] > 1 or bytes[pos + 5] >= @max(h.charcnt, 1)) return error.InvalidFile;
        o.* = .{ .utoff = utoff, .dst = bytes[pos + 4] == 1 };
    }
    at += len - h.timecnt * (time_size + 1);

    var footer: ?Posix = null;
    if (time_size == 8) {
        // `\n<rule>\n`; an empty rule means none.
        const rest = bytes[at..];
        if (rest.len < 2 or rest[0] != '\n') return error.InvalidFile;
        const end = std.mem.indexOfScalarPos(u8, rest, 1, '\n') orelse return error.InvalidFile;
        if (end > 1) footer = Posix.parse(rest[1..end]) catch return error.InvalidFile;
    }
    return .{
        .name = try arena.dupe(u8, name),
        .transitions = transitions,
        .kinds = kinds,
        .offsets = offsets,
        .initial = 0,
        .footer = footer,
    };
}

// ---------------------------------------------------------------------------
// Names and the cache of loaded zones

pub const LookupError = error{
    /// No zone of that name.
    UnknownZone,
    /// The zoneinfo directory does not exist (the name is unknown, too).
    NoZoneDatabase,
    /// The file is not a valid TZif file.
    InvalidZoneFile,
    OutOfMemory,
};

/// `UTC`/`Z` in any case, or an ISO 8601 offset `[+-]hh[[:]mm]` (hours up
/// to 15, `+` east of UTC); null for anything else.
pub fn fixedZone(text: []const u8) ?Zone {
    if (std.ascii.eqlIgnoreCase(text, "UTC") or std.ascii.eqlIgnoreCase(text, "Z")) return .utc;
    const seconds = isoOffset(text) orelse return null;
    return .{ .fixed = seconds };
}

/// An ISO 8601 offset `[+-]hh[[:]mm[:ss]]` in seconds east of UTC, hours
/// up to 15, minutes and seconds up to 59; `allow_seconds` for value text.
pub fn parseIsoOffset(text: []const u8, allow_seconds: bool) ?i32 {
    if (text.len < 3 or (text[0] != '+' and text[0] != '-')) return null;
    var i: usize = 1;
    const hours = digits(text, &i, 2, 2) orelse return null;
    var minutes: i64 = 0;
    var seconds: i64 = 0;
    if (i < text.len) {
        const colon = text[i] == ':';
        if (colon) i += 1;
        minutes = digits(text, &i, 2, 2) orelse return null;
        if (i < text.len) {
            if (!allow_seconds or !colon or text[i] != ':') return null;
            i += 1;
            seconds = digits(text, &i, 2, 2) orelse return null;
        }
    }
    if (i != text.len or hours > 15 or minutes > 59 or seconds > 59) return null;
    const total = hours * 3600 + minutes * 60 + seconds;
    return @intCast(if (text[0] == '-') -total else total);
}

fn isoOffset(text: []const u8) ?i32 {
    return parseIsoOffset(text, false);
}

/// Whether `text` may name a zone file: components of letters, digits,
/// `_`, `+` and `-`, separated by single `/`. So no name can leave the
/// directory (no `.`, `..`, leading `/`).
pub fn validName(text: []const u8) bool {
    if (text.len == 0 or text.len > 255) return false;
    var parts = std.mem.splitScalar(u8, text, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '+' and c != '-') return false;
        }
    }
    return true;
}

/// The zones of a database: its zoneinfo directory and the rules loaded
/// from it, cached by lower-case name until `deinit`.
pub const Zones = struct {
    io: std.Io,
    /// The zoneinfo directory, borrowed: it outlives the `Zones`.
    dir: []const u8,
    /// Owns the cached rules and their keys.
    arena: std.heap.ArenaAllocator,
    map: std.StringHashMapUnmanaged(*const Rules) = .empty,
    mutex: std.Io.Mutex = .init,

    /// Allocates nothing until the first lookup; `dir` must outlive it.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) Zones {
        return .{ .io = io, .dir = dir, .arena = .init(gpa) };
    }

    pub fn deinit(z: *Zones) void {
        z.arena.deinit();
        z.* = undefined;
    }

    /// The zone a name stands for (see the spec, "Time zone names").
    pub fn lookup(z: *Zones, text: []const u8) LookupError!Zone {
        if (fixedZone(text)) |f| return f;
        if (!validName(text)) return error.UnknownZone;
        var key_buf: [255]u8 = undefined;
        const key = std.ascii.lowerString(&key_buf, text);
        z.mutex.lockUncancelable(z.io);
        defer z.mutex.unlock(z.io);
        if (z.map.get(key)) |r| return .{ .rules = r };
        const a = z.arena.allocator();
        const path = try z.resolve(text);
        const rules = try a.create(Rules);
        rules.* = try z.load(path);
        try z.map.put(a, try a.dupe(u8, key), rules);
        return .{ .rules = rules };
    }

    /// The database's spelling of `text`, component by component: an exact
    /// match first, else the only case-insensitive one.
    fn resolve(z: *Zones, text: []const u8) LookupError![]const u8 {
        const io = z.io;
        var dir = std.Io.Dir.cwd().openDir(io, z.dir, .{ .iterate = true }) catch |err| return switch (err) {
            error.FileNotFound, error.NotDir => error.NoZoneDatabase,
            else => error.UnknownZone,
        };
        var path: std.ArrayList(u8) = .empty;
        const a = z.arena.allocator();
        var parts = std.mem.splitScalar(u8, text, '/');
        while (parts.next()) |part| {
            const found = try findEntry(a, io, dir, part);
            if (path.items.len > 0) try path.append(a, '/');
            try path.appendSlice(a, found);
            if (parts.peek() == null) break;
            const next = dir.openDir(io, found, .{ .iterate = true }) catch {
                dir.close(io);
                return error.UnknownZone;
            };
            dir.close(io);
            dir = next;
        }
        dir.close(io);
        return path.items;
    }

    fn findEntry(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, part: []const u8) LookupError![]const u8 {
        var match: ?[]const u8 = null;
        var it = dir.iterate();
        while (it.next(io) catch return error.UnknownZone) |entry| {
            if (std.mem.eql(u8, entry.name, part)) return part;
            if (std.ascii.eqlIgnoreCase(entry.name, part)) {
                if (match != null) return error.UnknownZone;
                match = try a.dupe(u8, entry.name);
            }
        }
        return match orelse error.UnknownZone;
    }

    fn load(z: *Zones, path: []const u8) LookupError!Rules {
        const io = z.io;
        const gpa = z.arena.child_allocator;
        var dir = std.Io.Dir.cwd().openDir(io, z.dir, .{}) catch return error.NoZoneDatabase;
        defer dir.close(io);
        const buf = try gpa.alloc(u8, max_file_size + 1);
        defer gpa.free(buf);
        const bytes = dir.readFile(io, path, buf) catch return error.UnknownZone;
        // Not a TZif file (zone.tab, tzdata.zi): no zone of that name.
        if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "TZif")) return error.UnknownZone;
        if (bytes.len > max_file_size) return error.InvalidZoneFile;
        return parse(z.arena.allocator(), bytes, path) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidFile => error.InvalidZoneFile,
        };
    }

    /// Fills `d` with the failure of looking up `text`.
    pub fn fail(z: *const Zones, d: *diagnostic.Diagnostic, category: diagnostic.Category, err: LookupError, text: []const u8) error{ Sql, OutOfMemory } {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnknownZone => d.fail(category, "time zone \"{s}\" is not known", .{text}),
            error.NoZoneDatabase => d.fail(category, "time zone \"{s}\" is not known: the operating system's time zone database was not found in {s}", .{ text, z.dir }),
            error.InvalidZoneFile => d.fail(category, "time zone \"{s}\": not a valid time zone file", .{text}),
        };
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const berlin_bytes = @embedFile("fixtures/zoneinfo/Europe/Berlin");
const new_york_bytes = @embedFile("fixtures/zoneinfo/America/New_York");
const kolkata_bytes = @embedFile("fixtures/zoneinfo/Asia/Kolkata");
const utc_bytes = @embedFile("fixtures/zoneinfo/UTC");
const slim_bytes = @embedFile("fixtures/zoneinfo/Test/Slim");
const no_footer_bytes = @embedFile("fixtures/zoneinfo/Test/NoFooter");

fn us(y: i64, m: u8, d: u8, h: i64, mi: i64, s: i64) i64 {
    return datetime.daysFromCivil(y, m, d) * datetime.day_us + h * datetime.hour_us + mi * datetime.minute_us + s * second_us;
}

test "Berlin: offsets, the 2024 gap and overlap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = try parse(arena.allocator(), berlin_bytes, "Europe/Berlin");
    const z: Zone = .{ .rules = &rules };
    try testing.expectEqual(7200, z.offsetAt(us(2024, 7, 1, 12, 0, 0)));
    try testing.expectEqual(3600, z.offsetAt(us(2024, 1, 15, 12, 0, 0)));
    // The change to summer time: 2024-03-31 01:00 UTC.
    try testing.expectEqual(3600, z.offsetAt(us(2024, 3, 31, 0, 59, 59)));
    try testing.expectEqual(7200, z.offsetAt(us(2024, 3, 31, 1, 0, 0)));
    // 02:30 is skipped: forward by the gap, 03:30+02.
    try testing.expectEqual(us(2024, 3, 31, 1, 30, 0), z.toUtc(us(2024, 3, 31, 2, 30, 0)));
    // 02:30 on 2024-10-27 happens twice: the later instant (+01).
    try testing.expectEqual(us(2024, 10, 27, 1, 30, 0), z.toUtc(us(2024, 10, 27, 2, 30, 0)));
    try testing.expectEqual(us(2024, 10, 27, 1, 59, 0), z.toUtc(us(2024, 10, 27, 2, 59, 0)));
    // Round trips away from changes.
    try testing.expectEqual(us(2024, 7, 1, 14, 0, 0), z.toLocal(us(2024, 7, 1, 12, 0, 0)));
    try testing.expectEqual(us(2024, 7, 1, 12, 0, 0), z.toUtc(us(2024, 7, 1, 14, 0, 0)));
    // Local mean time before 1893: +00:53:28.
    try testing.expectEqual(3208, z.offsetAt(us(1850, 1, 1, 12, 0, 0)));
    // After the last transition, the footer's rule.
    try testing.expectEqual(7200, z.offsetAt(us(2060, 7, 1, 12, 0, 0)));
    try testing.expectEqual(3600, z.offsetAt(us(2060, 1, 1, 12, 0, 0)));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Europe/Berlin", z.name(&buf));
}

test "New York's local mean time and its rules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = try parse(arena.allocator(), new_york_bytes, "America/New_York");
    const z: Zone = .{ .rules = &rules };
    try testing.expectEqual(-17762, z.offsetAt(us(1850, 1, 1, 12, 0, 0)));
    try testing.expectEqual(-4 * 3600, z.offsetAt(us(2024, 7, 1, 12, 0, 0)));
    try testing.expectEqual(-5 * 3600, z.offsetAt(us(2024, 1, 1, 12, 0, 0)));
    // 2024-03-10 02:30 is skipped; 2024-11-03 01:30 repeats.
    try testing.expectEqual(us(2024, 3, 10, 7, 30, 0), z.toUtc(us(2024, 3, 10, 2, 30, 0)));
    try testing.expectEqual(us(2024, 11, 3, 6, 30, 0), z.toUtc(us(2024, 11, 3, 1, 30, 0)));
}

test "Kolkata and UTC" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const kolkata = try parse(arena.allocator(), kolkata_bytes, "Asia/Kolkata");
    try testing.expectEqual(19800, (Zone{ .rules = &kolkata }).offsetAt(us(2024, 7, 1, 0, 0, 0)));
    const utc = try parse(arena.allocator(), utc_bytes, "UTC");
    try testing.expectEqual(0, (Zone{ .rules = &utc }).offsetAt(us(2024, 7, 1, 0, 0, 0)));
}

test "slim files: instants after the last transition need the footer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const slim = try parse(arena.allocator(), slim_bytes, "Test/Slim");
    try testing.expect(slim.footer != null);
    try testing.expect(slim.transitions[slim.transitions.len - 1] < @divFloor(us(1997, 1, 1, 0, 0, 0), second_us));
    const fat = try parse(arena.allocator(), berlin_bytes, "Europe/Berlin");
    const a: Zone = .{ .rules = &slim };
    const b: Zone = .{ .rules = &fat };
    // Every hour from 1990 to 2040 has the same offset in both.
    var t = us(1990, 1, 1, 0, 0, 0);
    while (t < us(2040, 1, 1, 0, 0, 0)) : (t += 3600 * second_us) {
        try testing.expectEqual(b.offsetAt(t), a.offsetAt(t));
    }
    try testing.expectEqual(us(2060, 3, 28, 1, 30, 0), a.toUtc(us(2060, 3, 28, 2, 30, 0)));
    try testing.expectEqual(us(2060, 10, 31, 1, 30, 0), a.toUtc(us(2060, 10, 31, 2, 30, 0)));
}

test "version 1 files have no footer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v1 = try parse(arena.allocator(), no_footer_bytes, "Test/NoFooter");
    try testing.expect(v1.footer == null);
    const z: Zone = .{ .rules = &v1 };
    try testing.expectEqual(7200, z.offsetAt(us(2024, 7, 1, 12, 0, 0)));
    try testing.expectEqual(3600, z.offsetAt(us(2024, 1, 1, 12, 0, 0)));
}

test "POSIX rules of real zones" {
    const cases = [_]struct { rule: []const u8, at: i64, offset: i32 }{
        .{ .rule = "CET-1CEST,M3.5.0,M10.5.0/3", .at = us(2030, 7, 1, 0, 0, 0), .offset = 7200 },
        .{ .rule = "CET-1CEST,M3.5.0,M10.5.0/3", .at = us(2030, 12, 1, 0, 0, 0), .offset = 3600 },
        .{ .rule = "EST5EDT,M3.2.0,M11.1.0", .at = us(2030, 7, 1, 0, 0, 0), .offset = -4 * 3600 },
        .{ .rule = "EST5EDT,M3.2.0,M11.1.0", .at = us(2030, 1, 1, 0, 0, 0), .offset = -5 * 3600 },
        // Southern hemisphere: summer time across the year's end.
        .{ .rule = "AEST-10AEDT,M10.1.0,M4.1.0/3", .at = us(2030, 1, 15, 0, 0, 0), .offset = 11 * 3600 },
        .{ .rule = "AEST-10AEDT,M10.1.0,M4.1.0/3", .at = us(2030, 7, 15, 0, 0, 0), .offset = 10 * 3600 },
        // Names in angle brackets, offsets with minutes.
        .{ .rule = "<+0530>-5:30", .at = us(2030, 7, 1, 0, 0, 0), .offset = 19800 },
        .{ .rule = "<-03>3", .at = us(2030, 7, 1, 0, 0, 0), .offset = -3 * 3600 },
        // Times beyond 24 hours and negative (America/Godthab, Asia/Jerusalem style).
        .{ .rule = "<-02>2<-01>,M3.5.0/-1,M10.5.0/0", .at = us(2030, 7, 1, 0, 0, 0), .offset = -3600 },
        .{ .rule = "IST-2IDT,M3.4.4/26,M10.5.0", .at = us(2030, 7, 1, 0, 0, 0), .offset = 3 * 3600 },
        .{ .rule = "IST-2IDT,M3.4.4/26,M10.5.0", .at = us(2030, 1, 1, 0, 0, 0), .offset = 2 * 3600 },
        // Julian days.
        .{ .rule = "XXX3YYY,J60/2,J300/2", .at = us(2030, 7, 1, 0, 0, 0), .offset = -2 * 3600 },
        .{ .rule = "XXX3YYY,59/2,299/2", .at = us(2030, 1, 1, 0, 0, 0), .offset = -3 * 3600 },
        // Daylight-saving time all year (a common zic idiom).
        .{ .rule = "EST5EDT,0/0,J365/25", .at = us(2030, 1, 1, 0, 0, 0), .offset = -4 * 3600 },
        .{ .rule = "UTC0", .at = 0, .offset = 0 },
    };
    for (cases) |c| {
        const p = try Posix.parse(c.rule);
        try testing.expectEqual(c.offset, p.spanAt(@divFloor(c.at, second_us)).offset);
    }
    for ([_][]const u8{ "", "C", "CET", "CET-1CEST", "CET-1CEST,M3.5.0", "CET-1CEST,M13.5.0,M10.5.0", "CET-1CEST,M3.6.0,M10.5.0", "CET-1CEST,J0,J365", "CET-1CEST,366,0", "CET-25", "<+05", "CET-1:60", "CET-1CEST,M3.5.0/168,M10.5.0" }) |bad| {
        try testing.expectError(error.InvalidRule, Posix.parse(bad));
    }
}

test "the exact transition instants of a POSIX rule" {
    const p = try Posix.parse("CET-1CEST,M3.5.0,M10.5.0/3");
    const start = @divFloor(us(2030, 3, 31, 1, 0, 0), second_us);
    try testing.expectEqual(3600, p.spanAt(start - 1).offset);
    try testing.expectEqual(7200, p.spanAt(start).offset);
    const end = @divFloor(us(2030, 10, 27, 1, 0, 0), second_us);
    try testing.expectEqual(7200, p.spanAt(end - 1).offset);
    try testing.expectEqual(3600, p.spanAt(end).offset);
    const span = p.spanAt(start + 100);
    try testing.expectEqual(start, span.start);
    try testing.expectEqual(end, span.end);
}

test "truncated and inconsistent files fail without panicking" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var n: usize = 0;
    while (n < berlin_bytes.len - 1) : (n += 1) {
        // Only the complete file (a trailing newline cut is still invalid) parses.
        try testing.expectError(error.InvalidFile, parse(a, berlin_bytes[0..n], "x"));
    }
    var bad = berlin_bytes.*;
    bad[4] = '1'; // unknown version
    try testing.expectError(error.InvalidFile, parse(a, &bad, "x"));
    // A huge count in the second header.
    bad = berlin_bytes.*;
    const second = 44 + (Header.read(&bad, 0) catch unreachable).dataLen(4).?;
    std.mem.writeInt(u32, bad[second + 32 ..][0..4], 0xFFFF_FFFF, .big);
    try testing.expectError(error.InvalidFile, parse(a, &bad, "x"));
    // A type index beyond the types.
    bad = berlin_bytes.*;
    const h2 = Header.read(&bad, second) catch unreachable;
    bad[second + 44 + h2.timecnt * 8] = 200;
    try testing.expectError(error.InvalidFile, parse(a, &bad, "x"));
    // Transitions out of order.
    bad = berlin_bytes.*;
    @memcpy(bad[second + 44 ..][0..8], bad[second + 44 + 8 ..][0..8]);
    try testing.expectError(error.InvalidFile, parse(a, &bad, "x"));
    // A broken footer.
    bad = berlin_bytes.*;
    bad[bad.len - 3] = '!';
    try testing.expectError(error.InvalidFile, parse(a, &bad, "x"));
    try testing.expectError(error.InvalidFile, parse(a, "TZif", "x"));
    try testing.expectError(error.InvalidFile, parse(a, "", "x"));
}

test "the cursor agrees with offsetAt across transitions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const slim = try parse(arena.allocator(), slim_bytes, "Test/Slim");
    const berlin = try parse(arena.allocator(), berlin_bytes, "Europe/Berlin");
    for ([_]Zone{ .{ .rules = &slim }, .{ .rules = &berlin }, .{ .fixed = -12600 } }) |z| {
        var c: Cursor = .{ .zone = z };
        var t = us(1890, 1, 1, 0, 0, 0);
        while (t < us(2070, 1, 1, 0, 0, 0)) : (t += 7 * 3600 * second_us + 123) {
            try testing.expectEqual(z.offsetAt(t), c.offsetAt(t));
            try testing.expectEqual(z.toUtc(t), c.toUtc(t));
        }
        // Backwards too.
        while (t > us(1890, 1, 1, 0, 0, 0)) : (t -= 13 * 3600 * second_us) {
            try testing.expectEqual(z.offsetAt(t), c.offsetAt(t));
        }
    }
}

test "intervals on the local calendar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ny = try parse(arena.allocator(), new_york_bytes, "America/New_York");
    var c: Cursor = .{ .zone = .{ .rules = &ny } };
    const noon_before = us(2024, 3, 9, 17, 0, 0); // 12:00-05
    // A day keeps the wall clock across the spring change; 24 hours do not.
    try testing.expectEqual(us(2024, 3, 10, 16, 0, 0), try addInterval(&c, noon_before, .{ .days = 1 }));
    try testing.expectEqual(us(2024, 3, 10, 17, 0, 0), try addInterval(&c, noon_before, .{ .micros = 24 * datetime.hour_us }));
    // Months clamp on the local calendar: Jan 31 + 1 month = Feb 29.
    try testing.expectEqual(us(2024, 2, 29, 17, 0, 0), try addInterval(&c, us(2024, 1, 31, 17, 0, 0), .{ .months = 1 }));
    // A fixed offset that moves the local date across midnight.
    var f: Cursor = .{ .zone = .{ .fixed = 7200 } };
    try testing.expectEqual(us(2024, 2, 28, 23, 0, 0), try addInterval(&f, us(2024, 1, 30, 23, 0, 0), .{ .months = 1 }));
    try testing.expectError(error.OutOfRange, addInterval(&f, datetime.max_timestamp - datetime.hour_us, .{ .days = 1 }));
    try testing.expectError(error.OutOfRange, addInterval(&f, datetime.min_timestamp, .{ .months = -1 }));
    try testing.expectError(error.OutOfRange, addInterval(&f, 0, .{ .days = std.math.maxInt(i32) }));
}

test "fixed zones and names" {
    try testing.expect(fixedZone("utc").?.eql(.utc));
    try testing.expect(fixedZone("z").?.eql(.utc));
    try testing.expectEqual(7200, fixedZone("+02:00").?.fixed);
    try testing.expectEqual(7200, fixedZone("+0200").?.fixed);
    try testing.expectEqual(-10800, fixedZone("-03").?.fixed);
    try testing.expectEqual(19800, fixedZone("+05:30").?.fixed);
    for ([_][]const u8{ "+16:00", "+2", "+02:60", "02:00", "+02:00:00", "UTC+2", "+0200x", "+02:0", "" }) |bad| {
        try testing.expect(fixedZone(bad) == null);
    }
    try testing.expectEqual(-17762, parseIsoOffset("-04:56:02", true).?);
    try testing.expect(parseIsoOffset("-04:56:02", false) == null);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("UTC", (Zone{ .fixed = 0 }).name(&buf));
    try testing.expectEqualStrings("+05:30", (Zone{ .fixed = 19800 }).name(&buf));
    try testing.expectEqualStrings("-03:00", (Zone{ .fixed = -10800 }).name(&buf));
    try testing.expect(validName("Europe/Berlin") and validName("Etc/GMT+2") and validName("America/Argentina/Buenos_Aires"));
    for ([_][]const u8{ "", "/etc/passwd", "../zoneinfo/UTC", "Europe//Berlin", "Europe/", "zone.tab", "a b" }) |bad| {
        try testing.expect(!validName(bad));
    }
}

test "offsets in value text" {
    var buf: [32]u8 = undefined;
    for ([_]struct { i32, []const u8 }{ .{ 7200, "+02" }, .{ 19800, "+05:30" }, .{ -17762, "-04:56:02" }, .{ 0, "+00" }, .{ -3600, "-01" }, .{ 3208, "+00:53:28" } }) |c| {
        var w: std.Io.Writer = .fixed(&buf);
        try writeOffset(&w, c[0]);
        try testing.expectEqualStrings(c[1], w.buffered());
    }
}

fn zoneinfoTree(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    const files = [_]struct { []const u8, []const u8 }{
        .{ "UTC", utc_bytes },                            .{ "Europe/Berlin", berlin_bytes },
        .{ "America/New_York", new_york_bytes },          .{ "Asia/Kolkata", kolkata_bytes },
        .{ "Test/Slim", slim_bytes },                     .{ "zone.tab", "# not a zone\n" },
        .{ "Test/Broken", "TZif2 but nothing after it" },
    };
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |dir| try tmp.dir.createDirPath(testing.io, dir);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = f[0], .data = f[1] });
    }
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
}

test "looking zones up by name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var zones = Zones.init(testing.allocator, testing.io, try zoneinfoTree(&tmp, &buf));
    defer zones.deinit();
    var name_buf: [64]u8 = undefined;
    const berlin = try zones.lookup("Europe/Berlin");
    try testing.expectEqualStrings("Europe/Berlin", berlin.name(&name_buf));
    // Case-insensitive, shown in the database's spelling, cached once.
    const lower = try zones.lookup("europe/BERLIN");
    try testing.expectEqualStrings("Europe/Berlin", lower.name(&name_buf));
    try testing.expect(lower.eql(berlin));
    try testing.expect((try zones.lookup("utc")).eql(.utc));
    try testing.expectEqual(19800, (try zones.lookup("+05:30")).fixed);
    try testing.expectEqual(-14400, (try zones.lookup("america/new_york")).offsetAt(us(2024, 7, 1, 0, 0, 0)));
    try testing.expectError(error.UnknownZone, zones.lookup("Mars/Olympus"));
    try testing.expectError(error.UnknownZone, zones.lookup("Europe"));
    try testing.expectError(error.UnknownZone, zones.lookup("../Europe/Berlin"));
    try testing.expectError(error.UnknownZone, zones.lookup("zone.tab"));
    try testing.expectError(error.UnknownZone, zones.lookup("Europe/Berlin/x"));
    try testing.expectError(error.InvalidZoneFile, zones.lookup("Test/Broken"));

    var missing = Zones.init(testing.allocator, testing.io, ".zig-cache/tmp/no-such-zoneinfo");
    defer missing.deinit();
    try testing.expectError(error.NoZoneDatabase, missing.lookup("Europe/Berlin"));
    try testing.expect((try missing.lookup("+02:00")).eql(.{ .fixed = 7200 }));
}

fn fuzzZoneFile(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = parse(arena.allocator(), input, "fuzz") catch return;
    const z: Zone = .{ .rules = &rules };
    for ([_]i64{ datetime.min_timestamp, 0, us(2024, 7, 1, 0, 0, 0), us(2060, 1, 1, 0, 0, 0), datetime.max_timestamp }) |t| {
        const local = z.toLocal(t);
        _ = z.toUtc(local);
    }
}

test "fuzz time zone files" {
    try testing.fuzz({}, fuzzZoneFile, .{ .corpus = &.{ berlin_bytes, slim_bytes, no_footer_bytes, utc_bytes } });
}

fn fuzzRule(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [64]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    const p = Posix.parse(input) catch return;
    for ([_]i64{ datetime.min_timestamp, 0, us(2030, 7, 1, 0, 0, 0), datetime.max_timestamp }) |t| {
        const span = p.spanAt(@divFloor(t, second_us));
        try testing.expect(span.start <= @divFloor(t, second_us) and @divFloor(t, second_us) < span.end);
    }
}

test "fuzz POSIX rules" {
    try testing.fuzz({}, fuzzRule, .{ .corpus = &.{ "CET-1CEST,M3.5.0,M10.5.0/3", "<-02>2<-01>,M3.5.0/-1,M10.5.0/0", "EST5EDT,0/0,J365/25", "<+0530>-5:30" } });
}
