//! A progress bar: a thin track filled from the left by `value` (0..1), or, when the amount
//! of work is unknown, an animated segment sweeping across ("indeterminate").

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Widget = core.Widget;
const Ui = core.Ui;

/// A progress bar. Not focusable; screen readers see it as a range.
pub const ProgressBar = struct {
    base: Widget,
    /// 0..1.
    value: f32,
    indeterminate: bool,
    /// Animation position of the indeterminate segment, 0..1.
    phase: f32 = 0,
    timer: usize = 0,

    const bar_h: f32 = 4;
    const frame_ms = 16;
    /// One sweep takes this long.
    const sweep_ms: f32 = 1600;

    pub const Options = struct {
        /// How much is done, 0..1 (clamped).
        value: f32 = 0,
        /// Animate a sweeping segment instead of showing `value` (unknown amount of work).
        indeterminate: bool = false,
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    /// Creates a progress bar. The caller owns it until it is added to a container.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*ProgressBar {
        const self = try gpa.create(ProgressBar);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .value = std.math.clamp(opts.value, 0, 1),
            .indeterminate = opts.indeterminate,
        };
        self.base.flags.hit_test = false;
        return self;
    }

    /// The bar's tree node, for containers and the `Widget` methods.
    pub fn widget(self: *ProgressBar) *Widget {
        return &self.base;
    }

    /// Sets how much is done, 0..1 (clamped), and redraws.
    pub fn setValue(self: *ProgressBar, v: f32) void {
        const x = std.math.clamp(v, 0, 1);
        if (x == self.value) return;
        self.value = x;
        self.base.invalidate();
        self.base.a11yChanged(.range);
    }

    /// Switches between the sweeping animation (true) and showing `value` (false).
    pub fn setIndeterminate(self: *ProgressBar, on: bool) void {
        if (self.indeterminate == on) return;
        self.indeterminate = on;
        if (!on) self.stopAnimation();
        self.base.invalidate();
    }

    fn stopAnimation(self: *ProgressBar) void {
        if (self.timer != 0) if (self.base.ui) |ui| ui.stopTimer(self.timer);
        self.timer = 0;
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(ProgressBar));
    }

    fn measure(_: *Widget, _: *Ui, available: gfx.Size) gfx.Size {
        const w = if (std.math.isInf(available.w)) 200 else available.w;
        return .{ .w = w, .h = bar_h + 8 };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(ProgressBar);
        const t = ctx.theme;
        const c = ctx.canvas;
        const r = w.contentRect();
        const enabled = w.isEnabled();
        const fill = if (enabled) t.accent else t.accent_disabled;
        const y = r.y + (r.h - bar_h) / 2;
        // A hairline track under the bar.
        c.fillRoundRect(.{ .x = r.x, .y = y + bar_h / 2 - 0.5, .w = r.w, .h = 1 }, 0.5, t.control_border_strong);

        if (self.indeterminate) {
            // Start the animation the first time we're drawn (and again after re-parenting).
            if (!ctx.ui.hasTimer(self.timer)) self.timer = ctx.ui.startTimer(w, frame_ms);
            // A segment 40% wide sliding in from the left edge and out past the right.
            const seg = r.w * 0.4;
            const x0 = r.x - seg + (r.w + seg) * self.phase;
            const a = @max(r.x, x0);
            const b = @min(r.right(), x0 + seg);
            if (b > a) c.fillRoundRect(.{ .x = a, .y = y, .w = b - a, .h = bar_h }, bar_h / 2, fill);
        } else if (self.value > 0) {
            c.fillRoundRect(.{ .x = r.x, .y = y, .w = r.w * self.value, .h = bar_h }, bar_h / 2, fill);
        }
    }

    fn event(w: *Widget, _: *core.EventContext, e: core.Event) void {
        const self = w.as(ProgressBar);
        switch (e) {
            .timer => |id| if (id == self.timer) {
                if (!self.indeterminate or !w.isVisible()) {
                    self.stopAnimation();
                    return;
                }
                self.phase += frame_ms / sweep_ms;
                if (self.phase >= 1) self.phase -= 1;
                w.invalidate();
            },
            else => {},
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(ProgressBar);
        if (self.indeterminate) return .{ .role = .progress_bar };
        return .{ .role = .progress_bar, .range = .{ .min = 0, .max = 100, .value = @round(self.value * 1000) / 10, .read_only = true } };
    }
};
