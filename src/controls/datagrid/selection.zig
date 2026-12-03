//! Which cells are selected: a list of rectangles in view coordinates (view rows, display
//! columns). Shift extends the last rectangle from the anchor; Ctrl adds another.

const std = @import("std");

/// A cell in view coordinates: the view row and the display position of the column.
pub const CellPos = struct {
    row: usize,
    col: usize,

    pub fn eql(a: CellPos, b: CellPos) bool {
        return a.row == b.row and a.col == b.col;
    }
};

/// Inclusive on all sides.
pub const Range = struct {
    top: usize,
    left: usize,
    bottom: usize,
    right: usize,

    /// The rectangle spanned by two corners.
    pub fn of(a: CellPos, b: CellPos) Range {
        return .{ .top = @min(a.row, b.row), .left = @min(a.col, b.col), .bottom = @max(a.row, b.row), .right = @max(a.col, b.col) };
    }

    pub fn cell(p: CellPos) Range {
        return of(p, p);
    }

    pub fn contains(r: Range, row: usize, col: usize) bool {
        return row >= r.top and row <= r.bottom and col >= r.left and col <= r.right;
    }

    pub fn rows(r: Range) usize {
        return r.bottom - r.top + 1;
    }

    pub fn cols(r: Range) usize {
        return r.right - r.left + 1;
    }

    pub fn unite(a: Range, b: Range) Range {
        return .{ .top = @min(a.top, b.top), .left = @min(a.left, b.left), .bottom = @max(a.bottom, b.bottom), .right = @max(a.right, b.right) };
    }
};

pub const Selection = struct {
    ranges: std.ArrayList(Range) = .empty,

    pub fn deinit(self: *Selection, gpa: std.mem.Allocator) void {
        self.ranges.deinit(gpa);
    }

    pub fn clear(self: *Selection) void {
        self.ranges.clearRetainingCapacity();
    }

    pub fn isEmpty(self: *const Selection) bool {
        return self.ranges.items.len == 0;
    }

    /// Exactly one cell is selected.
    pub fn isSingleCell(self: *const Selection) bool {
        if (self.ranges.items.len != 1) return false;
        const r = self.ranges.items[0];
        return r.top == r.bottom and r.left == r.right;
    }

    /// Selects only `r`.
    pub fn set(self: *Selection, gpa: std.mem.Allocator, r: Range) void {
        self.ranges.clearRetainingCapacity();
        self.ranges.append(gpa, r) catch {};
    }

    /// Adds `r` (Ctrl+click).
    pub fn add(self: *Selection, gpa: std.mem.Allocator, r: Range) void {
        self.ranges.append(gpa, r) catch {};
    }

    /// Replaces the last rectangle (Shift extends it).
    pub fn setLast(self: *Selection, gpa: std.mem.Allocator, r: Range) void {
        if (self.ranges.items.len == 0) return self.set(gpa, r);
        self.ranges.items[self.ranges.items.len - 1] = r;
    }

    pub fn contains(self: *const Selection, row: usize, col: usize) bool {
        for (self.ranges.items) |r| if (r.contains(row, col)) return true;
        return false;
    }

    /// The smallest rectangle around everything selected.
    pub fn bounds(self: *const Selection) ?Range {
        if (self.ranges.items.len == 0) return null;
        var b = self.ranges.items[0];
        for (self.ranges.items[1..]) |r| b = b.unite(r);
        return b;
    }

    /// Keeps the rectangles inside `rows` × `cols` (drops those wholly outside).
    pub fn clamp(self: *Selection, rows: usize, cols: usize) void {
        var i: usize = 0;
        while (i < self.ranges.items.len) {
            const r = &self.ranges.items[i];
            if (rows == 0 or cols == 0 or r.top >= rows or r.left >= cols) {
                _ = self.ranges.orderedRemove(i);
                continue;
            }
            r.bottom = @min(r.bottom, rows - 1);
            r.right = @min(r.right, cols - 1);
            i += 1;
        }
    }
};

test "ranges" {
    const gpa = std.testing.allocator;
    var s: Selection = .{};
    defer s.deinit(gpa);
    s.set(gpa, .cell(.{ .row = 2, .col = 1 }));
    try std.testing.expect(s.isSingleCell());
    s.setLast(gpa, .of(.{ .row = 2, .col = 1 }, .{ .row = 0, .col = 3 }));
    try std.testing.expect(s.contains(0, 3) and s.contains(1, 2) and !s.contains(3, 1));
    s.add(gpa, .cell(.{ .row = 9, .col = 0 }));
    try std.testing.expectEqual(Range{ .top = 0, .left = 0, .bottom = 9, .right = 3 }, s.bounds().?);
    s.clamp(5, 2);
    try std.testing.expectEqual(@as(usize, 1), s.ranges.items.len);
    try std.testing.expectEqual(@as(usize, 1), s.ranges.items[0].right);
}
