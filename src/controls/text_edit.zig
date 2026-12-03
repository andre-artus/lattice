//! The editing model behind TextBox: a UTF-8 buffer, a selection (anchor and caret, as byte
//! offsets), character and word movement, and undo/redo that groups typing into words.
//!
//! It knows nothing about layout or drawing; moves that need lines (Up, Down, Home, End)
//! are done by the TextBox through `moveTo`.

const std = @import("std");

pub const TextEdit = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    anchor: usize = 0,
    caret: usize = 0,
    multiline: bool = false,
    /// Longest text allowed, in code points.
    max_len: usize = std.math.maxInt(usize),
    undo_stack: std.ArrayList(Op) = .empty,
    redo_stack: std.ArrayList(Op) = .empty,
    /// The newest undo entry may absorb the next edit (typing a word, a run of Backspaces).
    merge: bool = false,

    pub const undo_limit = 500;

    pub const Kind = enum { typing, delete_back, delete_forward, other };

    pub const Selection = struct { anchor: usize, caret: usize };

    /// One undoable change: at `pos`, `removed` was replaced by `inserted`.
    pub const Op = struct {
        pos: usize,
        removed: []u8,
        inserted: []u8,
        before: Selection,
        after: Selection,
        kind: Kind,

        fn deinit(op: *Op, gpa: std.mem.Allocator) void {
            gpa.free(op.removed);
            gpa.free(op.inserted);
        }
    };

    pub const Options = struct {
        multiline: bool = false,
        max_len: ?usize = null,
    };

    pub fn init(gpa: std.mem.Allocator, opts: Options) TextEdit {
        return .{ .gpa = gpa, .multiline = opts.multiline, .max_len = opts.max_len orelse std.math.maxInt(usize) };
    }

    pub fn deinit(self: *TextEdit) void {
        self.clearHistory();
        self.undo_stack.deinit(self.gpa);
        self.redo_stack.deinit(self.gpa);
        self.buf.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn text(self: *const TextEdit) []const u8 {
        return self.buf.items;
    }

    pub fn selStart(self: *const TextEdit) usize {
        return @min(self.anchor, self.caret);
    }
    pub fn selEnd(self: *const TextEdit) usize {
        return @max(self.anchor, self.caret);
    }
    pub fn hasSelection(self: *const TextEdit) bool {
        return self.anchor != self.caret;
    }
    pub fn selectedText(self: *const TextEdit) []const u8 {
        return self.buf.items[self.selStart()..self.selEnd()];
    }

    /// Replaces the whole text (clears undo history); the caret goes to the end.
    pub fn setText(self: *TextEdit, s: []const u8) !void {
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.gpa);
        try self.sanitize(s, &clean);
        truncateCodepoints(&clean, self.max_len);
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(self.gpa, clean.items);
        self.clearHistory();
        self.anchor = self.buf.items.len;
        self.caret = self.buf.items.len;
    }

    pub fn clearHistory(self: *TextEdit) void {
        for (self.undo_stack.items) |*op| op.deinit(self.gpa);
        for (self.redo_stack.items) |*op| op.deinit(self.gpa);
        self.undo_stack.clearRetainingCapacity();
        self.redo_stack.clearRetainingCapacity();
        self.merge = false;
    }

    // ------------------------------------------------------------ selection and movement

    /// Sets the selection (offsets are clamped and snapped to code point starts).
    pub fn select(self: *TextEdit, anchor: usize, caret: usize) void {
        self.anchor = self.snap(anchor);
        self.caret = self.snap(caret);
        self.merge = false;
    }

    /// Moves the caret to `pos`; with `extend` the anchor stays (Shift held).
    pub fn moveTo(self: *TextEdit, pos: usize, extend: bool) void {
        self.select(if (extend) self.anchor else pos, pos);
    }

    pub fn selectAll(self: *TextEdit) void {
        self.select(0, self.buf.items.len);
    }

    /// Left arrow: by character or word; without Shift a selection collapses to its start.
    pub fn moveLeft(self: *TextEdit, extend: bool, word: bool) void {
        if (!extend and self.hasSelection() and !word) return self.moveTo(self.selStart(), false);
        const t = self.text();
        self.moveTo(if (word) prevWord(t, self.caret) else prevBoundary(t, self.caret), extend);
    }

    /// Right arrow: by character or word; without Shift a selection collapses to its end.
    pub fn moveRight(self: *TextEdit, extend: bool, word: bool) void {
        if (!extend and self.hasSelection() and !word) return self.moveTo(self.selEnd(), false);
        const t = self.text();
        self.moveTo(if (word) nextWord(t, self.caret) else nextBoundary(t, self.caret), extend);
    }

    /// Selects the word (or run of spaces or punctuation) at `pos`.
    pub fn selectWordAt(self: *TextEdit, pos: usize) void {
        const r = wordAt(self.text(), pos);
        self.select(r[0], r[1]);
    }

    fn snap(self: *const TextEdit, pos: usize) usize {
        const t = self.buf.items;
        var p = @min(pos, t.len);
        while (p > 0 and p < t.len and isContinuation(t[p])) p -= 1;
        return p;
    }

    // ------------------------------------------------------------ editing

    /// Types `s` over the selection. Returns whether the text changed.
    pub fn insert(self: *TextEdit, s: []const u8) !bool {
        return self.replace(self.selStart(), self.selEnd(), s, .typing);
    }

    /// Pastes `s` over the selection (one undo step).
    pub fn paste(self: *TextEdit, s: []const u8) !bool {
        return self.replace(self.selStart(), self.selEnd(), s, .other);
    }

    /// Backspace: the selection, or the character (word) before the caret.
    pub fn backspace(self: *TextEdit, word: bool) !bool {
        if (self.hasSelection()) return self.replace(self.selStart(), self.selEnd(), "", .other);
        const t = self.text();
        const from = if (word) prevWord(t, self.caret) else prevBoundary(t, self.caret);
        return self.replace(from, self.caret, "", .delete_back);
    }

    /// Delete: the selection, or the character (word) after the caret.
    pub fn deleteForward(self: *TextEdit, word: bool) !bool {
        if (self.hasSelection()) return self.replace(self.selStart(), self.selEnd(), "", .other);
        const t = self.text();
        const to = if (word) nextWord(t, self.caret) else nextBoundary(t, self.caret);
        return self.replace(self.caret, to, "", .delete_forward);
    }

    /// Replaces bytes `start..end` with `s` (cleaned up and cut to the length limit); the
    /// caret lands after the inserted text. Returns whether the text changed.
    pub fn replace(self: *TextEdit, start_: usize, end_: usize, s: []const u8, kind: Kind) !bool {
        const start = self.snap(@min(start_, end_));
        const end = self.snap(@max(start_, end_));
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.gpa);
        try self.sanitize(s, &clean);
        const kept = countCodepoints(self.buf.items) - countCodepoints(self.buf.items[start..end]);
        truncateCodepoints(&clean, if (kept >= self.max_len) 0 else self.max_len - kept);
        if (start == end and clean.items.len == 0) return false;

        const before: Selection = .{ .anchor = self.anchor, .caret = self.caret };
        const removed = try self.gpa.dupe(u8, self.buf.items[start..end]);
        errdefer self.gpa.free(removed);
        const inserted = try self.gpa.dupe(u8, clean.items);
        errdefer self.gpa.free(inserted);
        try self.undo_stack.ensureUnusedCapacity(self.gpa, 1);
        try self.buf.replaceRange(self.gpa, start, end - start, clean.items);
        self.anchor = start + clean.items.len;
        self.caret = self.anchor;

        for (self.redo_stack.items) |*op| op.deinit(self.gpa);
        self.redo_stack.clearRetainingCapacity();
        var op: Op = .{
            .pos = start,
            .removed = removed,
            .inserted = inserted,
            .before = before,
            .after = .{ .anchor = self.anchor, .caret = self.caret },
            .kind = kind,
        };
        if (!self.mergeInto(&op)) {
            if (self.undo_stack.items.len == undo_limit) {
                var oldest = self.undo_stack.orderedRemove(0);
                oldest.deinit(self.gpa);
            }
            self.undo_stack.appendAssumeCapacity(op);
        }
        self.merge = kind != .other;
        return true;
    }

    /// Folds `op` into the newest undo entry when they continue each other; frees `op`'s
    /// buffers and returns true if it did.
    fn mergeInto(self: *TextEdit, op: *Op) bool {
        if (!self.merge or self.undo_stack.items.len == 0) return false;
        const last = &self.undo_stack.items[self.undo_stack.items.len - 1];
        if (last.kind != op.kind) return false;
        const joined: ?[]u8 = switch (op.kind) {
            .typing => blk: {
                if (op.removed.len != 0 or op.pos != last.pos + last.inserted.len) return false;
                // A new word starts a new undo step.
                if (last.inserted.len > 0 and isSpaceByte(last.inserted[last.inserted.len - 1]) and op.inserted.len > 0 and !isSpaceByte(op.inserted[0])) return false;
                break :blk std.mem.concat(self.gpa, u8, &.{ last.inserted, op.inserted }) catch null;
            },
            .delete_back => blk: {
                if (op.inserted.len != 0 or op.pos + op.removed.len != last.pos) return false;
                break :blk std.mem.concat(self.gpa, u8, &.{ op.removed, last.removed }) catch null;
            },
            .delete_forward => blk: {
                if (op.inserted.len != 0 or op.pos != last.pos) return false;
                break :blk std.mem.concat(self.gpa, u8, &.{ last.removed, op.removed }) catch null;
            },
            .other => return false,
        };
        const j = joined orelse return false;
        switch (op.kind) {
            .typing => {
                self.gpa.free(last.inserted);
                last.inserted = j;
            },
            .delete_back => {
                self.gpa.free(last.removed);
                last.removed = j;
                last.pos = op.pos;
            },
            else => {
                self.gpa.free(last.removed);
                last.removed = j;
            },
        }
        last.after = op.after;
        op.deinit(self.gpa);
        return true;
    }

    pub fn canUndo(self: *const TextEdit) bool {
        return self.undo_stack.items.len > 0;
    }
    pub fn canRedo(self: *const TextEdit) bool {
        return self.redo_stack.items.len > 0;
    }

    /// Reverts the newest change. Returns whether there was one.
    pub fn undo(self: *TextEdit) !bool {
        if (self.undo_stack.items.len == 0) return false;
        try self.redo_stack.ensureUnusedCapacity(self.gpa, 1);
        const op = self.undo_stack.items[self.undo_stack.items.len - 1];
        try self.buf.replaceRange(self.gpa, op.pos, op.inserted.len, op.removed);
        _ = self.undo_stack.pop();
        self.redo_stack.appendAssumeCapacity(op);
        self.anchor = op.before.anchor;
        self.caret = op.before.caret;
        self.merge = false;
        return true;
    }

    /// Re-applies the newest undone change. Returns whether there was one.
    pub fn redo(self: *TextEdit) !bool {
        if (self.redo_stack.items.len == 0) return false;
        try self.undo_stack.ensureUnusedCapacity(self.gpa, 1);
        const op = self.redo_stack.items[self.redo_stack.items.len - 1];
        try self.buf.replaceRange(self.gpa, op.pos, op.removed.len, op.inserted);
        _ = self.redo_stack.pop();
        self.undo_stack.appendAssumeCapacity(op);
        self.anchor = op.after.anchor;
        self.caret = op.after.caret;
        self.merge = false;
        return true;
    }

    /// Drops carriage returns and other control characters (tabs stay); a single-line field
    /// keeps only the first line.
    fn sanitize(self: *const TextEdit, s: []const u8, out: *std.ArrayList(u8)) !void {
        try out.ensureTotalCapacity(self.gpa, s.len);
        for (s, 0..) |c, i| {
            if (c == '\r') {
                // CR LF and lone CR both mean a line break.
                if (i + 1 < s.len and s[i + 1] == '\n') continue;
                if (!self.multiline) break;
                out.appendAssumeCapacity('\n');
            } else if (c == '\n') {
                if (!self.multiline) break;
                out.appendAssumeCapacity('\n');
            } else if (c < 0x20 and c != '\t' or c == 0x7F) {
                continue;
            } else out.appendAssumeCapacity(c);
        }
        // Invalid UTF-8 would confuse every offset computation: replace it.
        if (!std.unicode.utf8ValidateSlice(out.items)) {
            const copy = try self.gpa.dupe(u8, out.items);
            defer self.gpa.free(copy);
            out.clearRetainingCapacity();
            var i: usize = 0;
            while (i < copy.len) {
                const n = std.unicode.utf8ByteSequenceLength(copy[i]) catch 0;
                if (n > 0 and i + n <= copy.len and std.unicode.utf8ValidateSlice(copy[i .. i + n])) {
                    try out.appendSlice(self.gpa, copy[i .. i + n]);
                    i += n;
                } else {
                    try out.appendSlice(self.gpa, "\u{FFFD}");
                    i += 1;
                }
            }
        }
    }
};

