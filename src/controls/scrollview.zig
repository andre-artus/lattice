//! A viewport onto content larger than itself: vertical scrolling by default, horizontal on
//! request. The wheel scrolls (Shift+wheel sideways); slim scroll bars overlay the right
//! and bottom edges; focusing a widget inside scrolls it into view.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const ScrollBar = @import("scrollbar.zig").ScrollBar;
const Widget = core.Widget;
const Ui = core.Ui;

pub const ScrollView = struct {
    base: Widget,
    horizontal: bool,
    vertical: bool,
    offset: gfx.Point = .{},
    /// Size of the content (at least the viewport).
    extent: gfx.Size = .{},
    viewport: gfx.Rect = .{},
    vbar: *ScrollBar,
    hbar: *ScrollBar,
    content: ?*Widget = null,

    pub const Options = struct {
        /// The widget that scrolls (owned).
        content: ?*Widget = null,
        /// Scroll vertically: the content gets its natural height.
        vertical: bool = true,
        /// Scroll sideways: the content gets its natural width (otherwise the view's width).
        horizontal: bool = false,
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .event = event,
        .bring_into_view = bringIntoView,
        .describe = describe,
    };

    /// Takes ownership of `content`.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*ScrollView {
        errdefer if (opts.content) |c| c.destroy();
        const self = try gpa.create(ScrollView);
        errdefer gpa.destroy(self);
        const vbar = try ScrollBar.create(gpa, .{ .axis = .vertical });
        errdefer vbar.base.destroy();
        const hbar = try ScrollBar.create(gpa, .{ .axis = .horizontal });
        errdefer hbar.base.destroy();
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .horizontal = opts.horizontal,
            .vertical = opts.vertical,
            .vbar = vbar,
            .hbar = hbar,
        };
        self.base.flags.clip = true;
        vbar.on_scroll = .of(ScrollView, self, onBar);
        hbar.on_scroll = .of(ScrollView, self, onBar);
        // From here on the widget tree owns the parts.
        try self.base.children.ensureTotalCapacity(gpa, 3);
        errdefer self.base.children.deinit(gpa);
        if (opts.content) |c| self.base.addChild(c) catch unreachable;
        self.base.addChild(&vbar.base) catch unreachable;
        self.base.addChild(&hbar.base) catch unreachable;
        self.content = opts.content;
        return self;
    }

    pub fn widget(self: *ScrollView) *Widget {
        return &self.base;
    }

    /// Replaces the content (the old one is destroyed).
    pub fn setContent(self: *ScrollView, c: ?*Widget) !void {
        if (self.content) |old| old.destroy();
        self.content = null;
        if (c) |new| {
            try self.base.insertChild(0, new);
            self.content = new;
        }
        self.offset = .{};
    }

    /// Scrolls to `p` (clamped to the content).
    pub fn scrollTo(self: *ScrollView, p: gfx.Point) void {
        const max_x = @max(0, self.extent.w - self.viewport.w);
        const max_y = @max(0, self.extent.h - self.viewport.h);
        const ui = self.base.ui;
        const sx = if (ui) |u| u.snap(p.x) else p.x;
        const sy = if (ui) |u| u.snap(p.y) else p.y;
        const o: gfx.Point = .{ .x = std.math.clamp(sx, 0, max_x), .y = std.math.clamp(sy, 0, max_y) };
        if (o.x == self.offset.x and o.y == self.offset.y) return;
        if (self.content) |c| {
            c.bounds.x += self.offset.x - o.x;
            c.bounds.y += self.offset.y - o.y;
        }
        self.offset = o;
        _ = self.vbar.setValue(o.y);
        _ = self.hbar.setValue(o.x);
        self.base.invalidate();
    }

    fn onBar(self: *ScrollView, _: *ScrollBar) void {
        self.scrollTo(.{ .x = self.hbar.value, .y = self.vbar.value });
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(ScrollView));
    }

    fn contentAvailable(self: *const ScrollView, available: gfx.Size) gfx.Size {
        const inf = std.math.inf(f32);
        return .{ .w = if (self.horizontal) inf else available.w, .h = if (self.vertical) inf else available.h };
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(ScrollView);
        _ = self.vbar.base.measure(ui, available);
        _ = self.hbar.base.measure(ui, available);
        const c = self.content orelse return .{};
        const d = c.measure(ui, self.contentAvailable(available));
        return .{ .w = @min(d.w, available.w), .h = @min(d.h, available.h) };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(ScrollView);
        self.viewport = r;
        if (self.content) |c| {
            // Measure again at the final width (wrapped text gets taller as it gets narrower).
            const d = c.measure(ui, self.contentAvailable(r.size()));
            self.extent = .{
                .w = if (self.horizontal) @max(d.w, r.w) else r.w,
                .h = if (self.vertical) @max(d.h, r.h) else r.h,
            };
        } else self.extent = r.size();
        self.offset.x = std.math.clamp(self.offset.x, 0, @max(0, self.extent.w - r.w));
        self.offset.y = std.math.clamp(self.offset.y, 0, @max(0, self.extent.h - r.h));
        if (self.content) |c| {
            c.arrange(ui, .{ .x = r.x - self.offset.x, .y = r.y - self.offset.y, .w = self.extent.w, .h = self.extent.h });
        }

        const b = w.localBounds();
        const t = ui.theme.scrollbar_size;
        self.vbar.setRange(self.extent.h, r.h);
        self.hbar.setRange(self.extent.w, r.w);
        _ = self.vbar.setValue(self.offset.y);
        _ = self.hbar.setValue(self.offset.x);
        const both = self.vbar.needed() and self.hbar.needed();
        const corner: f32 = if (both) t else 0;
        self.vbar.base.arrange(ui, .{ .x = b.w - t, .y = 0, .w = t, .h = b.h - corner });
        self.hbar.base.arrange(ui, .{ .x = 0, .y = b.h - t, .w = b.w - corner, .h = t });
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(ScrollView);
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .wheel => |wh| {
                const before = self.offset;
                var d = wh.delta;
                if (wh.mods.shift and d.x == 0) d = .{ .x = -d.y };
                const step = self.vbar.step;
                self.scrollTo(.{ .x = self.offset.x + d.x * step, .y = self.offset.y - d.y * step });
                // At the end already: let an outer scroller have it.
                if (self.offset.x != before.x or self.offset.y != before.y) ctx.handle();
            },
            else => {},
        }
    }

    fn bringIntoView(w: *Widget, _: *Ui, r: gfx.Rect) gfx.Rect {
        const self = w.as(ScrollView);
        const vp = self.viewport;
        // Scroll by just enough; when `r` is bigger than the viewport its top-left wins.
        var d: gfx.Point = .{};
        if (r.bottom() > vp.bottom()) d.y = r.bottom() - vp.bottom();
        if (r.y - d.y < vp.y) d.y = r.y - vp.y;
        if (r.right() > vp.right()) d.x = r.right() - vp.right();
        if (r.x - d.x < vp.x) d.x = r.x - vp.x;
        const before = self.offset;
        self.scrollTo(before.add(d));
        return r.offset(before.x - self.offset.x, before.y - self.offset.y);
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .pane };
    }
};
