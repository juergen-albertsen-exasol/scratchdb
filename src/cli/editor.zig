//! The line editor of the interactive shell (cli-shell spec, "Line editing
//! and history"; change multi-line-editor): one buffer holds the whole
//! statement over its lines, Enter hands it to the shell once it is
//! finished (`shell.finished`) and inserts a line break before, long lines
//! wrap onto the next screen row, characters take their display width
//! (`types.width`), and the history keeps whole statements. Entries added
//! go to a `Store` (the history file, `history.zig`; change saved-history)
//! unless they carry a secret, and Ctrl-R searches the history backwards.
//! With `colors` on, the buffer is drawn with syntax highlighting
//! (`session.highlight`; change syntax-highlighting).
//! It makes no system calls: keys come from a `std.Io.Reader` and the
//! screen is a `std.Io.Writer`; `terminal.zig` puts the terminal into raw
//! mode around each statement.
const std = @import("std");
const shell = @import("shell.zig");
const complete = @import("complete.zig");
const session = @import("../session.zig");
const types = @import("../types.zig");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Line = shell.Line;
const highlight = session.highlight;

/// History entries kept; older ones are dropped.
pub const max_history = 1000;

/// Where entries added to the history are saved (the history file).
pub const Store = struct {
    ctx: *anyopaque,
    addFn: *const fn (ctx: *anyopaque, text: []const u8) error{OutOfMemory}!void,
};

/// What a key does in reverse search.
const SearchStep = enum {
    /// The key was a search key; the search goes on.
    stay,
    /// The search ended (or was cancelled) and the key is used up.
    done,
    /// The search ended with the match in the buffer; the key is then
    /// handled as in normal editing.
    pass,
};

/// A candidate of Tab completion (design D7 of tab-completion).
pub const Candidate = struct {
    /// The name as stored, for matching.
    name: []const u8,
    /// What replaces the word: the name, quoted where needed.
    text: []const u8,
    /// What follows a single candidate at the end of a line.
    suffix: []const u8,
};

/// What Tab completes: the word from `start` to the cursor, and the
/// candidates, matching it, sorted and without repeats.
pub const Completion = struct {
    start: usize = 0,
    candidates: []const Candidate = &.{},
};

/// Finds the candidates for the cursor; allocates from `arena`, which the
/// editor resets at the next Tab.
pub const Completer = struct {
    ctx: *anyopaque,
    completeFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, text: []const u8, cursor: usize) error{OutOfMemory}!Completion,
};

/// Candidates listed at most by one Tab.
pub const max_listed = 100;

