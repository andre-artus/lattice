//! Two panes side by side (or one above the other) with a draggable divider between them.
//! The first pane keeps its size when the splitter resizes, unless `ratio` is used.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Axis = @import("stack.zig").Axis;
const Widget = core.Widget;
const Ui = core.Ui;

pub const Splitter = struct {
    base: Widget,
    axis: Axis,
    /// The first pane's size along the axis, in DIPs (when `ratio` is null).
    position: f32,
    /// The first pane's share of the space (0..1), kept as the splitter resizes.
    ratio: ?f32,
    min_first: f32,
    min_second: f32,
    first: *Widget,
    second: *Widget,
    divider: *Divider,
    /// The space split between the panes (divider excluded), from the last arrange.
    span: f32 = 0,
    on_change: core.Callback(*Splitter),

    pub const divider_size: f32 = 6;

    pub const Options = struct {
        /// `.horizontal`: side by side; `.vertical`: one above the other.
        axis: Axis = .horizontal,
        /// The left (or top) pane (owned).
        first: *Widget,
        /// The right (or bottom) pane (owned).
        second: *Widget,
        /// The first pane's size in DIPs, kept as the splitter resizes (when `ratio` is null).
        position: f32 = 240,
        /// The first pane's share of the space (0..1), kept as the splitter resizes.
        ratio: ?f32 = null,
        /// The smallest the first pane can be dragged to, in DIPs.
        min_first: f32 = 48,
        /// The smallest the second pane can be dragged to, in DIPs.
        min_second: f32 = 48,
        /// The user moved the divider.
        on_change: core.Callback(*Splitter) = .none,
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .describe = describe,
    };

    /// Takes ownership of both panes.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*Splitter {
        errdefer {
            opts.first.destroy();
            opts.second.destroy();
        }
        const self = try gpa.create(Splitter);
        errdefer gpa.destroy(self);
        const div = try gpa.create(Divider);
        errdefer gpa.destroy(div);
        div.* = .{ .base = .init(&Divider.vtable, gpa, .{}), .owner = self };
        div.base.cursor = if (opts.axis == .horizontal) .resize_ew else .resize_ns;
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .axis = opts.axis,
            .position = opts.position,
            .ratio = opts.ratio,
            .min_first = opts.min_first,
            .min_second = opts.min_second,
            .first = opts.first,
            .second = opts.second,
            .divider = div,
            .on_change = opts.on_change,
        };
        try self.base.children.ensureTotalCapacity(gpa, 3);
        self.base.addChild(opts.first) catch unreachable;
        self.base.addChild(opts.second) catch unreachable;
        self.base.addChild(&div.base) catch unreachable;
        return self;
    }

    pub fn widget(self: *Splitter) *Widget {
        return &self.base;
    }

    /// The first pane's size for the current span.
    pub fn firstSize(self: *const Splitter) f32 {
        const want = if (self.ratio) |r| r * self.span else self.position;
        const hi = @max(0, self.span - self.min_second);
        return std.math.clamp(want, @min(self.min_first, hi), hi);
    }

    /// Moves the divider so the first pane is `size` DIPs (or that share, with `ratio`).
    pub fn setFirstSize(self: *Splitter, size: f32) void {
        if (self.ratio != null and self.span > 0) {
            self.ratio = std.math.clamp(size / self.span, 0, 1);
        } else self.position = size;
        self.base.invalidateLayout();
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(Splitter));
    }

    /// The one pane showing when the other is hidden (`setVisible(false)`), else null.
    fn onlyPane(self: *const Splitter) ?*Widget {
        if (!self.first.flags.visible) return self.second;
        if (!self.second.flags.visible) return self.first;
        return null;
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(Splitter);
        _ = self.divider.base.measure(ui, available);
        if (self.onlyPane()) |p| return p.measure(ui, available);
        const a = self.first.measure(ui, available);
        const b = self.second.measure(ui, available);
        return switch (self.axis) {
            .horizontal => .{ .w = a.w + b.w + divider_size, .h = @max(a.h, b.h) },
            .vertical => .{ .w = @max(a.w, b.w), .h = a.h + b.h + divider_size },
        };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(Splitter);
        const total = if (self.axis == .horizontal) r.w else r.h;
        self.span = @max(0, total - divider_size);
        // A hidden pane gives the other all the space, and there's no divider to drag.
        if (self.onlyPane()) |p| {
            self.divider.base.arrange(ui, .{ .x = r.x, .y = r.y, .w = 0, .h = 0 });
            p.arrange(ui, r);
            return;
        }
        const f = self.firstSize();
        const s = self.span - f;
        switch (self.axis) {
            .horizontal => {
                self.first.arrange(ui, .{ .x = r.x, .y = r.y, .w = f, .h = r.h });
                self.divider.base.arrange(ui, .{ .x = r.x + f, .y = r.y, .w = divider_size, .h = r.h });
                self.second.arrange(ui, .{ .x = r.x + f + divider_size, .y = r.y, .w = s, .h = r.h });
            },
            .vertical => {
                self.first.arrange(ui, .{ .x = r.x, .y = r.y, .w = r.w, .h = f });
                self.divider.base.arrange(ui, .{ .x = r.x, .y = r.y + f, .w = r.w, .h = divider_size });
                self.second.arrange(ui, .{ .x = r.x, .y = r.y + f + divider_size, .w = r.w, .h = s });
            },
        }
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .pane };
    }
};

