//! Rows and columns sized as fixed lengths, to content ("auto") or as shares of the space
//! left over ("star"). Children pick their cell with `layout.row/col` (and spans).
//!
//! Auto and star tracks size to the children that sit in them alone (span 1); spanning
//! children get the space of the tracks they cover but don't widen them.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Widget = core.Widget;
const Ui = core.Ui;

pub const Track = union(enum) {
    fixed: f32,
    auto,
    /// A share (weight) of the remaining space.
    star: f32,

    pub const fill: Track = .{ .star = 1 };
};

pub const Grid = struct {
    base: Widget,
    columns: []Track,
    rows: []Track,
    column_spacing: f32,
    row_spacing: f32,
    /// Per-track content sizes from the last measure, then resolved sizes.
    col_content: []f32,
    row_content: []f32,
    col_sizes: []f32,
    row_sizes: []f32,

    pub const Options = struct {
        /// Column tracks, left to right: `.fixed(px)`, `.auto`, `.star(weight)` or `.fill`.
        columns: []const Track = &.{.fill},
        /// Row tracks, top to bottom; same kinds as `columns`.
        rows: []const Track = &.{.fill},
        /// Gap between columns, in DIPs.
        column_spacing: f32 = 0,
        /// Gap between rows, in DIPs.
        row_spacing: f32 = 0,
        layout: core.Layout = .{},
        /// Owned. Each child's `layout.row`/`col` (and `row_span`/`col_span`) place it.
        children: []const *Widget = &.{},
    };

    const vtable: core.VTable = .{ .destroy = destroy, .measure = measure, .arrange = arrange };

    /// Takes ownership of `children` (destroyed if creation fails).
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*Grid {
        const self = createEmpty(gpa, opts) catch |e| {
            for (opts.children) |c| c.destroy();
            return e;
        };
        errdefer self.base.destroy();
        try self.base.adopt(opts.children);
        return self;
    }

    fn createEmpty(gpa: std.mem.Allocator, opts: Options) !*Grid {
        const columns = if (opts.columns.len > 0) opts.columns else &[_]Track{.fill};
        const rows = if (opts.rows.len > 0) opts.rows else &[_]Track{.fill};
        const self = try gpa.create(Grid);
        errdefer gpa.destroy(self);
        // One allocation per array keeps destroy simple.
        const cols = try gpa.dupe(Track, columns);
        errdefer gpa.free(cols);
        const rws = try gpa.dupe(Track, rows);
        errdefer gpa.free(rws);
        const floats = try gpa.alloc(f32, 2 * (cols.len + rws.len));
        @memset(floats, 0);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .columns = cols,
            .rows = rws,
            .column_spacing = opts.column_spacing,
            .row_spacing = opts.row_spacing,
            .col_content = floats[0..cols.len],
            .col_sizes = floats[cols.len .. 2 * cols.len],
            .row_content = floats[2 * cols.len ..][0..rws.len],
            .row_sizes = floats[2 * cols.len + rws.len ..][0..rws.len],
        };
        return self;
    }

    pub fn widget(self: *Grid) *Widget {
        return &self.base;
    }

    fn destroy(w: *Widget) void {
        const self = w.as(Grid);
        const gpa = w.gpa;
        gpa.free(self.col_content.ptr[0 .. 2 * (self.columns.len + self.rows.len)]);
        gpa.free(self.columns);
        gpa.free(self.rows);
        gpa.destroy(self);
    }

    const Cell = struct { col: usize, row: usize, col_end: usize, row_end: usize };

    fn cellOf(self: *const Grid, c: *const Widget) Cell {
        const l = c.layout;
        const col = @min(l.col, self.columns.len - 1);
        const row = @min(l.row, self.rows.len - 1);
        return .{
            .col = col,
            .row = row,
            .col_end = @min(self.columns.len, col + @max(1, l.col_span)),
            .row_end = @min(self.rows.len, row + @max(1, l.row_span)),
        };
    }

    /// The extent of tracks from..to (exclusive), with the spacing between them.
    fn span(sizes: []const f32, from: usize, to: usize, spacing: f32) f32 {
        if (to <= from) return 0;
        var s: f32 = 0;
        for (sizes[from..to]) |v| s += v;
        return s + spacing * @as(f32, @floatFromInt(to - from - 1));
    }

    /// Where track `i` starts.
    fn offset(sizes: []const f32, i: usize, spacing: f32) f32 {
        var s: f32 = 0;
        for (sizes[0..i]) |v| s += v + spacing;
        return s;
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(Grid);
        const inf = std.math.inf(f32);

        // Columns: only measure children whose column width depends on content
        // (.auto always; .star only when available width is unbounded).
        @memset(self.col_content, 0);
        const finite_w = std.math.isFinite(available.w);
        for (w.children.items) |c| {
            const cell = self.cellOf(c);
            if (cell.col_end - cell.col != 1) continue;
            const needs = switch (self.columns[cell.col]) {
                .auto => true,
                .star => !finite_w,
                .fixed => false,
            };
            if (!needs) continue;
            const d = c.measure(ui, .{ .w = inf, .h = inf });
            self.col_content[cell.col] = @max(self.col_content[cell.col], d.w);
        }
        resolve(self.columns, self.col_content, available.w, self.column_spacing, self.col_sizes);

        // Rows: measure again at the final column widths (text may wrap).
        @memset(self.row_content, 0);
        for (w.children.items) |c| {
            const cell = self.cellOf(c);
            const width = span(self.col_sizes, cell.col, cell.col_end, self.column_spacing);
            const d = c.measure(ui, .{ .w = width, .h = inf });
            if (cell.row_end - cell.row == 1) self.row_content[cell.row] = @max(self.row_content[cell.row], d.h);
        }
        resolve(self.rows, self.row_content, available.h, self.row_spacing, self.row_sizes);

        return .{
            .w = span(self.col_sizes, 0, self.columns.len, self.column_spacing),
            .h = span(self.row_sizes, 0, self.rows.len, self.row_spacing),
        };
    }

    fn arrange(w: *Widget, ui: *Ui, content: gfx.Rect) void {
        const self = w.as(Grid);
        resolve(self.columns, self.col_content, content.w, self.column_spacing, self.col_sizes);
        resolve(self.rows, self.row_content, content.h, self.row_spacing, self.row_sizes);
        for (w.children.items) |c| {
            const cell = self.cellOf(c);
            const x = offset(self.col_sizes, cell.col, self.column_spacing);
            const y = offset(self.row_sizes, cell.row, self.row_spacing);
            c.arrange(ui, .{
                .x = content.x + x,
                .y = content.y + y,
                .w = span(self.col_sizes, cell.col, cell.col_end, self.column_spacing),
                .h = span(self.row_sizes, cell.row, cell.row_end, self.row_spacing),
            });
        }
    }
};