/// Whether a buffer is finished, so Enter hands it to the shell.
pub const Finished = *const fn (gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool;

const Action = enum { none, left, right, home, end, up, down, delete, newline };

/// A place on the screen: the row counted from the statement's first row,
/// and the column.
const Pos = struct { row: usize, col: usize };

/// The prompts and the terminal width a statement is drawn with.
const View = struct {
    prompt: []const u8,
    /// Columns of `prompt` and of the continuation prompt.
    first: usize,
    cont: usize,
    /// Columns of a screen row.
    cols: usize,

    fn init(prompt: []const u8, width: usize) View {
        const first = types.width.of(prompt);
        const cont = types.width.of(shell.continuation_prompt);
        // Room for a wide character after either prompt, however narrow
        // the terminal says it is.
        return .{ .prompt = prompt, .first = first, .cont = cont, .cols = @max(width, @max(first, cont) + 2) };
    }
};

/// Walks the buffer character by character, giving each byte offset its
/// place on the screen (design D2 of multi-line-editor): a line starts
/// after its prompt, a character that does not fit on the row starts the
/// next one, and a place at the end of a full row belongs to the next row.
const Layout = struct {
    text: []const u8,
    view: View,
    /// Offset of the next character.
    i: usize = 0,
    pos: Pos,

    fn init(text: []const u8, view: View) Layout {
        return .{ .text = text, .view = view, .pos = .{ .row = 0, .col = view.first } };
    }

    /// Moves to the next row when the character at `i` (or the end) does
    /// not fit on this one; returns whether it did. A zero-width character
    /// stays with the one before it.
    fn settle(l: *Layout) bool {
        const wrap = if (l.i >= l.text.len or l.text[l.i] == '\n')
            l.pos.col >= l.view.cols
        else blk: {
            const w = charWidth(l.text, l.i);
            break :blk w > 0 and l.pos.col + w > l.view.cols;
        };
        if (wrap) l.pos = .{ .row = l.pos.row + 1, .col = 0 };
        return wrap;
    }

    /// Steps over the character at `i` (`i < text.len`), after `settle`.
    fn step(l: *Layout) void {
        if (l.text[l.i] == '\n') {
            l.pos = .{ .row = l.pos.row + 1, .col = l.view.cont };
            l.i += 1;
        } else {
            l.pos.col += charWidth(l.text, l.i);
            l.i += types.utf8.next(l.text, l.i).len;
        }
    }
};

pub const Editor = struct {
    gpa: std.mem.Allocator,
    /// UTF-8 bytes of the statement being edited, lines separated by `\n`.
    buf: std.ArrayList(u8) = .empty,
    /// Byte offset; always at a character boundary. `buf` is always valid
    /// UTF-8, because `insert` replaces invalid input with U+FFFD.
    cursor: usize = 0,
    /// Owned statements, oldest first.
    history: std.ArrayList([]u8) = .empty,
    /// The history entry shown; `history.items.len` is the buffer being typed.
    index: usize = 0,
    /// The buffer being typed, kept while browsing the history.
    saved: std.ArrayList(u8) = .empty,
    finished: Finished = shell.finished,
    /// Gets every entry added to the history that carries no secret.
    store: ?Store = null,
    /// Reverse search (design D8 of saved-history): whether it is on, its
    /// text, the history entry shown, whether the last step found nothing,
    /// and the buffer, cursor and history position before it started.
    searching: bool = false,
    search: std.ArrayList(u8) = .empty,
    match: ?usize = null,
    failed: bool = false,
    typed: std.ArrayList(u8) = .empty,
    typed_cursor: usize = 0,
    typed_index: usize = 0,
    /// The search prompt, rebuilt for each redraw.
    search_prompt: std.ArrayList(u8) = .empty,
    /// Tab completion: what finds the candidates (none: Tab is ignored),
    /// and the arena of the last Tab's candidates.
    completer: ?Completer = null,
    complete_arena: ?std.heap.ArenaAllocator = null,
    /// Syntax highlighting (design D3 and D5 of syntax-highlighting):
    /// whether it is on, and the spans of the last redraw.
    colors: bool = false,
    spans: std.ArrayList(highlight.Span) = .empty,
    /// Where the last redraw left the cursor, and where the buffer ends.
    drawn: Pos = .{ .row = 0, .col = 0 },
    end: Pos = .{ .row = 0, .col = 0 },

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .gpa = gpa };
    }

    pub fn deinit(e: *Editor) void {
        for (e.history.items) |h| e.gpa.free(h);
        e.history.deinit(e.gpa);
        e.buf.deinit(e.gpa);
        e.saved.deinit(e.gpa);
        e.search.deinit(e.gpa);
        e.typed.deinit(e.gpa);
        e.search_prompt.deinit(e.gpa);
        e.spans.deinit(e.gpa);
        if (e.complete_arena) |*a| a.deinit();
    }

    /// Takes `entries` (oldest first, each allocated by `gpa`; the slice
    /// stays the caller's) as the history before the entries added so far,
    /// keeping the newest `max_history`.
    pub fn adopt(e: *Editor, entries: []const []u8) error{OutOfMemory}!void {
        const total = entries.len + e.history.items.len;
        const drop = total -| max_history;
        var next: std.ArrayList([]u8) = try .initCapacity(e.gpa, total - drop);
        for (entries, 0..) |entry, i| {
            if (i < drop) e.gpa.free(entry) else next.appendAssumeCapacity(entry);
        }
        for (e.history.items, entries.len..) |entry, i| {
            if (i < drop) e.gpa.free(entry) else next.appendAssumeCapacity(entry);
        }
        e.history.deinit(e.gpa);
        e.history = next;
    }

    /// Shows `prompt` and edits one statement, reading keys from `in` and
    /// drawing on `out`, a terminal `width` columns wide; further lines get
    /// the continuation prompt. The returned text (lines separated by
    /// `\n`) is valid until the next call.
    pub fn readLine(e: *Editor, in: *Reader, out: *Writer, prompt: []const u8, width: usize) shell.ReadError!Line {
        e.buf.clearRetainingCapacity();
        e.cursor = 0;
        e.index = e.history.items.len;
        e.saved.clearRetainingCapacity();
        e.searching = false;
        e.drawn = .{ .row = 0, .col = 0 };
        const view: View = .init(prompt, width);
        try e.refresh(out, view);
        while (true) {
            const c = in.takeByte() catch {
                try e.leave(out, "\r\n");
                return .eof;
            };
            if (e.searching) {
                switch (try e.searchKey(in, c)) {
                    .stay => {
                        try e.refresh(out, try e.searchView(width));
                        continue;
                    },
                    .done => {
                        try e.refresh(out, view);
                        continue;
                    },
                    .pass => {},
                }
            }
            var action: Action = .none;
            switch (c) {
                '\r' => {
                    if (try e.finished(e.gpa, e.buf.items)) {
                        try e.leave(out, "\r\n");
                        try e.addHistory(e.buf.items);
                        return .{ .line = e.buf.items };
                    }
                    action = .newline;
                },
                '\n' => action = .newline, // Ctrl-J
                0x03 => { // Ctrl-C
                    try e.leave(out, "^C\r\n");
                    return .interrupt;
                },
                0x04 => { // Ctrl-D
                    const text = e.buf.items;
                    if (text.len == 0 or (e.cursor == text.len and text[text.len - 1] == '\n')) {
                        try e.leave(out, "\r\n");
                        return .eof;
                    }
                    action = .delete;
                },
                0x01 => action = .home, // Ctrl-A
                0x05 => action = .end, // Ctrl-E
                0x02 => action = .left, // Ctrl-B
                0x06 => action = .right, // Ctrl-F
                0x10 => action = .up, // Ctrl-P
                0x0e => action = .down, // Ctrl-N
                0x08, 0x7f => e.backspace(), // Ctrl-H, Backspace
                0x0b => e.killToEnd(), // Ctrl-K
                0x15 => e.killToStart(), // Ctrl-U
                0x17 => e.deleteWord(), // Ctrl-W
                0x0c => { // Ctrl-L
                    try out.writeAll("\x1b[H\x1b[2J");
                    e.drawn = .{ .row = 0, .col = 0 };
                },
                0x12 => { // Ctrl-R
                    try e.startSearch();
                    try e.refresh(out, try e.searchView(width));
                    continue;
                },
                0x09 => try e.tab(out, width), // Tab
                0x1b => action = escape(in),
                else => if (c >= 0x20) try e.insert(in, c),
            }
            switch (action) {
                .none => {},
                .left => e.cursor = e.prevUnit(e.cursor),
                .right => e.cursor = e.nextUnit(e.cursor),
                .home => e.cursor = e.lineStart(e.cursor),
                .end => e.cursor = e.lineEnd(e.cursor),
                .delete => if (e.cursor < e.buf.items.len) e.remove(e.cursor, e.nextUnit(e.cursor)),
                .up => {
                    const at = e.place(view, e.cursor);
                    if (at.row == 0) {
                        try e.historyUp();
                    } else {
                        e.cursor = e.offsetAt(view, at.row - 1, at.col);
                    }
                },
                .down => {
                    const at = e.place(view, e.cursor);
                    if (at.row >= e.place(view, e.buf.items.len).row) {
                        try e.historyDown();
                    } else {
                        e.cursor = e.offsetAt(view, at.row + 1, at.col);
                    }
                },
                .newline => {
                    try e.buf.insert(e.gpa, e.cursor, '\n');
                    e.cursor += 1;
                },
            }
            try e.refresh(out, view);
        }
    }

    /// Inserts the character starting with byte `c`, taking its UTF-8
    /// continuation bytes from `in`. Input that is not valid UTF-8 (a stray
    /// continuation byte, a cut-off or overlong sequence) is inserted as
    /// U+FFFD, so the buffer stays valid UTF-8.
    fn insert(e: *Editor, in: *Reader, c: u8) error{OutOfMemory}!void {
        var bytes: [4]u8 = undefined;
        const char = readChar(in, c, &bytes);
        try e.buf.insertSlice(e.gpa, e.cursor, char);
        e.cursor += char.len;
    }

    /// Starts reverse search from the buffer being edited.
    fn startSearch(e: *Editor) error{OutOfMemory}!void {
        if (e.index == e.history.items.len) {
            e.saved.clearRetainingCapacity();
            try e.saved.appendSlice(e.gpa, e.buf.items);
        }
        e.typed.clearRetainingCapacity();
        try e.typed.appendSlice(e.gpa, e.buf.items);
        e.typed_cursor = e.cursor;
        e.typed_index = e.index;
        e.search.clearRetainingCapacity();
        e.match = null;
        e.failed = false;
        e.searching = true;
    }

    /// Handles key `c` during reverse search (cli-shell spec, "Reverse
    /// search").
    fn searchKey(e: *Editor, in: *Reader, c: u8) error{OutOfMemory}!SearchStep {
        switch (c) {
            0x12 => { // Ctrl-R: the next older match
                if (e.search.items.len == 0) return .stay;
                const m = e.match orelse return .stay;
                if (m > 0) {
                    if (e.find(m - 1)) |older| {
                        e.match = older;
                        e.failed = false;
                        try e.showMatch();
                        return .stay;
                    }
                }
                e.failed = true;
                return .stay;
            },
            0x07, 0x03 => { // Ctrl-G, Ctrl-C: cancel
                try e.load(e.typed.items);
                e.cursor = e.typed_cursor;
                e.index = e.typed_index;
                e.searching = false;
                return .done;
            },
            0x08, 0x7f => { // Ctrl-H, Backspace: shorten the text
                if (e.search.items.len == 0) return .stay;
                e.search.shrinkRetainingCapacity(prevChar(e.search.items, e.search.items.len));
                e.match = null;
                e.failed = false;
                if (e.search.items.len > 0) try e.research(e.history.items.len);
                try e.showMatch();
                return .stay;
            },
            0x1b => {
                // A key sequence arrives in one read; Esc alone has nothing
                // after it yet.
                const rest = in.buffered();
                e.endSearch();
                if (rest.len > 0 and (rest[0] == '[' or rest[0] == 'O')) return .pass;
                return .done;
            },
            else => {
                if (c < 0x20) {
                    e.endSearch();
                    return .pass;
                }
                var bytes: [4]u8 = undefined;
                try e.search.appendSlice(e.gpa, readChar(in, c, &bytes));
                try e.research((e.match orelse e.history.items.len -| 1) + 1);
                try e.showMatch();
                return .stay;
            },
        }
    }

    /// Looks for the search text from entry `before - 1` towards older
    /// ones; keeps the old match and sets `failed` when there is none.
    fn research(e: *Editor, before: usize) error{OutOfMemory}!void {
        if (before == 0) {
            e.failed = true;
            return;
        }
        if (e.find(before - 1)) |m| {
            e.match = m;
            e.failed = false;
        } else {
            e.failed = true;
        }
    }

    /// The newest entry at or before `from` that contains the search text,
    /// ignoring case while the text has no upper-case letter.
    fn find(e: *const Editor, from: usize) ?usize {
        const text = e.search.items;
        if (e.history.items.len == 0) return null;
        const fold = !hasUpper(text);
        var i = @min(from, e.history.items.len - 1) + 1;
        while (i > 0) {
            i -= 1;
            if (entryContains(e.history.items[i], text, fold)) return i;
        }
        return null;
    }

    /// Shows the match, else the buffer typed before the search.
    fn showMatch(e: *Editor) error{OutOfMemory}!void {
        if (e.match) |m| try e.load(e.history.items[m]) else try e.load(e.typed.items);
    }

    /// Ends the search with what it shows in the buffer, cursor at its end.
    fn endSearch(e: *Editor) void {
        e.searching = false;
        e.index = e.match orelse e.typed_index;
        e.cursor = e.buf.items.len;
    }

    /// The view of a search: its prompt in place of the shell's.
    fn searchView(e: *Editor, width: usize) error{OutOfMemory}!View {
        e.search_prompt.clearRetainingCapacity();
        try e.search_prompt.appendSlice(e.gpa, if (e.failed) "(failed search)'" else "(search)'");
        try e.search_prompt.appendSlice(e.gpa, e.search.items);
        try e.search_prompt.appendSlice(e.gpa, "': ");
        return .init(e.search_prompt.items, width);
    }

    /// Completes the word before the cursor (cli-shell spec, "Tab
    /// completion"; design D4 and D6 of tab-completion): one candidate
    /// replaces it, several extend it to their common prefix, or are listed
    /// below the statement when that adds nothing.
    fn tab(e: *Editor, out: *Writer, width: usize) shell.ReadError!void {
        const completer = e.completer orelse return;
        if (e.complete_arena == null) e.complete_arena = .init(e.gpa);
        const arena = &e.complete_arena.?;
        _ = arena.reset(.retain_capacity);
        const got = try completer.completeFn(completer.ctx, arena.allocator(), e.buf.items, e.cursor);
        const cands = got.candidates;
        if (cands.len == 0 or got.start > e.cursor) return;
        const word_len = e.cursor - got.start;
        if (cands.len == 1) {
            const text = cands[0].text;
            try e.buf.replaceRange(e.gpa, got.start, word_len, text);
            e.cursor = got.start + text.len;
            if (e.cursor == e.lineEnd(e.cursor)) {
                try e.buf.insertSlice(e.gpa, e.cursor, cands[0].suffix);
                e.cursor += cands[0].suffix.len;
            }
            return;
        }
        const word = e.buf.items[got.start..e.cursor];
        const first = cands[0].text;
        var common = first.len;
        for (cands) |cand| {
            if (!std.ascii.startsWithIgnoreCase(cand.text, word)) {
                common = 0;
                break;
            }
            var n: usize = 0;
            while (n < common and n < cand.text.len and std.ascii.toLower(first[n]) == std.ascii.toLower(cand.text[n])) n += 1;
            common = n;
        }
        // Never end inside a character.
        while (common > word_len and common < first.len and isContinuation(first[common])) common -= 1;
        if (common > word_len) {
            const more = first[word_len..common];
            try e.buf.insertSlice(e.gpa, e.cursor, more);
            e.cursor += more.len;
            return;
        }
        try e.list(out, cands, width);
    }

    /// Lists `cands` below the statement in columns (column-major), at
    /// most `max_listed`; the next redraw draws the statement below them.
    fn list(e: *Editor, out: *Writer, cands: []const Candidate, width: usize) Writer.Error!void {
        try e.leave(out, "\r\n");
        const shown = cands[0..@min(cands.len, max_listed)];
        var widest: usize = 0;
        for (shown) |c| widest = @max(widest, types.width.of(c.text));
        const col_width = widest + 2;
        const columns = @max(1, (width + 2) / col_width);
        const rows = (shown.len + columns - 1) / columns;
        for (0..rows) |row| {
            var col: usize = 0;
            while (col < columns) : (col += 1) {
                const i = col * rows + row;
                if (i >= shown.len) break;
                try out.writeAll(shown[i].text);
                const next = (col + 1) * rows + row;
                if (col + 1 < columns and next < shown.len) {
                    try out.splatByteAll(' ', col_width - types.width.of(shown[i].text));
                }
            }
            try out.writeAll("\r\n");
        }
        if (cands.len > shown.len) try out.print("({d} more)\r\n", .{cands.len - shown.len});
        e.drawn = .{ .row = 0, .col = 0 };
    }

    fn backspace(e: *Editor) void {
        if (e.cursor == 0) return;
        const start = e.prevUnit(e.cursor);
        e.remove(start, e.cursor);
        e.cursor = start;
    }

    /// Deletes to the end of the cursor's line, or the line break at its end.
    fn killToEnd(e: *Editor) void {
        const end = e.lineEnd(e.cursor);
        if (end > e.cursor) {
            e.remove(e.cursor, end);
        } else if (end < e.buf.items.len) {
            e.remove(end, end + 1);
        }
    }

    /// Deletes to the start of the cursor's line, or the line break before it.
    fn killToStart(e: *Editor) void {
        const start = e.lineStart(e.cursor);
        if (start < e.cursor) {
            e.remove(start, e.cursor);
            e.cursor = start;
        } else if (start > 0) {
            e.remove(start - 1, start);
            e.cursor = start - 1;
        }
    }

    /// Deletes blanks and line breaks before the cursor, then the word
    /// before them.
    fn deleteWord(e: *Editor) void {
        const text = e.buf.items;
        var i = e.cursor;
        while (i > 0 and isBlank(text[i - 1])) i -= 1;
        while (i > 0 and !isBlank(text[i - 1])) i -= 1;
        e.remove(i, e.cursor);
        e.cursor = i;
    }

    fn remove(e: *Editor, start: usize, end: usize) void {
        e.buf.replaceRangeAssumeCapacity(start, end - start, &.{});
    }

    /// The start of the character before `pos`, together with the
    /// zero-width characters that follow it (a letter and its accents move
    /// and are deleted as one unit; a line break never joins one).
    fn prevUnit(e: *const Editor, pos: usize) usize {
        const text = e.buf.items;
        if (pos == 0) return 0;
        var i = prevChar(text, pos);
        while (i > 0 and text[i - 1] != '\n' and text[i] != '\n' and charWidth(text, i) == 0) i = prevChar(text, i);
        return i;
    }

    /// The end of the unit that starts at `pos` (see `prevUnit`).
    fn nextUnit(e: *const Editor, pos: usize) usize {
        const text = e.buf.items;
        if (pos >= text.len) return text.len;
        if (text[pos] == '\n') return pos + 1;
        var i = pos + types.utf8.next(text, pos).len;
        while (i < text.len and text[i] != '\n' and charWidth(text, i) == 0) i += types.utf8.next(text, i).len;
        return i;
    }

    fn lineStart(e: *const Editor, pos: usize) usize {
        const start = std.mem.lastIndexOfScalar(u8, e.buf.items[0..pos], '\n') orelse return 0;
        return start + 1;
    }

    fn lineEnd(e: *const Editor, pos: usize) usize {
        return std.mem.indexOfScalarPos(u8, e.buf.items, pos, '\n') orelse e.buf.items.len;
    }

    /// Where the character at `target` (or the end) is drawn.
    fn place(e: *const Editor, view: View, target: usize) Pos {
        var l: Layout = .init(e.buf.items, view);
        while (l.i < target) {
            _ = l.settle();
            l.step();
        }
        _ = l.settle();
        return l.pos;
    }

    /// The offset on screen row `row` whose column is the largest not
    /// beyond `col`; the row's first offset when every one lies beyond it.
    fn offsetAt(e: *const Editor, view: View, row: usize, col: usize) usize {
        var l: Layout = .init(e.buf.items, view);
        var first: ?usize = null;
        var best: ?usize = null;
        while (true) {
            _ = l.settle();
            if (l.pos.row > row) break;
            if (l.pos.row == row) {
                if (first == null) first = l.i;
                if (l.pos.col <= col) best = l.i;
            }
            if (l.i >= l.text.len) break;
            l.step();
        }
        return best orelse first orelse e.buf.items.len;
    }

    fn historyUp(e: *Editor) error{OutOfMemory}!void {
        if (e.index == 0) return;
        if (e.index == e.history.items.len) {
            e.saved.clearRetainingCapacity();
            try e.saved.appendSlice(e.gpa, e.buf.items);
        }
        e.index -= 1;
        try e.load(e.history.items[e.index]);
    }

    fn historyDown(e: *Editor) error{OutOfMemory}!void {
        if (e.index == e.history.items.len) return;
        e.index += 1;
        if (e.index == e.history.items.len) {
            try e.load(e.saved.items);
        } else {
            try e.load(e.history.items[e.index]);
        }
    }

    fn load(e: *Editor, text: []const u8) error{OutOfMemory}!void {
        e.buf.clearRetainingCapacity();
        try e.buf.appendSlice(e.gpa, text);
        e.cursor = e.buf.items.len;
    }

    /// Adds a buffer handed to the shell, unless it is empty, starts with
    /// a space or repeats the newest entry; then saves it unless it carries
    /// a secret (design D5 of saved-history).
    fn addHistory(e: *Editor, text: []const u8) error{OutOfMemory}!void {
        if (text.len == 0 or text[0] == ' ') return;
        const items = e.history.items;
        if (items.len > 0 and std.mem.eql(u8, items[items.len - 1], text)) return;
        const copy = try e.gpa.dupe(u8, text);
        errdefer e.gpa.free(copy);
        try e.history.ensureUnusedCapacity(e.gpa, 1);
        if (items.len == max_history) e.gpa.free(e.history.orderedRemove(0));
        e.history.appendAssumeCapacity(copy);
        if (e.store) |store| {
            if (!session.carriesSecret(text)) try store.addFn(store.ctx, text);
        }
    }

    /// Redraws prompt and buffer (design D3 of multi-line-editor): up to the
    /// statement's first row, clear to the end of the screen, every row
    /// written with its own line break, then the cursor moved into place.
    /// With `colors`, each span's color code comes before its first
    /// character and `reset` after its last, and no color is active while a
    /// row break, a prompt or a cursor movement is written (design D5 of
    /// syntax-highlighting).
    fn refresh(e: *Editor, out: *Writer, view: View) Writer.Error!void {
        const text = e.buf.items;
        e.spans.clearRetainingCapacity();
        if (e.colors and !isMeta(text)) {
            // Out of memory: drawn plain.
            highlight.spans(e.gpa, text, &e.spans) catch e.spans.clearRetainingCapacity();
        }
        const spans = e.spans.items;
        // The first span not yet ended, and the span whose color is on.
        var next: usize = 0;
        var active: ?usize = null;
        if (e.drawn.row > 0) try out.print("\x1b[{d}A", .{e.drawn.row});
        try out.writeAll("\r\x1b[J");
        try out.writeAll(view.prompt);
        var l: Layout = .init(text, view);
        var cursor = l.pos;
        while (true) {
            if (l.settle()) {
                if (active != null) try out.writeAll(reset);
                active = null;
                try out.writeAll("\r\n");
            }
            if (l.i == e.cursor) cursor = l.pos;
            if (l.i >= text.len) break;
            while (next < spans.len and spans[next].end <= l.i) next += 1;
            const want: ?usize = if (next < spans.len and spans[next].start <= l.i) next else null;
            if (text[l.i] == '\n') {
                if (active != null) try out.writeAll(reset);
                active = null;
                try out.writeAll("\r\n" ++ shell.continuation_prompt);
            } else {
                if (want != active) {
                    if (active != null) try out.writeAll(reset);
                    if (want) |w| try out.writeAll(colorOf(spans[w].class));
                    active = want;
                }
                try out.writeAll(text[l.i..][0..types.utf8.next(text, l.i).len]);
            }
            l.step();
        }
        if (active != null) try out.writeAll(reset);
        e.end = l.pos;
        if (e.end.row > cursor.row) try out.print("\x1b[{d}A", .{e.end.row - cursor.row});
        try out.writeAll("\r");
        if (cursor.col > 0) try out.print("\x1b[{d}C", .{cursor.col});
        e.drawn = cursor;
        try out.flush();
    }

    /// Moves the cursor to the end of the buffer, so what comes next shows
    /// below the statement, and writes `text`.
    fn leave(e: *Editor, out: *Writer, text: []const u8) Writer.Error!void {
        if (e.end.row > e.drawn.row) try out.print("\x1b[{d}B", .{e.end.row - e.drawn.row});
        try out.writeAll("\r");
        if (e.end.col > 0) try out.print("\x1b[{d}C", .{e.end.col});
        try out.writeAll(text);
        try out.flush();
    }
};

