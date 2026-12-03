//! The rows a DataGrid shows, in the order it shows them: a permutation of the source's
//! rows. Unsorted, the view is the identity and costs no memory; sorted, it is one u32 per
//! row.
//!
//! Sorting reads every sort column out of the source once (numbers as doubles, text copied
//! into one buffer), then sorts row indices against those arrays, so the source is never
//! called from inside the comparison. Ties keep the source order.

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

pub const View = struct {
    /// View row → source row. Empty: the identity.
    order: std.ArrayList(u32) = .empty,
    /// Most significant first.
    keys: std.ArrayList(SortKey) = .empty,
    /// Rows in the view (the source's count when it was last rebuilt).
    len: usize = 0,

    pub const max_keys = 8;

    pub fn deinit(self: *View, gpa: std.mem.Allocator) void {
        self.order.deinit(gpa);
        self.keys.deinit(gpa);
    }

    pub fn isSorted(self: *const View) bool {
        return self.keys.items.len > 0;
    }

    /// The source row shown at `view_row`.
    pub fn sourceRow(self: *const View, view_row: usize) usize {
        return if (self.order.items.len == 0) view_row else self.order.items[view_row];
    }

    /// Where `source_row` is shown (a linear search when sorted).
    pub fn viewRow(self: *const View, source_row: usize) ?usize {
        if (self.order.items.len == 0) return if (source_row < self.len) source_row else null;
        for (self.order.items, 0..) |r, i| if (r == source_row) return i;
        return null;
    }

    /// The position of `field` among the sort keys.
    pub fn keyIndex(self: *const View, field: usize) ?usize {
        for (self.keys.items, 0..) |k, i| if (k.field == field) return i;
        return null;
    }

    /// Re-reads the row count and re-sorts. On failure the view is left unsorted
    /// (the keys are kept, so a later rebuild can try again).
    pub fn rebuild(self: *View, gpa: std.mem.Allocator, source: DataSource) !void {
        const n = source.rowCount();
        self.len = n;
        if (self.keys.items.len == 0 or n == 0) {
            self.order.clearAndFree(gpa);
            return;
        }
        if (n > std.math.maxInt(u32)) return error.TooManyRows;
        errdefer self.order.clearAndFree(gpa);
        try self.order.resize(gpa, n);
        for (self.order.items, 0..) |*o, i| o.* = @intCast(i);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var columns: [max_keys]Column = undefined;
        const nk = @min(self.keys.items.len, max_keys);
        var scratch: [DataSource.scratch_len]u8 = undefined;
        for (self.keys.items[0..nk], 0..) |k, ki| {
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
    for (want, 0..) |w, i| try std.testing.expectEqual(@as(usize, w), v.sourceRow(i));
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
    try std.testing.expectEqual(@as(usize, 3), v.sourceRow(3));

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
        const x = Big.cell(&big, v.sourceRow(i), 0, &scratch).int;
        try std.testing.expect(x > prev);
        prev = x;
    }
}
