//! Static text. Not focusable; its access key focuses `target` (the control it labels).

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Widget = core.Widget;
const Ui = core.Ui;

/// Static text. Create with `Label.create`; add `widget()` to a container.
pub const Label = struct {
    base: Widget,
    caption: core.AccessText,
    variant: Variant,
    style: ?gfx.TextStyle,
    color: ?gfx.Color,
    wrap: bool,
    align_x: gfx.TextAlign,
    ellipsis: bool,
    target: ?*Widget,
    cache: core.TextCache = .{},

    /// The theme text style to use: `body` (default), `body_strong`, `caption` (small),
    /// `subtitle`, `title`, or `muted` (body text in the secondary colour).
    pub const Variant = enum { body, body_strong, caption, subtitle, title, muted };

    pub const Options = struct {
        /// "&" marks the access key.
        text: []const u8 = "",
        /// Which theme text style to draw with.
        variant: Variant = .body,
        /// Overrides the variant's text style (the family string must outlive the label).
        style: ?gfx.TextStyle = null,
        /// Overrides the theme colour.
        color: ?gfx.Color = null,
        /// Wrap onto several lines at the width the layout gives (otherwise one line).
        wrap: bool = false,
        /// Horizontal alignment of the text within the label's bounds.
        align_x: gfx.TextAlign = .leading,
        /// Single line too long for its width: end it with "…" instead of clipping.
        ellipsis: bool = false,
        /// Focused when the label's access key is pressed.
        target: ?*Widget = null,
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .activate = activate,
        .describe = describe,
    };

    /// Creates a label (its text is copied). The caller owns it until it is added to a container.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*Label {
        const self = try gpa.create(Label);
        errdefer gpa.destroy(self);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .caption = try .parse(gpa, opts.text),
            .variant = opts.variant,
            .style = opts.style,
            .color = opts.color,
            .wrap = opts.wrap,
            .align_x = opts.align_x,
            .ellipsis = opts.ellipsis,
            .target = opts.target,
        };
        self.base.flags.hit_test = false;
        self.base.access_key = if (opts.target != null) self.caption.key else 0;
        return self;
    }

    /// The label's tree node, for containers and the `Widget` methods.
    pub fn widget(self: *Label) *Widget {
        return &self.base;
    }

    /// The displayed text, without the "&" access-key markers.
    pub fn text(self: *const Label) []const u8 {
        return self.caption.text;
    }

    /// Replaces the text (copied; "&" marks the access key) and re-lays out.
    pub fn setText(self: *Label, s: []const u8) !void {
        try self.caption.set(self.base.gpa, s);
        self.base.access_key = if (self.target != null) self.caption.key else 0;
        self.cache.drop();
        self.base.invalidateLayout();
    }

    /// Overrides the text colour; null returns to the theme's.
    pub fn setColor(self: *Label, c: ?gfx.Color) void {
        self.color = c;
        self.base.invalidate();
    }

    fn resolvedStyle(self: *const Label, theme: *const core.Theme) gfx.TextStyle {
        if (self.style) |s| return s;
        return switch (self.variant) {
            .body, .muted => theme.body,
            .body_strong => theme.body_strong,
            .caption => theme.caption,
            .subtitle => theme.subtitle,
            .title => theme.title,
        };
    }

    fn options(self: *const Label, max_width: f32) gfx.TextOptions {
        return .{ .max_width = max_width, .wrap = self.wrap, .align_x = self.align_x, .ellipsis = self.ellipsis };
    }

    fn destroy(w: *Widget) void {
        const self = w.as(Label);
        self.cache.drop();
        self.caption.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(Label);
        const max_w = if (self.wrap) available.w else std.math.inf(f32);
        const layout = self.cache.get(ui, self.caption.text, self.resolvedStyle(&ui.theme), self.options(max_w)) orelse return .{};
        return layout.size();
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(Label);
        const content = w.contentRect();
        // Wrapping, alignment and trimming happen within the final width.
        const needs_box = self.wrap or self.ellipsis or self.align_x != .leading;
        const max_w = if (needs_box) content.w else std.math.inf(f32);
        const layout = self.cache.get(ctx.ui, self.caption.text, self.resolvedStyle(ctx.theme), self.options(max_w)) orelse return;
        const color = self.color orelse if (!w.isEnabled())
            ctx.theme.text_disabled
        else if (self.variant == .muted or self.variant == .caption)
            ctx.theme.text_muted
        else
            ctx.theme.text;
        if (self.ellipsis) ctx.canvas.pushClip(content);
        ctx.accessText(layout, content.origin(), color, &self.caption);
        if (self.ellipsis) ctx.canvas.popClip();
    }

    fn activate(w: *Widget, ui: *Ui) void {
        const self = w.as(Label);
        const t = self.target orelse return;
        if (t.vtable.activate != null and !t.flags.focusable) {
            t.vtable.activate.?(t, ui);
        } else if (t.isEnabled() and t.isVisible()) {
            ui.setFocus(t);
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        return .{ .role = .text, .name = w.as(Label).caption.text };
    }
};
