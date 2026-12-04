//! What each widget tells assistive technology. The shared model (roles, `Info`, actions)
//! lives in the platform layer so backends can map it; this adds what widgets implement.
//!
//! A widget describes itself (`VTable.describe`) and may handle actions (`VTable.act`).
//! A widget that draws its own items (list rows, tabs, grid cells) also implements `Items`,
//! which numbers them (any non-zero u64; 0 is the widget itself) and lets the Ui present
//! them as nodes of their own.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const shared = @import("../platform/a11y.zig");
const Widget = @import("widget.zig").Widget;
const Ui = @import("ui.zig").Ui;

pub const Role = shared.Role;
pub const Toggle = shared.Toggle;
pub const Expand = shared.Expand;
pub const Range = shared.Range;
pub const Info = shared.Info;
pub const Node = shared.Node;
pub const Dir = shared.Dir;
pub const Action = shared.Action;
pub const Change = shared.Change;
pub const Notification = shared.Notification;
pub const Tree = shared.Tree;

pub const Items = struct {
    /// From item 0 (the widget), first/last child give its first/last item; from an item,
    /// the parent of a top-level item is 0. Null: nothing that way.
    navigate: *const fn (*Widget, u64, Dir) ?u64,
    /// Whether `item` still names an item.
    exists: *const fn (*Widget, u64) bool,
    /// Strings may point into a buffer of the widget's, valid until the next call.
    describe: *const fn (*Widget, u64) Info,
    /// Local coordinates; null when scrolled out of view.
    rect: *const fn (*Widget, u64) ?gfx.Rect,
    /// The item at a local point.
    hit: *const fn (*Widget, gfx.Point) ?u64,
    act: *const fn (*Widget, *Ui, u64, Action) bool,
    /// The item with keyboard focus within the widget (while the widget has focus).
    focused: *const fn (*Widget) ?u64,
    /// Grids: a cell, and a column's header.
    cell: ?*const fn (*Widget, usize, usize) ?u64 = null,
    column_header: ?*const fn (*Widget, usize) ?u64 = null,
    /// The selected items; returns how many (only `out.len` written).
    selection: ?*const fn (*Widget, []u64) usize = null,
};

/// Navigation over a flat list of `n` items numbered 1..n.
pub fn flatNavigate(n: usize, item: u64, d: Dir) ?u64 {
    if (item == 0) return switch (d) {
        .first_child => if (n > 0) 1 else null,
        .last_child => if (n > 0) n else null,
        else => null,
    };
    return switch (d) {
        .parent => 0,
        .next => if (item < n) item + 1 else null,
        .prev => if (item > 1) item - 1 else null,
        .first_child, .last_child => null,
    };
}

test flatNavigate {
    try std.testing.expectEqual(@as(?u64, 1), flatNavigate(3, 0, .first_child));
    try std.testing.expectEqual(@as(?u64, 3), flatNavigate(3, 0, .last_child));
    try std.testing.expectEqual(@as(?u64, null), flatNavigate(0, 0, .first_child));
    try std.testing.expectEqual(@as(?u64, 3), flatNavigate(3, 2, .next));
    try std.testing.expectEqual(@as(?u64, null), flatNavigate(3, 3, .next));
    try std.testing.expectEqual(@as(?u64, 0), flatNavigate(3, 2, .parent));
}
