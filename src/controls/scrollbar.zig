//! A slim scroll bar: a thin thumb that widens under the pointer. Drag the thumb, click the
//! track to page, or use the wheel. Hidden (and click-through) while there's nothing to
//! scroll. Owned by scrolling controls; it reports changes through `on_scroll`.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Widget = core.Widget;
const Ui = core.Ui;

/// How a scrollable control reveals the current row or item when it moves.
pub const ScrollMode = enum {
    /// Scroll only when the item would leave the visible area (the default).
    edge,
    /// Keep the current item near the vertical middle of the visible area while
    /// navigating, letting it walk to the edges near the start and end of the content.
    center,
};

/// Internal hint for how a reveal was triggered (drives non-reversing `.center` mode).
pub const RevealDir = enum {
    /// Keep in view at the nearest edge (mouse clicks/drags, same-row horizontal moves).
    edge,
    /// Step toward lower offsets (Up arrow, parent, wrapping to previous tile row).
    up,
    /// Step toward higher offsets (Down arrow, first child, wrapping to next tile row).
    down,
    /// Jump or programmatic reveal (PageUp/PageDown, Home/End, type-ahead, API calls).
    any,
};

/// Computes the unclamped target scroll offset to reveal an item spanning
/// `[item_top, item_top + item_h]` inside a viewport of height `view_h` currently
/// scrolled to `offset`. Callers clamp the result to `[0, max_offset]`.
pub fn revealOffset(comptime T: type, mode: ScrollMode, dir: RevealDir, offset: T, item_top: T, item_h: T, view_h: T) T {
    const item_bottom = item_top + item_h;
    if (mode == .edge or dir == .edge) {
        if (item_top < offset) return item_top;
        if (item_bottom > offset + view_h) return item_bottom - view_h;
        return offset;
    }
    const centered = item_top - @max(@as(T, 0), view_h - item_h) / 2;
    return switch (dir) {
        .edge => unreachable,
        .any => centered,
        .down => if (item_top < offset or item_bottom > offset + view_h) centered else @max(offset, centered),
        .up => if (item_top < offset or item_bottom > offset + view_h) centered else @min(offset, centered),
    };
}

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

test "revealOffset: edge and non-reversing sticky center" {
    const eq = std.testing.expectEqual;
    // Viewport 320 (10 rows of 32); centered offset for row r is r*32 - 144.
    // Edge mode: unchanged while inside, nudged at top/bottom.
    try eq(@as(f32, 64), revealOffset(f32, .edge, .down, 64, 128, 32, 320));
    try eq(@as(f32, 32), revealOffset(f32, .edge, .up, 64, 32, 32, 320));
    try eq(@as(f32, 96), revealOffset(f32, .edge, .down, 64, 384, 32, 320));

    // Center mode walking down from top: rows 0..4 stay at 0, row 5 starts centering.
    try eq(@as(f32, 0), revealOffset(f32, .center, .down, 0, 128, 32, 320));
    try eq(@as(f32, 16), revealOffset(f32, .center, .down, 0, 160, 32, 320));
    try eq(@as(f32, 48), revealOffset(f32, .center, .down, 16, 192, 32, 320));

    // Non-reversing when off-center: pressing Down in top half never scrolls up,
    // and pressing Up in bottom half never scrolls down.
    try eq(@as(f32, 320), revealOffset(f32, .center, .down, 320, 384, 32, 320));
    try eq(@as(f32, 320), revealOffset(f32, .center, .up, 320, 544, 32, 320));
    // Once Up reaches/passes the middle (row 14: centered = 304 < 320), it scrolls up.
    try eq(@as(f32, 304), revealOffset(f32, .center, .up, 320, 448, 32, 320));

    // Off-screen target (e.g. after mouse-wheel scrolling) centers immediately.
    try eq(@as(f32, 208), revealOffset(f32, .center, .down, 640, 352, 32, 320));
    try eq(@as(f32, 496), revealOffset(f32, .center, .up, 0, 640, 32, 320));

    // Click (.edge dir) keeps visible items put even in .center mode.
    try eq(@as(f32, 320), revealOffset(f32, .center, .edge, 320, 576, 32, 320));

    // Jump (.any dir) always centers, and f64 works identically.
    try eq(@as(f64, 16), revealOffset(f64, .center, .any, 320, 160, 32, 320));

    // Viewport shorter than one item aligns to the item's top.
    try eq(@as(f32, 96), revealOffset(f32, .center, .any, 0, 96, 32, 20));
}
