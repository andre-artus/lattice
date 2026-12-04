//! Children in a row or column, each at its desired size along the stacking axis.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Widget = core.Widget;
const Ui = core.Ui;

pub const Axis = enum { vertical, horizontal };

pub const Stack = struct {
    base: Widget,
    axis: Axis,
    spacing: f32,

    pub const Options = struct {
        /// `.vertical` stacks top to bottom; `.horizontal` left to right.
        axis: Axis = .vertical,
        /// Gap between children, in DIPs.
        spacing: f32 = 0,
        layout: core.Layout = .{},
        /// Owned. Hidden children take no space.
        children: []const *Widget = &.{},
    };

    const vtable: core.VTable = .{ .destroy = destroy, .measure = measure, .arrange = arrange };

    /// Takes ownership of `children` (destroyed if creation fails).
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*Stack {
        const self = gpa.create(Stack) catch |e| {
            for (opts.children) |c| c.destroy();
            return e;
        };
        self.* = .{ .base = .init(&vtable, gpa, opts.layout), .axis = opts.axis, .spacing = opts.spacing };
        errdefer self.base.destroy();
        try self.base.adopt(opts.children);
        return self;
    }

    pub fn widget(self: *Stack) *Widget {
        return &self.base;
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(Stack));
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(Stack);
        const inf = std.math.inf(f32);
        var main: f32 = 0;
        var cross: f32 = 0;
        var count: usize = 0;
        for (w.children.items) |c| {
            if (!c.flags.visible) {
                _ = c.measure(ui, available);
                continue;
            }
            const d = switch (self.axis) {
                .vertical => c.measure(ui, .{ .w = available.w, .h = inf }),
                .horizontal => c.measure(ui, .{ .w = inf, .h = available.h }),
            };
            const m, const x = switch (self.axis) {
                .vertical => .{ d.h, d.w },
                .horizontal => .{ d.w, d.h },
            };
            main += m;
            cross = @max(cross, x);
            count += 1;
        }
        if (count > 1) main += self.spacing * @as(f32, @floatFromInt(count - 1));
        return switch (self.axis) {
            .vertical => .{ .w = cross, .h = main },
            .horizontal => .{ .w = main, .h = cross },
        };
    }

    fn arrange(w: *Widget, ui: *Ui, content: gfx.Rect) void {
        const self = w.as(Stack);
        var pos: f32 = 0;
        for (w.children.items) |c| {
            if (!c.flags.visible) {
                c.arrange(ui, .{ .x = content.x, .y = content.y });
                continue;
            }
            switch (self.axis) {
                .vertical => {
                    c.arrange(ui, .{ .x = content.x, .y = content.y + pos, .w = content.w, .h = c.desired.h });
                    pos += c.desired.h + self.spacing;
                },
                .horizontal => {
                    c.arrange(ui, .{ .x = content.x + pos, .y = content.y, .w = c.desired.w, .h = content.h });
                    pos += c.desired.w + self.spacing;
                },
            }
        }
    }
};
