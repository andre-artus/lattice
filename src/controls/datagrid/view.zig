//! The rows a DataGrid shows, in the order it shows them: a permutation of the source's
//! rows, optionally grouped by one field. Unsorted and ungrouped, the view is the identity
//! and costs no memory; otherwise it is one u32 per row (plus one entry per group).
//!
//! Sorting reads every sort column out of the source once (numbers as doubles, text copied
//! into one buffer), then sorts row indices against those arrays, so the source is never
//! called from inside the comparison. Ties keep the source order.
//!
//! Grouped, the group field is the most significant sort key, and each run of equal values
//! becomes a group: a header row followed (when expanded) by its rows. Which groups are
//! collapsed is remembered by value, so re-sorting keeps it.

const std = @import("std");
const src_mod = @import("source.zig");
const DataSource = src_mod.DataSource;
const CellValue = src_mod.CellValue;
const Date = src_mod.Date;

pub const SortDirection = enum {
    ascending,
    descending,

    pub fn flipped(d: SortDirection) SortDirection {
        return if (d == .ascending) .descending else .ascending;
    }
};

pub const SortKey = struct {
    field: usize,
    direction: SortDirection = .ascending,
};

/// What a view row shows.
pub const Entry = union(enum) {
    /// A data row: its source row.
    row: usize,
    /// A group header: the group's index.
    group: usize,
};

pub const Group = struct {
    /// Its rows: `order[start..][0..count]`.
    start: u32,
    count: u32,
    /// Identifies the group's value across rebuilds.
    key: u64,
    expanded: bool = true,
    /// The view row of its header.
    view_row: usize = 0,
};

