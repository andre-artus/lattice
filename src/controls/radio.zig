//! A radio button. Radio buttons with the same `group` number under the same parent form a
//! group: checking one unchecks the others. Only the group's checked button (or its first,
//! when none is checked) is a Tab stop; the arrow keys move and check within the group.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Press = @import("press.zig").Press;
const Widget = core.Widget;
const Ui = core.Ui;

pub const RadioButton = struct {
    base: Widget,
    caption: core.AccessText,
    checked: bool,
    group: u32,
    /// Runs on the button that became checked.
    on_change: core.Callback(*RadioButton),
    press: Press = .{},
    cache: core.TextCache = .{},

    const gap: f32 = 8;

    pub const Options = struct {
        /// "&" marks the access key.
        text: []const u8 = "",
        /// Initially checked (checking one unchecks the others in its group).
        checked: bool = false,
        /// Radio buttons with the same number under the same parent form a group.
        group: u32 = 0,
        /// Runs on the button that became checked.
        on_change: core.Callback(*RadioButton) = .none,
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

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*RadioButton {
        const self = try gpa.create(RadioButton);
        errdefer gpa.destroy(self);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .caption = try .parse(gpa, opts.text),
            .checked = opts.checked,
            .group = opts.group,
            .on_change = opts.on_change,
        };
        self.base.flags.focusable = true;
        self.base.flags.enabled = opts.enabled;
        self.base.access_key = self.caption.key;
        return self;
    }

    pub fn widget(self: *RadioButton) *Widget {
        return &self.base;
    }

    /// The radio buttons of `w`'s parent with the same group, in order.
    fn siblings(self: *RadioButton, buf: []*RadioButton) []*RadioButton {
        const parent = self.base.parent orelse {
            buf[0] = self;
            return buf[0..1];
        };
        var n: usize = 0;
        for (parent.children.items) |c| {
            if (c.vtable != &vtable) continue;
            const r = c.as(RadioButton);
            if (r.group != self.group or n == buf.len) continue;
            buf[n] = r;
            n += 1;
        }
        return buf[0..n];
    }

    /// The checked button of this button's group, if any.
    pub fn checkedInGroup(self: *RadioButton) ?*RadioButton {
        var buf: [64]*RadioButton = undefined;
        for (self.siblings(&buf)) |r| if (r.checked) return r;
        return null;
    }

    /// Checks this button (unchecking the rest of its group) without running on_change.
    pub fn setChecked(self: *RadioButton) void {
        var buf: [64]*RadioButton = undefined;
        for (self.siblings(&buf)) |r| {
            const was = r.checked;
            r.checked = r == self;
            if (was != r.checked) r.base.a11yChanged(.selected);
        }
        syncTabStops(self);
        self.base.invalidate();
    }

    /// Checks this button as a click would and runs on_change if it wasn't checked.
    pub fn select(self: *RadioButton) void {
        if (!self.base.isEnabled()) return;
        const was = self.checked;
        self.setChecked();
        if (!was) self.on_change.call(self);
    }

    fn syncTabStops(self: *RadioButton) void {
        var buf: [64]*RadioButton = undefined;
        const group = self.siblings(&buf);
        var any = false;
        for (group) |r| any = any or (r.checked and r.base.isEnabled());
        var first = true;
        for (group) |r| {
            const enabled = r.base.flags.enabled;
            r.base.flags.focusable = if (any) r.checked else (first and enabled);
            if (enabled) first = false;
        }
    }

    fn move(self: *RadioButton, ui: *Ui, forward: bool) void {
        var buf: [64]*RadioButton = undefined;
        const group = self.siblings(&buf);
        const at = std.mem.indexOfScalar(*RadioButton, group, self) orelse return;
        var i = at;
        for (0..group.len) |_| {
            i = if (forward) (i + 1) % group.len else (i + group.len - 1) % group.len;
            const r = group[i];
            if (r.base.isEnabled() and r.base.flags.visible) {
                r.select();
                ui.focus_visible = true;
                ui.setFocus(&r.base);
                return;
            }
        }
    }

    fn destroy(w: *Widget) void {
        const self = w.as(RadioButton);
        self.cache.drop();
        self.caption.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, _: gfx.Size) gfx.Size {
        const self = w.as(RadioButton);
        // Layout runs after the tree changes: a good moment to settle the Tab stops.
        syncTabStops(self);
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
        const self = w.as(RadioButton);
        const t = ctx.theme;
        const c = ctx.canvas;
        const content = w.contentRect();
        const enabled = w.isEnabled();
        const pressed = self.press.looksPressed(w);
        const hovered = w.flags.hovered;
        const size = t.check_size;
        const ring: gfx.Rect = .{ .x = content.x, .y = content.y + (content.h - size) / 2, .w = size, .h = size };

        if (!self.checked) {
            const bg = if (!enabled) t.control_bg_disabled else if (pressed) t.control_bg_pressed else if (hovered) t.control_bg_hover else t.control_bg;
            c.fillEllipse(ring, bg);
            c.strokeEllipse(ring.inset(0.5), if (enabled) t.control_border_strong else t.text_disabled, 1);
            if (pressed) c.fillEllipse(ring.inset(size * 0.3), t.control_border_strong);
        } else {
            c.fillEllipse(ring, if (!enabled) t.accent_disabled else if (pressed) t.accent_pressed else if (hovered) t.accent_hover else t.accent);
            const dot = if (pressed) size * 0.3 else if (hovered) size * 0.22 else size * 0.25;
            c.fillEllipse(ring.inset(dot), if (enabled) t.on_accent else t.on_accent_disabled);
        }

        if (self.caption.text.len > 0) {
            if (self.cache.get(ctx.ui, self.caption.text, t.body, .{})) |layout| {
                const s = layout.size();
                const origin: gfx.Point = .{ .x = ring.right() + gap, .y = content.y + (content.h - s.h) / 2 };
                ctx.accessText(layout, origin, if (enabled) t.text else t.text_disabled, &self.caption);
            }
        }
        ctx.focusRing(w, w.localBounds(), t.radius);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(RadioButton);
        if (self.press.event(w, ctx, e, false)) {
            self.select();
            // Unchecked buttons aren't Tab stops, so the click didn't focus this one.
            if (w.isEnabled()) ctx.focus(w);
            return;
        }
        if (!ctx.isTargetOrBubble() or ctx.target != w) return;
        switch (e) {
            .key_down => |k| if (k.mods.only(.none)) switch (k.key) {
                .down, .right => {
                    self.move(ctx.ui, true);
                    ctx.handle();
                },
                .up, .left => {
                    self.move(ctx.ui, false);
                    ctx.handle();
                },
                else => {},
            },
            else => {},
        }
    }

    fn activate(w: *Widget, ui: *Ui) void {
        const self = w.as(RadioButton);
        self.select();
        ui.setFocus(w);
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(RadioButton);
        return .{
            .role = .radio_button,
            .name = self.caption.text,
            .access_key = self.caption.key,
            .selectable = true,
            .selected = self.checked,
        };
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        if (a != .select and a != .add_to_selection) return false;
        w.as(RadioButton).select();
        return true;
    }
};
