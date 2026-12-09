//! The Ui's widget tree as an accessibility `Tree`: widgets (visible ones) and the items
//! widgets draw themselves, named by id so stale nodes resolve to nothing.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const a11y = @import("a11y.zig");
const Widget = @import("widget.zig").Widget;
const Ui = @import("ui.zig").Ui;

const Node = a11y.Node;
const Rect = gfx.Rect;
const Point = gfx.Point;

pub fn tree(ui: *Ui) a11y.Tree {
    return .{ .ctx = ui, .vtable = &vtable };
}

const vtable: a11y.Tree.VTable = .{
    .root = root,
    .exists = exists,
    .navigate = navigate,
    .describe = describe,
    .bounds = bounds,
    .hit = hit,
    .focus = focus,
    .act = act,
    .cell = cell,
    .column_header = columnHeader,
    .selection = selection,
    .container = container,
};

fn uiOf(ctx: *anyopaque) *Ui {
    return @ptrCast(@alignCast(ctx));
}

/// The node for `w` (and `item`), giving `w` an id if it has none.
pub fn nodeOf(ui: *Ui, w: *Widget, item: u64) Node {
    if (w.a11y_id == 0) {
        var id = ui.next_a11y_id +% 1;
        if (id == 0) id = 1;
        ui.a11y_ids.put(ui.gpa, id, w) catch return .{ .id = 0 };
        ui.next_a11y_id = id;
        w.a11y_id = id;
    }
    return .{ .id = w.a11y_id, .item = item };
}

/// Drops the ids of a subtree leaving the Ui.
pub fn forget(ui: *Ui, w: *Widget) void {
    if (w.a11y_id != 0) {
        _ = ui.a11y_ids.remove(w.a11y_id);
        w.a11y_id = 0;
    }
    for (w.children.items) |c| forget(ui, c);
}

fn widgetOf(ui: *Ui, n: Node) ?*Widget {
    const w = ui.a11y_ids.get(n.id) orelse return null;
    if (w.ui != ui or !w.isVisible()) return null;
    return w;
}

fn root(ctx: *anyopaque) ?Node {
    const ui = uiOf(ctx);
    return nodeOf(ui, ui.root orelse return null, 0);
}

fn exists(ctx: *anyopaque, n: Node) bool {
    const w = widgetOf(uiOf(ctx), n) orelse return false;
    if (n.item == 0) return true;
    const it = w.vtable.items orelse return false;
    return it.exists(w, n.item);
}

fn visibleChild(w: *Widget, last: bool) ?*Widget {
    const cs = w.children.items;
    var i: usize = 0;
    while (i < cs.len) : (i += 1) {
        const c = cs[if (last) cs.len - 1 - i else i];
        if (c.flags.visible) return c;
    }
    return null;
}

fn sibling(w: *Widget, next: bool) ?*Widget {
    const p = w.parent orelse return null;
    const cs = p.children.items;
    var i = std.mem.indexOfScalar(*Widget, cs, w) orelse return null;
    while (true) {
        if (next) {
            i += 1;
            if (i >= cs.len) return null;
        } else {
            if (i == 0) return null;
            i -= 1;
        }
        if (cs[i].flags.visible) return cs[i];
    }
}

fn topItem(w: *Widget, last: bool) ?u64 {
    const it = w.vtable.items orelse return null;
    return it.navigate(w, 0, if (last) .last_child else .first_child);
}

fn navigate(ctx: *anyopaque, n: Node, d: a11y.Dir) ?Node {
    const ui = uiOf(ctx);
    const w = widgetOf(ui, n) orelse return null;
    if (n.item != 0) {
        const it = w.vtable.items orelse return null;
        if (!it.exists(w, n.item)) return null;
        if (it.navigate(w, n.item, d)) |x| return nodeOf(ui, w, x);
        // After the last top-level item come the widget's child widgets (scroll bars).
        if (d == .next and it.navigate(w, n.item, .parent) == 0)
            if (visibleChild(w, false)) |c| return nodeOf(ui, c, 0);
        return null;
    }
    const is_root = ui.root == w;
    return switch (d) {
        .parent => if (is_root) null else nodeOf(ui, w.parent orelse return null, 0),
        .first_child => if (topItem(w, false)) |x| nodeOf(ui, w, x) else nodeOf(ui, visibleChild(w, false) orelse return null, 0),
        .last_child => if (visibleChild(w, true)) |c| nodeOf(ui, c, 0) else nodeOf(ui, w, topItem(w, true) orelse return null),
        .next => if (is_root) null else nodeOf(ui, sibling(w, true) orelse return null, 0),
        .prev => blk: {
            if (is_root) break :blk null;
            if (sibling(w, false)) |s| break :blk nodeOf(ui, s, 0);
            const p = w.parent orelse break :blk null;
            break :blk nodeOf(ui, p, topItem(p, true) orelse break :blk null);
        },
    };
}

