//! A horizontal slider over a numeric range. Drag the thumb or click the track; the arrow
//! keys step, Page Up/Down take ten steps, Home/End jump to the ends.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Widget = core.Widget;
const Ui = core.Ui;

pub const Slider = struct {
    base: Widget,
    min: f64,
    max: f64,
    value: f64,
    /// Values snap to multiples of `step` from `min`; 0 is continuous (keys move 1/100).
    step: f64,
    on_change: core.Callback(*Slider),
    dragging: bool = false,
    /// Wheel movement not yet turned into a step (touchpads send fractions of a notch).
    wheel_acc: f32 = 0,

    const thumb_d: f32 = 20;
    const track_h: f32 = 4;

    pub const Options = struct {
        /// The value at the left end.
        min: f64 = 0,
        /// The value at the right end.
        max: f64 = 100,
        /// The initial value (clamped to `min`..`max`).
        value: f64 = 0,
        /// Values snap to multiples of `step` from `min`; 0 is continuous (keys move 1/100).
        step: f64 = 1,
        /// The value changed (dragging, clicking the track, the keyboard, or the wheel while
        /// focused).
        on_change: core.Callback(*Slider) = .none,
        /// Disabled controls are greyed out, ignore input and are skipped by Tab.
        enabled: bool = true,
        layout: core.Layout = .{ .min_width = 120 },
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .event = event,
        .describe = describe,
        .act = act,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*Slider {
        const self = try gpa.create(Slider);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .min = opts.min,
            .max = @max(opts.min, opts.max),
            .value = opts.min,
            .step = opts.step,
            .on_change = opts.on_change,
        };
        self.value = self.snap(opts.value);
        self.base.flags.focusable = true;
        self.base.flags.enabled = opts.enabled;
        return self;
    }

    pub fn widget(self: *Slider) *Widget {
        return &self.base;
    }

    fn snap(self: *const Slider, v: f64) f64 {
        var x = std.math.clamp(v, self.min, self.max);
        if (self.step > 0) {
            x = self.min + @round((x - self.min) / self.step) * self.step;
            x = std.math.clamp(x, self.min, self.max);
        }
        return x;
    }

    /// Sets the value (snapped and clamped) without running on_change.
    pub fn setValue(self: *Slider, v: f64) void {
        const x = self.snap(v);
        if (x == self.value) return;
        self.value = x;
        self.base.invalidate();
        self.base.a11yChanged(.range);
    }

    /// Sets the value as the user would: runs on_change when it changes.
    fn userSet(self: *Slider, v: f64) void {
        const before = self.value;
        self.setValue(v);
        if (self.value != before) self.on_change.call(self);
    }

    fn keyStep(self: *const Slider) f64 {
        return if (self.step > 0) self.step else (self.max - self.min) / 100;
    }

    fn fraction(self: *const Slider) f32 {
        if (self.max <= self.min) return 0;
        return @floatCast((self.value - self.min) / (self.max - self.min));
    }

    /// The thumb's travel: from the first thumb centre to the last.
    fn travel(w: *Widget) struct { x0: f32, len: f32 } {
        const r = w.contentRect();
        return .{ .x0 = r.x + thumb_d / 2, .len = @max(0, r.w - thumb_d) };
    }

    fn valueAt(self: *Slider, x: f32) f64 {
        const tr = travel(&self.base);
        if (tr.len <= 0) return self.min;
        const f: f64 = std.math.clamp((x - tr.x0) / tr.len, 0, 1);
        return self.min + f * (self.max - self.min);
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(Slider));
    }

    fn measure(_: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const w = if (std.math.isInf(available.w)) 200 else available.w;
        return .{ .w = w, .h = ui.theme.control_height };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(Slider);
        const t = ctx.theme;
        const c = ctx.canvas;
        const r = w.contentRect();
        const enabled = w.isEnabled();
        const tr = travel(w);
        const cy = r.y + r.h / 2;
        const cx = tr.x0 + tr.len * self.fraction();

        const track: gfx.Rect = .{ .x = r.x, .y = cy - track_h / 2, .w = r.w, .h = track_h };
        c.fillRoundRect(track, track_h / 2, if (enabled) t.control_border_strong else t.control_bg_disabled);
        const filled: gfx.Rect = .{ .x = r.x, .y = track.y, .w = cx - r.x, .h = track_h };
        c.fillRoundRect(filled, track_h / 2, if (enabled) t.accent else t.accent_disabled);

        const thumb: gfx.Rect = .{ .x = cx - thumb_d / 2, .y = cy - thumb_d / 2, .w = thumb_d, .h = thumb_d };
        c.fillEllipse(thumb, t.control_bg);
        c.strokeEllipse(thumb.inset(0.5), t.control_border, 1);
        const dot: f32 = if (self.dragging) 0.32 else if (w.flags.hovered) 0.24 else 0.28;
        c.fillEllipse(thumb.inset(thumb_d * dot), if (!enabled) t.accent_disabled else if (self.dragging) t.accent_pressed else if (w.flags.hovered) t.accent_hover else t.accent);
        ctx.focusRing(w, thumb, thumb_d / 2);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(Slider);
        if (!ctx.isTargetOrBubble() or ctx.target != w) return;
        switch (e) {
            .pointer_down => |b| if (b.button == .left) {
                self.dragging = true;
                ctx.capture(w);
                self.userSet(self.valueAt(b.pos.x));
                ctx.handle();
                w.invalidate();
            },
            .pointer_move => |m| if (self.dragging) {
                if (!m.buttons.left) {
                    self.dragging = false;
                    w.invalidate();
                    return;
                }
                self.userSet(self.valueAt(m.pos.x));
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
            .key_down => |k| if (k.mods.only(.none)) {
                const s = self.keyStep();
                const target: ?f64 = switch (k.key) {
                    .left, .down => self.value - s,
                    .right, .up => self.value + s,
                    .page_down => self.value - 10 * s,
                    .page_up => self.value + 10 * s,
                    .home => self.min,
                    .end => self.max,
                    else => null,
                };
                if (target) |v| {
                    self.userSet(v);
                    ctx.handle();
                }
            },
            // Only while focused, so wheeling over the slider in a ScrollView scrolls the page.
            // Up (away from the user) increases the value, like the Up key.
            .wheel => |wh| if (w.flags.focused) {
                self.wheel_acc += wh.delta.y;
                const notches = @trunc(self.wheel_acc);
                if (notches != 0) {
                    self.wheel_acc -= notches;
                    self.userSet(self.value + notches * self.keyStep());
                }
                ctx.handle();
            },
            else => {},
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(Slider);
        const step = self.keyStep();
        return .{ .role = .slider, .range = .{
            .min = self.min,
            .max = self.max,
            .value = self.value,
            .small_step = step,
            .large_step = @max(step, (self.max - self.min) / 10),
        } };
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        switch (a) {
            .set_range => |v| w.as(Slider).userSet(v),
            else => return false,
        }
        return true;
    }
};