pub const View = struct {
    /// View position → source row (data rows only). Empty: the identity.
    order: std.ArrayList(u32) = .empty,
    /// Most significant first.
    keys: std.ArrayList(SortKey) = .empty,
    /// Rows in the view: data rows, plus group headers when grouped.
    len: usize = 0,
    /// The source's row count at the last rebuild.
    source_len: usize = 0,
    group_field: ?usize = null,
    groups: std.ArrayList(Group) = .empty,
    /// Keys of collapsed groups.
    collapsed: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub const max_keys = 8;

    pub fn deinit(self: *View, gpa: std.mem.Allocator) void {
        self.order.deinit(gpa);
        self.keys.deinit(gpa);
        self.groups.deinit(gpa);
        self.collapsed.deinit(gpa);
    }

    pub fn isSorted(self: *const View) bool {
        return self.keys.items.len > 0;
    }

    pub fn isGrouped(self: *const View) bool {
        return self.group_field != null;
    }

    /// What view row `view_row` shows.
    pub fn entry(self: *const View, view_row: usize) Entry {
        if (self.group_field == null) return .{ .row = self.dataRow(view_row) };
        const gi = self.groupOf(view_row);
        const g = self.groups.items[gi];
        if (view_row == g.view_row) return .{ .group = gi };
        return .{ .row = self.dataRow(g.start + (view_row - g.view_row - 1)) };
    }

    /// The source row shown at `view_row` (null: a group header).
    pub fn sourceRow(self: *const View, view_row: usize) ?usize {
        return switch (self.entry(view_row)) {
            .row => |r| r,
            .group => null,
        };
    }

    fn dataRow(self: *const View, pos: usize) usize {
        return if (self.order.items.len == 0) pos else self.order.items[pos];
    }

    /// The group whose header or rows hold `view_row`.
    fn groupOf(self: *const View, view_row: usize) usize {
        const items = self.groups.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (items[mid].view_row <= view_row) lo = mid else hi = mid;
        }
        return lo;
    }

    /// Where `source_row` is shown (its group's header if the group is collapsed; a linear
    /// search when sorted).
    pub fn viewRow(self: *const View, source_row: usize) ?usize {
        if (source_row >= self.source_len) return null;
        const pos: usize = if (self.order.items.len == 0) source_row else blk: {
            for (self.order.items, 0..) |r, i| if (r == source_row) break :blk i;
            return null;
        };
        if (self.group_field == null) return pos;
        // The group holding position `pos`.
        const items = self.groups.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (items[mid].start <= pos) lo = mid else hi = mid;
        }
        const g = items[lo];
        return if (g.expanded) g.view_row + 1 + (pos - g.start) else g.view_row;
    }

    /// The position of `field` among the sort keys.
    pub fn keyIndex(self: *const View, field: usize) ?usize {
        for (self.keys.items, 0..) |k, i| if (k.field == field) return i;
        return null;
    }

    /// Expands or collapses group `gi`.
    pub fn setExpanded(self: *View, gpa: std.mem.Allocator, gi: usize, expanded: bool) void {
        const g = &self.groups.items[gi];
        if (g.expanded == expanded) return;
        if (expanded) {
            _ = self.collapsed.remove(g.key);
        } else {
            self.collapsed.put(gpa, g.key, {}) catch return;
        }
        g.expanded = expanded;
        self.layoutGroups();
    }

    /// Expands or collapses every group.
    pub fn setAllExpanded(self: *View, gpa: std.mem.Allocator, expanded: bool) void {
        for (self.groups.items) |*g| {
            if (expanded) {
                _ = self.collapsed.remove(g.key);
            } else {
                self.collapsed.put(gpa, g.key, {}) catch continue;
            }
            g.expanded = expanded;
        }
        self.layoutGroups();
    }

    fn layoutGroups(self: *View) void {
        var v: usize = 0;
        for (self.groups.items) |*g| {
            g.view_row = v;
            v += 1 + (if (g.expanded) @as(usize, g.count) else 0);
        }
        self.len = v;
    }

    /// Groups by `field` (null: no groups). Forgets which groups were collapsed.
    pub fn setGroupField(self: *View, gpa: std.mem.Allocator, field: ?usize) void {
        if (self.group_field == field) return;
        self.group_field = field;
        self.collapsed.clearAndFree(gpa);
    }

    /// Re-reads the row count, re-sorts and regroups. On failure the view is left unsorted
    /// and ungrouped (the settings are kept, so a later rebuild can try again).
    pub fn rebuild(self: *View, gpa: std.mem.Allocator, source: DataSource) !void {
        const n = source.rowCount();
        self.source_len = n;
        self.len = n;
        self.groups.clearRetainingCapacity();
        errdefer {
            self.order.clearAndFree(gpa);
            self.groups.clearRetainingCapacity();
            self.len = n;
        }

        // The effective keys: the group field first (in the direction of its own sort key,
        // if it has one), then the sort keys.
        var keys: [max_keys + 1]SortKey = undefined;
        var nk: usize = 0;
        if (self.group_field) |gf| {
            const dir = if (self.keyIndex(gf)) |k| self.keys.items[k].direction else .ascending;
            keys[0] = .{ .field = gf, .direction = dir };
            nk = 1;
        }
        for (self.keys.items) |k| {
            if (nk == keys.len) break;
            if (self.group_field != null and k.field == self.group_field.?) continue;
            keys[nk] = k;
            nk += 1;
        }
        if (nk == 0 or n == 0) {
            self.order.clearAndFree(gpa);
            return;
        }
        if (n > std.math.maxInt(u32)) return error.TooManyRows;
        try self.order.resize(gpa, n);
        for (self.order.items, 0..) |*o, i| o.* = @intCast(i);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var columns: [max_keys + 1]Column = undefined;
        var scratch: [DataSource.scratch_len]u8 = undefined;
        for (keys[0..nk], 0..) |k, ki| {
            const vals = try arena.alloc(Val, n);
            var text: std.ArrayList(u8) = .empty;
            for (vals, 0..) |*v, row| {
                const cv = source.cell(row, k.field, &scratch);
                v.* = .{ .num = 0, .off = 0, .len = 0, .rank = cv.rank(), .is_int = false };
                switch (cv) {
                    .none => {},
                    .boolean => |b| v.num = if (b) 1 else 0,
                    .float => |f| v.num = f,
                    .int => |i| {
                        // Integers that a double can't hold exactly keep their bits.
                        v.is_int = true;
                        v.num = @bitCast(i);
                    },
                    .date, .time => {
                        v.is_int = true;
                        v.num = @bitCast(cv.ordinal().?);
                    },
                    .text => |s| {
                        const len = @min(s.len, std.math.maxInt(u24));
                        if (text.items.len + len > std.math.maxInt(u32)) return error.TooMuchText;
                        v.off = @intCast(text.items.len);
                        v.len = @intCast(len);
                        try text.appendSlice(arena, s[0..len]);
                    },
                }
            }
            columns[ki] = .{ .vals = vals, .text = text.items, .descending = k.direction == .descending };
        }
        // Columns with few distinct values (relative to the rows) get dense ranks, and as many
        // leading ranked columns as fit are n_packed into one u64 per row. Then the sort runs
        // over contiguous (prefix, row) pairs and only ties read the columns again.
        var coded: [max_keys + 1]?Coded = @splat(null);
        for (columns[0..nk], 0..) |c, ki| coded[ki] = try denseRanks(arena, c);
        var n_packed: usize = 0;
        var used: u32 = 0;
        while (n_packed < nk) : (n_packed += 1) {
            const cd = coded[n_packed] orelse break;
            if (used + cd.width > 64) break;
            used += cd.width;
        }
        const ctx: Ctx = .{ .columns = columns[0..nk], .coded = coded[0..nk], .skip = n_packed };
        const entries = try arena.alloc(SortEntry, n);
        for (entries, 0..) |*e, row| {
            var p: u64 = 0;
            if (n_packed == 0) {
                p = prefixOf(columns[0], columns[0].vals[row]);
            } else for (columns[0..n_packed], coded[0..n_packed]) |c, cd| {
                const code = if (c.descending) cd.?.max - cd.?.codes[row] else cd.?.codes[row];
                p = std.math.shl(u64, p, cd.?.width) | code;
            }
            e.* = .{ .prefix = p, .row = @intCast(row) };
        }
        if (n_packed == nk and used <= 32) {
            // Every key is in the prefix: a stable radix sort over its bits (rows start in
            // source order, so ties stay in row order, as `entryLess` would put them).
            try radixSort(arena, entries, used);
        } else {
            std.sort.pdq(SortEntry, entries, ctx, Ctx.entryLess);
        }
        for (self.order.items, entries) |*o, e| o.* = e.row;

        if (self.group_field == null) return;
        // Runs of equal group values.
        const gc = columns[0];
        var start: usize = 0;
        while (start < n) {
            const first = gc.vals[self.order.items[start]];
            var end = start + 1;
            while (end < n and Ctx.compare(gc, first, gc.vals[self.order.items[end]]) == .eq) end += 1;
            const key = groupKey(gc, first);
            try self.groups.append(gpa, .{
                .start = @intCast(start),
                .count = @intCast(end - start),
                .key = key,
                .expanded = !self.collapsed.contains(key),
            });
            start = end;
        }
        self.layoutGroups();
    }

    /// Sorts by `field` alone (null: unsorted).
    pub fn setSingle(self: *View, gpa: std.mem.Allocator, key: ?SortKey) !void {
        self.keys.clearRetainingCapacity();
        if (key) |k| try self.keys.append(gpa, k);
    }

    /// What a header click does. Alone: ascending → descending → unsorted on the same column,
    /// ascending on another. With `add` (Shift): the column joins the keys, or flips, or
    /// (from descending) leaves them.
    pub fn cycle(self: *View, gpa: std.mem.Allocator, field: usize, add: bool) !void {
        const at = self.keyIndex(field);
        if (!add) {
            const only = self.keys.items.len == 1 and at != null;
            if (only and self.keys.items[0].direction == .ascending) {
                self.keys.items[0].direction = .descending;
            } else if (only) {
                self.keys.clearRetainingCapacity();
            } else {
                try self.setSingle(gpa, .{ .field = field });
            }
            return;
        }
        if (at) |i| {
            if (self.keys.items[i].direction == .ascending) {
                self.keys.items[i].direction = .descending;
            } else {
                _ = self.keys.orderedRemove(i);
            }
        } else if (self.keys.items.len < max_keys) {
            try self.keys.append(gpa, .{ .field = field });
        }
    }
};

