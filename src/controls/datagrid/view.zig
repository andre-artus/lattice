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
        std.sort.pdq(u32, self.order.items, Ctx{ .columns = columns[0..nk] }, Ctx.lessThan);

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
        3 => h.update(c.text[v.off..][0..v.len]),
        else => {
            const x: f64 = if (v.is_int) @floatFromInt(@as(i64, @bitCast(v.num))) else v.num;
            h.update(std.mem.asBytes(&x));
        },
    }
    return h.final();
}

const Ctx = struct {
    columns: []const Column,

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
            3 => src_mod.orderText(c.text[x.off..][0..x.len], c.text[y.off..][0..y.len]),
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
