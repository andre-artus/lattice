//! A number box: a text field for a number, with step buttons. Up/Down step, Page Up/Down
//! take ten steps; typed text is parsed and clamped when Enter is pressed or focus leaves.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const TextBox = @import("textbox.zig").TextBox;
const Widget = core.Widget;
const Ui = core.Ui;

pub const NumberBox = struct {
    base: Widget,
    box: *TextBox,
    up: *Spin,
    down: *Spin,
    value: f64,
    min: f64,
    max: f64,
    step: f64,
    /// Digits after the decimal point when shown.
    decimals: u8,
    on_change: core.Callback(*NumberBox),
    buf: [64]u8 = undefined,
    /// Wheel movement not yet turned into a step (touchpads send fractions of a notch).
    wheel_acc: f32 = 0,

    const spin_w: f32 = 26;

    pub const Options = struct {
        /// The initial value (clamped to `min`..`max`).
        value: f64 = 0,
        /// The smallest value allowed.
        min: f64 = -std.math.inf(f64),
        /// The largest value allowed.
        max: f64 = std.math.inf(f64),
        /// How much the spin buttons, Up/Down and the mouse wheel (while focused) change the
        /// value; Page Up/Down take ten steps.
        step: f64 = 1,
        /// Digits after the decimal point when shown.
        decimals: u8 = 0,
        /// The value changed (typed and confirmed, spun or stepped).
        on_change: core.Callback(*NumberBox) = .none,
        /// Disabled controls are greyed out, ignore input and are skipped by Tab.
        enabled: bool = true,
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .event = event,
        .describe = describe,
        .act = act,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*NumberBox {
        const self = try gpa.create(NumberBox);
        errdefer gpa.destroy(self);
        const box = try TextBox.create(gpa, .{});
        errdefer box.base.destroy();
        const up = try Spin.create(gpa, self, true);
        errdefer up.base.destroy();
        const down = try Spin.create(gpa, self, false);
        errdefer down.base.destroy();
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .box = box,
            .up = up,
            .down = down,
            .value = 0,
            .min = opts.min,
            .max = @max(opts.min, opts.max),
            .step = opts.step,
            .decimals = opts.decimals,
            .on_change = opts.on_change,
        };
        box.trailing = 2 * spin_w;
        box.on_submit = .of(NumberBox, self, onCommit);
        box.on_blur = .of(NumberBox, self, onCommit);
        try self.base.children.ensureTotalCapacity(gpa, 3);
        // From here on the widget tree owns the parts.
        self.base.addChild(&box.base) catch unreachable;
        self.base.addChild(&up.base) catch unreachable;
        self.base.addChild(&down.base) catch unreachable;
        self.base.flags.enabled = opts.enabled;
        self.value = self.clamp(opts.value);
        self.showValue();
        return self;
    }

    pub fn widget(self: *NumberBox) *Widget {
        return &self.base;
    }

    fn clamp(self: *const NumberBox, v: f64) f64 {
        if (std.math.isNan(v)) return self.value;
        return std.math.clamp(v, self.min, self.max);
    }

    /// Sets the value (clamped) without running on_change.
    pub fn setValue(self: *NumberBox, v: f64) void {
        self.value = self.clamp(v);
        self.showValue();
    }

    fn userSet(self: *NumberBox, v: f64) void {
        const before = self.value;
        self.setValue(v);
        if (self.value != before) self.on_change.call(self);
    }

    /// Steps by `n` steps (negative: down), as the buttons do.
    pub fn stepBy(self: *NumberBox, n: f64) void {
        if (!self.base.isEnabled()) return;
        self.commitText();
        self.userSet(self.value + n * self.step);
    }

    fn showValue(self: *NumberBox) void {
        const s = format(&self.buf, self.value, self.decimals);
        self.box.setText(s) catch {};
        self.box.edit.moveTo(s.len, false);
        self.base.a11yChanged(.value);
    }

    fn format(buf: []u8, v: f64, decimals: u8) []const u8 {
        switch (@min(decimals, 8)) {
            inline 0...8 => |p| return std.fmt.bufPrint(buf, std.fmt.comptimePrint("{{d:.{d}}}", .{p}), .{v}) catch "",
            else => unreachable,
        }
    }

    /// Parses the typed text; bad text goes back to the current value.
    fn commitText(self: *NumberBox) void {
        const t = std.mem.trim(u8, self.box.text(), " \t");
        const v = std.fmt.parseFloat(f64, t) catch {
            self.showValue();
            return;
        };
        self.userSet(v);
        self.showValue();
    }

    fn onCommit(self: *NumberBox, _: *TextBox) void {
        self.commitText();
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(NumberBox));
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(NumberBox);
        _ = self.up.base.measure(ui, available);
        _ = self.down.base.measure(ui, available);
        return self.box.base.measure(ui, available);
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(NumberBox);
        self.box.base.arrange(ui, r);
        const h = @max(0, r.h - 8);
        const y = r.y + 4;
        self.down.base.arrange(ui, .{ .x = r.right() - 4 - spin_w, .y = y, .w = spin_w, .h = h });
        self.up.base.arrange(ui, .{ .x = r.right() - 4 - 2 * spin_w, .y = y, .w = spin_w, .h = h });
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(NumberBox);
        if (ctx.phase != .bubble and ctx.target != w) return;
        switch (e) {
            .key_down => |k| if (k.mods.only(.none)) {
                const n: f64 = switch (k.key) {
                    .up => 1,
                    .down => -1,
                    .page_up => 10,
                    .page_down => -10,
                    else => return,
                };
                self.stepBy(n);
                self.box.selectAll();
                ctx.handle();
            },
            // Only while focused, so wheeling over the box in a ScrollView scrolls the page.
            .wheel => |wh| if (self.box.base.flags.focused) {
                self.wheel_acc += wh.delta.y;
                const notches = @trunc(self.wheel_acc);
                if (notches != 0) {
                    self.wheel_acc -= notches;
                    self.stepBy(notches);
                    self.box.selectAll();
                }
                ctx.handle();
            },
            else => {},
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(NumberBox);
        const finite = !std.math.isInf(self.min) and !std.math.isInf(self.max);
        return .{
            .role = .spinner,
            .value = self.box.text(),
            .range = if (finite) .{ .min = self.min, .max = self.max, .value = self.value, .small_step = self.step, .large_step = self.step * 10 } else null,
        };
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        const self = w.as(NumberBox);
        switch (a) {
            .set_range => |v| self.userSet(v),
            .set_value => |s| {
                const v = std.fmt.parseFloat(f64, std.mem.trim(u8, s, &std.ascii.whitespace)) catch return false;
                self.userSet(v);
            },
            else => return false,
        }
        self.showValue();
        return true;
    }
};

