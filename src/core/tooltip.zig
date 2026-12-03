//! The tooltip's content: a short wrapped text on a popup-coloured card. The Ui shows it in
//! a click-through popup window after the pointer rests on a widget that has a `tooltip`.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const Widget = @import("widget.zig").Widget;
const VTable = @import("widget.zig").VTable;
const Ui = @import("ui.zig").Ui;
const ev = @import("event.zig");
const a11y = @import("a11y.zig");

pub const TipBody = struct {
    base: Widget,
    text: std.ArrayList(u8) = .empty,
    cache: ev.TextCache = .{},

    pub const max_width: f32 = 360;
    pub const pad_x: f32 = 8;
    pub const pad_y: f32 = 6;

    const vtable: VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .describe = describe,
    };

    pub fn create(gpa: std.mem.Allocator) !*TipBody {
        const self = try gpa.create(TipBody);
        self.* = .{ .base = .init(&vtable, gpa, .{ .padding = .{ .left = pad_x, .right = pad_x, .top = pad_y, .bottom = pad_y } }) };
        self.base.flags.hit_test = false;
        return self;
    }

    pub fn setText(self: *TipBody, s: []const u8) !void {
        self.text.clearRetainingCapacity();
        try self.text.appendSlice(self.base.gpa, s);
        self.cache.drop();
        self.base.invalidateLayout();
    }

    /// The window size the text needs.
    pub fn preferredSize(self: *TipBody, ui: *Ui) gfx.Size {
        return self.base.measure(ui, .{ .w = max_width, .h = std.math.inf(f32) });
    }

    fn layout(self: *TipBody, ui: *Ui) ?*gfx.TextLayout {
        return self.cache.get(ui, self.text.items, ui.theme.caption, .{ .wrap = true, .max_width = max_width - 2 * pad_x });
    }

    fn destroy(w: *Widget) void {
        const self = w.as(TipBody);
        self.cache.drop();
        self.text.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, _: gfx.Size) gfx.Size {
        const l = w.as(TipBody).layout(ui) orelse return .{};
        const s = l.size();
        return .{ .w = @ceil(s.w), .h = @ceil(s.h) };
    }

    fn paint(w: *Widget, ctx: *ev.PaintContext) void {
        const self = w.as(TipBody);
        const t = ctx.theme;
        const b = w.localBounds();
        ctx.canvas.fillRect(b, t.popup_bg);
        ctx.canvas.strokeRect(b.inset(0.5), t.popup_border, 1);
        const l = self.layout(ctx.ui) orelse return;
        ctx.canvas.drawText(l, .{ .x = pad_x, .y = pad_y }, t.text);
    }

    fn describe(w: *Widget) a11y.Info {
        return .{ .role = .tooltip, .name = w.as(TipBody).text.items };
    }
};