/// The SGR codes of syntax highlighting (design D2 of syntax-highlighting,
/// colors of design D1 of highlight-colors).
const reset = "\x1b[0m";

fn colorOf(class: highlight.Class) []const u8 {
    return switch (class) {
        .keyword => "\x1b[34m",
        .type => "\x1b[2;36m",
        .string => "\x1b[31m",
        .number => "\x1b[32m",
        .comment => "\x1b[32m",
    };
}

/// Whether `text` is a meta command: its first non-blank character is `.`.
fn isMeta(text: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    return trimmed.len > 0 and trimmed[0] == '.';
}

/// Reads the rest of an escape sequence after ESC. Unknown sequences are
/// consumed and ignored; input ending inside one is left to the caller.
fn escape(in: *Reader) Action {
    const kind = in.takeByte() catch return .none;
    switch (kind) {
        '\r', '\n' => return .newline, // Alt-Enter
        '[' => {
            var number: usize = 0;
            var in_first = true;
            while (true) {
                const b = in.takeByte() catch return .none;
                switch (b) {
                    '0'...'9' => if (in_first) {
                        number = @min(number * 10 + (b - '0'), 1000);
                    },
                    ';' => in_first = false,
                    0x40...0x7e => return switch (b) {
                        'A' => .up,
                        'B' => .down,
                        'C' => .right,
                        'D' => .left,
                        'H' => .home,
                        'F' => .end,
                        '~' => switch (number) {
                            1, 7 => .home,
                            4, 8 => .end,
                            3 => .delete,
                            else => .none,
                        },
                        else => .none,
                    },
                    else => return .none,
                }
            }
        },
        'O' => {
            const b = in.takeByte() catch return .none;
            return switch (b) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                'H' => .home,
                'F' => .end,
                else => .none,
            };
        },
        else => return .none,
    }
}

