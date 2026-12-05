//! Regular expressions (design of regular-expressions): a parser into a
//! tree, a compiler into a program, and a Pike VM that runs the program
//! over the text with all threads in step, so a search costs O(text length
//! × program size) for every pattern (D1). Matching is leftmost-first
//! (D2): among the matches starting leftmost, the one the preferred
//! branches give. Also the translation of `SIMILAR TO` patterns (D6).
//!
//! Text is read as UTF-8 code points; a byte that starts no valid sequence
//! is one character of its own (`invalid`), matched only by `.` and
//! negated brackets.

const std = @import("std");
const utf8 = @import("utf8.zig");
const case = @import("case.zig");

const Allocator = std.mem.Allocator;

pub const Flags = struct {
    /// `i`: Unicode simple case mapping on both sides.
    insensitive: bool = false,
    /// `n`/`m`: `.` and negated brackets skip `\n`; `^`/`$` also match
    /// next to one.
    newline: bool = false,
};

/// `InvalidPattern` leaves its reason in the `problem` argument of
/// `compile`.
pub const Error = error{ OutOfMemory, InvalidPattern, Backreference, TooLarge };

/// Limits (D1): instructions per program, the largest repetition count,
/// groups and quantifiers together (which bounds the tree's depth, so
/// parser and compiler recursion), and thread memory (thread instructions
/// × capture slots, per thread list).
pub const max_insts = 10_000;
pub const max_repeat = 1000;
pub const max_nodes = 1000;
const max_thread_slots = 1 << 20;

/// The character of a byte that starts no valid UTF-8 sequence.
const invalid: u21 = 0x1FFFFF;
const no_pos = std.math.maxInt(usize);

const Range = struct { lo: u21, hi: u21 };
const Class = struct { ranges: []const Range, negated: bool };
const Assertion = enum { line_start, line_end, word, not_word };

const Inst = union(enum) {
    char: u21,
    any,
    class: Class,
    /// Continue at both; `x` is preferred.
    split: struct { x: u32, y: u32 },
    jmp: u32,
    save: u32,
    assert: Assertion,
    match,

    /// Whether a thread waits at this instruction for the next character.
    fn waits(i: Inst) bool {
        return switch (i) {
            .char, .any, .class, .match => true,
            else => false,
        };
    }
};

const Node = union(enum) {
    empty,
    char: u21,
    any,
    class: Class,
    assert: Assertion,
    /// `index` null: `(?:...)`.
    group: struct { index: ?u32, node: *const Node },
    concat: []const *const Node,
    alt: []const *const Node,
    repeat: struct { node: *const Node, min: u32, max: ?u32, greedy: bool },
};

/// A compiled pattern. Owns its memory; `deinit` frees it.
pub const Regex = struct {
    arena: std.heap.ArenaAllocator,
    insts: []const Inst,
    /// Capture groups, group 0 (the whole match) included.
    groups: u32,
    flags: Flags,
    /// UTF-8 bytes every match starts with (empty if unknown); lets a
    /// search skip ahead with `indexOf`.
    prefix: []const u8,
    /// The pattern starts with `^` outside newline mode: matches start at 0.
    anchored: bool,
    /// Instructions where threads wait, numbered for the thread lists.
    thread_index: []const u32,
    threads: u32,

    pub fn deinit(re: *Regex) void {
        re.arena.deinit();
    }
};

/// Compiles `pattern`. On `InvalidPattern`, `problem` names the reason.
pub fn compile(gpa: Allocator, pattern: []const u8, flags: Flags, problem: *[]const u8) Error!Regex {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var p: Parser = .{ .arena = a, .s = pattern, .problem = problem };
    const root = try p.alternation();
    if (p.pos < pattern.len) return p.fail("unmatched )");

    var c: Compiler = .{ .gpa = a };
    try c.emit(.{ .save = 0 });
    try c.node(root);
    try c.emit(.{ .save = 1 });
    try c.emit(.match);
    const insts = c.insts.items;

    const thread_index = try a.alloc(u32, insts.len);
    var threads: u32 = 0;
    for (insts, thread_index) |inst, *t| {
        t.* = threads;
        if (inst.waits()) threads += 1;
    }
    const slots = 2 * @as(usize, p.groups);
    if (@as(usize, threads) * slots > max_thread_slots) return error.TooLarge;

    var prefix: std.ArrayList(u8) = .empty;
    var anchored = false;
    if (!flags.insensitive) {
        const leading: []const *const Node = switch (root.*) {
            .concat => |items| items,
            .char => &.{root},
            else => &.{},
        };
        for (leading) |n| {
            if (n.* != .char or n.char == invalid) break;
            var buf: [4]u8 = undefined;
            try prefix.appendSlice(a, buf[0..utf8.encode(n.char, &buf)]);
        }
    }
    if (!flags.newline) {
        const first = switch (root.*) {
            .concat => |items| items[0],
            else => root,
        };
        anchored = first.* == .assert and first.assert == .line_start;
    }
    return .{
        .arena = arena,
        .insts = insts,
        .groups = p.groups,
        .flags = flags,
        .prefix = prefix.items,
        .anchored = anchored,
        .thread_index = thread_index,
        .threads = threads,
    };
}