/// One extracted sort value (16 bytes).
const Val = struct {
    /// The number (or the i64's bits when `is_int`).
    num: f64,
    off: u32,
    len: u24,
    rank: u8,
    is_int: bool,
};

const Column = struct {
    vals: []const Val,
    text: []const u8,
    descending: bool,
};

fn groupKey(c: Column, v: Val) u64 {
    var h: std.hash.Wyhash = .init(v.rank);
    switch (v.rank) {
        0 => {},
        CellValue.text_rank => h.update(c.text[v.off..][0..v.len]),
        else => {
            const x: f64 = if (v.is_int) @floatFromInt(@as(i64, @bitCast(v.num))) else v.num;
            h.update(std.mem.asBytes(&x));
        },
    }
    return h.final();
}

const SortEntry = struct {
    prefix: u64,
    row: u32,
};

/// A key whose order agrees with `Ctx.compare` (and the column's direction) wherever two
/// keys differ; equal keys may still compare unequal in full.
fn prefixOf(c: Column, v: Val) u64 {
    const rank: u64 = @as(u64, v.rank) << 61;
    const body: u64 = switch (v.rank) {
        0 => 0,
        CellValue.text_rank => blk: {
            // The first 7 bytes, lower-cased (orderText compares case-insensitively first).
            var k: u64 = 0;
            const t = c.text[v.off..][0..v.len];
            for (0..7) |i| k = (k << 8) | (if (i < t.len) std.ascii.toLower(t[i]) else 0);
            break :blk k << 5;
        },
        else => blk: {
            // Ints go through f64 too: rounding is monotonic, so order is never reversed.
            var x = Ctx.asFloat(v);
            if (x == 0) x = 0; // -0 == +0
            const bits: u64 = if (std.math.isNan(x))
                std.math.maxInt(u64)
            else blk2: {
                const u: u64 = @bitCast(x);
                break :blk2 if (u >> 63 == 1) ~u else u | (1 << 63);
            };
            break :blk bits >> 3;
        },
    };
    const p = rank | body;
    return if (c.descending) ~p else p;
}