/// Reads the character starting with byte `c`, taking its UTF-8
/// continuation bytes from `in`, into `bytes`. Input that is not valid
/// UTF-8 (a stray continuation byte, a cut-off or overlong sequence) is
/// U+FFFD.
fn readChar(in: *Reader, c: u8, bytes: *[4]u8) []const u8 {
    bytes.* = .{ c, 0, 0, 0 };
    const n: usize = std.unicode.utf8ByteSequenceLength(c) catch 1;
    var len: usize = 1;
    while (len < n) : (len += 1) {
        const b = in.peekByte() catch break;
        if (!isContinuation(b)) break;
        bytes[len] = in.takeByte() catch break;
    }
    return if (std.unicode.utf8ValidateSlice(bytes[0..len])) bytes[0..len] else "\u{FFFD}";
}

/// Whether `text` has a letter that simple case mapping lowers.
fn hasUpper(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const c = types.utf8.next(text, i);
        if (c.cp) |cp| if (types.case.lower(cp) != cp) return true;
        i += c.len;
    }
    return false;
}

/// Whether `entry` contains `text`, comparing lowered code points when
/// `fold` is set and bytes otherwise.
fn entryContains(entry: []const u8, text: []const u8, fold: bool) bool {
    if (!fold) return std.mem.indexOf(u8, entry, text) != null;
    if (text.len == 0) return true;
    var i: usize = 0;
    while (i < entry.len) {
        if (matchesAt(entry, i, text)) return true;
        i += types.utf8.next(entry, i).len;
    }
    return false;
}

fn matchesAt(entry: []const u8, start: usize, text: []const u8) bool {
    var i = start;
    var j: usize = 0;
    while (j < text.len) {
        if (i >= entry.len) return false;
        const a = types.utf8.next(entry, i);
        const b = types.utf8.next(text, j);
        const same = if (a.cp) |ca| (if (b.cp) |cb| types.case.lower(ca) == types.case.lower(cb) else false) else std.mem.eql(u8, entry[i..][0..a.len], text[j..][0..b.len]);
        if (!same) return false;
        i += a.len;
        j += b.len;
    }
    return true;
}

fn isContinuation(b: u8) bool {
    return b & 0xc0 == 0x80;
}

fn isBlank(b: u8) bool {
    return b == ' ' or b == '\n';
}

/// The start of the character before `pos` (`pos > 0`).
fn prevChar(text: []const u8, pos: usize) usize {
    var i = pos - 1;
    while (i > 0 and isContinuation(text[i])) i -= 1;
    return i;
}

/// Display columns of the character at `i`.
fn charWidth(text: []const u8, i: usize) usize {
    const c = types.utf8.next(text, i);
    return if (c.cp) |cp| types.width.codepoint(cp) else 1;
}

/// A `LineSource` over an editor and fixed streams (tests; the terminal
/// source in `terminal.zig` adds raw mode and the real width).
pub const Source = struct {
    editor: *Editor,
    in: *Reader,
    out: *Writer,
    width: usize = 80,
    names: complete.Names = undefined,

    pub fn source(s: *Source) shell.LineSource {
        return .{ .ctx = s, .readLineFn = readLineFn, .attachFn = attachFn };
    }

    fn attachFn(ctx: *anyopaque, runner: shell.Runner) void {
        const s: *Source = @ptrCast(@alignCast(ctx));
        s.names = .{ .runner = runner };
        s.editor.completer = s.names.completer();
    }

    fn readLineFn(ctx: *anyopaque, prompt: []const u8) shell.ReadError!Line {
        const s: *Source = @ptrCast(@alignCast(ctx));
        return s.editor.readLine(s.in, s.out, prompt, s.width);
    }
};

// Tests ------------------------------------------------------------------

const testing = std.testing;

const left = "\x1b[D";
const right = "\x1b[C";
const up = "\x1b[A";
const down = "\x1b[B";
const end_key = "\x1b[F";
const home_key = "\x1b[H";
const enter = "\r";
const alt_enter = "\x1b\r";
const ctrl_j = "\n";
const backspace_key = "\x7f";

/// `key` repeated `n` times.
fn times(comptime key: []const u8, comptime n: usize) []const u8 {
    comptime var s: []const u8 = "";
    inline for (0..n) |_| s = s ++ key;
    return s;
}

/// Every buffer is finished: Enter hands over each line, as the editor of
/// step 1.2 did, for tests of single keys.
fn always(_: std.mem.Allocator, _: []const u8) error{OutOfMemory}!bool {
    return true;
}

/// Feeds `keys` to a fresh editor and returns the buffers it produced,
/// joined by `|`; `^C` and `EOF` stand for interrupt and end of input.
fn buffers(keys: []const u8, finished: Finished) ![]u8 {
    var e: Editor = .init(testing.allocator);
    e.finished = finished;
    defer e.deinit();
    var in: Reader = .fixed(keys);
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    var result: Writer.Allocating = .init(testing.allocator);
    errdefer result.deinit();
    var first = true;
    while (true) {
        const l = try e.readLine(&in, &screen.writer, "> ", 80);
        if (!first) try result.writer.writeByte('|');
        first = false;
        switch (l) {
            .line => |text| try result.writer.writeAll(text),
            .interrupt => try result.writer.writeAll("^C"),
            .eof => {
                try result.writer.writeAll("EOF");
                return result.toOwnedSlice();
            },
        }
    }
}

