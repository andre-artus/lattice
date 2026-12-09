//! A toggle switch: an on/off pill with a sliding knob. Click, Space or its access key flips
//! it and runs `on_change`.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Press = @import("press.zig").Press;
const Widget = core.Widget;
const Ui = core.Ui;

pub const ToggleSwitch = struct {
    base: Widget,
    caption: core.AccessText,
    on: bool,
    /// Shown after the switch: "On"/"Off" by default; empty strings show nothing.
    on_text: []const u8,
    off_text: []const u8,
    on_change: core.Callback(*ToggleSwitch),
    press: Press = .{},
    cache: core.TextCache = .{},
    on_cache: core.TextCache = .{},
    off_cache: core.TextCache = .{},

    const track_w: f32 = 40;
    const track_h: f32 = 20;
    const gap: f32 = 12;

    pub const Options = struct {
        /// The header above the switch; "&" marks the access key.
        text: []const u8 = "",
        /// The initial state.
        on: bool = false,
        /// Shown beside the switch while it is on. Copied.
        on_text: []const u8 = "On",
        /// Shown beside the switch while it is off. Copied.
        off_text: []const u8 = "Off",
        /// The user flipped the switch (click, Space or the access key).
        on_change: core.Callback(*ToggleSwitch) = .none,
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

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*ToggleSwitch {
        const self = try gpa.create(ToggleSwitch);
        errdefer gpa.destroy(self);
        const on_text = try gpa.dupe(u8, opts.on_text);
        errdefer gpa.free(on_text);
        const off_text = try gpa.dupe(u8, opts.off_text);
        errdefer gpa.free(off_text);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .caption = try .parse(gpa, opts.text),
            .on = opts.on,
            .on_text = on_text,
            .off_text = off_text,
            .on_change = opts.on_change,
        };
        self.base.flags.focusable = true;
        self.base.flags.enabled = opts.enabled;
        self.base.access_key = self.caption.key;
        return self;
    }

    pub fn widget(self: *ToggleSwitch) *Widget {
        return &self.base;
    }

    /// Sets the state without running on_change.
    pub fn setOn(self: *ToggleSwitch, on: bool) void {
        if (self.on == on) return;
        self.on = on;
        self.base.invalidate();
        self.base.a11yChanged(.toggle);
    }

    /// Flips the state as a click would, and runs on_change.
    pub fn toggle(self: *ToggleSwitch) void {
        if (!self.base.isEnabled()) return;
        self.on = !self.on;
        self.base.invalidate();
        self.base.a11yChanged(.toggle);
        self.on_change.call(self);
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        if (a != .toggle) return false;
        w.as(ToggleSwitch).toggle();
        return true;
    }

    fn stateText(self: *const ToggleSwitch) []const u8 {
        return if (self.on) self.on_text else self.off_text;
    }

    fn stateLayout(self: *ToggleSwitch, ui: *Ui) ?*gfx.TextLayout {
        const s = self.stateText();
        if (s.len == 0) return null;
        const c = if (self.on) &self.on_cache else &self.off_cache;
        return c.get(ui, s, ui.theme.body, .{});
    }

    fn destroy(w: *Widget) void {
        const self = w.as(ToggleSwitch);
        self.cache.drop();
        self.on_cache.drop();
        self.off_cache.drop();
        self.caption.deinit(w.gpa);
        w.gpa.free(self.on_text);
        w.gpa.free(self.off_text);
        w.gpa.destroy(self);
    }

    fn headerHeight(self: *ToggleSwitch, ui: *Ui) f32 {
        if (self.caption.text.len == 0) return 0;
        const l = self.cache.get(ui, self.caption.text, ui.theme.body, .{}) orelse return 0;
        return l.size().h + 4;
    }

    fn measure(w: *Widget, ui: *Ui, _: gfx.Size) gfx.Size {
        const self = w.as(ToggleSwitch);
        const t = ui.theme;
        var row_w = track_w;
        // Room for the longer of the two state texts, so the width doesn't jump.
        if (self.on_text.len > 0) {
            if (self.on_cache.get(ui, self.on_text, t.body, .{})) |l| row_w = @max(row_w, track_w + gap + l.size().w);
        }
        if (self.off_text.len > 0) {
            if (self.off_cache.get(ui, self.off_text, t.body, .{})) |l| row_w = @max(row_w, track_w + gap + l.size().w);
        }
        var header_w: f32 = 0;
        if (self.caption.text.len > 0) {
            if (self.cache.get(ui, self.caption.text, t.body, .{})) |l| header_w = l.size().w;
        }
        return .{ .w = @max(row_w, header_w), .h = self.headerHeight(ui) + t.control_height };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(ToggleSwitch);
        const t = ctx.theme;
        const c = ctx.canvas;
        const content = w.contentRect();
        const enabled = w.isEnabled();
        const pressed = self.press.looksPressed(w);
        const hovered = w.flags.hovered;
        const fg_text = if (enabled) t.text else t.text_disabled;

        const header_h = self.headerHeight(ctx.ui);
        if (header_h > 0) {
            if (self.cache.get(ctx.ui, self.caption.text, t.body, .{})) |l| {
                ctx.accessText(l, .{ .x = content.x, .y = content.y }, fg_text, &self.caption);
            }
        }
        const row_y = content.y + header_h;
        const track: gfx.Rect = .{ .x = content.x, .y = row_y + (t.control_height - track_h) / 2, .w = track_w, .h = track_h };
        const knob_d: f32 = if (pressed) 14 else if (hovered and enabled) 14 else 12;
        var knob_x: f32 = undefined;
        if (self.on) {
            c.fillRoundRect(track, track_h / 2, if (!enabled) t.accent_disabled else if (pressed) t.accent_pressed else if (hovered) t.accent_hover else t.accent);
            knob_x = track.right() - track_h / 2;
        } else {
            const bg = if (!enabled) t.control_bg_disabled else if (pressed) t.control_bg_pressed else if (hovered) t.control_bg_hover else t.control_bg;
            c.fillRoundRect(track, track_h / 2, bg);
            c.strokeRoundRect(track.inset(0.5), track_h / 2 - 0.5, if (enabled) t.control_border_strong else t.text_disabled, 1);
            knob_x = track.x + track_h / 2;
        }
        const knob_w = if (pressed) knob_d + 3 else knob_d;
        const kx = if (self.on) knob_x - knob_w + knob_d / 2 else knob_x - knob_d / 2;
        const knob: gfx.Rect = .{ .x = kx, .y = track.y + (track_h - knob_d) / 2, .w = knob_w, .h = knob_d };
        const knob_c = if (self.on) (if (enabled) t.on_accent else t.on_accent_disabled) else (if (enabled) t.text_muted else t.text_disabled);
        c.fillRoundRect(knob, knob_d / 2, knob_c);

        if (self.stateLayout(ctx.ui)) |l| {
            const s = l.size();
            c.drawText(l, .{ .x = track.right() + gap, .y = row_y + (t.control_height - s.h) / 2 }, fg_text);
        }
        ctx.focusRing(w, track, track_h / 2);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(ToggleSwitch);
        if (self.press.event(w, ctx, e, false)) self.toggle();
    }

    fn activate(w: *Widget, ui: *Ui) void {
        ui.setFocus(w);
        w.as(ToggleSwitch).toggle();
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(ToggleSwitch);
        return .{
            .role = .checkbox,
            .name = self.caption.text,
            .access_key = self.caption.key,
            .toggle = if (self.on) .on else .off,
        };
    }
};
