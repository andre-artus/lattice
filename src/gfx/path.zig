//! A platform-free vector path: a list of figures made of lines and Béziers. Backends turn
//! it into their own geometry when it is drawn.

const std = @import("std");
const types = @import("types.zig");
const Point = types.Point;
const Rect = types.Rect;

pub const Path = struct {
    cmds: std.ArrayList(Cmd) = .empty,
    gpa: std.mem.Allocator,
    /// The pen is inside an open figure.
    open: bool = false,

    pub const Cmd = union(enum) {
        move: Point,
        line: Point,
        quad: struct { c: Point, p: Point },
        cubic: struct { c1: Point, c2: Point, p: Point },
        /// Ends the figure; `closed` joins it back to its start.
        end: struct { closed: bool },
    };

    pub fn init(gpa: std.mem.Allocator) Path {
        return .{ .gpa = gpa };
    }
    pub fn deinit(self: *Path) void {
        self.cmds.deinit(self.gpa);
    }
    pub fn reset(self: *Path) void {
        self.cmds.clearRetainingCapacity();
        self.open = false;
    }

    pub fn moveTo(self: *Path, p: Point) !void {
        if (self.open) try self.cmds.append(self.gpa, .{ .end = .{ .closed = false } });
        try self.cmds.append(self.gpa, .{ .move = p });
        self.open = true;
    }
    pub fn lineTo(self: *Path, p: Point) !void {
        try self.ensureOpen(p);
        try self.cmds.append(self.gpa, .{ .line = p });
    }
    pub fn quadTo(self: *Path, c: Point, p: Point) !void {
        try self.ensureOpen(c);
        try self.cmds.append(self.gpa, .{ .quad = .{ .c = c, .p = p } });
    }
    pub fn cubicTo(self: *Path, c1: Point, c2: Point, p: Point) !void {
        try self.ensureOpen(c1);
        try self.cmds.append(self.gpa, .{ .cubic = .{ .c1 = c1, .c2 = c2, .p = p } });
    }
    pub fn close(self: *Path) !void {
        if (!self.open) return;
        try self.cmds.append(self.gpa, .{ .end = .{ .closed = true } });
        self.open = false;
    }
    /// The commands, with any open figure ended (left open).
    pub fn finish(self: *Path) ![]const Cmd {
        if (self.open) {
            try self.cmds.append(self.gpa, .{ .end = .{ .closed = false } });
            self.open = false;
        }
        return self.cmds.items;
    }

    pub fn addRect(self: *Path, r: Rect) !void {
        try self.moveTo(.{ .x = r.x, .y = r.y });
        try self.lineTo(.{ .x = r.right(), .y = r.y });
        try self.lineTo(.{ .x = r.right(), .y = r.bottom() });
        try self.lineTo(.{ .x = r.x, .y = r.bottom() });
        try self.close();
    }

    fn ensureOpen(self: *Path, p: Point) !void {
        if (!self.open) try self.moveTo(p);
    }
};

test "figures are ended" {
    var p = Path.init(std.testing.allocator);
    defer p.deinit();
    try p.moveTo(.{ .x = 0, .y = 0 });
    try p.lineTo(.{ .x = 1, .y = 0 });
    try p.moveTo(.{ .x = 5, .y = 5 });
    try p.lineTo(.{ .x = 6, .y = 5 });
    const cmds = try p.finish();
    try std.testing.expectEqual(6, cmds.len);
    try std.testing.expect(cmds[2] == .end and !cmds[2].end.closed);
    try std.testing.expect(cmds[5] == .end);
}
