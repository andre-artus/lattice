//! A group box: a captioned frame around one child (usually a Stack of related options).

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Widget = core.Widget;
const Ui = core.Ui;

pub const GroupBox = struct {
    base: Widget,
    caption: core.AccessText,
    cache: core.TextCache = .{},

    const inner: f32 = 12;
    const header_gap: f32 = 6;

    pub const Options = struct {
        /// "&" marks the access key (it focuses the first control inside).
        text: []const u8 = "",
        /// The widget inside the frame (owned).
        content: ?*Widget = null,
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .activate = activate,
        .describe = describe,
    };

    /// Takes ownership of `content`.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*GroupBox {
        errdefer if (opts.content) |c| c.destroy();
        const self = try gpa.create(GroupBox);
        errdefer gpa.destroy(self);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .caption = try .parse(gpa, opts.text),
        };
        errdefer self.caption.deinit(gpa);
        self.base.access_key = self.caption.key;
        if (opts.content) |c| try self.base.addChild(c);
        return self;
    }

    pub fn widget(self: *GroupBox) *Widget {
        return &self.base;
    }

    fn headerHeight(self: *GroupBox, ui: *Ui) f32 {
        if (self.caption.text.len == 0) return 0;
        const l = self.cache.get(ui, self.caption.text, ui.theme.body_strong, .{}) orelse return 0;
        return l.size().h + header_gap;
    }

    fn destroy(w: *Widget) void {
        const self = w.as(GroupBox);
        self.cache.drop();
        self.caption.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(GroupBox);
        const hh = self.headerHeight(ui);
        var s: gfx.Size = .{};
        const avail: gfx.Size = .{ .w = @max(0, available.w - 2 * inner), .h = @max(0, available.h - hh - 2 * inner) };
        for (w.children.items) |c| {
            const d = c.measure(ui, avail);
            s.w = @max(s.w, d.w);
            s.h = @max(s.h, d.h);
        }
        var header_w: f32 = 0;
        if (self.caption.text.len > 0) {
            if (self.cache.get(ui, self.caption.text, ui.theme.body_strong, .{})) |l| header_w = l.size().w;
        }
        return .{ .w = @max(header_w, s.w + 2 * inner), .h = hh + s.h + 2 * inner };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(GroupBox);
        const hh = self.headerHeight(ui);
        const frame: gfx.Rect = .{ .x = r.x, .y = r.y + hh, .w = r.w, .h = @max(0, r.h - hh) };
        for (w.children.items) |c| c.arrange(ui, frame.inset(inner));
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(GroupBox);
        const t = ctx.theme;
        const r = w.contentRect();
        const hh = self.headerHeight(ctx.ui);
        if (hh > 0) {
            if (self.cache.get(ctx.ui, self.caption.text, t.body_strong, .{})) |l| {
                ctx.accessText(l, r.origin(), if (w.isEnabled()) t.text else t.text_disabled, &self.caption);
            }
        }
        const frame: gfx.Rect = .{ .x = r.x, .y = r.y + hh, .w = r.w, .h = @max(0, r.h - hh) };
        ctx.canvas.strokeRoundRect(frame.inset(0.5), t.radius, t.surface_border, 1);
    }

    fn firstFocusable(w: *Widget) ?*Widget {
        if (!w.flags.visible or !w.flags.enabled) return null;
        if (w.flags.focusable) return w;
        for (w.children.items) |c| if (firstFocusable(c)) |f| return f;
        return null;
    }

    fn activate(w: *Widget, ui: *Ui) void {
        for (w.children.items) |c| if (firstFocusable(c)) |f| {
            ui.setFocus(f);
            return;
        };
    }

    fn describe(w: *Widget) core.a11y.Info {
        return .{ .role = .group, .name = w.as(GroupBox).caption.text };
    }
};