/// The draggable bar between the panes.
const Divider = struct {
    base: Widget,
    owner: *Splitter,
    /// Pointer offset into the divider when the drag started.
    grab: f32 = 0,
    dragging: bool = false,

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(Divider));
    }

    fn measure(_: *Widget, _: *Ui, _: gfx.Size) gfx.Size {
        return .{ .w = Splitter.divider_size, .h = Splitter.divider_size };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(Divider);
        const t = ctx.theme;
        const b = w.localBounds();
        const active = self.dragging or w.flags.hovered;
        const thick: f32 = if (active) 2 else 1;
        const color = if (self.dragging) t.accent else if (w.flags.hovered) t.control_border_strong else t.divider;
        switch (self.owner.axis) {
            .horizontal => ctx.canvas.fillRect(.{ .x = (b.w - thick) / 2, .y = 0, .w = thick, .h = b.h }, color),
            .vertical => ctx.canvas.fillRect(.{ .x = 0, .y = (b.h - thick) / 2, .w = b.w, .h = thick }, color),
        }
    }

    fn along(self: *const Divider, p: gfx.Point) f32 {
        return if (self.owner.axis == .horizontal) p.x else p.y;
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(Divider);
        if (ctx.target != w or !ctx.isTargetOrBubble()) return;
        const sp = self.owner;
        switch (e) {
            .pointer_down => |b| if (b.button == .left) {
                self.dragging = true;
                self.grab = self.along(b.pos);
                ctx.capture(w);
                ctx.handle();
                w.invalidate();
            },
            .pointer_move => |m| if (self.dragging) {
                if (!m.buttons.left) {
                    self.dragging = false;
                    w.invalidate();
                    return;
                }
                // Compute the target first-pane size in splitter coordinates so multiple
                // pointer_move events before the next layout pass don't accumulate deltas.
                const want = self.along(w.bounds.origin()) + self.along(m.pos) - self.along(sp.base.contentRect().origin()) - self.grab;
                const hi = @max(0, sp.span - sp.min_second);
                const next = std.math.clamp(want, @min(sp.min_first, hi), hi);
                if (next != sp.firstSize()) {
                    sp.setFirstSize(next);
                    sp.on_change.call(sp);
                }
                ctx.handle();
            },
            .pointer_up => |b| if (b.button == .left and self.dragging) {
                self.dragging = false;
                ctx.handle();
                w.invalidate();
            },
            .capture_lost => {
                self.dragging = false;
                w.invalidate();
            },
            .pointer_enter, .pointer_leave => w.invalidate(),
            else => {},
        }
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .separator };
    }
};