const Parser = struct {
    arena: Allocator,
    s: []const u8,
    pos: usize = 0,
    groups: u32 = 1,
    /// Groups and quantifiers so far.
    nested: u32 = 0,
    problem: *[]const u8,

    fn fail(p: *Parser, why: []const u8) Error {
        p.problem.* = why;
        return error.InvalidPattern;
    }

    fn new(p: *Parser, n: Node) Error!*const Node {
        const ptr = try p.arena.create(Node);
        ptr.* = n;
        return ptr;
    }

    /// The character at `pos`, consumed.
    fn char(p: *Parser) u21 {
        const ch = utf8.next(p.s, p.pos);
        p.pos += ch.len;
        return ch.cp orelse invalid;
    }

    fn at(p: *const Parser, c: u8) bool {
        return p.pos < p.s.len and p.s[p.pos] == c;
    }

    fn nest(p: *Parser) Error!void {
        p.nested += 1;
        if (p.nested > max_nodes) return error.TooLarge;
    }

    fn alternation(p: *Parser) Error!*const Node {
        var alts: std.ArrayList(*const Node) = .empty;
        try alts.append(p.arena, try p.concat());
        while (p.at('|')) {
            p.pos += 1;
            try alts.append(p.arena, try p.concat());
        }
        if (alts.items.len == 1) return alts.items[0];
        return p.new(.{ .alt = alts.items });
    }

    fn concat(p: *Parser) Error!*const Node {
        var items: std.ArrayList(*const Node) = .empty;
        while (p.pos < p.s.len and p.s[p.pos] != '|' and p.s[p.pos] != ')') {
            const a = try p.atom();
            try items.append(p.arena, try p.quantifiers(a));
        }
        return switch (items.items.len) {
            0 => p.new(.empty),
            1 => items.items[0],
            else => p.new(.{ .concat = items.items }),
        };
    }

    fn quantifiers(p: *Parser, atom_in: *const Node) Error!*const Node {
        var a = atom_in;
        while (p.pos < p.s.len) {
            var min: u32 = 0;
            var max: ?u32 = null;
            switch (p.s[p.pos]) {
                '*' => p.pos += 1,
                '+' => {
                    p.pos += 1;
                    min = 1;
                },
                '?' => {
                    p.pos += 1;
                    max = 1;
                },
                '{' => {
                    const counted = try p.count() orelse break;
                    min = counted.min;
                    max = counted.max;
                },
                else => break,
            }
            try p.nest();
            var greedy = true;
            if (p.at('?')) {
                p.pos += 1;
                greedy = false;
            }
            a = try p.new(.{ .repeat = .{ .node = a, .min = min, .max = max, .greedy = greedy } });
        }
        return a;
    }

    /// `{n}`, `{n,}` or `{n,m}` at `pos`, consumed; null (nothing
    /// consumed) when the `{` starts none: then it is a literal.
    fn count(p: *Parser) Error!?struct { min: u32, max: ?u32 } {
        var i = p.pos + 1;
        const min = number(p.s, &i) orelse return null;
        var max: ?u64 = min;
        if (i < p.s.len and p.s[i] == ',') {
            i += 1;
            max = number(p.s, &i);
        }
        if (i >= p.s.len or p.s[i] != '}') return null;
        p.pos = i + 1;
        if (min > max_repeat or (max != null and max.? > max_repeat)) return p.fail("repetition count above 1000");
        if (max != null and max.? < min) return p.fail("invalid repetition count");
        return .{ .min = @intCast(min), .max = if (max) |m| @intCast(m) else null };
    }

    fn number(s: []const u8, i: *usize) ?u64 {
        const start = i.*;
        var n: u64 = 0;
        while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) {
            if (n <= max_repeat) n = n * 10 + (s[i.*] - '0');
        }
        return if (i.* == start) null else n;
    }

    fn atom(p: *Parser) Error!*const Node {
        switch (p.s[p.pos]) {
            '(' => {
                p.pos += 1;
                try p.nest();
                var index: ?u32 = null;
                if (p.at('?')) {
                    if (p.pos + 1 < p.s.len and p.s[p.pos + 1] == ':') {
                        p.pos += 2;
                    } else return p.fail("unsupported group syntax (?");
                } else {
                    index = p.groups;
                    p.groups += 1;
                }
                const inner = try p.alternation();
                if (!p.at(')')) return p.fail("missing )");
                p.pos += 1;
                return p.new(.{ .group = .{ .index = index, .node = inner } });
            },
            '*', '+', '?' => return p.fail("nothing to repeat"),
            '.' => {
                p.pos += 1;
                return p.new(.any);
            },
            '^' => {
                p.pos += 1;
                return p.new(.{ .assert = .line_start });
            },
            '$' => {
                p.pos += 1;
                return p.new(.{ .assert = .line_end });
            },
            '[' => return p.bracket(),
            '\\' => return p.escape(),
            else => return p.new(.{ .char = p.char() }),
        }
    }

    /// A backslash escape outside brackets.
    fn escape(p: *Parser) Error!*const Node {
        p.pos += 1;
        if (p.pos >= p.s.len) return p.fail("trailing backslash");
        const c = p.s[p.pos];
        switch (c) {
            'b' => {
                p.pos += 1;
                return p.new(.{ .assert = .word });
            },
            'B' => {
                p.pos += 1;
                return p.new(.{ .assert = .not_word });
            },
            'd', 'D', 'w', 'W', 's', 'S' => {
                p.pos += 1;
                return p.new(.{ .class = try p.shorthand(c) });
            },
            '1'...'9' => return error.Backreference,
            else => return p.new(.{ .char = try p.escapedChar() }),
        }
    }

    /// The character of an escape at `pos` (after the backslash), consumed:
    /// `\n \t \r \f \v`, `\xhh`, or punctuation and non-ASCII for itself.
    fn escapedChar(p: *Parser) Error!u21 {
        const c = p.s[p.pos];
        const simple: ?u21 = switch (c) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'f' => 0x0C,
            'v' => 0x0B,
            else => null,
        };
        if (simple) |s| {
            p.pos += 1;
            return s;
        }
        if (c == 'x') {
            if (p.pos + 3 > p.s.len) return p.fail("invalid escape \\x");
            const v = std.fmt.parseInt(u8, p.s[p.pos + 1 .. p.pos + 3], 16) catch return p.fail("invalid escape \\x");
            p.pos += 3;
            return v;
        }
        if (std.ascii.isAlphanumeric(c)) return p.fail("invalid escape");
        return p.char();
    }

    fn shorthand(p: *Parser, c: u8) Error!Class {
        const base: []const Range = switch (std.ascii.toLower(c)) {
            'd' => &digit,
            'w' => &word,
            else => &space,
        };
        if (std.ascii.isUpper(c)) return .{ .ranges = try complement(p.arena, base), .negated = false };
        return .{ .ranges = base, .negated = false };
    }

    fn bracket(p: *Parser) Error!*const Node {
        p.pos += 1;
        var negated = false;
        if (p.at('^')) {
            p.pos += 1;
            negated = true;
        }
        var ranges: std.ArrayList(Range) = .empty;
        var first = true;
        while (true) {
            if (p.pos >= p.s.len) return p.fail("missing ]");
            const c = p.s[p.pos];
            if (c == ']' and !first) {
                p.pos += 1;
                break;
            }
            first = false;
            if (c == '[' and p.pos + 1 < p.s.len and p.s[p.pos + 1] == ':') {
                const end = std.mem.indexOfPos(u8, p.s, p.pos + 2, ":]") orelse return p.fail("unknown class");
                const named = namedClass(p.s[p.pos + 2 .. end]) orelse return p.fail("unknown class");
                try ranges.appendSlice(p.arena, named);
                p.pos = end + 2;
                continue;
            }
            if (c == '\\' and p.pos + 1 < p.s.len and std.mem.indexOfScalar(u8, "dDwWsS", p.s[p.pos + 1]) != null) {
                const cls = try p.shorthand(p.s[p.pos + 1]);
                try ranges.appendSlice(p.arena, cls.ranges);
                p.pos += 2;
                continue;
            }
            const lo = try p.bracketChar();
            var hi = lo;
            if (p.at('-') and p.pos + 1 < p.s.len and p.s[p.pos + 1] != ']') {
                p.pos += 1;
                hi = try p.bracketChar();
                if (hi < lo) return p.fail("invalid range");
            }
            try ranges.append(p.arena, .{ .lo = lo, .hi = hi });
        }
        return p.new(.{ .class = .{ .ranges = ranges.items, .negated = negated } });
    }

    fn bracketChar(p: *Parser) Error!u21 {
        if (p.s[p.pos] != '\\') return p.char();
        p.pos += 1;
        if (p.pos >= p.s.len) return p.fail("missing ]");
        return p.escapedChar();
    }
};

