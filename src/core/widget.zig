//! The widget header every control embeds, the tree it forms, and the two-pass layout
//! (measure, then arrange) that sizes it.
//!
//! A control is a struct whose first concern is a `base: Widget` field; the Widget's vtable
//! points at the control's functions, which get back to the control with `w.as(T)`.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const platform = @import("../platform/root.zig");
const a11y = @import("a11y.zig");
const ev = @import("event.zig");
const Ui = @import("ui.zig").Ui;

const Point = gfx.Point;
const Size = gfx.Size;
const Rect = gfx.Rect;
const Insets = gfx.Insets;

const inf = std.math.inf(f32);

pub const Align = enum { start, center, end, stretch };

/// How a widget asks to be placed by its parent.
pub const Layout = struct {
    /// Space outside the widget's bounds.
    margin: Insets = .{},
    /// Space between the bounds and the content (children, text).
    padding: Insets = .{},
    /// Fixed size (including padding); null sizes to content.
    width: ?f32 = null,
    height: ?f32 = null,
    min_width: f32 = 0,
    min_height: f32 = 0,
    max_width: f32 = inf,
    max_height: f32 = inf,
    align_x: Align = .stretch,
    align_y: Align = .stretch,
    /// Grid placement (ignored by other containers).
    row: u16 = 0,
    col: u16 = 0,
    row_span: u16 = 1,
    col_span: u16 = 1,
};

pub const Flags = packed struct(u16) {
    visible: bool = true,
    enabled: bool = true,
    /// Takes keyboard focus (Tab stops, clicks).
    focusable: bool = false,
    /// Receives pointer events; when false, hits fall through to the parent.
    hit_test: bool = true,
    /// Clip children (and painting) to the bounds.
    clip: bool = false,
    // State kept up to date by the Ui:
    hovered: bool = false,
    focused: bool = false,
    // State kept by controls:
    pressed: bool = false,
    /// Takes typed text, so the input method (IME) is on while it has focus.
    text_input: bool = false,
    _pad: u7 = 0,
};

pub const VTable = struct {
    /// Frees the control's own memory (its children are already gone).
    destroy: *const fn (*Widget) void,
    /// Desired content size (padding excluded) within `available` (may be infinite).
    measure: *const fn (*Widget, *Ui, Size) Size = measureOverlay,
    /// Places the children inside `content` (local coordinates, padding applied).
    arrange: *const fn (*Widget, *Ui, Rect) void = arrangeOverlay,
    /// Draws the widget itself; the canvas origin is the widget's top-left corner.
    /// Children are drawn afterwards, on top.
    paint: *const fn (*Widget, *ev.PaintContext) void = paintNothing,
    /// Handles an event (positions are local).
    event: *const fn (*Widget, *ev.EventContext, ev.Event) void = ignoreEvent,
    /// Invoked by the widget's access key.
    activate: ?*const fn (*Widget, *Ui) void = null,
    describe: *const fn (*Widget) a11y.Info = describeGroup,
    /// Carries out what assistive technology asks (invoke, toggle, set a value...); returns
    /// whether it was done. Without it, invoke and toggle fall back to `activate`.
    act: ?*const fn (*Widget, *Ui, a11y.Action) bool = null,
    /// The items the widget draws itself, as accessibility nodes (lists, tabs, grids).
    items: ?*const a11y.Items = null,
    /// Scrolls so that `r` (local coordinates, inside a descendant) is visible; returns where
    /// `r` is afterwards. Scrolling containers implement this.
    bring_into_view: ?*const fn (*Widget, *Ui, Rect) Rect = null,
    /// Offered every key press nobody handled (menus' Ctrl+S and the like), in tree order;
    /// return true to consume it.
    accelerator: ?*const fn (*Widget, *Ui, platform.KeyEvent) bool = null,
    /// Alt pressed and released alone, or F10: a menu bar takes keyboard focus. Return true
    /// when taken.
    menu_key: ?*const fn (*Widget, *Ui) bool = null,
};

/// Shows a context menu for `owner` at `pos` (window coordinates). The menu behind `ctx`
/// must outlive every widget it is attached to.
pub const ContextMenuRef = struct {
    ctx: *anyopaque,
    show: *const fn (ctx: *anyopaque, owner: *Widget, pos: Point) void,
};

