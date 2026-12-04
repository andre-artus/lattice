//! A box behind its children: a card, or a plain colour. Children overlap (use a Stack or
//! Grid inside for arrangement).

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Widget = core.Widget;

pub const Panel = struct {
    base: Widget,
    variant: Variant,
    background: ?gfx.Color,
    border: ?gfx.Color,
    radius: ?f32,

    pub const Variant = enum {
        /// Nothing drawn unless background/border are given.
        plain,
        /// The theme's card surface, border and corner radius.
        card,
    };

    pub const Options = struct {
        /// `plain` draws nothing unless `background`/`border` are given; `card` uses the
        /// theme's card surface.
        variant: Variant = .plain,
        /// Fill colour (overrides the variant's).
        background: ?gfx.Color = null,
        /// Border colour (overrides the variant's).
        border: ?gfx.Color = null,
        /// Corner radius in DIPs (overrides the variant's).
        radius: ?f32 = null,
        /// Clip children's painting to the panel's bounds.
        clip: bool = false,
        layout: core.Layout = .{},
        /// Owned; they overlap (put a Stack or Grid inside to arrange several).
        children: []const *Widget = &.{},
    };

    const vtable: core.VTable = .{ .destroy = destroy, .paint = paint };

    /// Takes ownership of `children` (destroyed if creation fails).
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*Panel {
        const self = gpa.create(Panel) catch |e| {
            for (opts.children) |c| c.destroy();
            return e;
        };
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .variant = opts.variant,
            .background = opts.background,
            .border = opts.border,
            .radius = opts.radius,
        };
        self.base.flags.clip = opts.clip;
        errdefer self.base.destroy();
        try self.base.adopt(opts.children);
        return self;
    }

    pub fn widget(self: *Panel) *Widget {
        return &self.base;
    }

    /// Changes the fill colour (null: the variant's).
    pub fn setBackground(self: *Panel, c: ?gfx.Color) void {
        self.background = c;
        self.base.invalidate();
    }

    /// Changes the border colour (null: the variant's).
    pub fn setBorder(self: *Panel, c: ?gfx.Color) void {
        self.border = c;
        self.base.invalidate();
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(Panel));
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(Panel);
        const t = ctx.theme;
        const card = self.variant == .card;
        const bg = self.background orelse if (card) t.surface else null;
        const border = self.border orelse if (card) t.surface_border else null;
        const radius = self.radius orelse if (card) t.card_radius else 0;
        const r = w.localBounds();
        if (bg) |c| ctx.canvas.fillRoundRect(r, radius, c);
        if (border) |c| ctx.canvas.strokeRoundRect(r, radius, c, 1);
    }
};