const digit = [_]Range{.{ .lo = '0', .hi = '9' }};
const word = [_]Range{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = '_', .hi = '_' }, .{ .lo = 'a', .hi = 'z' } };
const space = [_]Range{ .{ .lo = '\t', .hi = '\r' }, .{ .lo = ' ', .hi = ' ' } };

fn namedClass(name: []const u8) ?[]const Range {
    const Named = struct { []const u8, []const Range };
    const all = [_]Named{
        .{ "alpha", &.{ .{ .lo = 'A', .hi = 'Z' }, .{ .lo = 'a', .hi = 'z' } } },
        .{ "digit", &digit },
        .{ "alnum", &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = 'a', .hi = 'z' } } },
        .{ "upper", &.{.{ .lo = 'A', .hi = 'Z' }} },
        .{ "lower", &.{.{ .lo = 'a', .hi = 'z' }} },
        .{ "space", &space },
        .{ "punct", &.{ .{ .lo = '!', .hi = '/' }, .{ .lo = ':', .hi = '@' }, .{ .lo = '[', .hi = '`' }, .{ .lo = '{', .hi = '~' } } },
        .{ "xdigit", &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'F' }, .{ .lo = 'a', .hi = 'f' } } },
        .{ "word", &word },
        .{ "blank", &.{ .{ .lo = '\t', .hi = '\t' }, .{ .lo = ' ', .hi = ' ' } } },
        .{ "cntrl", &.{ .{ .lo = 0, .hi = 0x1F }, .{ .lo = 0x7F, .hi = 0x7F } } },
        .{ "print", &.{.{ .lo = ' ', .hi = '~' }} },
        .{ "graph", &.{.{ .lo = '!', .hi = '~' }} },
    };
    for (all) |n| if (std.mem.eql(u8, n[0], name)) return n[1];
    return null;
}