/// `buffers` with every buffer finished.
fn expectLines(keys: []const u8, expected: []const u8) !void {
    const got = try buffers(keys, always);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

/// `buffers` with the shell's test of finished statements.
fn expectBuffers(keys: []const u8, expected: []const u8) !void {
    const got = try buffers(keys, shell.finished);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

/// Runs the shell on an editor fed with `keys` and returns stdout.
fn shellOutput(keys: []const u8) ![]u8 {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed(keys);
    var out: Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var src: Source = .{ .editor = &e, .in = &in, .out = &out.writer };
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    _ = try shell.run(testing.allocator, &db, src.source(), .csv, &out.writer, &err.writer);
    return out.toOwnedSlice();
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn count(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

test "insert and delete in the middle of a line" {
    const out = try shellOutput("SELECT 13 AS x" ++ (comptime times(left, 5)) ++ backspace_key ++ "2" ++ end_key ++ ";" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "x\n12\n"));
}

test "kill to the start and end of the line" {
    const out = try shellOutput("SELECT 1 AS a;\x15SELECT 2 AS b;\x01\x0bSELECT 3 AS c;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "c\n3\n"));
    try testing.expect(!contains(out, "a\n1\n"));
    try testing.expect(!contains(out, "b\n2\n"));
}

test "delete a word" {
    const out = try shellOutput("SELECT 1 AS wrong\x17a;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "a\n1\n"));
}

test "recall a statement from history" {
    const out = try shellOutput("SELECT 1 AS a;" ++ enter ++ up ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(2, count(out, "a\n1\n"));
}

test "Down returns to the buffer being typed" {
    const out = try shellOutput("SELECT 1 AS a;" ++ enter ++ "SELECT 2 AS b;" ++ up ++ down ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(1, count(out, "a\n1\n"));
    try testing.expectEqual(1, count(out, "b\n2\n"));
}

test "multi-byte characters" {
    const out = try shellOutput("SELECT 'hé' AS s;" ++ (comptime times(left, 7)) ++ backspace_key ++ "e" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "s\nhe\n"));
}

test "with line editing, a buffer runs when it is finished" {
    const out = try shellOutput("SELECT 1 AS a; SELECT 2" ++ enter ++ "AS b;" ++ enter);
    defer testing.allocator.free(out);
    const cont = std.mem.indexOf(u8, out, shell.continuation_prompt) orelse return error.TestUnexpectedResult;
    const a = std.mem.indexOf(u8, out, "a\n1\n") orelse return error.TestUnexpectedResult;
    const b = std.mem.indexOf(u8, out, "b\n2\n") orelse return error.TestUnexpectedResult;
    try testing.expect(cont < a);
    try testing.expect(a < b);
}

test "edit an earlier line of the statement" {
    const out = try shellOutput("SELECT 1 AS a," ++ enter ++ "2 AS b;" ++ up ++ end_key ++ (comptime times(backspace_key, 2)) ++ "x," ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, shell.continuation_prompt));
    try testing.expect(contains(out, "x,b\n1,2\n"));
}

test "Enter runs a finished statement wherever the cursor is" {
    const out = try shellOutput("SELECT 1" ++ alt_enter ++ "AS a;\x01" ++ up ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "a\n1\n"));
}

test "line breaks on request" {
    const out = try shellOutput("SELECT 'x" ++ ctrl_j ++ "y' AS s;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "s\n\"x\ny\"\n"));
    // Alt-Enter and Ctrl-J insert a line break even into a finished buffer.
    try expectBuffers("a;\x01" ++ ctrl_j ++ enter, "\na;|EOF");
    try expectBuffers("a;\x01" ++ alt_enter ++ enter, "\na;|EOF");
    try expectBuffers("a;\x01\x1b\n" ++ enter, "\na;|EOF");
}

test "a statement is one history entry" {
    const out = try shellOutput("SELECT 1" ++ enter ++ "AS a;" ++ enter ++ "SELECT 2 AS b;" ++ enter ++ up ++ up ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(2, count(out, "a\n1\n"));
    try testing.expectEqual(1, count(out, "b\n2\n"));
    try expectBuffers("SELECT 1" ++ enter ++ "AS a;" ++ enter ++ up ++ enter, "SELECT 1\nAS a;|SELECT 1\nAS a;|EOF");
}

test "Up moves between lines before reaching the history" {
    const out = try shellOutput("SELECT 7 AS a;" ++ enter ++ "SELECT 1" ++ enter ++ "AS b;" ++ up ++ up ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(2, count(out, "a\n7\n"));
    try testing.expect(!contains(out, "b\n"));
    // A recalled statement shows with the cursor at its end: Up walks up
    // its rows first, then reaches the entry before it.
    try expectBuffers("x;" ++ enter ++ "SELECT 1" ++ enter ++ "AS a;" ++ enter ++ up ++ up ++ up ++ enter, "x;|SELECT 1\nAS a;|x;|EOF");
    // Down from the first row moves to the second (to its start: column 4
    // lies inside the continuation prompt), not into the history.
    try expectBuffers("x;" ++ enter ++ "ab" ++ enter ++ "cd" ++ up ++ down ++ "e" ++ end_key ++ ";" ++ enter, "x;|ab\necd;|EOF");
}

test "joining lines" {
    const out = try shellOutput("SELECT 1" ++ enter ++ "AS a;" ++ home_key ++ backspace_key ++ " " ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "a\n1\n"));
    // Delete at a line's end, Ctrl-K at its end and Ctrl-U at its start
    // delete the line break.
    try expectBuffers("SELECT 1" ++ enter ++ "AS a;" ++ up ++ "\x05\x1b[3~" ++ enter, "SELECT 1AS a;|EOF");
    try expectBuffers("SELECT 1" ++ enter ++ "AS a;" ++ up ++ "\x05\x0b" ++ enter, "SELECT 1AS a;|EOF");
    try expectBuffers("SELECT 1" ++ enter ++ "AS a;\x01\x15" ++ enter, "SELECT 1AS a;|EOF");
    // Ctrl-K and Ctrl-U inside a line keep the other lines.
    try expectBuffers("SELECT 1" ++ enter ++ "AS a;xyz" ++ (comptime times(left, 3)) ++ "\x0b" ++ enter, "SELECT 1\nAS a;|EOF");
    try expectBuffers("SELECT 1" ++ enter ++ "xyzAS a;" ++ (comptime times(left, 5)) ++ "\x15" ++ enter, "SELECT 1\nAS a;|EOF");
    // Ctrl-W takes line breaks before the word too.
    try expectBuffers("a; b" ++ enter ++ "\x17" ++ enter, "a; |EOF");
}

test "Ctrl-C discards the whole buffer" {
    const out = try shellOutput("SELECT 1" ++ enter ++ "AS a\x03SELECT 2 AS b;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(!contains(out, "a\n1\n"));
    try testing.expect(contains(out, "b\n2\n"));
}

test "Ctrl-D ends input on an empty last line, deletes elsewhere" {
    try expectBuffers("SELECT 1" ++ enter ++ "\x04", "EOF");
    try expectBuffers("SELECT 1" ++ enter ++ "x\x01\x04;" ++ enter, "SELECT 1\n;|EOF");
    // On a non-empty last line it deletes (nothing at the end).
    try expectBuffers("SELECT 1;\x04" ++ enter, "SELECT 1;|EOF");
}

test "what Enter hands over" {
    // A meta command and an empty buffer are finished.
    try expectBuffers(".help" ++ enter ++ enter ++ "  -- note" ++ enter, ".help||  -- note|EOF");
    // Pasted statements, their lines separated by CR, arrive one by one.
    try expectBuffers("SELECT 1;\rSELECT 2;\r", "SELECT 1;|SELECT 2;|EOF");
    try expectBuffers("SELECT 1\rAS a;\r", "SELECT 1\nAS a;|EOF");
}

test "cursor keys in both escape forms" {
    try expectLines("bc\x1b[Ha" ++ enter, "abc|EOF");
    try expectLines("bc\x1bOHa" ++ enter, "abc|EOF");
    try expectLines("bc\x1b[1~a" ++ enter, "abc|EOF");
    try expectLines("bc\x1b[7~a" ++ enter, "abc|EOF");
    try expectLines("ab\x01\x1b[Fc" ++ enter, "abc|EOF");
    try expectLines("ab\x01\x1bOFc" ++ enter, "abc|EOF");
    try expectLines("ab\x01\x1b[4~c" ++ enter, "abc|EOF");
    try expectLines("ab\x01\x1b[8~c" ++ enter, "abc|EOF");
    try expectLines("ab\x01\x05c" ++ enter, "abc|EOF");
    try expectLines("ac\x02b" ++ enter, "abc|EOF");
    try expectLines("ac\x1bODb" ++ enter, "abc|EOF");
    try expectLines("bc\x01\x06\x02a" ++ enter, "abc|EOF");
    try expectLines("ac" ++ left ++ left ++ right ++ "b" ++ enter, "abc|EOF");
    try expectLines("ab" ++ (comptime times(left, 5)) ++ (comptime times(right, 5)) ++ "c" ++ enter, "abc|EOF");
    // Modifiers (Ctrl-Left is ESC [1;5D) are read as the plain key.
    try expectLines("ac\x1b[1;5Db" ++ enter, "abc|EOF");
    // Left and Right cross line breaks.
    try expectBuffers("a" ++ enter ++ "b;" ++ (comptime times(left, 3)) ++ "x" ++ right ++ right ++ "y" ++ enter, "ax\nby;|EOF");
}

test "deleting keys" {
    try expectLines("abx\x08c" ++ enter, "abc|EOF");
    try expectLines("abxc" ++ left ++ backspace_key ++ enter, "abc|EOF");
    try expectLines("axbc\x01\x06\x1b[3~" ++ enter, "abc|EOF");
    try expectLines("axbc\x01\x06\x04" ++ enter, "abc|EOF");
    try expectLines("abc\x1b[3~\x04" ++ enter, "abc|EOF");
    try expectLines(backspace_key ++ "abc" ++ enter, "abc|EOF");
    try expectLines("abcxyz" ++ (comptime times(left, 3)) ++ "\x0b" ++ enter, "abc|EOF");
    try expectLines("xyzabc" ++ (comptime times(left, 3)) ++ "\x15" ++ enter, "abc|EOF");
    try expectLines("one two  \x17\x17" ++ enter, "|EOF");
    try expectLines("one two  \x17" ++ enter, "one |EOF");
}

test "a letter and its combining marks are one unit" {
    try expectLines("ae\u{301}" ++ backspace_key ++ enter, "a|EOF");
    try expectLines("e\u{301}\u{302}" ++ left ++ "x" ++ enter, "xe\u{301}\u{302}|EOF");
    try expectLines("e\u{301}b\x01\x1b[3~" ++ enter, "b|EOF");
    try expectLines("e\u{301}b\x01" ++ right ++ "x" ++ enter, "e\u{301}xb|EOF");
    // A mark at the start of a line stands alone.
    try expectBuffers("a" ++ enter ++ "\u{301}b;" ++ (comptime times(left, 3)) ++ backspace_key ++ enter, "a\u{301}b;|EOF");
}

test "history keys" {
    // Ctrl-P / Ctrl-N like Up / Down; Up at the oldest entry stays there.
    try expectLines("a" ++ enter ++ "b" ++ enter ++ "\x10\x10\x10\x0e" ++ enter, "a|b|b|EOF");
    // Down without browsing does nothing; an edited recalled line is entered as edited.
    try expectLines("a" ++ enter ++ "x" ++ down ++ enter ++ up ++ up ++ "b" ++ enter, "a|x|ab|EOF");
    // Empty lines and repeats are not added.
    try expectLines("a" ++ enter ++ enter ++ "a" ++ enter ++ up ++ up ++ enter, "a||a|a|EOF");
}

test "history keeps the latest entries" {
    var e: Editor = .init(testing.allocator);
    e.finished = always;
    defer e.deinit();
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    var keys: Writer.Allocating = .init(testing.allocator);
    defer keys.deinit();
    for (0..max_history + 5) |i| try keys.writer.print("{d}\r", .{i});
    var in: Reader = .fixed(keys.written());
    for (0..max_history + 5) |_| _ = try e.readLine(&in, &screen.writer, "> ", 80);
    try testing.expectEqual(max_history, e.history.items.len);
    try testing.expectEqualStrings("5", e.history.items[0]);
    try testing.expectEqualStrings("1004", e.history.items[max_history - 1]);
}

test "Ctrl-C, Ctrl-D and end of input" {
    try expectLines("abc\x03def" ++ enter, "^C|def|EOF");
    try expectLines("\x04", "EOF");
    try expectLines("abc", "EOF");
    try expectLines("abc\x1b[", "EOF");
}

test "unknown keys and sequences are ignored" {
    try expectLines("a\x1b[2~\x1b[99Zb\x1bxc\x1bOZ\x09\x00d" ++ enter, "abcd|EOF");
}

test "invalid UTF-8 becomes U+FFFD" {
    try expectLines("a\xffb" ++ enter, "a\u{FFFD}b|EOF");
    try expectLines("a\xffb" ++ left ++ backspace_key ++ enter, "ab|EOF");
    // A stray continuation byte, then a sequence cut off by a plain character.
    try expectLines("\x80\xe2\x82x" ++ enter, "\u{FFFD}\u{FFFD}x|EOF");
    try expectLines("\x80\x01_" ++ enter, "_\u{FFFD}|EOF");
    // Overlong encoding of "/".
    try expectLines("\xc0\xaf" ++ enter, "\u{FFFD}|EOF");
}

test "a statement typed with a leading space is not added" {
    const out = try shellOutput(" SELECT 1 AS a;" ++ enter ++ "SELECT 2 AS b;" ++ enter ++ up ++ up ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(1, count(out, "a\n1\n"));
    try testing.expectEqual(2, count(out, "b\n2\n"));
}

/// A store that keeps copies of what it gets.
const Recorder = struct {
    entries: std.ArrayList([]u8) = .empty,

    fn store(r: *Recorder) Store {
        return .{ .ctx = r, .addFn = add };
    }

    fn add(ctx: *anyopaque, text: []const u8) error{OutOfMemory}!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        try r.entries.append(testing.allocator, try testing.allocator.dupe(u8, text));
    }

    fn deinit(r: *Recorder) void {
        for (r.entries.items) |e| testing.allocator.free(e);
        r.entries.deinit(testing.allocator);
    }
};

test "entries go to the store, secrets do not" {
    var rec: Recorder = .{};
    defer rec.deinit();
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    e.store = rec.store();
    var in: Reader = .fixed("create user bob with password 'x';" ++ enter ++ "CREATE OR REPLACE SECRET s (TYPE s3);" ++ enter ++
        "SELECT 'password' AS p;" ++ enter ++ " SELECT 9;" ++ enter ++ "SELECT 'password' AS p;" ++ enter ++ up ++ up ++ enter);
    var screen: Writer.Discarding = .init(&.{});
    var last: []const u8 = "";
    for (0..6) |_| last = (try e.readLine(&in, &screen.writer, "> ", 80)).line;
    // The session keeps the secret: Up, Up recalls it.
    try testing.expectEqualStrings("CREATE OR REPLACE SECRET s (TYPE s3);", last);
    try testing.expectEqual(1, rec.entries.items.len);
    try testing.expectEqualStrings("SELECT 'password' AS p;", rec.entries.items[0]);
}

test "adopt keeps the newest entries before the session's own" {
    var e: Editor = .init(testing.allocator);
    e.finished = always;
    defer e.deinit();
    var in: Reader = .fixed("own1" ++ enter ++ "own2" ++ enter);
    var screen: Writer.Discarding = .init(&.{});
    _ = try e.readLine(&in, &screen.writer, "> ", 80);
    _ = try e.readLine(&in, &screen.writer, "> ", 80);
    var loaded: [max_history][]u8 = undefined;
    for (&loaded, 0..) |*l, i| l.* = try std.fmt.allocPrint(testing.allocator, "{d}", .{i});
    try e.adopt(&loaded);
    try testing.expectEqual(max_history, e.history.items.len);
    try testing.expectEqualStrings("2", e.history.items[0]);
    try testing.expectEqualStrings("999", e.history.items[max_history - 3]);
    try testing.expectEqualStrings("own2", e.history.items[max_history - 1]);
}

const ctrl_r = "\x12";

test "find and run an older statement" {
    const out = try shellOutput("SELECT 1 AS a;" ++ enter ++ "SELECT 2 AS b;" ++ enter ++ "SELECT 3 AS c;" ++ enter ++ ctrl_r ++ "as b" ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(1, count(out, "a\n1\n"));
    try testing.expectEqual(2, count(out, "b\n2\n"));
    try testing.expectEqual(1, count(out, "c\n3\n"));
}

test "Ctrl-R steps to older matches" {
    const out = try shellOutput("SELECT 1 AS x;" ++ enter ++ "SELECT 2 AS x;" ++ enter ++ ctrl_r ++ "x;" ++ ctrl_r ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(2, count(out, "x\n1\n"));
    try testing.expectEqual(1, count(out, "x\n2\n"));
}

test "smart case" {
    const out = try shellOutput("SELECT 1 AS up;" ++ enter ++ "select 2 as low;" ++ enter ++ ctrl_r ++ "AS" ++ enter ++ ctrl_r ++ "as" ++ ctrl_r ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(2, count(out, "up\n1\n"));
    try testing.expectEqual(2, count(out, "low\n2\n"));
}

test "Esc keeps the match for editing" {
    const out = try shellOutput("SELECT 1 AS a;" ++ enter ++ ctrl_r ++ "1 AS\x1b" ++ backspace_key ++ "b;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(1, count(out, "a\n1\n"));
    try testing.expectEqual(1, count(out, "ab\n1\n"));
}

test "Ctrl-G restores the typed buffer" {
    const out = try shellOutput("SELECT 1 AS a;" ++ enter ++ "SELECT 2 AS b;" ++ ctrl_r ++ "AS a\x07" ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(1, count(out, "a\n1\n"));
    try testing.expectEqual(1, count(out, "b\n2\n"));
}

test "no match" {
    const out = try shellOutput("SELECT 1 AS a;" ++ ctrl_r ++ "zz" ++ enter);
    defer testing.allocator.free(out);
    try testing.expectEqual(1, count(out, "a\n1\n"));
    try expectScreen("SELECT 1 AS a;" ++ ctrl_r ++ "zz", "(failed search)'zz': SELECT 1 AS a;");
}

/// The whole screen output after feeding `keys` to an editor (as the
/// shell would, buffer by buffer).
fn screenOf(keys: []const u8) ![]u8 {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed(keys);
    var screen: Writer.Allocating = .init(testing.allocator);
    errdefer screen.deinit();
    while (try e.readLine(&in, &screen.writer, shell.prompt, 80) != .eof) {}
    return screen.toOwnedSlice();
}

fn expectScreen(keys: []const u8, expected: []const u8) !void {
    const got = try screenOf(keys);
    defer testing.allocator.free(got);
    if (!contains(got, expected)) {
        std.debug.print("screen: {f}\n", .{std.zig.fmtString(got)});
        return error.TestUnexpectedResult;
    }
}

test "the search prompt" {
    try expectScreen("SELECT 1 AS a;" ++ enter ++ ctrl_r ++ "a;", "(search)'a;': SELECT 1 AS a;");
    try expectScreen("SELECT 1 AS a;" ++ enter ++ ctrl_r ++ "a;z", "(failed search)'a;z': SELECT 1 AS a;");
    // Before any text: the typed buffer after the search prompt.
    try expectScreen("x" ++ ctrl_r, "(search)'': x");
}

test "a multi-line match" {
    try expectScreen("SELECT 1" ++ enter ++ "AS a;" ++ enter ++ ctrl_r ++ "as a", "(search)'as a': SELECT 1\r\n" ++ shell.continuation_prompt ++ "AS a;");
}

test "search keys" {
    // Backspace shortens the text; a failed step keeps the match.
    try expectLines("abc" ++ enter ++ "xyz" ++ enter ++ ctrl_r ++ "xyq" ++ backspace_key ++ enter, "abc|xyz|xyz|EOF");
    try expectLines("abc" ++ enter ++ "xyz" ++ enter ++ ctrl_r ++ "xyq" ++ enter, "abc|xyz|xyz|EOF");
    // Backspace to an empty text shows the typed buffer again.
    try expectLines("abc" ++ enter ++ "t" ++ ctrl_r ++ "a" ++ backspace_key ++ enter, "abc|t|EOF");
    // Ctrl-C cancels the search, not the buffer, and restores the cursor.
    try expectLines("abc" ++ enter ++ "xy\x01" ++ ctrl_r ++ "ab\x03Z" ++ enter, "abc|Zxy|EOF");
    // An arrow key leaves with the match and then moves.
    try expectLines("abc" ++ enter ++ "def" ++ enter ++ ctrl_r ++ "ab" ++ left ++ "X" ++ enter, "abc|def|abXc|EOF");
    // Ctrl-A leaves and goes to the start.
    try expectLines("abc" ++ enter ++ ctrl_r ++ "bc\x01X" ++ enter, "abc|Xabc|EOF");
    // Ctrl-R without text does nothing.
    try expectLines("abc" ++ enter ++ ctrl_r ++ ctrl_r ++ enter, "abc||EOF");
    // Multi-byte text; an upper-case letter makes the match exact.
    try expectLines("héllo" ++ enter ++ "world" ++ enter ++ ctrl_r ++ "hé" ++ enter, "héllo|world|héllo|EOF");
    try expectLines("héllo" ++ enter ++ ctrl_r ++ "HÉ" ++ enter, "héllo||EOF");
    try expectLines("HÉLLO" ++ enter ++ ctrl_r ++ "hé" ++ enter, "HÉLLO|HÉLLO|EOF");
    // After the search, Up goes on from the match.
    try expectLines("a" ++ enter ++ "b" ++ enter ++ "c" ++ enter ++ ctrl_r ++ "b\x1b" ++ up ++ enter, "a|b|c|a|EOF");
    // Ctrl-R steps past entries that do not match; at the oldest it fails.
    try expectLines("ab" ++ enter ++ "x" ++ enter ++ "ab" ++ enter ++ ctrl_r ++ "ab" ++ ctrl_r ++ ctrl_r ++ enter, "ab|x|ab|ab|EOF");
    // An empty history: the text fails, Enter takes the typed buffer.
    try expectLines("t" ++ ctrl_r ++ "q" ++ enter, "t|EOF");
}

/// The screen output of the last redraw after typing `keys` after
/// `prompt` on a terminal `width` columns wide.
fn lastRedraw(keys: []const u8, prompt: []const u8, width: usize) ![]u8 {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed(keys);
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    _ = try e.readLine(&in, &screen.writer, prompt, width);
    const all = screen.written();
    const start = std.mem.lastIndexOf(u8, all, "\r\x1b[J") orelse return error.TestUnexpectedResult;
    return testing.allocator.dupe(u8, redrawOf(all[start..]));
}

/// The first redraw in `s` (which starts with one): up to and including the
/// cursor move that ends it.
fn redrawOf(s: []const u8) []const u8 {
    // A redraw ends with `\r`, optionally followed by `ESC [ n C`, after
    // the last written row; anything after that belongs to `leave`.
    var i: usize = 4; // past "\r\x1b[J"
    var last_cr: usize = s.len;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\r' and (i + 1 >= s.len or s[i + 1] != '\n')) {
            last_cr = i;
            break;
        }
    }
    var j = last_cr + 1;
    if (j + 1 < s.len and s[j] == 0x1b and s[j + 1] == '[') {
        j += 2;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        if (j < s.len and s[j] == 'C') j += 1 else j = last_cr + 1;
    }
    return s[0..@min(j, s.len)];
}

fn expectRedraw(keys: []const u8, prompt: []const u8, width: usize, expected: []const u8) !void {
    const got = try lastRedraw(keys, prompt, width);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "redraw puts the cursor in its column" {
    try expectRedraw("", "> ", 80, "\r\x1b[J> \r\x1b[2C");
    try expectRedraw("abc", "> ", 80, "\r\x1b[J> abc\r\x1b[5C");
    try expectRedraw("abc" ++ left, "> ", 80, "\r\x1b[J> abc\r\x1b[4C");
    try expectRedraw("hé" ++ left, "> ", 80, "\r\x1b[J> hé\r\x1b[3C");
}

test "long lines wrap" {
    try expectRedraw("SELECT 123456789 AS x", shell.prompt, 20, "\r\x1b[Jscratchdb> SELECT 12\r\n3456789 AS x\r\x1b[12C");
    try expectRedraw("abcdefghijkl", "> ", 10, "\r\x1b[J> abcdefgh\r\nijkl\r\x1b[4C");
    try expectRedraw("abcdefghijkl\x01", "> ", 10, "\r\x1b[J> abcdefgh\r\nijkl\x1b[1A\r\x1b[2C");
    // A row filled exactly, the cursor at its end: on the next row.
    try expectRedraw("abcdefgh", "> ", 10, "\r\x1b[J> abcdefgh\r\n\r");
    // A terminal narrower than the prompts is drawn as if wide enough for
    // them and a wide character.
    try expectRedraw("abc", "> ", 1, "\r\x1b[J> abc\r\x1b[5C");
}

test "wide characters take two columns" {
    try expectRedraw("漢字" ++ left, shell.prompt, 80, "\r\x1b[Jscratchdb> 漢字\r\x1b[13C");
    try expectRedraw("e\u{301}x" ++ left, shell.prompt, 80, "\r\x1b[Jscratchdb> e\u{301}x\r\x1b[12C");
}

test "a wide character that does not fit starts the next row" {
    try expectRedraw("abcdefgh漢", shell.prompt, 20, "\r\x1b[Jscratchdb> abcdefgh\r\n漢\r\x1b[2C");
}

test "a statement of two lines with the cursor on the first" {
    try expectRedraw("ab" ++ enter ++ "cd" ++ up, "> ", 80, "\r\x1b[J> ab\r\n" ++ shell.continuation_prompt ++ "cd\x1b[1A\r\x1b[4C");
}

test "Up and Down keep the column across rows" {
    // On a 10-column terminal "> abcdefgh" and "ijkl" are two rows; Up
    // from after "ij" (column 2) lands on column 2 of the first row, right
    // after the prompt, and Down from there returns to column 2 of the
    // second row (before "k", since "x" moved the rest).
    var e: Editor = .init(testing.allocator);
    e.finished = always;
    defer e.deinit();
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    var in: Reader = .fixed("abcdefghijkl" ++ left ++ left ++ up ++ "x" ++ down ++ "y" ++ enter);
    const l = try e.readLine(&in, &screen.writer, "> ", 10);
    try testing.expectEqualStrings("xabcdefghijykl", l.line);
}

test "Ctrl-L clears the screen and redraws" {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var in: Reader = .fixed("ab\x0c");
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    _ = try e.readLine(&in, &screen.writer, "> ", 80);
    try testing.expect(contains(screen.written(), "\x1b[H\x1b[2J\r\x1b[J> ab\r\x1b[4C"));
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    e.completer = Fixed.completer();
    var in: Reader = .fixed(input);
    var screen: Writer.Discarding = .init(&.{});
    while (true) {
        const l = try e.readLine(&in, &screen.writer, "> ", 20);
        try expectValid(&e);
        if (l == .eof) break;
    }
    // Keys leave a valid buffer and the cursor on a character boundary:
    // replay 4 prefixes of the input, which end the runs at different keys
    // (more prefixes make long fuzz runs impractically slow).
    var e2: Editor = .init(testing.allocator);
    defer e2.deinit();
    e2.completer = Fixed.completer();
    // The replays draw with syntax highlighting.
    e2.colors = true;
    for (1..5) |k| {
        var in2: Reader = .fixed(input[0 .. input.len * k / 4]);
        while (true) {
            const l = try e2.readLine(&in2, &screen.writer, "> ", 20);
            try expectValid(&e2);
            if (l == .eof) break;
        }
    }
}

fn expectValid(e: *const Editor) !void {
    const c = e.cursor;
    try testing.expect(c <= e.buf.items.len);
    try testing.expect(std.unicode.utf8ValidateSlice(e.buf.items));
    try testing.expect(c == e.buf.items.len or !isContinuation(e.buf.items[c]));
}

test "fuzz: editing arbitrary keys never panics or leaks" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        "SELECT 1\x1b[D\x1b[D\x7fx\r",
        "a\rb\r\x1b[A\x1b[A\x1b[B\x0b\x15\x17\r",
        "h\xc3\xa9\xe2\x82\xac\x1b[D\x7f\x1b[3~\xff\x80\r",
        "SELECT 'a\rb' -- c\r/* d\x1b[A\x1b[D#1\r",
        "\x1b[1;5C\x1bOH\x1b[4~\x04\x03\x0c",
        "SELECT 1\rAS a\n\x1b\r\x1b[A\x1b[A\x05\x0b\x01\x15;\r",
        "abcdefghijklmnopqrstuvwxyz\xe6\xbc\xa2\xe5\xad\x97e\xcc\x81\x1b[A\x1b[B\x1b[D\x7f\r",
        "ab\rcd\r\x12a\x12\x7f\x1b\x1b[A\x07\x12x\xc3\x01\r\x12\x03\x12zz\r",
        "al\t\tSELECT \t\x01\tb\t;x\x1b[D\t\r\t\xc3\xa9\t\n\t",
    } });
}

// Tab completion (cli-shell spec, "Tab completion") -----------------------

/// A completer over a fixed list of names: words of name characters
/// before the cursor, candidates whose name starts with the word.
const Fixed = struct {
    const names = [_]Candidate{
        .{ .name = "alpha", .text = "alpha", .suffix = " " },
        .{ .name = "alpine", .text = "alpine", .suffix = "(" },
        .{ .name = "My T", .text = "\"My T\"", .suffix = " " },
        .{ .name = "beta", .text = "beta", .suffix = "." },
        .{ .name = "\u{e9}t\u{e9}", .text = "\u{e9}t\u{e9}", .suffix = " " },
        .{ .name = "\u{e9}ta", .text = "\u{e9}ta", .suffix = " " },
    };

    fn completer() Completer {
        return .{ .ctx = undefined, .completeFn = completeFn };
    }

    fn completeFn(_: *anyopaque, arena: std.mem.Allocator, text: []const u8, cursor: usize) error{OutOfMemory}!Completion {
        var start = cursor;
        while (start > 0 and session.completion.isNameChar(text[start - 1])) start -= 1;
        var out: std.ArrayList(Candidate) = .empty;
        for (names) |n| if (std.ascii.startsWithIgnoreCase(n.name, text[start..cursor])) try out.append(arena, n);
        return .{ .start = start, .candidates = out.items };
    }
};

/// `buffers` of an editor with the fixed completer.
fn fixedBuffers(keys: []const u8) ![]u8 {
    var e: Editor = .init(testing.allocator);
    e.finished = always;
    e.completer = Fixed.completer();
    defer e.deinit();
    var in: Reader = .fixed(keys);
    var screen: Writer.Discarding = .init(&.{});
    var result: Writer.Allocating = .init(testing.allocator);
    errdefer result.deinit();
    while (true) {
        const l = try e.readLine(&in, &screen.writer, "> ", 80);
        switch (l) {
            .line => |text| try result.writer.print("{s}|", .{text}),
            .interrupt => try result.writer.writeAll("^C|"),
            .eof => {
                try result.writer.writeAll("EOF");
                return result.toOwnedSlice();
            },
        }
    }
}

fn expectFixed(keys: []const u8, expected: []const u8) !void {
    const got = try fixedBuffers(keys);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "Tab with a fixed completer" {
    // One candidate: replaced, its suffix at the end of a line only.
    try expectFixed("alph\t\r", "alpha |EOF");
    try expectFixed("ALPI\t\r", "alpine(|EOF");
    try expectFixed("alpi)" ++ left ++ "\t\r", "alpine)|EOF");
    try expectFixed("x alpi" ++ alt_enter ++ "y" ++ up ++ "\t\r", "x alpine(\ny|EOF");
    try expectFixed("be\t\r", "beta.|EOF");
    try expectFixed("my\t\r", "\"My T\" |EOF");
    // Several: the common prefix, keeping the typed letters.
    try expectFixed("a\t\r", "alp|EOF");
    try expectFixed("AL\t\r", "ALp|EOF");
    // The common prefix never ends inside a character.
    try expectFixed("\u{e9}\t\r", "\u{e9}t|EOF");
    // None, or no completer: nothing changes.
    try expectFixed("zz\t\r", "zz|EOF");
    try expectLines("al\tb\r", "alb|EOF");
}

test "Tab lists candidates it cannot extend" {
    var e: Editor = .init(testing.allocator);
    e.finished = always;
    e.completer = Fixed.completer();
    defer e.deinit();
    var in: Reader = .fixed("x alp\t\r");
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    const l = try e.readLine(&in, &screen.writer, "> ", 80);
    try testing.expectEqualStrings("x alp", l.line);
    // Below the statement: the list, then the statement drawn again.
    try testing.expect(contains(screen.written(), "\r\nalpha   alpine\r\n\r\x1b[J> x alp\r\x1b[7C"));
}

test "the list fills columns of the terminal's width" {
    var cands: [7]Candidate = undefined;
    const words = [_][]const u8{ "a1", "a2", "a3", "a4", "a5", "a6", "a7" };
    for (&cands, words) |*c, w| c.* = .{ .name = w, .text = w, .suffix = " " };
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    // 10 columns: three columns 4 wide ("a1" and two spaces, the last
    // without them), filled column by column.
    try e.list(&screen.writer, &cands, 10);
    try testing.expectEqualStrings("\r\r\na1  a4  a7\r\na2  a5\r\na3  a6\r\n", screen.written());
    // 9 columns: two.
    screen.clearRetainingCapacity();
    try e.list(&screen.writer, &cands, 9);
    try testing.expectEqualStrings("\r\r\na1  a5\r\na2  a6\r\na3  a7\r\na4\r\n", screen.written());
}

/// An editor over a database in memory whose session ran `setup`, with
/// Tab completion through that session.
const Completing = struct {
    db: session.Database,
    s: session.Session,
    names: complete.Names,
    e: Editor,

    fn init(c: *Completing, setup: []const u8) !void {
        c.db = session.Database.init(testing.allocator, testing.io, .{});
        c.s = c.db.session();
        c.names = .{ .runner = .local(&c.s) };
        c.e = .init(testing.allocator);
        c.e.completer = c.names.completer();
        const statements = try session.splitScript(testing.allocator, setup);
        defer testing.allocator.free(statements);
        for (statements) |st| {
            var o = try c.s.execute(st.text(setup));
            defer o.deinit();
            try testing.expect(o == .result);
        }
    }

    fn deinit(c: *Completing) void {
        c.e.deinit();
        c.s.deinit();
        c.db.deinit();
    }

    /// The buffers the keys produce, each followed by `|`, then the screen.
    fn run(c: *Completing, keys: []const u8, screen: *Writer.Allocating) ![]u8 {
        var in: Reader = .fixed(keys);
        var result: Writer.Allocating = .init(testing.allocator);
        errdefer result.deinit();
        while (true) {
            switch (try c.e.readLine(&in, &screen.writer, shell.prompt, 80)) {
                .line => |text| try result.writer.print("{s}|", .{text}),
                .interrupt => try result.writer.writeAll("^C|"),
                .eof => return result.toOwnedSlice(),
            }
        }
    }
};

fn expectCompleted(setup: []const u8, keys: []const u8, expected: []const u8) !void {
    var c: Completing = undefined;
    try c.init(setup);
    defer c.deinit();
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    const got = try c.run(keys, &screen);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

const orders = "CREATE TABLE orders (customer VARCHAR, amount INTEGER)";

test "complete a keyword in the case typed" {
    const out = try shellOutput("sel\t1 AS a;" ++ enter ++ "SEL\t2 AS b;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "a\n1\n"));
    try testing.expect(contains(out, "b\n2\n"));
    try expectCompleted("", "sel\t1 AS a;" ++ enter ++ "SEL\t2 AS b;" ++ enter, "select 1 AS a;|SELECT 2 AS b;|");
}

test "complete tables, columns, functions and settings" {
    try expectCompleted(orders, "SELECT count(*) AS n FROM ord\t;" ++ enter, "SELECT count(*) AS n FROM orders ;|");
    try expectCompleted(orders, "SELECT cus FROM orders;" ++ (comptime times(left, 13)) ++ "\t" ++ enter, "SELECT customer FROM orders;|");
    try expectCompleted(orders, "SELECT o.am FROM orders o;" ++ (comptime times(left, 15)) ++ "\t" ++ enter, "SELECT o.amount FROM orders o;|");
    try expectCompleted("CREATE SCHEMA sales; CREATE TABLE sales.items (a INTEGER)", "SELECT * FROM sal\tit\t;" ++ enter, "SELECT * FROM sales.items ;|");
    try expectCompleted("", "SELECT upp\t'a') AS u;" ++ enter, "SELECT upper('a') AS u;|");
    try expectCompleted("", "SET time\t;" ++ enter ++ "SHOW tab\t;" ++ enter, "SET TimeZone ;|SHOW tables ;|");
    try expectCompleted("CREATE TABLE \"My Table\" (a INTEGER)", "SELECT a FROM my\t;" ++ enter, "SELECT a FROM \"My Table\" ;|");
    try expectCompleted("BEGIN; CREATE TABLE fresh (a INTEGER)", "SELECT * FROM fr\t;" ++ enter, "SELECT * FROM fresh ;|");
    const out = try shellOutput("SELECT upp\t'a') AS u;" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, "u\nA\n"));
}

test "no match, inside a string or comment, at the start of a line" {
    try expectCompleted("", "SELECT zzq\t;" ++ enter, "SELECT zzq;|");
    try expectCompleted("", "SELECT 'sel\t';" ++ enter, "SELECT 'sel';|");
    try expectCompleted("", "SELECT 1; -- sel\t" ++ enter, "SELECT 1; -- sel|");
    try expectCompleted("", "SELECT" ++ alt_enter ++ "\t1;" ++ enter, "SELECT\n1;|");
}

test "a meta command" {
    const out = try shellOutput(".he\t" ++ enter);
    defer testing.allocator.free(out);
    try testing.expect(contains(out, shell.help));
}

test "completion queries are not in the history" {
    try expectCompleted(orders, "SELECT * FROM o\t\x03" ++ up ++ enter, "^C||");
}

test "several candidates: common prefix, then a list" {
    var c: Completing = undefined;
    try c.init("CREATE TABLE orders (a INTEGER); CREATE TABLE order_lines (a INTEGER)");
    defer c.deinit();
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    const got = try c.run("SELECT * FROM or\t\t;" ++ enter, &screen);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("SELECT * FROM order;|", got);
    try testing.expect(contains(screen.written(), "\r\norder_lines  orders\r\n\r\x1b[Jscratchdb> SELECT * FROM order\r"));
}

test "only the first 100 candidates are listed" {
    var setup: Writer.Allocating = .init(testing.allocator);
    defer setup.deinit();
    for (0..105) |i| try setup.writer.print("CREATE TABLE t{d:0>3} (a INTEGER);", .{i});
    var c: Completing = undefined;
    try c.init(setup.written());
    defer c.deinit();
    var screen: Writer.Allocating = .init(testing.allocator);
    defer screen.deinit();
    const got = try c.run("SELECT * FROM t\t;" ++ enter, &screen);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("SELECT * FROM t;|", got);
    const s = screen.written();
    try testing.expect(contains(s, "t000"));
    try testing.expect(contains(s, "t099"));
    try testing.expect(!contains(s, "t100"));
    try testing.expect(contains(s, "\r\n(5 more)\r\n"));
}

// Syntax highlighting (change syntax-highlighting) -------------------------

/// The screen of `keys` typed with highlighting on, `width` columns wide.
fn coloredScreen(keys: []const u8, width: usize) ![]u8 {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    e.colors = true;
    var in: Reader = .fixed(keys);
    var screen: Writer.Allocating = .init(testing.allocator);
    errdefer screen.deinit();
    while (try e.readLine(&in, &screen.writer, shell.prompt, width) != .eof) {}
    return screen.toOwnedSlice();
}

/// Checks that the screen of `keys` (highlighting on, 80 columns) ends its
/// last redraw of the statement with `expected` (`ESC` as `\x1b`) followed
/// only by cursor movements.
fn expectColored(keys: []const u8, expected: []const u8) !void {
    const got = try coloredScreen(keys, 80);
    defer testing.allocator.free(got);
    if (!contains(got, expected)) {
        std.debug.print("screen: {f}\n", .{std.zig.fmtString(got)});
        return error.TestUnexpectedResult;
    }
}

const kw = "\x1b[34m";
const ty = "\x1b[2;36m";
const str = "\x1b[31m";
const num = "\x1b[32m";
const com = "\x1b[32m";
const off = "\x1b[0m";

test "keywords, strings, numbers and comments" {
    try expectColored("SELECT 'a' AS s, 42 -- note", kw ++ "SELECT" ++ off ++ " " ++ str ++ "'a'" ++ off ++ " " ++ kw ++ "AS" ++ off ++ " s, " ++ num ++ "42" ++ off ++ " " ++ com ++ "-- note" ++ off);
}

test "keywords in any case and in place of names" {
    try expectColored("select date, upper(x) from t", kw ++ "select" ++ off ++ " " ++ ty ++ "date" ++ off ++ ", upper(x) " ++ kw ++ "from" ++ off ++ " t");
}

test "type names" {
    try expectColored("SELECT CAST(x AS integer), INTERVAL 3 DAY", kw ++ "SELECT" ++ off ++ " " ++ kw ++ "CAST" ++ off ++ "(x " ++ kw ++ "AS" ++ off ++ " " ++ ty ++ "integer" ++ off ++ "), " ++ ty ++ "INTERVAL" ++ off ++ " " ++ num ++ "3" ++ off ++ " DAY");
}

test "binary strings, decimals, block comments and quoted names" {
    try expectColored("SELECT X'0a', 1.5e3 /* c */ AS \"Select\"", kw ++ "SELECT" ++ off ++ " " ++ str ++ "X'0a'" ++ off ++ ", " ++ num ++ "1.5e3" ++ off ++ " " ++ com ++ "/* c */" ++ off ++ " " ++ kw ++ "AS" ++ off ++ " \"Select\"");
}

test "an unclosed string is colored to the end" {
    try expectColored("SELECT 'ab", kw ++ "SELECT" ++ off ++ " " ++ str ++ "'ab" ++ off ++ "\r");
}

test "a string over two lines" {
    try expectColored("SELECT 'a" ++ enter ++ "b';", str ++ "'a" ++ off ++ "\r\n" ++ shell.continuation_prompt ++ str ++ "b'" ++ off ++ ";");
}

test "an unreadable character" {
    try expectColored("SELECT # 1", kw ++ "SELECT" ++ off ++ " # " ++ num ++ "1" ++ off);
}

test "prompts and meta commands stay plain" {
    const help = try coloredScreen(".help", 80);
    defer testing.allocator.free(help);
    try testing.expect(contains(help, shell.prompt ++ ".help"));
    try testing.expect(!contains(help, kw));
    try testing.expect(!contains(help, off));
    try expectColored("SELECT 1 AS a;" ++ enter ++ ctrl_r ++ "as", "\r\x1b[J(search)'as': " ++ kw ++ "SELECT" ++ off ++ " " ++ num ++ "1" ++ off ++ " " ++ kw ++ "AS" ++ off ++ " a;");
    // The prompt itself is never inside a color.
    try expectColored("SELECT 1", "\r\x1b[J" ++ shell.prompt ++ kw ++ "SELECT");
}

test "a colored token across a wrapped row" {
    // The narrowest view is 13 columns (the prompt's 11 plus room for a
    // wide character), so the string wraps after `'a`.
    const got = try coloredScreen("'abc'", 12);
    defer testing.allocator.free(got);
    if (!contains(got, shell.prompt ++ str ++ "'a" ++ off ++ "\r\n" ++ str ++ "bc'" ++ off)) {
        std.debug.print("screen: {f}\n", .{std.zig.fmtString(got)});
        return error.TestUnexpectedResult;
    }
}

test "without colors the screen holds no color code" {
    const got = try screenOf("SELECT 'a', 1 -- c" ++ enter);
    defer testing.allocator.free(got);
    try testing.expect(!contains(got, off));
    try testing.expect(!contains(got, kw));
    try testing.expect(!contains(got, str));
}

test "what runs is the typed text" {
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    e.colors = true;
    var in: Reader = .fixed("SELECT 'x' AS a;" ++ enter);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var src: Source = .{ .editor = &e, .in = &in, .out = &out.writer };
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    _ = try shell.run(testing.allocator, &db, src.source(), .csv, &out.writer, &err.writer);
    try testing.expect(contains(out.written(), "a\nx\n"));
    try testing.expectEqual(1, e.history.items.len);
    try testing.expectEqualStrings("SELECT 'x' AS a;", e.history.items[0]);
}
