//! A push button: click, Space, Enter or its access key runs `on_click`.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Press = @import("press.zig").Press;
const icon_mod = @import("icon.zig");
const Icon = icon_mod.Icon;
const Widget = core.Widget;
const Ui = core.Ui;

/// A push button. Create with `Button.create`; `on_click` runs when it is pressed.
pub const Button = struct {
    base: Widget,
    caption: core.AccessText,
    variant: Variant,
    on_click: core.Callback(*Button),
    press: Press = .{},
    cache: core.TextCache = .{},
    icon: ?Icon,
    glyph: icon_mod.Glyph = .{},

    pub const Variant = enum {
        standard,
        /// The primary action: filled with the accent colour.
        accent,
        /// No fill or border until hovered (tool bars).
        subtle,
    };

    pub const Options = struct {
        /// "&" marks the access key.
        text: []const u8 = "",
        /// A glyph before the text (see `icons`); with no text, a square icon button. Give
        /// an icon-only button a tooltip (`widget().setTooltip`), which is also its
        /// accessible name.
        icon: ?Icon = null,
        /// Look: `standard`, `accent` (the primary action) or `subtle` (tool bars).
        variant: Variant = .standard,
        /// Runs on a click, Space or Enter while focused, or the access key.
        on_click: core.Callback(*Button) = .none,
        /// Disabled buttons are greyed out, ignore input and are skipped by Tab.
        enabled: bool = true,
        /// Buttons default to their natural size (start-aligned) rather than stretching.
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

    /// Creates a button (its text is copied). The caller owns it until it is added to a container.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*Button {
        const self = try gpa.create(Button);
        errdefer gpa.destroy(self);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .caption = try .parse(gpa, opts.text),
            .variant = opts.variant,
            .on_click = opts.on_click,
            .icon = opts.icon,
        };
        self.base.flags.focusable = true;
        self.base.flags.enabled = opts.enabled;
        self.base.access_key = self.caption.key;
        return self;
    }

    /// The button's tree node, for containers and the `Widget` methods.
    pub fn widget(self: *Button) *Widget {
        return &self.base;
    }

    /// The caption, without the "&" access-key markers.
    pub fn text(self: *const Button) []const u8 {
        return self.caption.text;
    }

    /// Replaces the caption (copied; "&" marks the access key) and re-lays out.
    pub fn setText(self: *Button, s: []const u8) !void {
        try self.caption.set(self.base.gpa, s);
        self.base.access_key = self.caption.key;
        self.cache.drop();
        self.base.invalidateLayout();
    }

    /// Replaces the icon (null: none).
    pub fn setIcon(self: *Button, icon: ?Icon) void {
        if (std.meta.eql(icon, self.icon)) return;
        self.icon = icon;
        self.glyph.drop();
        self.base.invalidateLayout();
    }

    /// Runs on_click as if the user clicked.
    pub fn click(self: *Button) void {
        if (!self.base.isEnabled()) return;
        self.on_click.call(self);
    }

    const icon_gap: f32 = 8;

    fn style(theme: *const core.Theme) gfx.TextStyle {
        return theme.body;
    }

    fn destroy(w: *Widget) void {
        const self = w.as(Button);
        self.cache.drop();
        self.glyph.drop();
        self.caption.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, _: gfx.Size) gfx.Size {
        const self = w.as(Button);
        const t = ui.theme;
        if (self.caption.text.len == 0 and self.icon != null) return .{ .w = t.control_height, .h = t.control_height };
        const ts = if (self.cache.get(ui, self.caption.text, style(&t), .{})) |l| l.size() else gfx.Size{};
        const lead: f32 = if (self.icon != null) t.icon.size + icon_gap else 0;
        return .{
            .w = @max(ts.w + lead + 2 * t.control_padding_x, if (self.icon != null) t.control_height else 72),
            .h = @max(ts.h + 10, t.control_height),
        };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(Button);
        const t = ctx.theme;
        const c = ctx.canvas;
        const r = w.localBounds();
        const enabled = w.isEnabled();
        const pressed = self.press.looksPressed(w);
        const hovered = w.flags.hovered;

        var fg: gfx.Color = undefined;
        switch (self.variant) {
            .standard => {
                const bg = if (!enabled) t.control_bg_disabled else if (pressed) t.control_bg_pressed else if (hovered) t.control_bg_hover else t.control_bg;
                c.fillRoundRect(r, t.radius, bg);
                c.strokeRoundRect(r, t.radius, t.control_border, 1);
                fg = if (!enabled) t.text_disabled else if (pressed) t.control_text_pressed else t.text;
            },
            .accent => {
                const bg = if (!enabled) t.accent_disabled else if (pressed) t.accent_pressed else if (hovered) t.accent_hover else t.accent;
                c.fillRoundRect(r, t.radius, bg);
                fg = if (enabled) t.on_accent else t.on_accent_disabled;
            },
            .subtle => {
                if (enabled and (pressed or hovered)) c.fillRoundRect(r, t.radius, if (pressed) t.subtle_pressed else t.subtle_hover);
                fg = if (!enabled) t.text_disabled else if (pressed) t.control_text_pressed else t.text;
            },
        }

        const content = w.contentRect();
        const layout = if (self.caption.text.len > 0) self.cache.get(ctx.ui, self.caption.text, style(t), .{}) else null;
        const ts = if (layout) |l| l.size() else gfx.Size{};
        var x = content.x + (content.w - ts.w) / 2;
        if (self.icon) |ic| {
            const isz = t.icon.size;
            const total = if (layout != null) isz + icon_gap + ts.w else isz;
            const ix = content.x + (content.w - total) / 2;
            self.glyph.draw(ctx.ui, c, ic, isz, .{ .x = ix, .y = content.y, .w = isz, .h = content.h }, fg);
            x = ix + isz + icon_gap;
        }
        if (layout) |l| ctx.accessText(l, .{ .x = x, .y = content.y + (content.h - ts.h) / 2 }, fg, &self.caption);
        ctx.focusRing(w, r, t.radius);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(Button);
        if (self.press.event(w, ctx, e, true)) self.click();
    }

    fn activate(w: *Widget, ui: *Ui) void {
        ui.setFocus(w);
        w.as(Button).click();
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(Button);
        const name = if (self.caption.text.len == 0) self.base.tooltip orelse "" else self.caption.text;
        return .{ .role = .button, .name = name, .access_key = self.caption.key, .invokable = true };
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        if (a != .invoke) return false;
        w.as(Button).click();
        return true;
    }
};