/// The ranges not covered by `ranges` (sorted, disjoint ones in), up to
/// `invalid`.
fn complement(a: Allocator, ranges: []const Range) Allocator.Error![]const Range {
    var out: std.ArrayList(Range) = .empty;
    var next: u21 = 0;
    for (ranges) |r| {
        if (r.lo > next) try out.append(a, .{ .lo = next, .hi = r.lo - 1 });
        next = r.hi + 1;
    }
    try out.append(a, .{ .lo = next, .hi = invalid });
    return out.items;
}

const Compiler = struct {
    gpa: Allocator,
    insts: std.ArrayList(Inst) = .empty,

    fn pc(c: *const Compiler) u32 {
        return @intCast(c.insts.items.len);
    }

    fn emit(c: *Compiler, i: Inst) Error!void {
        if (c.insts.items.len >= max_insts) return error.TooLarge;
        try c.insts.append(c.gpa, i);
    }

    fn node(c: *Compiler, n: *const Node) Error!void {
        switch (n.*) {
            .empty => {},
            .char => |ch| try c.emit(.{ .char = ch }),
            .any => try c.emit(.any),
            .class => |cl| try c.emit(.{ .class = cl }),
            .assert => |as| try c.emit(.{ .assert = as }),
            .group => |g| {
                if (g.index) |i| try c.emit(.{ .save = 2 * i });
                try c.node(g.node);
                if (g.index) |i| try c.emit(.{ .save = 2 * i + 1 });
            },
            .concat => |items| for (items) |item| try c.node(item),
            .alt => |alts| {
                var jumps: std.ArrayList(u32) = .empty;
                for (alts, 0..) |alt, k| {
                    if (k + 1 == alts.len) {
                        try c.node(alt);
                        break;
                    }
                    const split = c.pc();
                    try c.emit(.{ .split = .{ .x = split + 1, .y = 0 } });
                    try c.node(alt);
                    try jumps.append(c.gpa, c.pc());
                    try c.emit(.{ .jmp = 0 });
                    c.insts.items[split].split.y = c.pc();
                }
                for (jumps.items) |j| c.insts.items[j] = .{ .jmp = c.pc() };
            },
            .repeat => |r| try c.repeat(r.node, r.min, r.max, r.greedy),
        }
    }

    fn repeat(c: *Compiler, body: *const Node, min: u32, max: ?u32, greedy: bool) Error!void {
        if (max == null) {
            if (min == 0) {
                // L: split body, end; body; jmp L
                const l = c.pc();
                try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
                try c.node(body);
                try c.emit(.{ .jmp = l });
                c.insts.items[l] = c.choice(l + 1, c.pc(), greedy);
                return;
            }
            for (1..min) |_| try c.node(body);
            // L: body; split L, next
            const l = c.pc();
            try c.node(body);
            try c.emit(c.choice(l, c.pc() + 1, greedy));
            return;
        }
        for (0..min) |_| try c.node(body);
        // Nested optionals: (body (body ...)?)?
        var splits: std.ArrayList(u32) = .empty;
        for (min..max.?) |_| {
            try splits.append(c.gpa, c.pc());
            try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
            try c.node(body);
        }
        const end = c.pc();
        for (splits.items) |s| c.insts.items[s] = c.choice(s + 1, end, greedy);
    }

    /// A split that prefers `more` when greedy, `less` otherwise.
    fn choice(_: *const Compiler, more: u32, less: u32, greedy: bool) Inst {
        return if (greedy) .{ .split = .{ .x = more, .y = less } } else .{ .split = .{ .x = less, .y = more } };
    }
};

