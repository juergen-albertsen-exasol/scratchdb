//! Brotli decoding (RFC 7932) for Parquet pages (design D1 of
//! parquet-writers). A page's decompressed size is known, so the decoder
//! writes straight into an output buffer of exactly that size, and
//! back-references read the output itself: no ring buffer. RFC 7932's
//! rule still decides what a distance means: up to `min(position,
//! 2^WBITS - 16)` it is a back-reference, beyond it a static-dictionary
//! reference, so the stream's window is honored exactly.
//!
//! Input is untrusted: every count read from the stream is checked against
//! the format's limits before it sizes anything; prefix-code tables come
//! from a per-meta-block arena and their sizes are bounded by the
//! alphabets (at most 256 trees per category, at most 704 symbols), not by
//! counts in the stream. The stream fails with `error.Corrupt` when it is
//! malformed, when it would write past the output, when it ends short of
//! it, when its padding bits are not zero, or when bytes follow the last
//! meta-block (as the `brotli` tool refuses them; see design D1).
//!
//! The static dictionary (`Dictionary`) is embedded compressed:
//! `brotli_dictionary.bin.br` is `c/common/dictionary.bin.br` of
//! google/brotli at commit `717514a67b3f8abf53365d4471a102a60fff8ef5`
//! (MIT license), the 122,784 bytes of RFC 7932, Appendix A, compressed by
//! Brotli without dictionary references. The transforms and context tables
//! at the end of this file are RFC 7932's Appendix B and section 7.1.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ Corrupt, OutOfMemory };

/// The size of RFC 7932's static dictionary.
pub const dictionary_len = 122_784;

/// The compressed dictionary in the binary (design D2).
const embedded_dictionary = @embedFile("brotli_dictionary.bin.br");

/// RFC 7932's static dictionary, unpacked on first use (design D2): owned
/// by the `Database`, allocated through its backing allocator, freed with
/// it. Not shared between threads (scans run on one thread today).
pub const Dictionary = struct {
    gpa: Allocator,
    /// The unpacked words; published once, so threads of a parallel
    /// scan may read pages at the same time (design D8 of
    /// parallel-scans).
    words: std.atomic.Value(?[*]u8) = .init(null),

    pub fn init(gpa: Allocator) Dictionary {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Dictionary) void {
        if (self.words.load(.acquire)) |w| self.gpa.free(w[0..dictionary_len]);
        self.words.store(null, .release);
    }

    /// The dictionary's bytes, unpacking them the first time. Threads that
    /// race unpack a copy each; the first one published stays.
    pub fn get(self: *Dictionary) Error![]const u8 {
        if (self.words.load(.acquire)) |w| return w[0..dictionary_len];
        const words = try self.gpa.alloc(u8, dictionary_len);
        errdefer self.gpa.free(words);
        // Decoded without a dictionary: a reference to one is corrupt.
        try decode(self.gpa, words, embedded_dictionary, null);
        if (self.words.cmpxchgStrong(null, words.ptr, .acq_rel, .acquire)) |won| {
            self.gpa.free(words);
            return won.?[0..dictionary_len];
        }
        return words;
    }
};

/// Decodes the Brotli stream `src` into `dst`, which it must fill exactly.
/// `dict` is the static dictionary, or null to treat a reference to it as
/// corrupt. Allocates only temporary prefix-code tables from `gpa`.
pub fn decode(gpa: Allocator, dst: []u8, src: []const u8, dict: ?[]const u8) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var d: Decoder = .{ .arena = &arena_state, .br = .{ .src = src }, .out = dst, .dict = dict };
    try d.run();
}

// Bit reader

/// Bits of `src` from the least significant bit of each byte on, as RFC
/// 7932 packs them.
const BitReader = struct {
    src: []const u8,
    /// The next byte to load into `buf`.
    pos: usize = 0,
    buf: u64 = 0,
    /// Bits in `buf`.
    n: u7 = 0,

    fn fill(r: *BitReader) void {
        while (r.n <= 56 and r.pos < r.src.len) {
            r.buf |= @as(u64, r.src[r.pos]) << @intCast(r.n);
            r.pos += 1;
            r.n += 8;
        }
    }

    /// The next `count` bits (at most 32), zero beyond the input's end.
    fn peek(r: *BitReader, count: u6) u32 {
        r.fill();
        return @intCast(r.buf & mask(count));
    }

    fn consume(r: *BitReader, count: u6) Error!void {
        if (count > r.n) return error.Corrupt;
        r.buf >>= count;
        r.n -= count;
    }

    fn read(r: *BitReader, count: u6) Error!u32 {
        const v = r.peek(count);
        try r.consume(count);
        return v;
    }

    fn bit(r: *BitReader) Error!bool {
        return try r.read(1) == 1;
    }

    /// Skips to the next byte boundary; the skipped bits must be zero.
    fn alignToByte(r: *BitReader) Error!void {
        const pad: u6 = @intCast(r.n % 8);
        if (try r.read(pad) != 0) return error.Corrupt;
    }

    /// Copies whole bytes after `alignToByte`.
    fn readBytes(r: *BitReader, dst: []u8) Error!void {
        var i: usize = 0;
        while (i < dst.len and r.n >= 8) : (i += 1) {
            dst[i] = @truncate(r.buf);
            r.buf >>= 8;
            r.n -= 8;
        }
        const rest = dst.len - i;
        if (rest == 0) return;
        if (rest > r.src.len - r.pos) return error.Corrupt;
        @memcpy(dst[i..], r.src[r.pos..][0..rest]);
        r.pos += rest;
    }

    /// Skips whole bytes after `alignToByte`.
    fn skipBytes(r: *BitReader, count: usize) Error!void {
        var left = count;
        while (left > 0 and r.n >= 8) : (left -= 1) {
            r.buf >>= 8;
            r.n -= 8;
        }
        if (left > r.src.len - r.pos) return error.Corrupt;
        r.pos += left;
    }

    /// Whether every input byte has been read (after `alignToByte`).
    fn atEnd(r: *const BitReader) bool {
        return r.n == 0 and r.pos == r.src.len;
    }
};

fn mask(count: u6) u64 {
    return (@as(u64, 1) << count) - 1;
}

// Prefix codes

/// The longest code RFC 7932 allows.
const max_code_len = 15;
const root_bits = 8;

/// A table entry: a symbol and its code length, or, in the root table, a
/// link to a second-level table of `sub` bits at `value`.
const Entry = struct {
    value: u16 = 0,
    len: u8 = 0,
    sub: u8 = 0,
};

/// A prefix code as a two-level lookup table indexed by the next bits.
const Tree = struct {
    table: []const Entry,

    fn decode(t: Tree, br: *BitReader) Error!u16 {
        const bits = br.peek(max_code_len);
        var e = t.table[bits & 0xff];
        if (e.sub != 0) {
            try br.consume(root_bits);
            e = t.table[e.value + ((bits >> root_bits) & @as(u32, @intCast(mask(@intCast(e.sub)))))];
        }
        try br.consume(@intCast(e.len));
        return e.value;
    }
};

