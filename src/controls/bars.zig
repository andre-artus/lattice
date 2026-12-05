//! ToolBar: a row of compact commands (subtle buttons, separators, any widget).
//! StatusBar: a strip along the bottom of a window for status text and small indicators.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Button = @import("button.zig").Button;
const Icon = @import("icon.zig").Icon;
const Widget = core.Widget;
const Ui = core.Ui;

/// Lays children out in a row: each at its desired width, vertically centred. With
/// `fill_first`, the first child takes the width left over.
fn arrangeRow(w: *Widget, ui: *Ui, r: gfx.Rect, spacing: f32, fill_first: bool) void {
    var fixed: f32 = 0;
    var n: usize = 0;
    for (w.children.items, 0..) |c, i| {
        if (!c.flags.visible) continue;
        if (!(fill_first and i == 0)) fixed += c.desired.w;
        n += 1;
    }
    if (n > 1) fixed += spacing * @as(f32, @floatFromInt(n - 1));
    var x = r.x;
    for (w.children.items, 0..) |c, i| {
        if (!c.flags.visible) {
            c.arrange(ui, .{ .x = x, .y = r.y });
            continue;
        }
        const cw = if (fill_first and i == 0) @max(0, r.w - fixed) else c.desired.w;
        const ch = @min(c.desired.h, r.h);
        c.arrange(ui, .{ .x = x, .y = r.y + (r.h - ch) / 2, .w = cw, .h = ch });
        x += cw + spacing;
    }
}

fn measureRow(w: *Widget, ui: *Ui, available: gfx.Size, spacing: f32) gfx.Size {
    var s: gfx.Size = .{};
    var n: usize = 0;
    for (w.children.items) |c| {
        const d = c.measure(ui, .{ .w = std.math.inf(f32), .h = available.h });
        if (!c.flags.visible) continue;
        s.w += d.w;
        s.h = @max(s.h, d.h);
        n += 1;
    }
    if (n > 1) s.w += spacing * @as(f32, @floatFromInt(n - 1));
    return s;
}

pub const ToolBar = struct {
    base: Widget,

    const spacing: f32 = 2;

    pub const Options = struct {
        /// The buttons and separators (owned); see `ToolBar.button` and `ToolBar.separator`.
        children: []const *Widget = &.{},
        layout: core.Layout = .{ .padding = .{ .left = 4, .right = 4, .top = 4, .bottom = 4 } },
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .describe = describe,
    };

    /// Takes ownership of `children`.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*ToolBar {
        const self = gpa.create(ToolBar) catch |e| {
            for (opts.children) |c| c.destroy();
            return e;
        };
        self.* = .{ .base = .init(&vtable, gpa, opts.layout) };
        errdefer self.base.destroy();
        try self.base.adopt(opts.children);
        return self;
    }

    pub fn widget(self: *ToolBar) *Widget {
        return &self.base;
    }

    /// A subtle button for the tool bar.
    pub fn button(gpa: std.mem.Allocator, text: []const u8, on_click: core.Callback(*Button)) !*Widget {
        const b = try Button.create(gpa, .{ .text = text, .variant = .subtle, .on_click = on_click, .layout = .{ .padding = .symmetric(10, 0), .height = 32 } });
        return b.widget();
    }

    /// A square icon button for the tool bar. `text` names the command: it is the tooltip
    /// and what screen readers say, e.g. `iconButton(gpa, icons.save, "Save (Ctrl+S)", cb)`.
    pub fn iconButton(gpa: std.mem.Allocator, icon: Icon, text: []const u8, on_click: core.Callback(*Button)) !*Widget {
        const b = try Button.create(gpa, .{ .icon = icon, .variant = .subtle, .on_click = on_click, .layout = .{ .width = 36, .height = 32 } });
        errdefer b.widget().destroy();
        try b.widget().setTooltip(text);
        return b.widget();
    }

    /// A thin vertical line between groups of commands.
    pub fn separator(gpa: std.mem.Allocator) !*Widget {
        const s = try gpa.create(Separator);
        s.* = .{ .base = .init(&Separator.vtable, gpa, .{ .margin = .symmetric(4, 0) }) };
        s.base.flags.hit_test = false;
        return &s.base;
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(ToolBar));
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const s = measureRow(w, ui, available, spacing);
        return .{ .w = s.w, .h = @max(s.h, ui.theme.control_height) };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        arrangeRow(w, ui, r, spacing, false);
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const b = w.localBounds();
        ctx.canvas.fillRect(.{ .x = 0, .y = b.h - 1, .w = b.w, .h = 1 }, ctx.theme.divider);
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .tool_bar };
    }
};

const Separator = struct {
    base: Widget,

    const vtable: core.VTable = .{ .destroy = destroy, .measure = measure, .paint = paint, .describe = describe };

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(Separator));
    }
    fn measure(_: *Widget, _: *Ui, _: gfx.Size) gfx.Size {
        return .{ .w = 1, .h = 20 };
    }
    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        ctx.canvas.fillRect(w.localBounds(), ctx.theme.divider);
    }
    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .separator };
    }
};

pub const StatusBar = struct {
    base: Widget,

    const spacing: f32 = 16;

    pub const Options = struct {
        /// The first child takes the spare width (usually the main status text).
        children: []const *Widget = &.{},
        layout: core.Layout = .{ .padding = .{ .left = 12, .right = 12, .top = 2, .bottom = 2 } },
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .describe = describe,
    };

    /// Takes ownership of `children`.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*StatusBar {
        const self = gpa.create(StatusBar) catch |e| {
            for (opts.children) |c| c.destroy();
            return e;
        };
        self.* = .{ .base = .init(&vtable, gpa, opts.layout) };
        errdefer self.base.destroy();
        try self.base.adopt(opts.children);
        return self;
    }

    pub fn widget(self: *StatusBar) *Widget {
        return &self.base;
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(StatusBar));
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const s = measureRow(w, ui, available, spacing);
        return .{ .w = s.w, .h = @max(s.h, 24) };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        arrangeRow(w, ui, r, spacing, true);
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const b = w.localBounds();
        ctx.canvas.fillRect(b, ctx.theme.surface);
        ctx.canvas.fillRect(.{ .x = 0, .y = 0, .w = b.w, .h = 1 }, ctx.theme.divider);
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .status_bar };
    }
};