/// LSD radix sort by `prefix` (its low `bits` bits), 8 bits a pass; stable.
fn radixSort(arena: std.mem.Allocator, entries: []SortEntry, bits: u32) !void {
    if (bits == 0) return;
    var src = entries;
    var dst = try arena.alloc(SortEntry, entries.len);
    var shift: u6 = 0;
    while (shift < bits) : (shift += 8) {
        var count: [257]usize = @splat(0);
        for (src) |e| count[@as(usize, @as(u8, @truncate(e.prefix >> shift))) + 1] += 1;
        for (1..257) |i| count[i] += count[i - 1];
        for (src) |e| {
            const d: u8 = @truncate(e.prefix >> shift);
            dst[count[d]] = e;
            count[d] += 1;
        }
        std.mem.swap([]SortEntry, &src, &dst);
    }
    if (src.ptr != entries.ptr) @memcpy(entries, src);
}

/// A column's values replaced by their dense rank (0 = smallest, equal values share one).
const Coded = struct {
    codes: []u32,
    /// The largest rank.
    max: u32,
    /// Bits that hold `max`.
    width: u32,
};

const ValKey = struct {
    text: []const u8,
    pub fn hash(self: ValKey, v: Val) u64 {
        var h: std.hash.Wyhash = .init(v.rank);
        switch (v.rank) {
            0 => {},
            CellValue.text_rank => h.update(self.text[v.off..][0..v.len]),
            else => {
                var x = Ctx.asFloat(v);
                if (x == 0) x = 0; // -0 == +0
                h.update(std.mem.asBytes(&x));
            },
        }
        return h.final();
    }
    pub fn eql(self: ValKey, a: Val, b: Val) bool {
        return Ctx.compare(.{ .vals = &.{}, .text = self.text, .descending = false }, a, b) == .eq;
    }
};