/// The thread lists and capture buffers of searches with one `Regex`;
/// reused for every search. `deinit` frees them.
pub const Matcher = struct {
    re: *const Regex,
    gpa: Allocator,
    slots: usize,
    lists: [2]List,
    stack: std.ArrayList(Entry) = .empty,
    work: []usize,
    best: []usize,
    /// The text of the running search.
    s: []const u8 = "",

    const List = struct {
        /// By instruction: the generation in which it was visited.
        seen: []u32,
        gen: u32 = 1,
        /// Waiting instructions in priority order.
        dense: []u32,
        len: u32 = 0,
        /// `slots` capture positions per entry of `dense`.
        caps: []usize,

        fn clear(l: *List) void {
            l.len = 0;
            if (l.gen == std.math.maxInt(u32)) {
                @memset(l.seen, 0);
                l.gen = 0;
            }
            l.gen += 1;
        }

        /// Marks `pc` visited; false if it was already.
        fn visit(l: *List, pc: u32) bool {
            if (l.seen[pc] == l.gen) return false;
            l.seen[pc] = l.gen;
            return true;
        }

        fn free(l: List, gpa: Allocator) void {
            gpa.free(l.seen);
            gpa.free(l.dense);
            gpa.free(l.caps);
        }
    };

    const Entry = union(enum) {
        explore: u32,
        restore: struct { slot: u32, pos: usize },
    };

    pub fn init(gpa: Allocator, re: *const Regex) Allocator.Error!Matcher {
        const slots = 2 * @as(usize, re.groups);
        var lists: [2]List = undefined;
        for (&lists, 0..) |*l, k| {
            errdefer for (lists[0..k]) |done| done.free(gpa);
            const seen = try gpa.alloc(u32, re.insts.len);
            errdefer gpa.free(seen);
            @memset(seen, 0);
            const dense = try gpa.alloc(u32, re.threads);
            errdefer gpa.free(dense);
            l.* = .{ .seen = seen, .dense = dense, .caps = try gpa.alloc(usize, re.threads * slots) };
        }
        errdefer for (lists) |l| l.free(gpa);
        const work = try gpa.alloc(usize, slots);
        errdefer gpa.free(work);
        return .{ .re = re, .gpa = gpa, .slots = slots, .lists = lists, .work = work, .best = try gpa.alloc(usize, slots) };
    }

    pub fn deinit(m: *Matcher) void {
        for (m.lists) |l| l.free(m.gpa);
        m.gpa.free(m.work);
        m.gpa.free(m.best);
        m.stack.deinit(m.gpa);
        m.* = undefined;
    }

    /// The leftmost-first match in `s` starting at byte `start` or later:
    /// two byte positions per group (`maxInt(usize)` for a group that took
    /// no part), valid until the next search. Assertions see all of `s`.
    pub fn find(m: *Matcher, s: []const u8, start: usize) Allocator.Error!?[]const usize {
        const re = m.re;
        m.s = s;
        var clist = &m.lists[0];
        var nlist = &m.lists[1];
        clist.clear();
        var matched = false;
        var pos = start;
        while (true) {
            if (!matched and (!re.anchored or pos == 0)) {
                if (clist.len == 0 and re.prefix.len > 0) {
                    pos = std.mem.indexOfPos(u8, s, pos, re.prefix) orelse break;
                }
                @memset(m.work, no_pos);
                try m.add(clist, 0, pos);
            }
            if (clist.len == 0 and (matched or (re.anchored and pos > 0))) break;
            var ch: utf8.Char = .{ .cp = null, .len = 0 };
            if (pos < s.len) ch = utf8.next(s, pos);
            const cp = ch.cp orelse invalid;
            nlist.clear();
            for (0..clist.len) |i| {
                const pc = clist.dense[i];
                const caps = clist.caps[i * m.slots ..][0..m.slots];
                const inst = re.insts[pc];
                if (inst == .match) {
                    matched = true;
                    @memcpy(m.best, caps);
                    break;
                }
                if (pos < s.len and m.accepts(inst, cp)) {
                    @memcpy(m.work, caps);
                    try m.add(nlist, pc + 1, pos + ch.len);
                }
            }
            std.mem.swap(*List, &clist, &nlist);
            if (pos >= s.len) break;
            pos += ch.len;
        }
        return if (matched) m.best else null;
    }

    /// Adds the thread at `pc` with the captures in `work`, following
    /// jumps, splits (preferred branch first), saves and assertions.
    fn add(m: *Matcher, list: *List, pc0: u32, pos: usize) Allocator.Error!void {
        try m.stack.append(m.gpa, .{ .explore = pc0 });
        while (m.stack.pop()) |entry| {
            switch (entry) {
                .restore => |r| m.work[r.slot] = r.pos,
                .explore => |pc| {
                    if (!list.visit(pc)) continue;
                    const inst = m.re.insts[pc];
                    if (inst.waits()) {
                        const i = list.len;
                        list.dense[i] = pc;
                        list.len += 1;
                        @memcpy(list.caps[i * m.slots ..][0..m.slots], m.work);
                        continue;
                    }
                    switch (inst) {
                        .jmp => |x| try m.stack.append(m.gpa, .{ .explore = x }),
                        .split => |sp| {
                            try m.stack.append(m.gpa, .{ .explore = sp.y });
                            try m.stack.append(m.gpa, .{ .explore = sp.x });
                        },
                        .save => |slot| {
                            try m.stack.append(m.gpa, .{ .restore = .{ .slot = slot, .pos = m.work[slot] } });
                            m.work[slot] = pos;
                            try m.stack.append(m.gpa, .{ .explore = pc + 1 });
                        },
                        .assert => |as| if (m.holds(as, pos)) try m.stack.append(m.gpa, .{ .explore = pc + 1 }),
                        else => unreachable, // waiting instructions are handled above
                    }
                },
            }
        }
    }

    fn holds(m: *const Matcher, as: Assertion, pos: usize) bool {
        const s = m.s;
        const nl = m.re.flags.newline;
        return switch (as) {
            .line_start => pos == 0 or (nl and s[pos - 1] == '\n'),
            .line_end => pos == s.len or (nl and s[pos] == '\n'),
            .word, .not_word => blk: {
                const before = pos > 0 and isWordByte(s[pos - 1]);
                const after = pos < s.len and isWordByte(s[pos]);
                break :blk (before != after) == (as == .word);
            },
        };
    }

    fn accepts(m: *const Matcher, inst: Inst, cp: u21) bool {
        const flags = m.re.flags;
        return switch (inst) {
            .char => |want| cp == want or (flags.insensitive and cp != invalid and want != invalid and
                (case.lower(cp) == case.lower(want) or case.upper(cp) == case.upper(want))),
            .any => !(flags.newline and cp == '\n'),
            .class => |cl| blk: {
                const in = inRanges(cl.ranges, cp) or (flags.insensitive and cp != invalid and
                    (inRanges(cl.ranges, case.lower(cp)) or inRanges(cl.ranges, case.upper(cp))));
                if (cl.negated) break :blk !in and !(flags.newline and cp == '\n');
                break :blk in;
            },
            else => false,
        };
    }
};

fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

fn inRanges(ranges: []const Range, cp: u21) bool {
    for (ranges) |r| if (cp >= r.lo and cp <= r.hi) return true;
    return false;
}

pub const SimilarError = error{ OutOfMemory, TrailingEscape, LongEscape };

/// The regular expression of a `SIMILAR TO` pattern (D6): the whole string
/// must match; `%` is `.*`, `_` is `.`, the escape character (`escape`:
/// one character or empty) makes the next character a literal, `.`, `^`,
/// `$` and `\` are literals, the other regex operators keep their meaning.
pub fn similarToRegex(a: Allocator, pattern: []const u8, escape: []const u8) SimilarError![]const u8 {
    var esc: ?u21 = null;
    if (escape.len > 0) {
        const ch = utf8.next(escape, 0);
        if (ch.len != escape.len) return error.LongEscape;
        esc = ch.cp orelse invalid;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "^(?:");
    var in_bracket = false;
    var bracket_start = false;
    var i: usize = 0;
    while (i < pattern.len) {
        const ch = utf8.next(pattern, i);
        const cp = ch.cp orelse invalid;
        const bytes = pattern[i..][0..ch.len];
        i += ch.len;
        if (esc != null and cp == esc.?) {
            if (i >= pattern.len) return error.TrailingEscape;
            const lit = utf8.next(pattern, i);
            const lit_bytes = pattern[i..][0..lit.len];
            i += lit.len;
            if (lit.len == 1 and !std.ascii.isAlphanumeric(lit_bytes[0]) and lit_bytes[0] < 0x80) try out.append(a, '\\');
            try out.appendSlice(a, lit_bytes);
            bracket_start = false;
            continue;
        }
        if (in_bracket) {
            if (cp == ']' and !bracket_start) in_bracket = false;
            bracket_start = bracket_start and cp == '^';
            if (cp == '\\') try out.append(a, '\\');
            try out.appendSlice(a, bytes);
            continue;
        }
        switch (cp) {
            '%' => try out.appendSlice(a, ".*"),
            '_' => try out.append(a, '.'),
            '.', '^', '$', '\\' => {
                try out.append(a, '\\');
                try out.appendSlice(a, bytes);
            },
            '[' => {
                in_bracket = true;
                bracket_start = true;
                try out.append(a, '[');
            },
            else => try out.appendSlice(a, bytes),
        }
    }
    try out.appendSlice(a, ")$");
    return out.items;
}

// Tests.

const testing = std.testing;

/// Whether `pattern` matches somewhere in `s`, or the compile error.
fn testMatch(pattern: []const u8, flags: Flags, s: []const u8) !bool {
    var problem: []const u8 = "";
    var re = try compile(testing.allocator, pattern, flags, &problem);
    defer re.deinit();
    var m = try Matcher.init(testing.allocator, &re);
    defer m.deinit();
    return try m.find(s, 0) != null;
}

/// The text of group `g` of the first match.
fn testGroup(pattern: []const u8, s: []const u8, g: usize) !?[]const u8 {
    var problem: []const u8 = "";
    var re = try compile(testing.allocator, pattern, .{}, &problem);
    defer re.deinit();
    var m = try Matcher.init(testing.allocator, &re);
    defer m.deinit();
    const caps = try m.find(s, 0) orelse return null;
    if (caps[2 * g] == no_pos) return null;
    return s[caps[2 * g]..caps[2 * g + 1]];
}

fn testProblem(pattern: []const u8) ![]const u8 {
    var problem: []const u8 = "";
    var re = compile(testing.allocator, pattern, .{}, &problem) catch |err| switch (err) {
        error.InvalidPattern => return problem,
        else => |e| return e,
    };
    re.deinit();
    return "";
}