/// Sizes tracks: fixed ones as given, auto ones to content, star ones share what's left of
/// `available` (or, when it's unbounded, size to content keeping their proportions).
pub fn resolve(tracks: []const Track, content: []const f32, available: f32, spacing: f32, out: []f32) void {
    var used: f32 = spacing * @as(f32, @floatFromInt(tracks.len -| 1));
    var stars: f32 = 0;
    for (tracks, content, out) |t, c, *o| switch (t) {
        .fixed => |v| {
            o.* = v;
            used += v;
        },
        .auto => {
            o.* = c;
            used += c;
        },
        .star => |weight| {
            o.* = 0;
            stars += @max(0, weight);
        },
    };
    if (stars <= 0) return;
    if (std.math.isFinite(available)) {
        const remaining = @max(0, available - used);
        for (tracks, out) |t, *o| if (t == .star) {
            o.* = remaining * @max(0, t.star) / stars;
        };
    } else {
        // Content size, proportional: the largest content-per-weight sets the unit.
        var unit: f32 = 0;
        for (tracks, content) |t, c| if (t == .star and t.star > 0) {
            unit = @max(unit, c / t.star);
        };
        for (tracks, out) |t, *o| if (t == .star) {
            o.* = unit * @max(0, t.star);
        };
    }
}

test resolve {
    const tracks = [_]Track{ .{ .fixed = 100 }, .auto, .{ .star = 1 }, .{ .star = 2 } };
    const content = [_]f32{ 0, 50, 10, 10 };
    var out: [4]f32 = undefined;
    resolve(&tracks, &content, 500, 10, &out);
    // used = 30 spacing + 100 + 50 = 180; 320 left: 1/3 and 2/3.
    try std.testing.expectEqualSlices(f32, &.{ 100, 50, 320.0 / 3.0, 640.0 / 3.0 }, &out);
    resolve(&tracks, &content, std.math.inf(f32), 10, &out);
    try std.testing.expectEqualSlices(f32, &.{ 100, 50, 10, 20 }, &out);
}