pub const Widget = struct {
    vtable: *const VTable,
    gpa: std.mem.Allocator,
    ui: ?*Ui = null,
    parent: ?*Widget = null,
    children: std.ArrayList(*Widget) = .empty,
    layout: Layout = .{},
    flags: Flags = .{},
    /// The pointer shape over this widget (null: the parent's).
    cursor: ?platform.Cursor = null,
    /// Alt+key that activates this widget (lowercase ASCII), or 0.
    access_key: u8 = 0,
    /// Position and size in the parent's coordinates, margin excluded. Set by arrange.
    bounds: Rect = .{},
    /// The last measured size, margin included.
    desired: Size = .{},
    /// Shown in a tooltip while the pointer rests on the widget (owned).
    tooltip: ?[]u8 = null,
    /// Opened by a right click, Shift+F10 or the menu key on this widget or a descendant.
    context_menu: ?ContextMenuRef = null,
    /// The widget's accessibility node id, given out by the Ui when first asked (0: none).
    a11y_id: u32 = 0,
    /// What screen readers call the widget, instead of what it says about itself (owned).
    /// For controls without a caption of their own: a text box next to its label.
    accessible_name: ?[]u8 = null,

    pub fn init(vtable: *const VTable, gpa: std.mem.Allocator, layout: Layout) Widget {
        return .{ .vtable = vtable, .gpa = gpa, .layout = layout };
    }

    /// The control that embeds this widget as its `base` field.
    pub fn as(self: *Widget, comptime T: type) *T {
        return @fieldParentPtr("base", self);
    }

    // ------------------------------------------------------------ tree

    pub fn addChild(self: *Widget, child: *Widget) !void {
        try self.insertChild(self.children.items.len, child);
    }

    pub fn insertChild(self: *Widget, index: usize, child: *Widget) !void {
        std.debug.assert(child.parent == null);
        try self.children.insert(self.gpa, index, child);
        child.parent = self;
        child.setUi(self.ui);
        self.invalidateLayout();
    }

    /// Adopts `children`; on failure destroys the ones not yet adopted (the adopted ones
    /// go with `self`).
    pub fn adopt(self: *Widget, children: []const *Widget) !void {
        for (children, 0..) |c, i| {
            self.addChild(c) catch |e| {
                for (children[i..]) |rest| rest.destroy();
                return e;
            };
        }
    }

    /// Detaches `child` (still alive: the caller owns it now).
    pub fn removeChild(self: *Widget, child: *Widget) void {
        const i = std.mem.indexOfScalar(*Widget, self.children.items, child) orelse return;
        if (self.ui) |ui| ui.forget(child);
        _ = self.children.orderedRemove(i);
        child.parent = null;
        child.setUi(null);
        self.invalidateLayout();
    }

    /// Detaches and frees this widget and everything under it.
    pub fn destroy(self: *Widget) void {
        if (self.parent) |p| {
            p.removeChild(self);
        } else if (self.ui) |ui| {
            ui.forget(self);
        }
        self.destroyTree();
    }

    fn destroyTree(self: *Widget) void {
        for (self.children.items) |c| {
            c.parent = null;
            c.destroyTree();
        }
        self.children.deinit(self.gpa);
        if (self.tooltip) |t| self.gpa.free(t);
        if (self.accessible_name) |n| self.gpa.free(n);
        self.vtable.destroy(self);
    }

    pub fn setUi(self: *Widget, ui: ?*Ui) void {
        self.ui = ui;
        for (self.children.items) |c| c.setUi(ui);
    }

    pub fn isAncestorOrSelf(self: *const Widget, other: *const Widget) bool {
        var cur: ?*const Widget = other;
        while (cur) |c| : (cur = c.parent) if (c == self) return true;
        return false;
    }

    // ------------------------------------------------------------ state

    /// Sets (or clears, with null or "") the tooltip text.
    pub fn setTooltip(self: *Widget, text: ?[]const u8) !void {
        const new: ?[]u8 = if (text) |t| (if (t.len > 0) try self.gpa.dupe(u8, t) else null) else null;
        if (self.tooltip) |old| self.gpa.free(old);
        self.tooltip = new;
        if (self.ui) |ui| ui.tooltipChanged(self);
    }

    /// Sets (or clears, with null) the name screen readers use for the widget.
    pub fn setAccessibleName(self: *Widget, name: ?[]const u8) !void {
        const new: ?[]u8 = if (name) |n| try self.gpa.dupe(u8, n) else null;
        if (self.accessible_name) |old| self.gpa.free(old);
        self.accessible_name = new;
        self.a11yChanged(.name);
    }

    /// Visible, and so are all its ancestors.
    pub fn isVisible(self: *const Widget) bool {
        var cur: ?*const Widget = self;
        while (cur) |c| : (cur = c.parent) if (!c.flags.visible) return false;
        return true;
    }

    /// Enabled, and so are all its ancestors.
    pub fn isEnabled(self: *const Widget) bool {
        var cur: ?*const Widget = self;
        while (cur) |c| : (cur = c.parent) if (!c.flags.enabled) return false;
        return true;
    }

    pub fn setVisible(self: *Widget, v: bool) void {
        if (self.flags.visible == v) return;
        self.flags.visible = v;
        if (!v) if (self.ui) |ui| ui.forgetInteraction(self);
        self.invalidateLayout();
    }

    pub fn setEnabled(self: *Widget, v: bool) void {
        if (self.flags.enabled == v) return;
        self.flags.enabled = v;
        if (!v) if (self.ui) |ui| ui.forgetInteraction(self);
        self.invalidate();
    }

    /// Repaint (the widget's look changed).
    pub fn invalidate(self: *Widget) void {
        if (self.ui) |ui| ui.invalidate();
    }

    /// Re-layout and repaint (the widget's size may have changed).
    pub fn invalidateLayout(self: *Widget) void {
        if (self.ui) |ui| ui.invalidateLayout();
    }

    /// The top-left corner in window coordinates.
    pub fn absoluteOrigin(self: *const Widget) Point {
        var p: Point = .{};
        var cur: ?*const Widget = self;
        while (cur) |c| : (cur = c.parent) p = p.add(c.bounds.origin());
        return p;
    }

    pub fn absoluteBounds(self: *const Widget) Rect {
        const o = self.absoluteOrigin();
        return .{ .x = o.x, .y = o.y, .w = self.bounds.w, .h = self.bounds.h };
    }

    /// The content area in local coordinates (padding applied).
    pub fn contentRect(self: *const Widget) Rect {
        return Rect.fromSize(self.bounds.size()).insetBy(self.layout.padding);
    }

    /// The local bounds (origin at 0, 0).
    pub fn localBounds(self: *const Widget) Rect {
        return Rect.fromSize(self.bounds.size());
    }

    /// Asks every scrolling ancestor to scroll this widget into view.
    pub fn bringIntoView(self: *Widget) void {
        self.bringRectIntoView(self.localBounds());
    }

    /// Asks every scrolling ancestor to scroll `r` (local coordinates) into view.
    pub fn bringRectIntoView(self: *Widget, r: Rect) void {
        const ui = self.ui orelse return;
        ui.layoutIfNeeded();
        var rect = r;
        var cur = self;
        while (cur.parent) |p| : (cur = p) {
            rect = rect.offset(cur.bounds.x, cur.bounds.y);
            if (p.vtable.bring_into_view) |f| rect = f(p, ui, rect);
        }
    }

    pub fn describe(self: *Widget) a11y.Info {
        var info = self.vtable.describe(self);
        if (self.accessible_name) |n| info.name = n;
        info.disabled = !self.isEnabled();
        info.focused = self.flags.focused;
        info.focusable = self.flags.focusable;
        if (info.access_key == 0) info.access_key = self.access_key;
        return info;
    }

    /// Tells assistive technology that something it reads changed.
    pub fn a11yChanged(self: *Widget, change: a11y.Change) void {
        if (self.ui) |ui| ui.a11yChanged(self, 0, change);
    }

    /// Tells assistive technology that the focused item within this widget moved (lists,
    /// grids: see `VTable.items`), or that this item became the selected one when the
    /// widget isn't focused (a drop-down's list).
    pub fn a11yItemMoved(self: *Widget) void {
        if (self.ui) |ui| ui.a11yItemMoved(self);
    }

    // ------------------------------------------------------------ layout

    /// Computes and stores the desired size (margin included) for `available` space.
    pub fn measure(self: *Widget, ui: *Ui, available: Size) Size {
        if (!self.flags.visible) {
            self.desired = .{};
            return .{};
        }
        const l = self.layout;
        const pad_w = l.padding.width();
        const pad_h = l.padding.height();
        var outer: Size = .{
            .w = sub(available.w, l.margin.width()),
            .h = sub(available.h, l.margin.height()),
        };
        if (l.width) |w| outer.w = w;
        if (l.height) |h| outer.h = h;
        outer.w = std.math.clamp(outer.w, l.min_width, @max(l.min_width, l.max_width));
        outer.h = std.math.clamp(outer.h, l.min_height, @max(l.min_height, l.max_height));

        const content = self.vtable.measure(self, ui, .{ .w = sub(outer.w, pad_w), .h = sub(outer.h, pad_h) });
        var d: Size = .{ .w = content.w + pad_w, .h = content.h + pad_h };
        if (l.width) |w| d.w = w;
        if (l.height) |h| d.h = h;
        d.w = std.math.clamp(d.w, l.min_width, @max(l.min_width, l.max_width));
        d.h = std.math.clamp(d.h, l.min_height, @max(l.min_height, l.max_height));
        self.desired = .{ .w = d.w + l.margin.width(), .h = d.h + l.margin.height() };
        return self.desired;
    }

    /// Places the widget within `slot` (parent coordinates) per its alignment, then
    /// arranges its children.
    pub fn arrange(self: *Widget, ui: *Ui, slot: Rect) void {
        if (!self.flags.visible) {
            self.bounds = .{ .x = slot.x, .y = slot.y };
            return;
        }
        const l = self.layout;
        const area = slot.insetBy(l.margin);
        const want: Size = .{ .w = self.desired.w - l.margin.width(), .h = self.desired.h - l.margin.height() };
        const w = axisSize(l.align_x, area.w, want.w, l.width, l.min_width, l.max_width);
        const h = axisSize(l.align_y, area.h, want.h, l.height, l.min_height, l.max_height);
        self.bounds = .{
            .x = area.x + axisOffset(l.align_x, area.w, w),
            .y = area.y + axisOffset(l.align_y, area.h, h),
            .w = w,
            .h = h,
        };
        self.vtable.arrange(self, ui, self.contentRect());
    }
};