/// A tree of one symbol, which takes no bits.
fn singleTree(arena: Allocator, symbol: u16) Error!Tree {
    const table = try arena.alloc(Entry, 1 << root_bits);
    @memset(table, .{ .value = symbol });
    return .{ .table = table };
}

/// Builds the canonical prefix code for code lengths `lengths` (0 for an
/// unused symbol). The code must be complete.
fn buildTree(arena: Allocator, lengths: []const u8) Error!Tree {
    var count: [max_code_len + 1]u16 = @splat(0);
    for (lengths) |l| count[l] += 1;
    count[0] = 0;
    var space: u32 = 0;
    for (1..max_code_len + 1) |l| space += @as(u32, count[l]) << @intCast(max_code_len - l);
    if (space != 1 << max_code_len) return error.Corrupt;

    var first: [max_code_len + 1]u16 = undefined;
    var code: u16 = 0;
    for (1..max_code_len + 1) |l| {
        code = (code + count[l - 1]) << 1;
        first[l] = code;
    }
    first[1] = 0;
    // The first pass sizes the second-level tables.
    var sub: [1 << root_bits]u8 = @splat(0);
    var next = first;
    for (lengths) |l| {
        if (l <= root_bits) {
            if (l != 0) next[l] += 1;
            continue;
        }
        const rev = reverse(next[l], l);
        next[l] += 1;
        const r = rev & 0xff;
        sub[r] = @max(sub[r], l - root_bits);
    }
    var total: usize = 1 << root_bits;
    var offset: [1 << root_bits]u16 = undefined;
    for (sub, 0..) |s, r| {
        offset[r] = @intCast(total);
        if (s != 0) total += @as(usize, 1) << @intCast(s);
    }
    const table = try arena.alloc(Entry, total);
    @memset(table, .{});
    next = first;
    for (lengths, 0..) |l, symbol| {
        if (l == 0) continue;
        const rev = reverse(next[l], l);
        next[l] += 1;
        const value: u16 = @intCast(symbol);
        if (l <= root_bits) {
            var k: usize = rev;
            while (k < 1 << root_bits) : (k += @as(usize, 1) << @intCast(l)) table[k] = .{ .value = value, .len = l };
        } else {
            const r = rev & 0xff;
            const s = sub[r];
            table[r] = .{ .value = offset[r], .sub = s };
            const low_len = l - root_bits;
            var k: usize = rev >> root_bits;
            while (k < @as(usize, 1) << @intCast(s)) : (k += @as(usize, 1) << @intCast(low_len)) {
                table[offset[r] + k] = .{ .value = value, .len = low_len };
            }
        }
    }
    return .{ .table = table };
}

/// The `len` low bits of `code` in reverse order: codes are packed from
/// their most significant bit into the least significant bits first.
fn reverse(code: u16, len: u8) u16 {
    var v: u16 = 0;
    var c = code;
    for (0..len) |_| {
        v = (v << 1) | (c & 1);
        c >>= 1;
    }
    return v;
}