/// Dense ranks for `c`, or null when it has too many distinct values for ranking to pay:
/// more than a quarter of the rows for text, a thirty-second for numbers (whose prefix
/// already orders them well).
fn denseRanks(arena: std.mem.Allocator, c: Column) !?Coded {
    const n = c.vals.len;
    const limit = @max(if (c.text.len > 0) n / 4 else n / 32, 64);
    const key: ValKey = .{ .text = c.text };
    var map: std.HashMapUnmanaged(Val, u32, ValKey, 80) = .empty;
    const codes = try arena.alloc(u32, n);
    for (c.vals, codes) |v, *code| {
        const gop = try map.getOrPutContext(arena, v, key);
        if (!gop.found_existing) {
            if (map.count() > limit) return null;
            gop.value_ptr.* = map.count() - 1;
        }
        code.* = gop.value_ptr.*;
    }
    // Sort the distinct values; id → rank.
    const d = map.count();
    const uniq = try arena.alloc(Val, d);
    var it = map.iterator();
    while (it.next()) |e| uniq[e.value_ptr.*] = e.key_ptr.*;
    const by_value = try arena.alloc(u32, d);
    for (by_value, 0..) |*b, i| b.* = @intCast(i);
    const U = struct {
        c: Column,
        uniq: []const Val,
        fn less(u: @This(), a: u32, b: u32) bool {
            return Ctx.compare(u.c, u.uniq[a], u.uniq[b]) == .lt;
        }
    };
    std.sort.pdq(u32, by_value, U{ .c = c, .uniq = uniq }, U.less);
    const rank_of = try arena.alloc(u32, d);
    for (by_value, 0..) |id, r| rank_of[id] = @intCast(r);
    for (codes) |*code| code.* = rank_of[code.*];
    const max: u32 = @intCast(d - 1);
    return .{ .codes = codes, .max = max, .width = if (max == 0) 0 else 32 - @clz(max) };
}

const Ctx = struct {
    columns: []const Column,
    coded: []const ?Coded = &.{},
    /// Leading columns already decided by the prefix.
    skip: usize = 0,

    fn entryLess(ctx: Ctx, a: SortEntry, b: SortEntry) bool {
        if (a.prefix != b.prefix) return a.prefix < b.prefix;
        for (ctx.columns[ctx.skip..], ctx.coded[ctx.skip..]) |c, cd| {
            var o = if (cd) |x| std.math.order(x.codes[a.row], x.codes[b.row]) else compare(c, c.vals[a.row], c.vals[b.row]);
            if (c.descending) o = o.invert();
            if (o != .eq) return o == .lt;
        }
        return a.row < b.row;
    }

    fn lessThan(ctx: Ctx, a: u32, b: u32) bool {
        for (ctx.columns) |c| {
            var o = compare(c, c.vals[a], c.vals[b]);
            if (c.descending) o = o.invert();
            if (o != .eq) return o == .lt;
        }
        return a < b;
    }

    fn compare(c: Column, x: Val, y: Val) std.math.Order {
        if (x.rank != y.rank) return std.math.order(x.rank, y.rank);
        return switch (x.rank) {
            0 => .eq,
            CellValue.text_rank => src_mod.orderText(c.text[x.off..][0..x.len], c.text[y.off..][0..y.len]),
            else => {
                if (x.is_int and y.is_int) return std.math.order(@as(i64, @bitCast(x.num)), @as(i64, @bitCast(y.num)));
                return src_mod.orderFloat(asFloat(x), asFloat(y));
            },
        };
    }

    fn asFloat(v: Val) f64 {
        return if (v.is_int) @floatFromInt(@as(i64, @bitCast(v.num))) else v.num;
    }
};

// ---------------------------------------------------------------- tests

const TestRows = struct {
    names: []const []const u8,
    ages: []const ?i64,

    pub fn rowCount(self: *TestRows) usize {
        return self.names.len;
    }
    pub fn cell(self: *TestRows, row: usize, field: usize, _: []u8) CellValue {
        return switch (field) {
            0 => .{ .text = self.names[row] },
            else => if (self.ages[row]) |a| .{ .int = a } else .none,
        };
    }
};

fn expectOrder(v: *const View, want: []const u32) !void {
    for (want, 0..) |w, i| try std.testing.expectEqual(@as(?usize, w), v.sourceRow(i));
}