/// One of the number box's step buttons.
const Spin = struct {
    base: Widget,
    owner: *NumberBox,
    up: bool,

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    fn create(gpa: std.mem.Allocator, owner: *NumberBox, up: bool) !*Spin {
        const self = try gpa.create(Spin);
        self.* = .{ .base = .init(&vtable, gpa, .{}), .owner = owner, .up = up };
        self.base.cursor = .arrow;
        return self;
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(Spin));
    }

    fn measure(_: *Widget, _: *Ui, _: gfx.Size) gfx.Size {
        return .{ .w = NumberBox.spin_w, .h = 24 };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(Spin);
        const t = ctx.theme;
        const r = w.localBounds();
        const enabled = w.isEnabled();
        if (enabled and w.flags.hovered) ctx.canvas.fillRoundRect(r, t.radius, if (w.flags.pressed) t.subtle_pressed else t.subtle_hover);
        const color = if (enabled) t.text_muted else t.text_disabled;
        const cx = r.x + r.w / 2;
        const cy = r.y + r.h / 2;
        const d: f32 = if (self.up) -1 else 1;
        const s: gfx.Stroke = .{ .width = 1.25, .cap = .round };
        ctx.canvas.drawLine(.{ .x = cx - 4.5, .y = cy - 2 * d }, .{ .x = cx, .y = cy + 2.5 * d }, color, s);
        ctx.canvas.drawLine(.{ .x = cx, .y = cy + 2.5 * d }, .{ .x = cx + 4.5, .y = cy - 2 * d }, color, s);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(Spin);
        if (ctx.target != w or !ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_down => |b| if (b.button == .left) {
                w.flags.pressed = true;
                ctx.capture(w);
                ctx.focus(&self.owner.box.base);
                self.owner.stepBy(if (self.up) 1 else -1);
                ctx.handle();
            },
            .pointer_up => |b| if (b.button == .left) {
                w.flags.pressed = false;
                w.invalidate();
                ctx.handle();
            },
            .pointer_enter, .pointer_leave => w.invalidate(),
            .capture_lost => w.flags.pressed = false,
            else => {},
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        return .{ .role = .button, .name = if (w.as(Spin).up) "Increase" else "Decrease" };
    }
};
