//! A plain icon: one `Icon` drawn on its own, at a given size, in a theme colour or the app's.
//! For a status mark beside a message (a warning bar's ⚠, an info line's ⓘ), a picture in an
//! empty state, or a legend. Not focusable and not clickable (use an icon `Button` for that).
//! Screen readers see an image named by its `description` (give one when the icon carries
//! meaning that no nearby text states).

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Icon = @import("icon.zig").Icon;
const Widget = core.Widget;
const Ui = core.Ui;

pub const IconView = struct {
    base: Widget,
    icon: ?Icon,
    size: ?f32,
    tone: Tone,
    color: ?gfx.Color,
    description: []u8,

    /// The theme colour to draw in (when `color` is not set).
    pub const Tone = enum {
        /// The text colour.
        text,
        /// The secondary text colour.
        muted,
        /// The accent colour.
        accent,
    };

    pub const Options = struct {
        icon: ?Icon = null,
        /// Width and height in DIPs (null: the theme's `icon_size`, 16).
        size: ?f32 = null,
        tone: Tone = .text,
        /// Overrides `tone` (a warning yellow, say).
        color: ?gfx.Color = null,
        /// What the icon means, for screen readers (copied).
        description: []const u8 = "",
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .describe = describe,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*IconView {
        const self = try gpa.create(IconView);
        errdefer gpa.destroy(self);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .icon = opts.icon,
            .size = opts.size,
            .tone = opts.tone,
            .color = opts.color,
            .description = try gpa.dupe(u8, opts.description),
        };
        self.base.flags.hit_test = false;
        return self;
    }

    pub fn widget(self: *IconView) *Widget {
        return &self.base;
    }

    /// Shows another icon (null: nothing, keeping the space).
    pub fn setIcon(self: *IconView, icon: ?Icon) void {
        if (Icon.eql(self.icon, icon)) return;
        self.icon = icon;
        self.base.invalidate();
    }

    /// Overrides the colour; null returns to the tone's theme colour.
    pub fn setColor(self: *IconView, c: ?gfx.Color) void {
        self.color = c;
        self.base.invalidate();
    }

    pub fn setTone(self: *IconView, t: Tone) void {
        self.tone = t;
        self.base.invalidate();
    }

    /// Changes the size in DIPs (null: the theme's) and re-lays out.
    pub fn setSize(self: *IconView, size: ?f32) void {
        self.size = size;
        self.base.invalidateLayout();
    }

    /// Changes what the icon means to screen readers (copied).
    pub fn setDescription(self: *IconView, text: []const u8) !void {
        const copy = try self.base.gpa.dupe(u8, text);
        self.base.gpa.free(self.description);
        self.description = copy;
    }

    /// The colour the icon is drawn in with `theme`.
    pub fn resolvedColor(self: *const IconView, theme: *const core.Theme) gfx.Color {
        if (!self.base.isEnabled()) return theme.text_disabled;
        if (self.color) |c| return c;
        return switch (self.tone) {
            .text => theme.text,
            .muted => theme.text_muted,
            .accent => theme.accent,
        };
    }

    fn sizeFor(self: *const IconView, theme: *const core.Theme) f32 {
        return self.size orelse theme.icon_size;
    }

    fn destroy(w: *Widget) void {
        const self = w.as(IconView);
        w.gpa.free(self.description);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, _: gfx.Size) gfx.Size {
        const s = w.as(IconView).sizeFor(&ui.theme);
        return .{ .w = s, .h = s };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(IconView);
        const icon = self.icon orelse return;
        const content = w.contentRect();
        const s = @min(self.sizeFor(ctx.theme), @min(content.w, content.h));
        if (s <= 0) return;
        icon.draw(ctx.ui, ctx.canvas, s, content, self.resolvedColor(ctx.theme));
    }

    fn describe(w: *Widget) core.a11y.Info {
        return .{ .role = .image, .name = w.as(IconView).description };
    }
};