test "sort by one and two keys" {
    const gpa = std.testing.allocator;
    var rows: TestRows = .{
        .names = &.{ "carol", "Bob", "alice", "bob", "Alice" },
        .ages = &.{ 30, 25, null, 40, 25 },
    };
    const src: DataSource = .of(TestRows, &rows);
    var v: View = .{};
    defer v.deinit(gpa);

    try v.rebuild(gpa, src);
    try std.testing.expectEqual(@as(?usize, 3), v.sourceRow(3));

    try v.cycle(gpa, 0, false);
    try v.rebuild(gpa, src);
    try expectOrder(&v, &.{ 4, 2, 1, 3, 0 }); // Alice alice Bob bob carol

    try v.cycle(gpa, 0, false); // descending
    try v.rebuild(gpa, src);
    try expectOrder(&v, &.{ 0, 3, 1, 2, 4 });

    try v.cycle(gpa, 0, false); // unsorted
    try v.rebuild(gpa, src);
    try std.testing.expect(!v.isSorted());
    try expectOrder(&v, &.{ 0, 1, 2, 3, 4 });

    // Age, then name descending; the empty age first.
    try v.cycle(gpa, 1, false);
    try v.cycle(gpa, 0, true);
    try v.cycle(gpa, 0, true);
    try v.rebuild(gpa, src);
    try std.testing.expectEqual(SortDirection.descending, v.keys.items[1].direction);
    try expectOrder(&v, &.{ 2, 1, 4, 0, 3 });
    try std.testing.expectEqual(@as(?usize, 1), v.viewRow(1));

    // A third Shift-click on the name removes it.
    try v.cycle(gpa, 0, true);
    try std.testing.expectEqual(@as(usize, 1), v.keys.items.len);
}

test "group by a field, collapse, and keep collapsed groups across sorts" {
    const gpa = std.testing.allocator;
    var rows: TestRows = .{
        .names = &.{ "carol", "Bob", "alice", "bob", "Alice", "dave" },
        .ages = &.{ 30, 25, null, 30, 25, 30 },
    };
    const src: DataSource = .of(TestRows, &rows);
    var v: View = .{};
    defer v.deinit(gpa);

    v.setGroupField(gpa, 1);
    try v.rebuild(gpa, src);
    // Groups: (none) [alice], 25 [Bob, Alice], 30 [carol, bob, dave].
    try std.testing.expectEqual(@as(usize, 3), v.groups.items.len);
    try std.testing.expectEqual(@as(usize, 9), v.len);
    try std.testing.expectEqual(Entry{ .group = 0 }, v.entry(0));
    try std.testing.expectEqual(Entry{ .row = 2 }, v.entry(1));
    try std.testing.expectEqual(Entry{ .group = 1 }, v.entry(2));
    try expectOrderAt(&v, 3, &.{ 1, 4 });
    try std.testing.expectEqual(Entry{ .group = 2 }, v.entry(5));
    try expectOrderAt(&v, 6, &.{ 0, 3, 5 });
    try std.testing.expectEqual(@as(?usize, 7), v.viewRow(3));

    // Collapse 25: its rows go, the rest move up.
    v.setExpanded(gpa, 1, false);
    try std.testing.expectEqual(@as(usize, 7), v.len);
    try std.testing.expectEqual(Entry{ .group = 2 }, v.entry(3));
    try std.testing.expectEqual(@as(?usize, 2), v.viewRow(4)); // shown by its header

    // Sorting by name within groups keeps 25 collapsed.
    try v.setSingle(gpa, .{ .field = 0 });
    try v.rebuild(gpa, src);
    try std.testing.expect(!v.groups.items[1].expanded);
    try expectOrderAt(&v, 4, &.{ 3, 0, 5 }); // bob carol dave

    // Descending on the group field reverses the groups.
    try v.setSingle(gpa, .{ .field = 1, .direction = .descending });
    try v.rebuild(gpa, src);
    try std.testing.expectEqual(Entry{ .row = 0 }, v.entry(1));
    try std.testing.expect(!v.groups.items[1].expanded); // 25 is still the middle one

    v.setAllExpanded(gpa, true);
    try std.testing.expectEqual(@as(usize, 9), v.len);
    v.setGroupField(gpa, null);
    try v.rebuild(gpa, src);
    try std.testing.expectEqual(@as(usize, 6), v.len);
}

fn expectOrderAt(v: *const View, at: usize, want: []const u32) !void {
    for (want, 0..) |w, i| try std.testing.expectEqual(@as(?usize, w), v.sourceRow(at + i));
}

