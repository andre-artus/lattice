//! A check box: on, off and (optionally) indeterminate. Click, Space or its access key
//! advances the state and runs `on_change`.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Press = @import("press.zig").Press;
const Widget = core.Widget;
const Ui = core.Ui;

pub const CheckState = enum { unchecked, checked, indeterminate };

pub const CheckBox = struct {
    base: Widget,
    caption: core.AccessText,
    state: CheckState,
    /// Clicking cycles through indeterminate too.
    three_state: bool,
    on_change: core.Callback(*CheckBox),
    press: Press = .{},
    cache: core.TextCache = .{},

    const gap: f32 = 8;

    pub const Options = struct {
        /// "&" marks the access key.
        text: []const u8 = "",
        /// The initial state.
        state: CheckState = .unchecked,
        /// Clicking cycles through `indeterminate` too (otherwise only checked and unchecked).
        three_state: bool = false,
        /// The user changed the state (click, Space or the access key).
        on_change: core.Callback(*CheckBox) = .none,
        /// Disabled controls are greyed out, ignore input and are skipped by Tab.
        enabled: bool = true,
        layout: core.Layout = .{ .align_x = .start, .align_y = .start },
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .event = event,
        .activate = activate,
        .describe = describe,
        .act = act,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*CheckBox {
        const self = try gpa.create(CheckBox);
        errdefer gpa.destroy(self);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .caption = try .parse(gpa, opts.text),
            .state = opts.state,
            .three_state = opts.three_state,
            .on_change = opts.on_change,
        };
        self.base.flags.focusable = true;
        self.base.flags.enabled = opts.enabled;
        self.base.access_key = self.caption.key;
        return self;
    }

    pub fn widget(self: *CheckBox) *Widget {
        return &self.base;
    }

    pub fn isChecked(self: *const CheckBox) bool {
        return self.state == .checked;
    }

    /// Sets the state without running on_change.
    pub fn setState(self: *CheckBox, s: CheckState) void {
        if (self.state == s) return;
        self.state = s;
        self.base.invalidate();
        self.base.a11yChanged(.toggle);
    }

    pub fn setChecked(self: *CheckBox, on: bool) void {
        self.setState(if (on) .checked else .unchecked);
    }

    /// Advances the state as a click would, and runs on_change.
    pub fn toggle(self: *CheckBox) void {
        if (!self.base.isEnabled()) return;
        self.state = switch (self.state) {
            .unchecked => .checked,
            .checked => if (self.three_state) .indeterminate else .unchecked,
            .indeterminate => .unchecked,
        };
        self.base.invalidate();
        self.base.a11yChanged(.toggle);
        self.on_change.call(self);
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        if (a != .toggle) return false;
        w.as(CheckBox).toggle();
        return true;
    }

    fn destroy(w: *Widget) void {
        const self = w.as(CheckBox);
        self.cache.drop();
        self.caption.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, _: gfx.Size) gfx.Size {
        const self = w.as(CheckBox);
        const t = ui.theme;
        var s: gfx.Size = .{ .w = t.check_size, .h = @max(t.check_size, t.control_height) };
        if (self.caption.text.len > 0) {
            if (self.cache.get(ui, self.caption.text, t.body, .{})) |l| {
                const ts = l.size();
                s.w += gap + ts.w;
                s.h = @max(s.h, ts.h);
            }
        }
        return s;
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(CheckBox);
        const t = ctx.theme;
        const c = ctx.canvas;
        const content = w.contentRect();
        const enabled = w.isEnabled();
        const pressed = self.press.looksPressed(w);
        const hovered = w.flags.hovered;
        const size = t.check_size;
        const box: gfx.Rect = .{ .x = content.x, .y = content.y + (content.h - size) / 2, .w = size, .h = size };

        if (self.state == .unchecked) {
            const bg = if (!enabled) t.control_bg_disabled else if (pressed) t.control_bg_pressed else if (hovered) t.control_bg_hover else t.control_bg;
            c.fillRoundRect(box, t.radius, bg);
            c.strokeRoundRect(box, t.radius, if (enabled) t.control_border_strong else t.text_disabled, 1);
        } else {
            const bg = if (!enabled) t.accent_disabled else if (pressed) t.accent_pressed else if (hovered) t.accent_hover else t.accent;
            c.fillRoundRect(box, t.radius, bg);
            const fg = if (enabled) t.on_accent else t.on_accent_disabled;
            const k = size / 20;
            if (self.state == .checked) {
                var path = gfx.Path.init(w.gpa);
                defer path.deinit();
                path.moveTo(.{ .x = box.x + 5.5 * k, .y = box.y + 10.5 * k }) catch return;
                path.lineTo(.{ .x = box.x + 8.5 * k, .y = box.y + 13.5 * k }) catch return;
                path.lineTo(.{ .x = box.x + 14.5 * k, .y = box.y + 7 * k }) catch return;
                c.strokePath(&path, fg, .{ .width = 1.5 * k, .cap = .round, .join = .round });
            } else {
                c.drawLine(.{ .x = box.x + 6 * k, .y = box.y + 10 * k }, .{ .x = box.x + 14 * k, .y = box.y + 10 * k }, fg, .{ .width = 1.5 * k, .cap = .round });
            }
        }

        if (self.caption.text.len > 0) {
            if (self.cache.get(ctx.ui, self.caption.text, t.body, .{})) |layout| {
                const s = layout.size();
                const origin: gfx.Point = .{ .x = box.right() + gap, .y = content.y + (content.h - s.h) / 2 };
                ctx.accessText(layout, origin, if (enabled) t.text else t.text_disabled, &self.caption);
            }
        }
        ctx.focusRing(w, w.localBounds(), t.radius);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(CheckBox);
        if (self.press.event(w, ctx, e, false)) self.toggle();
    }

    fn activate(w: *Widget, ui: *Ui) void {
        ui.setFocus(w);
        w.as(CheckBox).toggle();
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(CheckBox);
        return .{
            .role = .checkbox,
            .name = self.caption.text,
            .access_key = self.caption.key,
            .toggle = switch (self.state) {
                .unchecked => .off,
                .checked => .on,
                .indeterminate => .mixed,
            },
        };
    }
};
