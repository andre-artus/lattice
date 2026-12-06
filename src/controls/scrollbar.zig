//! A slim scroll bar: a thin thumb that widens under the pointer. Drag the thumb, click the
//! track to page, or use the wheel. Hidden (and click-through) while there's nothing to
//! scroll. Owned by scrolling controls; it reports changes through `on_scroll`.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Widget = core.Widget;
const Ui = core.Ui;

pub const ScrollBar = struct {
    base: Widget,
    axis: Axis,
    /// The scroll offset, 0..maxValue().
    value: f32 = 0,
    /// Length of the content.
    extent: f32 = 0,
    /// Length of the visible part.
    viewport: f32 = 0,
    /// Distance per wheel notch.
    step: f32 = 48,
    on_scroll: core.Callback(*ScrollBar),
    /// While dragging: where in the thumb it was grabbed.
    grab: ?f32 = null,

    pub const Axis = enum { vertical, horizontal };

    pub const Options = struct {
        axis: Axis = .vertical,
        on_scroll: core.Callback(*ScrollBar) = .none,
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*ScrollBar {
        const self = try gpa.create(ScrollBar);
        self.* = .{ .base = .init(&vtable, gpa, opts.layout), .axis = opts.axis, .on_scroll = opts.on_scroll };
        self.base.flags.hit_test = false;
        return self;
    }

    pub fn widget(self: *ScrollBar) *Widget {
        return &self.base;
    }

    pub fn maxValue(self: *const ScrollBar) f32 {
        return @max(0, self.extent - self.viewport);
    }

    /// There's something to scroll.
    pub fn needed(self: *const ScrollBar) bool {
        return self.extent > self.viewport + 0.5;
    }

    /// Updates the content and visible lengths (no callback).
    pub fn setRange(self: *ScrollBar, extent: f32, viewport: f32) void {
        self.extent = extent;
        self.viewport = viewport;
        self.value = std.math.clamp(self.value, 0, self.maxValue());
        self.base.flags.hit_test = self.needed();
        self.base.invalidate();
    }

    /// Sets the offset (clamped; no callback). Returns whether it changed.
    pub fn setValue(self: *ScrollBar, v: f32) bool {
        const c = std.math.clamp(v, 0, self.maxValue());
        if (c == self.value) return false;
        self.value = c;
        self.base.invalidate();
        return true;
    }

    /// Scrolls as the user would: sets the offset and calls on_scroll if it changed.
    pub fn scrollTo(self: *ScrollBar, v: f32) void {
        if (self.setValue(v)) self.on_scroll.call(self);
    }

    fn length(self: *const ScrollBar) f32 {
        const r = self.base.bounds;
        return if (self.axis == .vertical) r.h else r.w;
    }

    fn thumbLength(self: *const ScrollBar) f32 {
        const len = self.length();
        if (self.extent <= 0) return len;
        return @min(len, @max(24, len * self.viewport / self.extent));
    }

    /// Start of the thumb along the bar.
    fn thumbStart(self: *const ScrollBar) f32 {
        const travel = self.length() - self.thumbLength();
        const m = self.maxValue();
        return if (m <= 0) 0 else travel * self.value / m;
    }

    fn along(self: *const ScrollBar, p: gfx.Point) f32 {
        return if (self.axis == .vertical) p.y else p.x;
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(ScrollBar));
    }

    fn measure(w: *Widget, ui: *Ui, _: gfx.Size) gfx.Size {
        const t = ui.theme.scrollbar_size;
        return if (w.as(ScrollBar).axis == .vertical) .{ .w = t } else .{ .h = t };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(ScrollBar);
        if (!self.needed()) return;
        const t = ctx.theme;
        const c = ctx.canvas;
        const wide = w.flags.hovered or self.grab != null;
        const r = w.localBounds();
        if (wide) c.fillRoundRect(r, @min(r.w, r.h) / 2, t.subtle_hover);
        const thick: f32 = if (wide) 6 else 2;
        const s = self.thumbStart();
        const l = self.thumbLength();
        const inset: f32 = 2;
        const thumb: gfx.Rect = switch (self.axis) {
            .vertical => .{ .x = r.w - thick - 3, .y = s + inset, .w = thick, .h = l - 2 * inset },
            .horizontal => .{ .x = s + inset, .y = r.h - thick - 3, .w = l - 2 * inset, .h = thick },
        };
        c.fillRoundRect(thumb, thick / 2, if (wide) t.scrollbar_thumb else t.scrollbar_thumb.withAlpha(0.7));
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(ScrollBar);
        if (ctx.target != w or !ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_enter, .pointer_leave => w.invalidate(),
            .pointer_down => |b| if (b.button == .left and self.needed()) {
                const p = self.along(b.pos);
                const s = self.thumbStart();
                if (p >= s and p < s + self.thumbLength()) {
                    self.grab = p - s;
                } else {
                    const page = @max(self.viewport - self.step, self.step);
                    self.scrollTo(if (p < s) self.value - page else self.value + page);
                }
                ctx.capture(w);
                ctx.handle();
                w.invalidate();
            },
            .pointer_move => |m| if (self.grab) |g| {
                if (!m.buttons.left) {
                    self.grab = null;
                    w.invalidate();
                    return;
                }
                const travel = self.length() - self.thumbLength();
                if (travel > 0) self.scrollTo((self.along(m.pos) - g) / travel * self.maxValue());
                ctx.handle();
            },
            .pointer_up => |b| if (b.button == .left) {
                self.grab = null;
                ctx.handle();
                w.invalidate();
            },
            .capture_lost => {
                self.grab = null;
                w.invalidate();
            },
            .wheel => |wh| {
                const d = if (self.axis == .vertical) wh.delta.y else -wh.delta.x;
                const before = self.value;
                self.scrollTo(self.value - d * self.step);
                if (self.value != before) ctx.handle();
            },
            else => {},
        }
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .scroll_bar };
    }
};