test "syntax elements match" {
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "b", "abc", true },
        .{ "^a.c$", "abc", true },
        .{ "^b", "abc", false },
        .{ "c$", "abc", true },
        .{ "[a-c]+$", "xxabc", true },
        .{ "^[^a-c]", "abc", false },
        .{ "[]]", "]", true },
        .{ "^[a-]+$", "a-a", true },
        .{ "[[:digit:]]{3}", "a123", true },
        .{ "[[:upper:][:digit:]]", "a", false },
        .{ "\\d\\s\\w", "1 x", true },
        .{ "^\\D\\S\\W$", "a.!", true },
        .{ "[\\d.]+$", "1.5", true },
        .{ "\\bcat\\b", "a cat!", true },
        .{ "\\bcat\\b", "concat", false },
        .{ "\\Bcat", "concat", true },
        .{ "a\\.b", "a.b", true },
        .{ "a\\.b", "axb", false },
        .{ "\\x41\\t", "A\t", true },
        .{ "^a{3}$", "aaa", true },
        .{ "^a{3}$", "aaaa", false },
        .{ "^a{2,}$", "aaaaa", true },
        .{ "^a{1,2}$", "aaa", false },
        .{ "a{b", "a{b", true },
        .{ "a{,2}", "a{,2}", true },
        .{ "^(ab|cd)+$", "abcdab", true },
        .{ "^(?:x|y)*z$", "xyxz", true },
        .{ "^$", "", true },
        .{ "", "abc", true },
        .{ "a|", "b", true },
        .{ "^(a*)*b$", "b", true },
        .{ "^(a*?)+b$", "aab", true },
        .{ "^caf.$", "caf\xc3\xa9", true },
        .{ "^.$", "\xff", true },
        .{ "^[^a]$", "\xff", true },
        .{ "^\xc3\xa9+$", "\xc3\xa9\xc3\xa9", true },
    };
    for (cases) |c| {
        testing.expectEqual(c[2], try testMatch(c[0], .{}, c[1])) catch |err| {
            std.debug.print("pattern {s} on {s}\n", .{ c[0], c[1] });
            return err;
        };
    }
}

test "flags: case and newlines" {
    try testing.expect(try testMatch("äb", .{ .insensitive = true }, "ÄB"));
    try testing.expect(try testMatch("[a-z]+$", .{ .insensitive = true }, "ABC"));
    try testing.expect(!try testMatch("[^a-z]", .{ .insensitive = true }, "ABC"));
    try testing.expect(!try testMatch("ab", .{}, "AB"));
    try testing.expect(try testMatch("a.b", .{}, "a\nb"));
    try testing.expect(!try testMatch("a.b", .{ .newline = true }, "a\nb"));
    try testing.expect(!try testMatch("a[^x]b", .{ .newline = true }, "a\nb"));
    try testing.expect(try testMatch("^b$", .{ .newline = true }, "a\nb\nc"));
    try testing.expect(!try testMatch("^b$", .{}, "a\nb\nc"));
}

test "leftmost-first: preferred branches and laziness" {
    try testing.expectEqualStrings("a", (try testGroup("a|ab", "abcd", 0)).?);
    try testing.expectEqualStrings("ab", (try testGroup("ab|a", "abcd", 0)).?);
    try testing.expectEqualStrings("aaa", (try testGroup("a*", "aaab", 0)).?);
    try testing.expectEqualStrings("", (try testGroup("a*?", "aaab", 0)).?);
    try testing.expectEqualStrings("<a>", (try testGroup("<.+?>", "<a><b>", 0)).?);
    try testing.expectEqualStrings("<a><b>", (try testGroup("<.+>", "<a><b>", 0)).?);
    // Leftmost wins over longer later matches.
    try testing.expectEqualStrings("b", (try testGroup("b|cccc", "abcccc", 0)).?);
    // Groups: the last iteration; a group that took no part.
    try testing.expectEqualStrings("c", (try testGroup("(a|b|c)+", "abc", 1)).?);
    try testing.expect(try testGroup("(a)|(b)", "b", 1) == null);
    try testing.expectEqualStrings("b", (try testGroup("(a)|(b)", "b", 2)).?);
    try testing.expectEqualStrings("example.com", (try testGroup("@(.+)$", "x@example.com", 1)).?);
}

test "matching time stays linear" {
    var buf: [20000]u8 = undefined;
    @memset(&buf, 'a');
    try testing.expect(!try testMatch("(a+)+b", .{}, &buf));
    try testing.expect(try testMatch("(a|aa)*$", .{}, &buf));
    try testing.expect(!try testMatch("(a*)*(a*)*c", .{}, &buf));
}

