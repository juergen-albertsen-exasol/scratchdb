//! Display width of text on a terminal (cli-shell spec, "Output formats"
//! and "Line editing and history"): East Asian Wide and Fullwidth
//! characters take 2 columns, combining marks, format characters and Hangul
//! medial and final jamo none, everything else (invalid bytes too) 1. The
//! ranges are generated into `unicode_width.zig` by `zig build unicode`.
const std = @import("std");
const utf8 = @import("utf8.zig");
const table = @import("unicode_width.zig");

/// Columns that code point `cp` takes.
pub fn codepoint(cp: u21) u2 {
    if (cp >= 0x20 and cp < 0x7f) return 1;
    if (cp < 0x300) return if (cp == 0xad) 1 else if (inRanges(&table.zero, cp)) 0 else 1;
    if (inRanges(&table.zero, cp)) return 0;
    if (inRanges(&table.wide, cp)) return 2;
    return 1;
}

/// Columns that `text` takes; an invalid byte counts 1.
pub fn of(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = utf8.next(text, i);
        n += if (c.cp) |cp| codepoint(cp) else 1;
        i += c.len;
    }
    return n;
}

fn inRanges(ranges: []const table.Range, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (cp < r.first) {
            hi = mid;
        } else if (cp > r.last) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

const testing = std.testing;

test "code point widths" {
    try testing.expectEqual(1, codepoint('a'));
    try testing.expectEqual(1, codepoint(' '));
    try testing.expectEqual(1, codepoint(0xe9)); // é, precomposed
    try testing.expectEqual(0, codepoint(0x301)); // combining acute accent
    try testing.expectEqual(0, codepoint(0x200d)); // zero width joiner
    try testing.expectEqual(0, codepoint(0x200b)); // zero width space
    try testing.expectEqual(1, codepoint(0xad)); // soft hyphen
    try testing.expectEqual(0, codepoint(0x1160)); // Hangul jungseong filler
    try testing.expectEqual(0, codepoint(0x11ff));
    try testing.expectEqual(2, codepoint(0x1100)); // Hangul choseong
    try testing.expectEqual(2, codepoint(0x6f22)); // 漢
    try testing.expectEqual(2, codepoint(0xac00)); // 가
    try testing.expectEqual(2, codepoint(0xff21)); // fullwidth A
    try testing.expectEqual(2, codepoint(0x1f600)); // grinning face
    try testing.expectEqual(2, codepoint(0x20000)); // CJK extension B
    try testing.expectEqual(0, codepoint(0x3099)); // combining kana mark: zero before wide
    try testing.expectEqual(1, codepoint(0x10ffff));
    try testing.expectEqual(1, codepoint(0x2500)); // box drawing: ambiguous, 1
}

test "text widths" {
    try testing.expectEqual(0, of(""));
    try testing.expectEqual(3, of("abc"));
    try testing.expectEqual(4, of("漢字"));
    try testing.expectEqual(1, of("e\u{301}"));
    try testing.expectEqual(5, of("a漢e\u{301}x"));
    // Invalid bytes count one column each.
    try testing.expectEqual(3, of("a\xff\x80"));
    try testing.expectEqual(3, of("\xe6\xbcx")); // a cut-off sequence (one column per byte), then x
}