/// The order of the code length code lengths (RFC 7932, section 3.5).
const code_length_order = [18]u8{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
/// The static code of the code length code lengths, by the next 4 bits:
/// its length and value.
const code_length_code_len = [16]u8{ 2, 2, 2, 3, 2, 2, 2, 4, 2, 2, 2, 3, 2, 2, 2, 4 };
const code_length_code_value = [16]u8{ 0, 4, 3, 2, 0, 4, 3, 1, 0, 4, 3, 2, 0, 4, 3, 5 };

/// Reads a prefix code over `alphabet` symbols (RFC 7932, section 3).
fn readTree(arena: Allocator, br: *BitReader, alphabet: u16) Error!Tree {
    const hskip = try br.read(2);
    if (hskip == 1) return readSimpleTree(arena, br, alphabet);

    // Complex code: first the lengths of the code length code.
    var cl_lengths: [18]u8 = @splat(0);
    var space: i32 = 32;
    var nonzero: u32 = 0;
    for (code_length_order[hskip..]) |symbol| {
        const bits = br.peek(4);
        try br.consume(@intCast(code_length_code_len[bits]));
        const l = code_length_code_value[bits];
        cl_lengths[symbol] = l;
        if (l != 0) {
            space -= @as(i32, 32) >> @intCast(l);
            nonzero += 1;
            if (space <= 0) break;
        }
    }
    if (!(nonzero == 1 or space == 0)) return error.Corrupt;
    var cl_tree: Tree = undefined;
    if (nonzero == 1) {
        var only: u16 = 0;
        for (cl_lengths, 0..) |l, s| {
            if (l != 0) only = @intCast(s);
        }
        cl_tree = try singleTree(arena, only);
    } else cl_tree = try buildTree(arena, &cl_lengths);

    // Then the symbols' code lengths.
    const lengths = try arena.alloc(u8, alphabet);
    @memset(lengths, 0);
    var symbol: usize = 0;
    var left: i32 = 1 << max_code_len;
    var prev_len: u8 = 8;
    var repeat: u32 = 0;
    var repeat_len: u8 = 0;
    while (symbol < alphabet and left > 0) {
        const c = try cl_tree.decode(br);
        if (c < 16) {
            repeat = 0;
            const l: u8 = @intCast(c);
            lengths[symbol] = l;
            symbol += 1;
            if (l != 0) {
                prev_len = l;
                left -= @as(i32, 1 << max_code_len) >> @intCast(l);
            }
            continue;
        }
        // 16 repeats the previous non-zero length, 17 repeats zero; runs of
        // the same code extend each other.
        const extra_bits: u5 = if (c == 16) 2 else 3;
        const new_len: u8 = if (c == 16) prev_len else 0;
        if (repeat_len != new_len) {
            repeat = 0;
            repeat_len = new_len;
        }
        const old = repeat;
        if (repeat > 0) repeat = (repeat - 2) << extra_bits;
        repeat += try br.read(extra_bits) + 3;
        const delta = repeat - old;
        if (delta > alphabet - symbol) return error.Corrupt;
        if (repeat_len != 0) {
            @memset(lengths[symbol..][0..delta], repeat_len);
            left -= @as(i32, @intCast(delta)) * (@as(i32, 1 << max_code_len) >> @intCast(repeat_len));
            if (left < 0) return error.Corrupt;
        }
        symbol += delta;
    }
    if (left != 0) return error.Corrupt;
    return buildTree(arena, lengths);
}

fn readSimpleTree(arena: Allocator, br: *BitReader, alphabet: u16) Error!Tree {
    const nsym = try br.read(2) + 1;
    const bits: u6 = std.math.log2_int_ceil(u16, alphabet);
    var symbols: [4]u16 = undefined;
    for (symbols[0..nsym], 0..) |*s, i| {
        const v = try br.read(bits);
        if (v >= alphabet) return error.Corrupt;
        for (symbols[0..i]) |earlier| {
            if (earlier == v) return error.Corrupt;
        }
        s.* = @intCast(v);
    }
    if (nsym == 1) return singleTree(arena, symbols[0]);
    const lengths = try arena.alloc(u8, alphabet);
    @memset(lengths, 0);
    const shape: []const u8 = switch (nsym) {
        2 => &.{ 1, 1 },
        3 => &.{ 1, 2, 2 },
        else => if (try br.bit()) &.{ 1, 2, 3, 3 } else &.{ 2, 2, 2, 2 },
    };
    for (symbols[0..nsym], shape) |s, l| lengths[s] = l;
    return buildTree(arena, lengths);
}

/// A count of 1 to 256 (block types, trees; RFC 7932, section 9.2).
fn readCount(br: *BitReader) Error!u16 {
    if (!try br.bit()) return 1;
    const n = try br.read(3);
    if (n == 0) return 2;
    return @intCast((@as(u32, 1) << @intCast(n)) + try br.read(@intCast(n)) + 1);
}

/// A context map of `size` entries over `trees` trees (RFC 7932, section 7.3).
fn readContextMap(arena: Allocator, br: *BitReader, size: usize, trees: u16) Error![]u8 {
    const map = try arena.alloc(u8, size);
    @memset(map, 0);
    if (trees < 2) return map;
    const rle_max: u16 = if (try br.bit()) @intCast(try br.read(4) + 1) else 0;
    const tree = try readTree(arena, br, trees + rle_max);
    var i: usize = 0;
    while (i < size) {
        const c = try tree.decode(br);
        if (c == 0) {
            i += 1;
        } else if (c <= rle_max) {
            const run = (@as(usize, 1) << @intCast(c)) + try br.read(@intCast(c));
            if (run > size - i) return error.Corrupt;
            i += run; // already zero
        } else {
            map[i] = @intCast(c - rle_max);
            i += 1;
        }
    }
    if (try br.bit()) inverseMoveToFront(map);
    return map;
}

fn inverseMoveToFront(map: []u8) void {
    var mtf: [256]u8 = undefined;
    for (&mtf, 0..) |*m, i| m.* = @intCast(i);
    for (map) |*v| {
        const index = v.*;
        const value = mtf[index];
        v.* = value;
        std.mem.copyBackwards(u8, mtf[1 .. @as(usize, index) + 1], mtf[0..index]);
        mtf[0] = value;
    }
}

// Lengths and counts (RFC 7932, sections 5 and 6)

const Range = struct { base: u32, bits: u6 };

const block_count_ranges = [26]Range{
    .{ .base = 1, .bits = 2 },     .{ .base = 5, .bits = 2 },      .{ .base = 9, .bits = 2 },
    .{ .base = 13, .bits = 2 },    .{ .base = 17, .bits = 3 },     .{ .base = 25, .bits = 3 },
    .{ .base = 33, .bits = 3 },    .{ .base = 41, .bits = 3 },     .{ .base = 49, .bits = 4 },
    .{ .base = 65, .bits = 4 },    .{ .base = 81, .bits = 4 },     .{ .base = 97, .bits = 4 },
    .{ .base = 113, .bits = 5 },   .{ .base = 145, .bits = 5 },    .{ .base = 177, .bits = 5 },
    .{ .base = 209, .bits = 5 },   .{ .base = 241, .bits = 6 },    .{ .base = 305, .bits = 6 },
    .{ .base = 369, .bits = 7 },   .{ .base = 497, .bits = 8 },    .{ .base = 753, .bits = 9 },
    .{ .base = 1265, .bits = 10 }, .{ .base = 2289, .bits = 11 },  .{ .base = 4337, .bits = 12 },
    .{ .base = 8433, .bits = 13 }, .{ .base = 16625, .bits = 24 },
};

const insert_extra = [24]u6{ 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24 };
const copy_extra = [24]u6{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24 };
const insert_base = bases(0, insert_extra);
const copy_base = bases(2, copy_extra);

fn bases(first: u32, extra: [24]u6) [24]u32 {
    var out: [24]u32 = undefined;
    out[0] = first;
    for (1..24) |i| out[i] = out[i - 1] + (@as(u32, 1) << extra[i - 1]);
    return out;
}

/// Per 64-symbol cell of the insert-and-copy alphabet: the first insert
/// and copy length codes (RFC 7932, section 5). Cells 0 and 1 use the
/// last distance.
const cell_insert = [11]u8{ 0, 0, 0, 0, 8, 8, 0, 16, 8, 16, 16 };
const cell_copy = [11]u8{ 0, 8, 0, 8, 0, 8, 16, 0, 16, 8, 16 };

/// The number of bits of a word's index, by word length (RFC 7932, section 8).
const ndbits = [25]u5{ 0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5 };
/// Where the words of each length start in the dictionary.
const doffset = blk: {
    var out: [25]u32 = undefined;
    var o: u32 = 0;
    for (0..25) |l| {
        out[l] = o;
        if (l >= 4) o += l << ndbits[l];
    }
    std.debug.assert(o == dictionary_len);
    break :blk out;
};

// The decoder

const Category = struct {
    types: u16 = 1,
    type_tree: Tree = undefined,
    count_tree: Tree = undefined,
    current: u16 = 0,
    previous: u16 = 1,
    /// Commands (or literals, or distances) left in the current block.
    left: u32 = 0,

    fn read(c: *Category, arena: Allocator, br: *BitReader) Error!void {
        c.* = .{ .types = try readCount(br) };
        if (c.types < 2) {
            c.left = std.math.maxInt(u32);
            return;
        }
        c.type_tree = try readTree(arena, br, c.types + 2);
        c.count_tree = try readTree(arena, br, 26);
        c.left = try c.readBlockCount(br);
    }

    fn readBlockCount(c: *Category, br: *BitReader) Error!u32 {
        const r = block_count_ranges[try c.count_tree.decode(br)];
        return r.base + try br.read(r.bits);
    }

    /// Takes one item of the current block, switching blocks first if it
    /// is used up.
    fn next(c: *Category, br: *BitReader) Error!void {
        if (c.left == 0) {
            const s = try c.type_tree.decode(br);
            const t: u16 = switch (s) {
                0 => c.previous,
                1 => @intCast((@as(u32, c.current) + 1) % c.types),
                else => s - 2,
            };
            c.previous = c.current;
            c.current = t;
            c.left = try c.readBlockCount(br);
        }
        c.left -= 1;
    }
};

const ContextMode = enum(u2) { lsb6, msb6, utf8, signed };

const Decoder = struct {
    arena: *std.heap.ArenaAllocator,
    br: BitReader,
    out: []u8,
    pos: usize = 0,
    dict: ?[]const u8,
    /// The largest backward distance: 2^WBITS - 16.
    max_backward: usize = 0,
    /// The last four distances, the most recent first.
    last: [4]u32 = .{ 4, 11, 15, 16 },

    fn run(d: *Decoder) Error!void {
        d.max_backward = (@as(usize, 1) << try d.windowBits()) - 16;
        while (true) {
            _ = d.arena.reset(.retain_capacity);
            const is_last = try d.br.bit();
            if (is_last and try d.br.bit()) break; // ISLASTEMPTY
            const nibbles = try d.br.read(2);
            if (nibbles == 3) {
                try d.metadata();
            } else {
                const mlen = try d.metaBlockLength(@intCast(nibbles + 4));
                if (mlen > d.out.len - d.pos) return error.Corrupt;
                if (!is_last and try d.br.bit()) {
                    try d.br.alignToByte();
                    try d.br.readBytes(d.out[d.pos..][0..mlen]);
                    d.pos += mlen;
                } else try d.compressed(mlen);
            }
            if (is_last) break;
        }
        try d.br.alignToByte();
        if (!d.br.atEnd() or d.pos != d.out.len) return error.Corrupt;
    }

    /// WBITS from the stream header; the large-window extension is corrupt.
    fn windowBits(d: *Decoder) Error!u6 {
        if (!try d.br.bit()) return 16;
        const n = try d.br.read(3);
        if (n != 0) return @intCast(17 + n);
        const m = try d.br.read(3);
        if (m == 1) return error.Corrupt;
        return if (m == 0) 17 else @intCast(8 + m);
    }

    fn metaBlockLength(d: *Decoder, nibbles: u6) Error!usize {
        var mlen: usize = 0;
        for (0..nibbles) |i| {
            const v = try d.br.read(4);
            if (i + 1 == nibbles and nibbles > 4 and v == 0) return error.Corrupt;
            mlen |= @as(usize, v) << @intCast(4 * i);
        }
        return mlen + 1;
    }

    fn metadata(d: *Decoder) Error!void {
        if (try d.br.bit()) return error.Corrupt; // reserved
        const bytes = try d.br.read(2);
        var skip: usize = 0;
        for (0..bytes) |i| {
            const v = try d.br.read(8);
            if (i + 1 == bytes and bytes > 1 and v == 0) return error.Corrupt;
            skip |= @as(usize, v) << @intCast(8 * i);
        }
        if (bytes > 0) skip += 1;
        try d.br.alignToByte();
        try d.br.skipBytes(skip);
    }

    fn compressed(d: *Decoder, mlen: usize) Error!void {
        const arena = d.arena.allocator();
        const br = &d.br;
        var lit: Category = .{};
        var cmd: Category = .{};
        var dst: Category = .{};
        try lit.read(arena, br);
        try cmd.read(arena, br);
        try dst.read(arena, br);
        const npostfix: u5 = @intCast(try br.read(2));
        const ndirect: u32 = try br.read(4) << npostfix;
        const modes = try arena.alloc(ContextMode, lit.types);
        for (modes) |*m| m.* = @fromBackingInt(@intCast(try br.read(2)));
        const lit_trees = try readCount(br);
        const lit_map = try readContextMap(arena, br, @as(usize, 64) * lit.types, lit_trees);
        const dist_trees = try readCount(br);
        const dist_map = try readContextMap(arena, br, @as(usize, 4) * dst.types, dist_trees);
        const lit_codes = try arena.alloc(Tree, lit_trees);
        for (lit_codes) |*t| t.* = try readTree(arena, br, 256);
        const cmd_codes = try arena.alloc(Tree, cmd.types);
        for (cmd_codes) |*t| t.* = try readTree(arena, br, 704);
        const dist_alphabet: u16 = @intCast(16 + ndirect + (@as(u32, 48) << npostfix));
        const dist_codes = try arena.alloc(Tree, dist_trees);
        for (dist_codes) |*t| t.* = try readTree(arena, br, dist_alphabet);

        const end = d.pos + mlen;
        while (d.pos < end) {
            try cmd.next(br);
            const code = try cmd_codes[cmd.current].decode(br);
            const cell = code >> 6;
            const insert_code = cell_insert[cell] + ((code >> 3) & 7);
            const copy_code = cell_copy[cell] + (code & 7);
            const insert_len = insert_base[insert_code] + try br.read(insert_extra[insert_code]);
            const copy_len = copy_base[copy_code] + try br.read(copy_extra[copy_code]);

            if (insert_len > end - d.pos) return error.Corrupt;
            for (0..insert_len) |_| {
                try lit.next(br);
                const p1: u8 = if (d.pos >= 1) d.out[d.pos - 1] else 0;
                const p2: u8 = if (d.pos >= 2) d.out[d.pos - 2] else 0;
                const context: usize = switch (modes[lit.current]) {
                    .lsb6 => p1 & 0x3f,
                    .msb6 => p1 >> 2,
                    .utf8 => lut0[p1] | lut1[p2],
                    .signed => (@as(usize, lut2[p1]) << 3) | lut2[p2],
                };
                const tree = lit_map[@as(usize, lit.current) * 64 + context];
                d.out[d.pos] = @intCast(try lit_codes[tree].decode(br));
                d.pos += 1;
            }
            // The last command of a meta-block may end after its literals.
            if (d.pos == end) break;

            var distance_code: u32 = 0;
            if (cell >= 2) {
                try dst.next(br);
                const context: usize = if (copy_len > 4) 3 else copy_len - 2;
                const tree = dist_map[@as(usize, dst.current) * 4 + context];
                distance_code = try dist_codes[tree].decode(br);
            }
            const dist = try d.distanceOf(distance_code, npostfix, ndirect);
            const max_distance = @min(d.pos, d.max_backward);
            if (dist > max_distance) {
                try d.dictionaryWord(@intCast(dist - max_distance - 1), copy_len, end);
                continue;
            }
            if (copy_len > end - d.pos) return error.Corrupt;
            if (distance_code != 0) {
                // A copy first: the result location aliases `d.last`.
                const prev = d.last;
                d.last = .{ dist, prev[0], prev[1], prev[2] };
            }
            const from = d.pos - dist;
            if (dist >= copy_len) {
                @memcpy(d.out[d.pos..][0..copy_len], d.out[from..][0..copy_len]);
            } else {
                for (0..copy_len) |i| d.out[d.pos + i] = d.out[from + i];
            }
            d.pos += copy_len;
        }
    }

    /// The distance a distance code stands for (RFC 7932, section 4).
    fn distanceOf(d: *Decoder, code: u32, npostfix: u5, ndirect: u32) Error!u32 {
        if (code < 16) {
            const deltas = [16]i64{ 0, 0, 0, 0, -1, 1, -2, 2, -3, 3, -1, 1, -2, 2, -3, 3 };
            const base: u32 = switch (code) {
                0...3 => d.last[code],
                4...9 => d.last[0],
                else => d.last[1],
            };
            const v = @as(i64, base) + deltas[code];
            if (v <= 0) return error.Corrupt;
            return @intCast(v);
        }
        if (code < 16 + ndirect) return code - 15;
        const c = code - ndirect - 16;
        const nbits: u6 = @intCast(1 + (c >> (npostfix + 1)));
        const hcode = c >> npostfix;
        const lcode = c & @as(u32, @intCast(mask(npostfix)));
        const offset = ((@as(u64, 2) + (hcode & 1)) << nbits) - 4;
        const extra = try d.br.read(nbits);
        const v = ((offset + extra) << npostfix) + lcode + ndirect + 1;
        return std.math.cast(u32, v) orelse error.Corrupt;
    }

    /// Writes the static-dictionary word `word_id` of length `len` with its
    /// transform (RFC 7932, section 8).
    fn dictionaryWord(d: *Decoder, word_id: u32, len: u32, end: usize) Error!void {
        const dict = d.dict orelse return error.Corrupt;
        if (len < 4 or len > 24) return error.Corrupt;
        const index = word_id & @as(u32, @intCast(mask(ndbits[len])));
        const transform_id = word_id >> ndbits[len];
        if (transform_id >= transforms.len) return error.Corrupt;
        const t = transforms[transform_id];
        var word = dict[doffset[len] + index * len ..][0..len];
        switch (t.kind) {
            .omit_first_1, .omit_first_2, .omit_first_3, .omit_first_4, .omit_first_5, .omit_first_6, .omit_first_7, .omit_first_8, .omit_first_9 => {
                const n = @backingInt(t.kind) - @backingInt(Kind.omit_first_1) + 1;
                word = word[@min(n, word.len)..];
            },
            .omit_last_1, .omit_last_2, .omit_last_3, .omit_last_4, .omit_last_5, .omit_last_6, .omit_last_7, .omit_last_8, .omit_last_9 => {
                const n = @backingInt(t.kind) - @backingInt(Kind.omit_last_1) + 1;
                word = word[0 .. word.len - @min(n, word.len)];
            },
            else => {},
        }
        const total = t.prefix.len + word.len + t.suffix.len;
        if (total > end - d.pos) return error.Corrupt;
        var o = d.pos;
        @memcpy(d.out[o..][0..t.prefix.len], t.prefix);
        o += t.prefix.len;
        const w = d.out[o..][0..word.len];
        @memcpy(w, word);
        switch (t.kind) {
            .uppercase_first => if (w.len > 0) {
                _ = toUpper(w);
            },
            .uppercase_all => {
                var i: usize = 0;
                while (i < w.len) i += toUpper(w[i..]);
            },
            else => {},
        }
        o += word.len;
        @memcpy(d.out[o..][0..t.suffix.len], t.suffix);
        d.pos = o + t.suffix.len;
    }
};

/// RFC 7932's upper-casing of the character at the start of `p`; returns
/// how many bytes it covers. Changes beyond `p` are dropped: the reference
/// decoder makes them past the word, where the suffix overwrites them or
/// the output ends.
fn toUpper(p: []u8) usize {
    if (p[0] < 0xc0) {
        if (p[0] >= 'a' and p[0] <= 'z') p[0] ^= 32;
        return 1;
    }
    if (p[0] < 0xe0) {
        if (p.len > 1) p[1] ^= 32;
        return 2;
    }
    if (p.len > 2) p[2] ^= 5;
    return 3;
}

const Kind = enum(u8) {
    identity,
    omit_last_1,
    omit_last_2,
    omit_last_3,
    omit_last_4,
    omit_last_5,
    omit_last_6,
    omit_last_7,
    omit_last_8,
    omit_last_9,
    uppercase_first,
    uppercase_all,
    omit_first_1,
    omit_first_2,
    omit_first_3,
    omit_first_4,
    omit_first_5,
    omit_first_6,
    omit_first_7,
    omit_first_8,
    omit_first_9,
};

const Transform = struct {
    prefix: []const u8,
    kind: Kind,
    suffix: []const u8,
};

/// RFC 7932, Appendix B: the 121 word transforms (prefix, transform, suffix).
const transforms = [121]Transform{
    .{ .prefix = "", .kind = .identity, .suffix = "" }, // 0
    .{ .prefix = "", .kind = .identity, .suffix = " " }, // 1
    .{ .prefix = " ", .kind = .identity, .suffix = " " }, // 2
    .{ .prefix = "", .kind = .omit_first_1, .suffix = "" }, // 3
    .{ .prefix = "", .kind = .uppercase_first, .suffix = " " }, // 4
    .{ .prefix = "", .kind = .identity, .suffix = " the " }, // 5
    .{ .prefix = " ", .kind = .identity, .suffix = "" }, // 6
    .{ .prefix = "s ", .kind = .identity, .suffix = " " }, // 7
    .{ .prefix = "", .kind = .identity, .suffix = " of " }, // 8
    .{ .prefix = "", .kind = .uppercase_first, .suffix = "" }, // 9
    .{ .prefix = "", .kind = .identity, .suffix = " and " }, // 10
    .{ .prefix = "", .kind = .omit_first_2, .suffix = "" }, // 11
    .{ .prefix = "", .kind = .omit_last_1, .suffix = "" }, // 12
    .{ .prefix = ", ", .kind = .identity, .suffix = " " }, // 13
    .{ .prefix = "", .kind = .identity, .suffix = ", " }, // 14
    .{ .prefix = " ", .kind = .uppercase_first, .suffix = " " }, // 15
    .{ .prefix = "", .kind = .identity, .suffix = " in " }, // 16
    .{ .prefix = "", .kind = .identity, .suffix = " to " }, // 17
    .{ .prefix = "e ", .kind = .identity, .suffix = " " }, // 18
    .{ .prefix = "", .kind = .identity, .suffix = "\"" }, // 19
    .{ .prefix = "", .kind = .identity, .suffix = "." }, // 20
    .{ .prefix = "", .kind = .identity, .suffix = "\">" }, // 21
    .{ .prefix = "", .kind = .identity, .suffix = "\n" }, // 22
    .{ .prefix = "", .kind = .omit_last_3, .suffix = "" }, // 23
    .{ .prefix = "", .kind = .identity, .suffix = "]" }, // 24
    .{ .prefix = "", .kind = .identity, .suffix = " for " }, // 25
    .{ .prefix = "", .kind = .omit_first_3, .suffix = "" }, // 26
    .{ .prefix = "", .kind = .omit_last_2, .suffix = "" }, // 27
    .{ .prefix = "", .kind = .identity, .suffix = " a " }, // 28
    .{ .prefix = "", .kind = .identity, .suffix = " that " }, // 29
    .{ .prefix = " ", .kind = .uppercase_first, .suffix = "" }, // 30
    .{ .prefix = "", .kind = .identity, .suffix = ". " }, // 31
    .{ .prefix = ".", .kind = .identity, .suffix = "" }, // 32
    .{ .prefix = " ", .kind = .identity, .suffix = ", " }, // 33
    .{ .prefix = "", .kind = .omit_first_4, .suffix = "" }, // 34
    .{ .prefix = "", .kind = .identity, .suffix = " with " }, // 35
    .{ .prefix = "", .kind = .identity, .suffix = "'" }, // 36
    .{ .prefix = "", .kind = .identity, .suffix = " from " }, // 37
    .{ .prefix = "", .kind = .identity, .suffix = " by " }, // 38
    .{ .prefix = "", .kind = .omit_first_5, .suffix = "" }, // 39
    .{ .prefix = "", .kind = .omit_first_6, .suffix = "" }, // 40
    .{ .prefix = " the ", .kind = .identity, .suffix = "" }, // 41
    .{ .prefix = "", .kind = .omit_last_4, .suffix = "" }, // 42
    .{ .prefix = "", .kind = .identity, .suffix = ". The " }, // 43
    .{ .prefix = "", .kind = .uppercase_all, .suffix = "" }, // 44
    .{ .prefix = "", .kind = .identity, .suffix = " on " }, // 45
    .{ .prefix = "", .kind = .identity, .suffix = " as " }, // 46
    .{ .prefix = "", .kind = .identity, .suffix = " is " }, // 47
    .{ .prefix = "", .kind = .omit_last_7, .suffix = "" }, // 48
    .{ .prefix = "", .kind = .omit_last_1, .suffix = "ing " }, // 49
    .{ .prefix = "", .kind = .identity, .suffix = "\n\t" }, // 50
    .{ .prefix = "", .kind = .identity, .suffix = ":" }, // 51
    .{ .prefix = " ", .kind = .identity, .suffix = ". " }, // 52
    .{ .prefix = "", .kind = .identity, .suffix = "ed " }, // 53
    .{ .prefix = "", .kind = .omit_first_9, .suffix = "" }, // 54
    .{ .prefix = "", .kind = .omit_first_7, .suffix = "" }, // 55
    .{ .prefix = "", .kind = .omit_last_6, .suffix = "" }, // 56
    .{ .prefix = "", .kind = .identity, .suffix = "(" }, // 57
    .{ .prefix = "", .kind = .uppercase_first, .suffix = ", " }, // 58
    .{ .prefix = "", .kind = .omit_last_8, .suffix = "" }, // 59
    .{ .prefix = "", .kind = .identity, .suffix = " at " }, // 60
    .{ .prefix = "", .kind = .identity, .suffix = "ly " }, // 61
    .{ .prefix = " the ", .kind = .identity, .suffix = " of " }, // 62
    .{ .prefix = "", .kind = .omit_last_5, .suffix = "" }, // 63
    .{ .prefix = "", .kind = .omit_last_9, .suffix = "" }, // 64
    .{ .prefix = " ", .kind = .uppercase_first, .suffix = ", " }, // 65
    .{ .prefix = "", .kind = .uppercase_first, .suffix = "\"" }, // 66
    .{ .prefix = ".", .kind = .identity, .suffix = "(" }, // 67
    .{ .prefix = "", .kind = .uppercase_all, .suffix = " " }, // 68
    .{ .prefix = "", .kind = .uppercase_first, .suffix = "\">" }, // 69
    .{ .prefix = "", .kind = .identity, .suffix = "=\"" }, // 70
    .{ .prefix = " ", .kind = .identity, .suffix = "." }, // 71
    .{ .prefix = ".com/", .kind = .identity, .suffix = "" }, // 72
    .{ .prefix = " the ", .kind = .identity, .suffix = " of the " }, // 73
    .{ .prefix = "", .kind = .uppercase_first, .suffix = "'" }, // 74
    .{ .prefix = "", .kind = .identity, .suffix = ". This " }, // 75
    .{ .prefix = "", .kind = .identity, .suffix = "," }, // 76
    .{ .prefix = ".", .kind = .identity, .suffix = " " }, // 77
    .{ .prefix = "", .kind = .uppercase_first, .suffix = "(" }, // 78
    .{ .prefix = "", .kind = .uppercase_first, .suffix = "." }, // 79
    .{ .prefix = "", .kind = .identity, .suffix = " not " }, // 80
    .{ .prefix = " ", .kind = .identity, .suffix = "=\"" }, // 81
    .{ .prefix = "", .kind = .identity, .suffix = "er " }, // 82
    .{ .prefix = " ", .kind = .uppercase_all, .suffix = " " }, // 83
    .{ .prefix = "", .kind = .identity, .suffix = "al " }, // 84
    .{ .prefix = " ", .kind = .uppercase_all, .suffix = "" }, // 85
    .{ .prefix = "", .kind = .identity, .suffix = "='" }, // 86
    .{ .prefix = "", .kind = .uppercase_all, .suffix = "\"" }, // 87
    .{ .prefix = "", .kind = .uppercase_first, .suffix = ". " }, // 88
    .{ .prefix = " ", .kind = .identity, .suffix = "(" }, // 89
    .{ .prefix = "", .kind = .identity, .suffix = "ful " }, // 90
    .{ .prefix = " ", .kind = .uppercase_first, .suffix = ". " }, // 91
    .{ .prefix = "", .kind = .identity, .suffix = "ive " }, // 92
    .{ .prefix = "", .kind = .identity, .suffix = "less " }, // 93
    .{ .prefix = "", .kind = .uppercase_all, .suffix = "'" }, // 94
    .{ .prefix = "", .kind = .identity, .suffix = "est " }, // 95
    .{ .prefix = " ", .kind = .uppercase_first, .suffix = "." }, // 96
    .{ .prefix = "", .kind = .uppercase_all, .suffix = "\">" }, // 97
    .{ .prefix = " ", .kind = .identity, .suffix = "='" }, // 98
    .{ .prefix = "", .kind = .uppercase_first, .suffix = "," }, // 99
    .{ .prefix = "", .kind = .identity, .suffix = "ize " }, // 100
    .{ .prefix = "", .kind = .uppercase_all, .suffix = "." }, // 101
    .{ .prefix = "\xc2\xa0", .kind = .identity, .suffix = "" }, // 102
    .{ .prefix = " ", .kind = .identity, .suffix = "," }, // 103
    .{ .prefix = "", .kind = .uppercase_first, .suffix = "=\"" }, // 104
    .{ .prefix = "", .kind = .uppercase_all, .suffix = "=\"" }, // 105
    .{ .prefix = "", .kind = .identity, .suffix = "ous " }, // 106
    .{ .prefix = "", .kind = .uppercase_all, .suffix = ", " }, // 107
    .{ .prefix = "", .kind = .uppercase_first, .suffix = "='" }, // 108
    .{ .prefix = " ", .kind = .uppercase_first, .suffix = "," }, // 109
    .{ .prefix = " ", .kind = .uppercase_all, .suffix = "=\"" }, // 110
    .{ .prefix = " ", .kind = .uppercase_all, .suffix = ", " }, // 111
    .{ .prefix = "", .kind = .uppercase_all, .suffix = "," }, // 112
    .{ .prefix = "", .kind = .uppercase_all, .suffix = "(" }, // 113
    .{ .prefix = "", .kind = .uppercase_all, .suffix = ". " }, // 114
    .{ .prefix = " ", .kind = .uppercase_all, .suffix = "." }, // 115
    .{ .prefix = "", .kind = .uppercase_all, .suffix = "='" }, // 116
    .{ .prefix = " ", .kind = .uppercase_all, .suffix = ". " }, // 117
    .{ .prefix = " ", .kind = .uppercase_first, .suffix = "=\"" }, // 118
    .{ .prefix = " ", .kind = .uppercase_all, .suffix = "='" }, // 119
    .{ .prefix = " ", .kind = .uppercase_first, .suffix = "='" }, // 120
};

/// RFC 7932, section 7.1: `Lut0`, the UTF8 context mode's table for the last byte.
const lut0 = [256]u8{
    0,  0,  0,  0,  0,  0,  0,  0,  0,  4,  4,  0,  0,  4,  0,  0,
    0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,
    8,  12, 16, 12, 12, 20, 12, 16, 24, 28, 12, 12, 32, 12, 36, 12,
    44, 44, 44, 44, 44, 44, 44, 44, 44, 44, 32, 32, 24, 40, 28, 12,
    12, 48, 52, 52, 52, 48, 52, 52, 52, 48, 52, 52, 52, 52, 52, 48,
    52, 52, 52, 52, 52, 48, 52, 52, 52, 52, 52, 24, 12, 28, 12, 12,
    12, 56, 60, 60, 60, 56, 60, 60, 60, 56, 60, 60, 60, 60, 60, 56,
    60, 60, 60, 60, 60, 56, 60, 60, 60, 60, 60, 24, 12, 28, 12, 0,
    0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,
    0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,
    0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,
    0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,  0,  1,
    2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,
    2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,
    2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,
    2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,  2,  3,
};

/// RFC 7932, section 7.1: `Lut1`, the UTF8 context mode's table for the byte before it.
const lut1 = [256]u8{
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1,
    1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1,
    1, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 1, 1, 1, 1, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
};

/// RFC 7932, section 7.1: `Lut2`, the Signed context mode's table for both bytes.
const lut2 = [256]u8{
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 7,
};

// Tests

const testing = std.testing;

const Vector = struct { name: []const u8, data: []const u8, len: usize, sha256: *const [64]u8 };

fn vector(comptime name: []const u8, len: usize, sha256: *const [64]u8) Vector {
    return .{ .name = name, .data = @embedFile("fixtures/brotli/" ++ name), .len = len, .sha256 = sha256 };
}

const empty_sha = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
const x_sha = "4b68ab3847feda7d6c62c1fbcbeebfa35eab7351ed5e78f4ddadea5df64b8015";

/// google/brotli's test vectors (testdata/brotli/): the original's length
/// and SHA-256.
const vectors = [_]Vector{
    vector("empty.compressed", 0, empty_sha),
    vector("empty.compressed.00", 0, empty_sha),
    vector("empty.compressed.01", 0, empty_sha),
    vector("empty.compressed.02", 0, empty_sha),
    vector("empty.compressed.03", 0, empty_sha),
    vector("empty.compressed.04", 0, empty_sha),
    vector("empty.compressed.05", 0, empty_sha),
    vector("empty.compressed.06", 0, empty_sha),
    vector("empty.compressed.07", 0, empty_sha),
    vector("empty.compressed.08", 0, empty_sha),
    vector("empty.compressed.09", 0, empty_sha),
    vector("empty.compressed.10", 0, empty_sha),
    vector("empty.compressed.11", 0, empty_sha),
    vector("empty.compressed.12", 0, empty_sha),
    vector("empty.compressed.13", 0, empty_sha),
    vector("empty.compressed.14", 0, empty_sha),
    vector("empty.compressed.15", 0, empty_sha),
    vector("empty.compressed.16", 0, empty_sha),
    vector("x.compressed", 1, x_sha),
    vector("x.compressed.00", 1, x_sha),
    vector("x.compressed.01", 1, x_sha),
    vector("x.compressed.02", 1, x_sha),
    vector("x.compressed.03", 1, x_sha),
    vector("xyzzy.compressed", 5, "7609128715518308672067aab169e24944ead24e3d732aab8a8f0b7013a65564"),
    vector("10x10y.compressed", 20, "41bd4c895e9fb36d74bc97db5092872a24267e3b0455ff6152b0d262faa00d49"),
    vector("64x.compressed", 64, "be4d3ed1fc5f5cfa00735b28605a975f3293fa235d23abb1d9dea380fba0fb87"),
    vector("zeros.compressed", 262144, "8a39d2abd3999ab73c34db2476849cddf303ce389b35826850f9a700589b4a90"),
    vector("backward65536.compressed", 65792, "a6dbac2165542001c574fe1d5ed6ca646203660c228cac57b47a9fec68c20217"),
    vector("quickfox.compressed", 43, "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"),
    vector("quickfox_repeated.compressed", 176128, "254fdc641d1a65d0b1e427e4b0a1e16a96a5242adb98af71833782ba99c3dd82"),
    vector("ukkonooa.compressed", 119, "1fb2529b0c6fbf80a60d2bb4c20efba2fff6cecb0c52d42693d404501064f407"),
    vector("zerosukkanooa.compressed", 262263, "3f54e9caa8aa46d5eafde978d92ab5ebff42bac1396327320430c3b02fdcb77a"),
    vector("monkey.compressed", 843, "937ad127fe0e373e0e267d11905f2bca154f40fe6fd438b6ddcce40de2ddcd99"),
    vector("cp852-utf8.compressed", 706, "37465d3004d504c3d4320de2f821fa42f79a10917421cf1872ace46cfb152c42"),
    vector("cp1251-utf16le.compressed", 1554, "0817dfe4fe7b6e29e63bbb048a785f7cbe67dc3188f96df5b5bc69826ca2a6e6"),
    vector("random_org_10k.bin.compressed", 10000, "3035553aebbac63be49232495f41022bd9de43c6818917f3865e12ce8808b39e"),
    vector("alice29.txt.compressed", 152089, "7467306ee0feed4971260f3c87421154a05be571d944e9cb021a5713700c38f0"),
};

fn hexSha256(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "the dictionary unpacks to RFC 7932's bytes" {
    var dict: Dictionary = .init(testing.allocator);
    defer dict.deinit();
    const words = try dict.get();
    try testing.expectEqual(dictionary_len, words.len);
    try testing.expectEqualStrings("20e42eb1b511c21806d4d227d07e5dd06877d8ce7b3a817f378f313653f35c70", &hexSha256(words));
    // A second call returns the same bytes without unpacking again.
    try testing.expectEqual(words.ptr, (try dict.get()).ptr);
}

test "test vectors" {
    var dict: Dictionary = .init(testing.allocator);
    defer dict.deinit();
    const words = try dict.get();
    for (vectors) |v| {
        const out = try testing.allocator.alloc(u8, v.len);
        defer testing.allocator.free(out);
        decode(testing.allocator, out, v.data, words) catch |err| {
            std.debug.print("{s}: {t}\n", .{ v.name, err });
            return err;
        };
        try testing.expectEqualStrings(v.sha256, &hexSha256(out));
    }
}

test "test vectors fail on any other output length" {
    var dict: Dictionary = .init(testing.allocator);
    defer dict.deinit();
    const words = try dict.get();
    for (vectors) |v| {
        if (v.len > 1000) continue;
        const out = try testing.allocator.alloc(u8, v.len + 1);
        defer testing.allocator.free(out);
        try testing.expectError(error.Corrupt, decode(testing.allocator, out, v.data, words));
        if (v.len > 0) try testing.expectError(error.Corrupt, decode(testing.allocator, out[0 .. v.len - 1], v.data, words));
    }
}

/// Writes bits as RFC 7932 packs them, for hand-made streams.
const BitWriter = struct {
    buf: [64]u8 = @splat(0),
    n: usize = 0,

    fn put(w: *BitWriter, v: u32, count: u6) void {
        for (0..count) |i| {
            if ((v >> @intCast(i)) & 1 == 1) w.buf[w.n / 8] |= @as(u8, 1) << @intCast(w.n % 8);
            w.n += 1;
        }
    }

    fn bytes(w: *const BitWriter) []const u8 {
        return w.buf[0 .. (w.n + 7) / 8];
    }
};

/// A stream of one compressed meta-block of `mlen` bytes with one block
/// type per category, simple codes of one symbol each: the literal
/// `literal`, the insert-and-copy symbol `command`, distance symbol 0.
fn oneCommand(mlen: u32, literal: u8, command: u16) BitWriter {
    var w: BitWriter = .{};
    w.put(0, 1); // WBITS 16
    w.put(1, 1); // ISLAST
    w.put(0, 1); // ISLASTEMPTY
    w.put(0, 2); // MNIBBLES 4
    w.put(mlen - 1, 16);
    w.put(0, 1); // NBLTYPESL 1
    w.put(0, 1); // NBLTYPESI 1
    w.put(0, 1); // NBLTYPESD 1
    w.put(0, 2); // NPOSTFIX
    w.put(0, 4); // NDIRECT
    w.put(0, 2); // context mode LSB6
    w.put(0, 1); // NTREESL 1
    w.put(0, 1); // NTREESD 1
    w.put(1, 2); // literal code: simple
    w.put(0, 2); // one symbol
    w.put(literal, 8);
    w.put(1, 2); // insert-and-copy code: simple
    w.put(0, 2);
    w.put(command, 10);
    w.put(1, 2); // distance code: simple
    w.put(0, 2);
    w.put(0, 6);
    return w;
}

fn expectDecoded(expected: []const u8, src: []const u8, dict: ?[]const u8) !void {
    const out = try testing.allocator.alloc(u8, expected.len);
    defer testing.allocator.free(out);
    try decode(testing.allocator, out, src, dict);
    try testing.expectEqualStrings(expected, out);
}

fn expectCorrupt(len: usize, src: []const u8, dict: ?[]const u8) !void {
    const out = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(out);
    try testing.expectError(error.Corrupt, decode(testing.allocator, out, src, dict));
}

test "hand-made streams: back-references and dictionary words" {
    // Command 34: insert 4, copy 4, the last distance (initially 4).
    const copy = oneCommand(8, 'a', 34);
    try expectDecoded("aaaaaaaa", copy.bytes(), null);
    // Command 10: insert 1, copy 4 at distance 4, beyond the one byte
    // written so far: dictionary word 2 of length 4.
    var dict: Dictionary = .init(testing.allocator);
    defer dict.deinit();
    const words = try dict.get();
    const word = oneCommand(5, 'a', 10);
    try expectDecoded("a" ++ words[doffset[4] + 2 * 4 ..][0..4], word.bytes(), words);
    // Without a dictionary that reference is corrupt.
    try expectCorrupt(5, word.bytes(), null);
    // Command 9 copies 3 bytes: no dictionary word has length 3.
    const short = oneCommand(4, 'a', 9);
    try expectCorrupt(4, short.bytes(), words);
}

test "output too long, too short, trailing bytes, padding" {
    const copy = oneCommand(8, 'a', 34);
    try expectCorrupt(7, copy.bytes(), null);
    try expectCorrupt(9, copy.bytes(), null);
    var trailing: [64]u8 = undefined;
    @memcpy(trailing[0..copy.bytes().len], copy.bytes());
    trailing[copy.bytes().len] = 0;
    try expectCorrupt(8, trailing[0 .. copy.bytes().len + 1], null);
    var padded = copy;
    padded.put(1, 1); // a padding bit that is not zero
    try expectCorrupt(8, padded.bytes(), null);
    try expectCorrupt(0, "", null);
}

test "bad window bits" {
    // 1, 000, 001: the large-window extension.
    try expectCorrupt(0, "\x11\x03", null);
    // WBITS 10 is valid: 1, 000, 010; then ISLAST, ISLASTEMPTY.
    try expectDecoded("", "\xa1\x01", null);
    try expectCorrupt(1, "\xa1\x01", null);
}

test "bad prefix codes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A simple code naming one symbol twice.
    var dup: BitWriter = .{};
    dup.put(1, 2);
    dup.put(1, 2);
    dup.put(5, 8);
    dup.put(5, 8);
    var br: BitReader = .{ .src = dup.bytes() };
    try testing.expectError(error.Corrupt, readTree(arena, &br, 256));
    // A simple code with a symbol beyond the alphabet.
    var big: BitWriter = .{};
    big.put(1, 2);
    big.put(0, 2);
    big.put(30, 5);
    br = .{ .src = big.bytes() };
    try testing.expectError(error.Corrupt, readTree(arena, &br, 26));
    // A complex code whose code length code has no lengths at all.
    var none: BitWriter = .{};
    none.put(0, 2);
    for (0..18) |_| none.put(0, 2);
    br = .{ .src = none.bytes() };
    try testing.expectError(error.Corrupt, readTree(arena, &br, 256));
    // A complex code that is incomplete: symbols 0 and 1 of length 2 only.
    // Code length code: lengths 1 for symbol 2 and 0 (order 1, 2, 3, 4, 0):
    // codes 0111 (1)... simpler: symbols 2 and 0 both length 1.
    var incomplete: BitWriter = .{};
    incomplete.put(0, 2); // HSKIP 0
    incomplete.put(0, 2); // symbol 1: length 0
    incomplete.put(0b1110, 4); // symbol 2: length 1
    incomplete.put(0, 2); // symbol 3: 0
    incomplete.put(0, 2); // symbol 4: 0
    incomplete.put(0b1110, 4); // symbol 0: length 1; space is 0
    incomplete.put(0, 1); // code length 2 for symbol 0
    incomplete.put(0, 1); // code length 2 for symbol 1, then the input ends
    br = .{ .src = incomplete.bytes() };
    try testing.expectError(error.Corrupt, readTree(arena, &br, 256));
}

test "inverse move-to-front" {
    // Index 1 brings value 1 to the front, so the next index 1 is value 0.
    var map = [_]u8{ 0, 1, 1, 0, 2, 2 };
    inverseMoveToFront(&map);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 0, 0, 2, 1 }, &map);
}