// ---------------------------------------------------------------- text boundaries

fn isContinuation(b: u8) bool {
    return b & 0xC0 == 0x80;
}

fn isSpaceByte(b: u8) bool {
    return b == ' ' or b == '\t';
}

const Cp = struct { cp: u21, len: usize };

/// The code point starting at byte `i`.
fn cpAt(t: []const u8, i: usize) Cp {
    const n = std.unicode.utf8ByteSequenceLength(t[i]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (i + n > t.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(t[i .. i + n]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// The start of the code point before byte `i`.
fn cpStartBefore(t: []const u8, i: usize) usize {
    var j = i;
    while (j > 0) {
        j -= 1;
        if (!isContinuation(t[j])) return j;
    }
    return 0;
}

/// Combining marks, variation selectors, emoji modifiers and tags: they stick to the
/// character before them.
fn isExtend(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F,
        0x0483...0x0489,
        0x0591...0x05BD,
        0x0610...0x061A,
        0x064B...0x065F,
        0x0900...0x0903,
        0x093A...0x094F,
        0x1AB0...0x1AFF,
        0x1DC0...0x1DFF,
        0x200C,
        0x20D0...0x20FF,
        0xFE00...0xFE0F,
        0xFE20...0xFE2F,
        0x1F3FB...0x1F3FF,
        0xE0020...0xE007F,
        0xE0100...0xE01EF,
        => true,
        else => false,
    };
}

fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

/// The end of the user-perceived character starting at `i` (a base character with its
/// combining marks, an emoji ZWJ sequence, a flag).
pub fn nextBoundary(t: []const u8, i: usize) usize {
    if (i >= t.len) return t.len;
    const first = cpAt(t, i);
    var j = i + first.len;
    if (first.cp == '\n') return j;
    if (isRegionalIndicator(first.cp) and j < t.len and isRegionalIndicator(cpAt(t, j).cp)) {
        j += cpAt(t, j).len;
    }
    var prev = first.cp;
    while (j < t.len) {
        const c = cpAt(t, j);
        if (isExtend(c.cp) or c.cp == 0x200D or (prev == 0x200D and c.cp != '\n')) {
            j += c.len;
            prev = c.cp;
        } else break;
    }
    return j;
}

/// The start of the user-perceived character ending at `i`.
pub fn prevBoundary(t: []const u8, i: usize) usize {
    if (i == 0) return 0;
    // Walk forward from a little way back; clusters longer than this are vanishingly rare.
    var start = i;
    var n: usize = 0;
    while (start > 0 and n < 32) : (n += 1) start = cpStartBefore(t, start);
    var last = start;
    var p = start;
    while (p < i) {
        last = p;
        p = nextBoundary(t, p);
    }
    return last;
}

const Class = enum { space, newline, word, punct };

fn classOf(cp: u21) Class {
    return switch (cp) {
        '\n' => .newline,
        ' ', '\t', 0xA0, 0x3000 => .space,
        '0'...'9', 'a'...'z', 'A'...'Z', '_' => .word,
        0...8, 0x0B...0x1F, '!'...'/', ':'...'@', '['...'^', '`', '{'...'~', 0x7F => .punct,
        0x2000...0x206F, 0x3001...0x303F, 0xFF01...0xFF0F => .punct,
        else => .word,
    };
}

/// Ctrl+Right: past the current word (or punctuation run) and the spaces after it. A line
/// break is a stop of its own.
pub fn nextWord(t: []const u8, i: usize) usize {
    if (i >= t.len) return t.len;
    var j = i;
    const c0 = classOf(cpAt(t, j).cp);
    if (c0 == .newline) return j + 1;
    if (c0 != .space) {
        while (j < t.len and classOf(cpAt(t, j).cp) == c0) j = nextBoundary(t, j);
    }
    while (j < t.len and classOf(cpAt(t, j).cp) == .space) j = nextBoundary(t, j);
    return j;
}

/// Ctrl+Left: back over spaces, then to the start of the word (or punctuation run) before.
pub fn prevWord(t: []const u8, i: usize) usize {
    var j = @min(i, t.len);
    while (j > 0) {
        const p = prevBoundary(t, j);
        if (classOf(cpAt(t, p).cp) != .space) break;
        j = p;
    }
    if (j == 0) return 0;
    const p0 = prevBoundary(t, j);
    const c0 = classOf(cpAt(t, p0).cp);
    if (c0 == .newline) return p0;
    j = p0;
    while (j > 0) {
        const p = prevBoundary(t, j);
        if (classOf(cpAt(t, p).cp) != c0) break;
        j = p;
    }
    return j;
}

/// The run of same-class characters around `i` (what a double click selects).
pub fn wordAt(t: []const u8, i: usize) [2]usize {
    if (t.len == 0) return .{ 0, 0 };
    var at = @min(i, t.len);
    if (at == t.len or (cpAt(t, at).cp == '\n' and at > 0)) at = prevBoundary(t, at);
    const c = classOf(cpAt(t, at).cp);
    if (c == .newline) return .{ at, at };
    var s = at;
    while (s > 0) {
        const p = prevBoundary(t, s);
        if (classOf(cpAt(t, p).cp) != c) break;
        s = p;
    }
    var e = nextBoundary(t, at);
    while (e < t.len and classOf(cpAt(t, e).cp) == c) e = nextBoundary(t, e);
    return .{ s, e };
}

pub fn countCodepoints(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if (!isContinuation(b)) n += 1;
    }
    return n;
}

fn truncateCodepoints(list: *std.ArrayList(u8), max: usize) void {
    var n: usize = 0;
    for (list.items, 0..) |b, i| {
        if (!isContinuation(b)) {
            if (n == max) {
                list.shrinkRetainingCapacity(i);
                return;
            }
            n += 1;
        }
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "typing, selection and deletion" {
    var e: TextEdit = .init(testing.allocator, .{});
    defer e.deinit();
    _ = try e.insert("hello");
    _ = try e.insert(" ");
    _ = try e.insert("world");
    try testing.expectEqualStrings("hello world", e.text());
    try testing.expectEqual(11, e.caret);
    e.moveLeft(true, true); // Ctrl+Shift+Left selects "world"
    try testing.expectEqualStrings("world", e.selectedText());
    _ = try e.insert("there");
    try testing.expectEqualStrings("hello there", e.text());
    _ = try e.backspace(true); // Ctrl+Backspace
    try testing.expectEqualStrings("hello ", e.text());
    e.moveTo(0, false);
    _ = try e.deleteForward(false);
    try testing.expectEqualStrings("ello ", e.text());
    e.selectAll();
    _ = try e.backspace(false);
    try testing.expectEqualStrings("", e.text());
}

test "undo groups typing by word, redo replays" {
    var e: TextEdit = .init(testing.allocator, .{});
    defer e.deinit();
    for ("one two") |c| _ = try e.insert(&.{c});
    try testing.expectEqual(2, e.undo_stack.items.len); // "one " and "two"
    _ = try e.undo();
    try testing.expectEqualStrings("one ", e.text());
    _ = try e.undo();
    try testing.expectEqualStrings("", e.text());
    try testing.expect(!try e.undo());
    _ = try e.redo();
    _ = try e.redo();
    try testing.expectEqualStrings("one two", e.text());
    try testing.expectEqual(7, e.caret);

    // A run of Backspaces is one step; moving the caret starts a new one.
    _ = try e.backspace(false);
    _ = try e.backspace(false);
    try testing.expectEqualStrings("one t", e.text());
    e.moveTo(0, false);
    _ = try e.deleteForward(false);
    _ = try e.undo();
    try testing.expectEqualStrings("one t", e.text());
    _ = try e.undo();
    try testing.expectEqualStrings("one two", e.text());
    // A new edit clears redo.
    _ = try e.insert("!");
    try testing.expect(!e.canRedo());
}

test "single-line paste keeps the first line; length limit; control characters" {
    var e: TextEdit = .init(testing.allocator, .{ .max_len = 6 });
    defer e.deinit();
    _ = try e.paste("ab\x01c\r\nsecond line");
    try testing.expectEqualStrings("abc", e.text());
    _ = try e.paste("défghij");
    try testing.expectEqualStrings("abcdéf", e.text()); // 6 code points
    try testing.expect(!try e.insert("x")); // full

    var m: TextEdit = .init(testing.allocator, .{ .multiline = true });
    defer m.deinit();
    _ = try m.paste("a\r\nb\rc\n");
    try testing.expectEqualStrings("a\nb\nc\n", m.text());
}

test "clusters: combining marks, emoji sequences, flags" {
    const t = "e\u{301}x👍🏽y👩‍👩‍👧z🇿🇦";
    // é (decomposed) is one character.
    try testing.expectEqual(3, nextBoundary(t, 0));
    try testing.expectEqual(0, prevBoundary(t, 3));
    // thumbs up + skin tone (4 + 4 bytes)
    try testing.expectEqual(12, nextBoundary(t, 4));
    // family: woman ZWJ woman ZWJ girl (4+3+4+3+4)
    try testing.expectEqual(31, nextBoundary(t, 13));
    try testing.expectEqual(13, prevBoundary(t, 31));
    // flag: two regional indicators
    try testing.expectEqual(t.len, nextBoundary(t, 32));
    try testing.expectEqual(32, prevBoundary(t, t.len));

    var e: TextEdit = .init(testing.allocator, .{});
    defer e.deinit();
    try e.setText(t);
    _ = try e.backspace(false);
    try testing.expectEqualStrings("e\u{301}x👍🏽y👩‍👩‍👧z", e.text());
}

test "word movement and double-click words" {
    const t = "foo.bar  baz\nqux";
    try testing.expectEqual(3, nextWord(t, 0));
    try testing.expectEqual(4, nextWord(t, 3));
    try testing.expectEqual(9, nextWord(t, 4));
    try testing.expectEqual(12, nextWord(t, 9));
    try testing.expectEqual(13, nextWord(t, 12)); // the line break
    try testing.expectEqual(9, prevWord(t, 12));
    try testing.expectEqual(4, prevWord(t, 9));
    try testing.expectEqual(12, prevWord(t, 13));
    try testing.expectEqual([2]usize{ 4, 7 }, wordAt(t, 5));
    try testing.expectEqual([2]usize{ 7, 9 }, wordAt(t, 8));
    try testing.expectEqual([2]usize{ 13, 16 }, wordAt(t, 16));
}