test "pattern errors" {
    try testing.expectEqualStrings("missing )", try testProblem("(a"));
    try testing.expectEqualStrings("unmatched )", try testProblem("a)"));
    try testing.expectEqualStrings("nothing to repeat", try testProblem("*a"));
    try testing.expectEqualStrings("nothing to repeat", try testProblem("a|+"));
    try testing.expectEqualStrings("missing ]", try testProblem("[ab"));
    try testing.expectEqualStrings("missing ]", try testProblem("[]"));
    try testing.expectEqualStrings("invalid range", try testProblem("[z-a]"));
    try testing.expectEqualStrings("unknown class", try testProblem("[[:foo:]]"));
    try testing.expectEqualStrings("repetition count above 1000", try testProblem("a{1001}"));
    try testing.expectEqualStrings("invalid repetition count", try testProblem("a{3,2}"));
    try testing.expectEqualStrings("invalid escape", try testProblem("\\q"));
    try testing.expectEqualStrings("invalid escape \\x", try testProblem("\\xZ1"));
    try testing.expectEqualStrings("trailing backslash", try testProblem("a\\"));
    try testing.expectEqualStrings("unsupported group syntax (?", try testProblem("(?i)a"));
    var problem: []const u8 = "";
    try testing.expectError(error.Backreference, compile(testing.allocator, "(a)\\1", .{}, &problem));
    try testing.expectError(error.TooLarge, compile(testing.allocator, "((a{1000}){1000}){1000}", .{}, &problem));
}

test "groups and quantifiers are limited" {
    var buf: [2 * (max_nodes + 1)]u8 = undefined;
    @memset(buf[0 .. max_nodes + 1], '(');
    @memset(buf[max_nodes + 1 ..], ')');
    var problem: []const u8 = "";
    try testing.expectError(error.TooLarge, compile(testing.allocator, &buf, .{}, &problem));
}

test "searches from a start position see the whole text" {
    var problem: []const u8 = "";
    var re = try compile(testing.allocator, "\\bb|^a", .{}, &problem);
    defer re.deinit();
    var m = try Matcher.init(testing.allocator, &re);
    defer m.deinit();
    try testing.expect(try m.find("ab", 1) == null);
    try testing.expectEqual(@as(usize, 0), (try m.find("ab", 0)).?[0]);
    try testing.expectEqual(@as(usize, 2), (try m.find("a b", 1)).?[0]);
}

test "a literal prefix skips ahead" {
    var problem: []const u8 = "";
    var re = try compile(testing.allocator, "err(or)?", .{}, &problem);
    defer re.deinit();
    try testing.expectEqualStrings("err", re.prefix);
    var m = try Matcher.init(testing.allocator, &re);
    defer m.deinit();
    const caps = (try m.find("an error here", 0)).?;
    try testing.expectEqual(@as(usize, 3), caps[0]);
    try testing.expectEqual(@as(usize, 8), caps[1]);
}

test "SIMILAR TO translation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("^(?:a.*b.)$", try similarToRegex(a, "a%b_", "\\"));
    try testing.expectEqualStrings("^(?:a\\.\\^\\$)$", try similarToRegex(a, "a.^$", "\\"));
    try testing.expectEqualStrings("^(?:a\\%)$", try similarToRegex(a, "a#%", "#"));
    try testing.expectEqualStrings("^(?:a\\%)$", try similarToRegex(a, "a\\%", "\\"));
    try testing.expectEqualStrings("^(?:a\\\\b)$", try similarToRegex(a, "a\\b", ""));
    try testing.expectEqualStrings("^(?:(a|b)*[%_\\\\])$", try similarToRegex(a, "(a|b)*[%_\\]", ""));
    try testing.expectEqualStrings("^(?:d)$", try similarToRegex(a, "\\d", "\\"));
    try testing.expectError(error.TrailingEscape, similarToRegex(a, "a\\", "\\"));
    try testing.expectError(error.LongEscape, similarToRegex(a, "a", "##"));
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [128]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    // First byte picks the flags, the rest splits into pattern and text.
    if (input.len == 0) return;
    const flags: Flags = .{ .insensitive = input[0] & 1 != 0, .newline = input[0] & 2 != 0 };
    const rest = input[1..];
    const cut = std.mem.indexOfScalar(u8, rest, 0) orelse rest.len;
    const pattern = rest[0..cut];
    const s = if (cut < rest.len) rest[cut + 1 ..] else "";
    var problem: []const u8 = "";
    var re = compile(testing.allocator, pattern, flags, &problem) catch |err| switch (err) {
        error.InvalidPattern, error.Backreference, error.TooLarge => return,
        else => |e| return e,
    };
    defer re.deinit();
    var m = try Matcher.init(testing.allocator, &re);
    defer m.deinit();
    var pos: usize = 0;
    while (pos <= s.len) {
        const caps = try m.find(s, pos) orelse break;
        try testing.expect(caps[0] <= caps[1] and caps[1] <= s.len and caps[0] >= pos);
        pos = if (caps[1] > caps[0]) caps[1] else caps[1] + 1;
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const translated = similarToRegex(arena.allocator(), pattern, "\\") catch return;
    var re2 = compile(testing.allocator, translated, flags, &problem) catch return;
    re2.deinit();
}

test "fuzz: compiling and matching regular expressions never panic or leak" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        "\x00(a|b)*c\x00ababc",
        "\x01[[:alpha:]]+\\d{2,3}?\x00Xy12",
        "\x02^a.b$|\\bq\x00a\nb",
        "\x00(a*)*\x00aaaa",
        "\x03[^\\W\xc3\xa9-\xc3\xbf]\x00\xc3\xa9\xff",
        "\x00a%b_[x]\x00a%b",
    } });
}