/// Fuzz input: the output length (3 bytes, little-endian, at most 512 KiB),
/// then the stream.
fn fuzzOne(words: []const u8, smith: *testing.Smith) anyerror!void {
    var buf: [1024]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    if (input.len < 3) return;
    const len = std.mem.readInt(u24, input[0..3], .little) % (512 * 1024);
    const out = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(out);
    decode(testing.allocator, out, input[3..], words) catch |err| switch (err) {
        error.Corrupt => return,
        else => |e| return e,
    };
}

/// The test vectors that fit a fuzz input, with their lengths in front.
const fuzz_seeds = seeds: {
    @setEvalBranchQuota(100_000);
    var count = 0;
    for (vectors) |v| {
        if (v.data.len <= 1021) count += 1;
    }
    var out: [count][]const u8 = undefined;
    var i = 0;
    for (vectors) |v| {
        if (v.data.len > 1021) continue;
        out[i] = &[3]u8{ v.len & 0xff, (v.len >> 8) & 0xff, v.len >> 16 } ++ v.data;
        i += 1;
    }
    const final = out;
    break :seeds &final;
};

test "fuzz: decoding arbitrary input never panics" {
    var dict: Dictionary = .init(testing.allocator);
    defer dict.deinit();
    try testing.fuzz(try dict.get(), fuzzOne, .{ .corpus = fuzz_seeds });
}