fn sub(a: f32, b: f32) f32 {
    return @max(0, a - b);
}

fn axisSize(a: Align, area: f32, want: f32, fixed: ?f32, min: f32, max: f32) f32 {
    if (fixed) |f| return @min(f, area);
    const s = if (a == .stretch) area else @min(want, area);
    return @min(std.math.clamp(s, min, @max(min, max)), @max(area, 0));
}

fn axisOffset(a: Align, area: f32, size: f32) f32 {
    return switch (a) {
        .start, .stretch => 0,
        .center => @max(0, (area - size) / 2),
        .end => @max(0, area - size),
    };
}

// ---------------------------------------------------------------- defaults

/// Children stacked on top of each other; the size of the largest.
pub fn measureOverlay(w: *Widget, ui: *Ui, available: Size) Size {
    var s: Size = .{};
    for (w.children.items) |c| {
        const d = c.measure(ui, available);
        s.w = @max(s.w, d.w);
        s.h = @max(s.h, d.h);
    }
    return s;
}

pub fn arrangeOverlay(w: *Widget, ui: *Ui, content: Rect) void {
    for (w.children.items) |c| c.arrange(ui, content);
}

pub fn paintNothing(_: *Widget, _: *ev.PaintContext) void {}

pub fn ignoreEvent(_: *Widget, _: *ev.EventContext, _: ev.Event) void {}

pub fn describeGroup(_: *Widget) a11y.Info {
    return .{ .role = .group };
}