test "sort a large view" {
    const gpa = std.testing.allocator;
    const Big = struct {
        pub fn rowCount(_: *@This()) usize {
            return 200_000;
        }
        pub fn cell(_: *@This(), row: usize, _: usize, _: []u8) CellValue {
            return .{ .int = @intCast((row * 7919) % 200_000) };
        }
    };
    var big: Big = .{};
    var v: View = .{};
    defer v.deinit(gpa);
    try v.setSingle(gpa, .{ .field = 0 });
    try v.rebuild(gpa, .of(Big, &big));
    var prev: i64 = -1;
    var scratch: [16]u8 = undefined;
    for (0..v.len) |i| {
        const x = Big.cell(&big, v.sourceRow(i).?, 0, &scratch).int;
        try std.testing.expect(x > prev);
        prev = x;
    }
}

const MixedRows = struct {
    vals: [3][]CellValue,
    pub fn rowCount(self: *MixedRows) usize {
        return self.vals[0].len;
    }
    pub fn cell(self: *MixedRows, row: usize, field: usize, _: []u8) CellValue {
        return self.vals[field][row];
    }
};

fn refCompare(a: CellValue, b: CellValue) std.math.Order {
    if (a.rank() != b.rank()) return std.math.order(a.rank(), b.rank());
    return switch (a) {
        .none => .eq,
        .boolean => std.math.order(@intFromBool(a.boolean), @intFromBool(b.boolean)),
        .text => src_mod.orderText(a.text, b.text),
        .date, .time => std.math.order(a.ordinal().?, b.ordinal().?),
        else => if (a == .int and b == .int) std.math.order(a.int, b.int) else src_mod.orderFloat(a.asFloat(), b.asFloat()),
    };
}

test "fast sort paths agree with a plain comparison sort" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(77);
    const r = prng.random();
    const words = [_][]const u8{ "apple", "Apple", "APPLE", "banana", "Banana", "b", "", "applesauce", "applesaucy", "zebra", "Zeb" };
    // Small and large tables, few and many distinct values, so every path runs: prefix
    // only, ranked and packed, radix, and ties falling back to full comparisons.
    for ([_]usize{ 40, 3000 }) |n| for ([_]u32{ 3, 50, 100000 }) |spread| {
        var cols: [3][]CellValue = undefined;
        for (&cols) |*c| c.* = try gpa.alloc(CellValue, n);
        defer for (cols) |c| gpa.free(c);
        for (0..n) |i| {
            for (&cols, 0..) |c, f| c[i] = switch (r.uintLessThan(u8, if (f == 0) 10 else 4)) {
                0 => .none,
                1 => .{ .boolean = r.boolean() },
                2, 3 => .{ .int = @as(i64, r.uintLessThan(u32, spread)) - @as(i64, spread / 2) },
                4 => .{ .float = switch (r.uintLessThan(u8, 6)) {
                    0 => -0.0,
                    1 => std.math.nan(f64),
                    else => @as(f64, @floatFromInt(r.uintLessThan(u32, spread))) / 4 - 3,
                } },
                5, 6, 7 => .{ .text = words[r.uintLessThan(usize, @min(words.len, spread))] },
                8 => .{ .date = Date.fromDays(@as(i64, r.uintLessThan(u32, spread)) - 20) },
                else => .{ .time = .fromMinutes(r.uintLessThan(u32, @min(spread, 1440))) },
            };
        }
        var rows: MixedRows = .{ .vals = cols };
        const src: DataSource = .of(MixedRows, &rows);
        for (0..12) |_| {
            var v: View = .{};
            defer v.deinit(gpa);
            const nk = 1 + r.uintLessThan(usize, 3);
            for (0..nk) |k| try v.keys.append(gpa, .{ .field = k, .direction = if (r.boolean()) .ascending else .descending });
            try v.rebuild(gpa, src);
            for (1..n) |i| {
                const a = v.sourceRow(i - 1).?;
                const b = v.sourceRow(i).?;
                var o: std.math.Order = .eq;
                for (v.keys.items) |k| {
                    o = refCompare(cols[k.field][a], cols[k.field][b]);
                    if (k.direction == .descending) o = o.invert();
                    if (o != .eq) break;
                }
                if (o == .eq) o = std.math.order(a, b);
                try std.testing.expect(o == .lt);
            }
        }
    };
}
