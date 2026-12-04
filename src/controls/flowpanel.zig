//! Children placed left to right, wrapping onto a new row when the width runs out: tag
//! chips, tool palettes, small galleries. Its height depends on the width it is given,
//! so it reflows as the window resizes (put it in a ScrollView for long collections).
//! For thousands of items use TileView, which only builds what is on screen.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Widget = core.Widget;
const Ui = core.Ui;

pub const FlowPanel = struct {
    base: Widget,
    spacing: f32,
    row_spacing: f32,
    item_width: ?f32,
    item_height: ?f32,
    justify: Justify,
    align_items: AlignItems,

    /// How a row's spare width is used.
    pub const Justify = enum {
        /// Items packed at the left.
        start,
        center,
        /// Items packed at the right.
        end,
        /// Items grow to fill the row. A last row that isn't full grows its items by the
        /// same amount as the row above, so a grid of equal tiles stays even. An item with
        /// a fixed `layout.width` keeps it (left-aligned in its wider cell).
        stretch,
        /// The spare width goes into the gaps (a row of one item stays at the left).
        space_between,
    };

    /// Where an item shorter than its row sits.
    pub const AlignItems = enum { start, center, end, stretch };

    pub const Options = struct {
        /// Gap between items in a row, in DIPs.
        spacing: f32 = 8,
        /// Gap between rows, in DIPs (null: the same as `spacing`).
        row_spacing: ?f32 = null,
        /// Give every item this width (otherwise each child's measured width).
        item_width: ?f32 = null,
        /// Give every item this height (otherwise each child's measured height).
        item_height: ?f32 = null,
        justify: Justify = .start,
        align_items: AlignItems = .start,
        layout: core.Layout = .{},
        /// Owned. Hidden children take no space.
        children: []const *Widget = &.{},
    };

    const vtable: core.VTable = .{ .destroy = destroy, .measure = measure, .arrange = arrange };

    /// Takes ownership of `children` (destroyed if creation fails).
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*FlowPanel {
        const self = gpa.create(FlowPanel) catch |e| {
            for (opts.children) |c| c.destroy();
            return e;
        };
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .spacing = @max(0, opts.spacing),
            .row_spacing = @max(0, opts.row_spacing orelse opts.spacing),
            .item_width = opts.item_width,
            .item_height = opts.item_height,
            .justify = opts.justify,
            .align_items = opts.align_items,
        };
        errdefer self.base.destroy();
        try self.base.adopt(opts.children);
        return self;
    }

    /// The panel's tree node, for containers and the `Widget` methods.
    pub fn widget(self: *FlowPanel) *Widget {
        return &self.base;
    }

    /// Changes the gaps between items and between rows, and reflows.
    pub fn setSpacing(self: *FlowPanel, spacing: f32, row_spacing: ?f32) void {
        self.spacing = @max(0, spacing);
        self.row_spacing = @max(0, row_spacing orelse spacing);
        self.base.invalidateLayout();
    }

    /// Changes the uniform item size (null: measured), and reflows.
    pub fn setItemSize(self: *FlowPanel, width: ?f32, height: ?f32) void {
        self.item_width = width;
        self.item_height = height;
        self.base.invalidateLayout();
    }

    /// Changes how rows use their spare width, and reflows.
    pub fn setJustify(self: *FlowPanel, j: Justify) void {
        self.justify = j;
        self.base.invalidateLayout();
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(FlowPanel));
    }

    /// An item's cell size: the uniform size where set, else the child's desired size
    /// (margin included). Valid after the child has been measured.
    fn itemSize(self: *const FlowPanel, c: *const Widget) gfx.Size {
        return .{ .w = self.item_width orelse c.desired.w, .h = self.item_height orelse c.desired.h };
    }

    /// The end (exclusive) of the row starting at child `start`, and its natural width
    /// and height. Hidden children are skipped but stay inside the range.
    fn row(self: *const FlowPanel, children: []const *Widget, start: usize, max_w: f32) struct { end: usize, w: f32, h: f32, n: usize } {
        var i = start;
        var w: f32 = 0;
        var h: f32 = 0;
        var n: usize = 0;
        while (i < children.len) : (i += 1) {
            const c = children[i];
            if (!c.flags.visible) continue;
            const s = self.itemSize(c);
            const next = if (n == 0) s.w else w + self.spacing + s.w;
            if (n > 0 and next > max_w + 0.01) break;
            w = next;
            h = @max(h, s.h);
            n += 1;
        }
        return .{ .end = i, .w = w, .h = h, .n = n };
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(FlowPanel);
        const inf = std.math.inf(f32);
        const child_avail: gfx.Size = .{ .w = self.item_width orelse available.w, .h = self.item_height orelse inf };
        for (w.children.items) |c| _ = c.measure(ui, child_avail);

        var width: f32 = 0;
        var height: f32 = 0;
        var rows: usize = 0;
        var i: usize = 0;
        while (i < w.children.items.len) {
            const r = self.row(w.children.items, i, available.w);
            i = r.end;
            if (r.n == 0) continue;
            width = @max(width, r.w);
            height += r.h;
            rows += 1;
        }
        if (rows > 1) height += self.row_spacing * @as(f32, @floatFromInt(rows - 1));
        return .{ .w = width, .h = height };
    }

    fn arrange(w: *Widget, ui: *Ui, content: gfx.Rect) void {
        const self = w.as(FlowPanel);
        const kids = w.children.items;
        var y: f32 = 0;
        var i: usize = 0;
        // Per-item growth of the last full row, reused by a short last row (`.stretch`).
        var last_grow: f32 = 0;
        while (i < kids.len) {
            const r = self.row(kids, i, content.w);
            const start = i;
            i = r.end;
            if (r.n == 0) {
                for (kids[start..r.end]) |c| c.arrange(ui, .{ .x = content.x, .y = content.y });
                continue;
            }
            const spare = @max(0, content.w - r.w);
            const n: f32 = @floatFromInt(r.n);
            var x: f32 = 0;
            var gap = self.spacing;
            var grow: f32 = 0;
            switch (self.justify) {
                .start => {},
                .center => x = spare / 2,
                .end => x = spare,
                .space_between => if (r.n > 1) {
                    gap += spare / (n - 1);
                },
                .stretch => {
                    const is_last = r.end >= kids.len or self.row(kids, r.end, content.w).n == 0;
                    grow = spare / n;
                    if (is_last and start > 0) grow = @min(grow, last_grow) else last_grow = grow;
                },
            }
            for (kids[start..r.end]) |c| {
                if (!c.flags.visible) {
                    c.arrange(ui, .{ .x = content.x, .y = content.y });
                    continue;
                }
                const s = self.itemSize(c);
                const cw = s.w + grow;
                const ch = if (self.align_items == .stretch) r.h else s.h;
                const dy: f32 = switch (self.align_items) {
                    .start, .stretch => 0,
                    .center => (r.h - ch) / 2,
                    .end => r.h - ch,
                };
                c.arrange(ui, .{ .x = content.x + x, .y = content.y + y + dy, .w = cw, .h = ch });
                x += cw + gap;
            }
            y += r.h + self.row_spacing;
        }
    }
};