fn describe(ctx: *anyopaque, n: Node) ?a11y.Info {
    const ui = uiOf(ctx);
    const w = widgetOf(ui, n) orelse return null;
    if (n.item == 0) {
        var info = w.describe();
        info.offscreen = boundsCurrent(ui, n) == null;
        return info;
    }
    const it = w.vtable.items orelse return null;
    if (!it.exists(w, n.item)) return null;
    // Bounds first: describe's strings may live in a buffer another call would reuse.
    const off = boundsCurrent(ui, n) == null;
    var info = it.describe(w, n.item);
    info.disabled = info.disabled or !w.isEnabled();
    info.focusable = info.focusable or w.flags.focusable;
    // Items that stand in for focus (a menu's highlight) say so themselves.
    info.focused = info.focused or (w.flags.focused and it.focused(w) == n.item);
    info.offscreen = off;
    return info;
}

/// `r` (window coordinates, inside `w`) clipped by every clipping ancestor, or null when
/// nothing is left.
fn clipped(w: *Widget, r: Rect) ?Rect {
    var out = r;
    var cur: ?*Widget = w.parent;
    while (cur) |c| : (cur = c.parent) {
        if (c.flags.clip) out = out.intersect(c.absoluteBounds());
    }
    return if (out.w <= 0 or out.h <= 0) null else out;
}

fn boundsCurrent(ui: *Ui, n: Node) ?Rect {
    const w = widgetOf(ui, n) orelse return null;
    const abs = w.absoluteBounds();
    if (n.item == 0) return clipped(w, abs);
    const it = w.vtable.items orelse return null;
    if (!it.exists(w, n.item)) return null;
    const r = it.rect(w, n.item) orelse return null;
    const o = abs.origin();
    return clipped(w, r.offset(o.x, o.y).intersect(abs));
}

fn bounds(ctx: *anyopaque, n: Node) ?Rect {
    const ui = uiOf(ctx);
    ui.layoutIfNeeded();
    return boundsCurrent(ui, n);
}

fn hit(ctx: *anyopaque, p: Point) ?Node {
    const ui = uiOf(ctx);
    const w = ui.hitTest(p) orelse return root(ctx);
    if (w.vtable.items) |it| {
        if (it.hit(w, p.sub(w.absoluteOrigin()))) |x| return nodeOf(ui, w, x);
    }
    return nodeOf(ui, w, 0);
}

fn focus(ctx: *anyopaque) ?Node {
    const ui = uiOf(ctx);
    return focusNode(ui);
}

pub fn focusNode(ui: *Ui) ?Node {
    const f = ui.focused orelse return null;
    if (f.vtable.items) |it| if (it.focused(f)) |x| return nodeOf(ui, f, x);
    return nodeOf(ui, f, 0);
}

fn act(ctx: *anyopaque, n: Node, a: a11y.Action) bool {
    const ui = uiOf(ctx);
    const w = widgetOf(ui, n) orelse return false;
    if (a == .scroll_into_view and n.item == 0) {
        w.bringIntoView();
        return true;
    }
    if (!w.isEnabled()) return false;
    if (a == .focus) {
        if (!w.flags.focusable) return false;
        ui.focus_visible = true;
        ui.setFocus(w);
    }
    if (n.item != 0) {
        const it = w.vtable.items orelse return false;
        if (!it.exists(w, n.item)) return false;
        return it.act(w, ui, n.item, a);
    }
    if (a == .focus) return true;
    if (w.vtable.act) |f| if (f(w, ui, a)) return true;
    if (a == .invoke or a == .toggle) if (w.vtable.activate) |f| {
        f(w, ui);
        return true;
    };
    return false;
}

fn cell(ctx: *anyopaque, n: Node, row: usize, col: usize) ?Node {
    const ui = uiOf(ctx);
    const w = widgetOf(ui, n) orelse return null;
    const it = w.vtable.items orelse return null;
    const f = it.cell orelse return null;
    return nodeOf(ui, w, f(w, row, col) orelse return null);
}

fn columnHeader(ctx: *anyopaque, n: Node, col: usize) ?Node {
    const ui = uiOf(ctx);
    const w = widgetOf(ui, n) orelse return null;
    const it = w.vtable.items orelse return null;
    const f = it.column_header orelse return null;
    return nodeOf(ui, w, f(w, col) orelse return null);
}

fn selection(ctx: *anyopaque, n: Node, out: []Node) usize {
    const ui = uiOf(ctx);
    const w = widgetOf(ui, n) orelse return 0;
    const it = w.vtable.items orelse return 0;
    const f = it.selection orelse return 0;
    var buf: [256]u64 = undefined;
    const total = f(w, buf[0..@min(buf.len, out.len)]);
    for (out[0..@min(total, out.len, buf.len)], 0..) |*o, i| o.* = nodeOf(ui, w, buf[i]);
    return total;
}

fn container(ctx: *anyopaque, n: Node) ?Node {
    const ui = uiOf(ctx);
    const w = widgetOf(ui, n) orelse return null;
    return if (n.item != 0) nodeOf(ui, w, 0) else null;
}
