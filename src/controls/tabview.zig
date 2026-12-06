//! Tabs: a strip of titles over a page area that shows the selected tab's page. Click a
//! title, use Left/Right while the strip has focus, Ctrl+Tab / Ctrl+Shift+Tab from anywhere
//! inside, or Alt plus a title's access key.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Icon = @import("icon.zig").Icon;
const platform = @import("../platform/root.zig");
const Widget = core.Widget;
const Ui = core.Ui;

pub const TabView = struct {
    base: Widget,
    tabs: std.ArrayList(Tab) = .empty,
    selected: usize = 0,
    /// The title under the pointer.
    hot: ?usize = null,
    on_change: core.Callback(*TabView),

    pub const Tab = struct {
        caption: core.AccessText,
        icon: ?Icon = null,
        cache: core.TextCache = .{},
        /// Header geometry (local), set by arrange.
        x: f32 = 0,
        w: f32 = 0,
    };

    pub const Page = struct {
        /// "&" marks the access key.
        title: []const u8,
        content: *Widget,
        /// Drawn before the title.
        icon: ?Icon = null,
    };

    const strip_h: f32 = 40;
    const tab_pad: f32 = 12;
    const icon_gap: f32 = 6;
    const page_gap: f32 = 8;

    pub const Options = struct {
        /// The tabs and their content (titles copied, content owned).
        pages: []const Page = &.{},
        /// The page shown first.
        selected: usize = 0,
        /// The user switched pages; read `selected`.
        on_change: core.Callback(*TabView) = .none,
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .event = event,
        .accelerator = accelerator,
        .describe = describe,
        .items = &items_vt,
    };

    /// Takes ownership of every page's content.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*TabView {
        const self = try gpa.create(TabView);
        self.* = .{ .base = .init(&vtable, gpa, opts.layout), .on_change = opts.on_change };
        self.base.flags.focusable = true;
        // From here on `self.base.destroy()` frees everything adopted so far.
        for (opts.pages, 0..) |p, i| {
            self.addPage(p.title, p.content) catch |e| {
                for (opts.pages[i + 1 ..]) |rest| rest.content.destroy();
                self.base.destroy();
                return e;
            };
            self.tabs.items[i].icon = p.icon;
        }
        self.select(@min(opts.selected, self.tabs.items.len -| 1));
        return self;
    }

    pub fn widget(self: *TabView) *Widget {
        return &self.base;
    }

    /// Appends a tab (takes ownership of `content`, even on failure).
    pub fn addPage(self: *TabView, title: []const u8, content: *Widget) !void {
        const gpa = self.base.gpa;
        errdefer content.destroy();
        var caption = try core.AccessText.parse(gpa, title);
        errdefer caption.deinit(gpa);
        try self.tabs.ensureUnusedCapacity(gpa, 1);
        try self.base.addChild(content);
        self.tabs.appendAssumeCapacity(.{ .caption = caption });
        content.setVisible(self.tabs.items.len - 1 == self.selected);
    }

    /// Replaces tab `i`'s icon (null: none).
    pub fn setIcon(self: *TabView, i: usize, icon: ?Icon) void {
        if (i >= self.tabs.items.len) return;
        self.tabs.items[i].icon = icon;
        self.base.invalidateLayout();
    }

    /// The width of a tab's header: padding, icon and title.
    fn tabWidth(ui: *Ui, t: *Tab) f32 {
        const lead: f32 = if (t.icon != null) ui.theme.icon_size + icon_gap else 0;
        const text: f32 = if (t.cache.get(ui, t.caption.text, style(ui), .{})) |l| l.size().w else 0;
        return text + lead + 2 * tab_pad;
    }

    pub fn count(self: *const TabView) usize {
        return self.tabs.items.len;
    }

    /// Shows tab `i` (no on_change).
    pub fn select(self: *TabView, i: usize) void {
        if (i >= self.tabs.items.len) return;
        const was = self.selected;
        self.selected = i;
        for (self.base.children.items, 0..) |c, j| c.setVisible(j == i);
        self.base.invalidateLayout();
        if (was != i) if (self.base.ui) |ui| {
            ui.a11yItemMoved(&self.base);
            ui.a11yNotify(.{ .children = ui.a11yNode(&self.base, 0) });
        };
    }

    fn userSelect(self: *TabView, i: usize) void {
        if (i >= self.tabs.items.len or i == self.selected) return;
        // Focus inside the page that's going away moves to the strip.
        if (self.base.ui) |ui| if (ui.focused) |f| {
            if (self.base.children.items[self.selected].isAncestorOrSelf(f)) ui.setFocus(&self.base);
        };
        self.select(i);
        self.on_change.call(self);
    }

    /// The page shown for tab `i`.
    pub fn page(self: *TabView, i: usize) *Widget {
        return self.base.children.items[i];
    }

    fn style(ui: *Ui) gfx.TextStyle {
        return ui.theme.body;
    }

    fn destroy(w: *Widget) void {
        const self = w.as(TabView);
        for (self.tabs.items) |*t| {
            t.cache.drop();
            t.caption.deinit(w.gpa);
        }
        self.tabs.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(TabView);
        var strip_w: f32 = 0;
        for (self.tabs.items) |*t| strip_w += tabWidth(ui, t);
        var s: gfx.Size = .{ .w = strip_w, .h = strip_h };
        const avail: gfx.Size = .{ .w = available.w, .h = @max(0, available.h - strip_h - page_gap) };
        for (w.children.items) |c| {
            const d = c.measure(ui, avail);
            s.w = @max(s.w, d.w);
            if (c.flags.visible) s.h = @max(s.h, strip_h + page_gap + d.h);
        }
        return s;
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(TabView);
        var x = r.x;
        for (self.tabs.items) |*t| {
            const tw = tabWidth(ui, t);
            t.x = x;
            t.w = tw;
            x += tw;
        }
        const pr: gfx.Rect = .{ .x = r.x, .y = r.y + strip_h + page_gap, .w = r.w, .h = @max(0, r.h - strip_h - page_gap) };
        for (w.children.items) |c| c.arrange(ui, pr);
    }

    fn tabAt(self: *TabView, p: gfx.Point) ?usize {
        const top = self.base.layout.padding.top;
        if (p.y < top or p.y >= top + strip_h) return null;
        for (self.tabs.items, 0..) |t, i| if (p.x >= t.x and p.x < t.x + t.w) return i;
        return null;
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(TabView);
        const t = ctx.theme;
        const c = ctx.canvas;
        const top = w.layout.padding.top;
        const enabled = w.isEnabled();
        c.fillRect(.{ .x = 0, .y = top + strip_h - 1, .w = w.bounds.w, .h = 1 }, t.divider);
        for (self.tabs.items, 0..) |*tab, i| {
            const cell: gfx.Rect = .{ .x = tab.x, .y = top, .w = tab.w, .h = strip_h };
            const sel = i == self.selected;
            if (enabled and self.hot == i and !sel) c.fillRoundRect(cell.inset(3), t.radius, t.subtle_hover);
            const l = tab.cache.get(ctx.ui, tab.caption.text, style(ctx.ui), .{}) orelse continue;
            const s = l.size();
            const color = if (!enabled) t.text_disabled else if (sel) t.text else t.text_muted;
            var tx = cell.x + tab_pad;
            if (tab.icon) |ic| {
                ic.draw(ctx.ui, c, t.icon_size, .{ .x = tx, .y = cell.y, .w = t.icon_size, .h = strip_h - 2 }, color);
                tx += t.icon_size + icon_gap;
            }
            ctx.accessText(l, .{ .x = tx, .y = cell.y + (strip_h - s.h) / 2 - 1 }, color, &tab.caption);
            if (sel) {
                const pill_w = @min(cell.w - 2 * tab_pad, 24 + s.w / 2);
                c.fillRoundRect(.{ .x = cell.x + (cell.w - pill_w) / 2, .y = top + strip_h - 3, .w = pill_w, .h = 3 }, 1.5, if (enabled) t.accent else t.accent_disabled);
            }
        }
        if (self.tabs.items.len > 0) {
            const tab = self.tabs.items[self.selected];
            ctx.focusRing(w, .{ .x = tab.x + 2, .y = top + 4, .w = tab.w - 4, .h = strip_h - 8 }, t.radius);
        }
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(TabView);
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_move => |m| {
                const h = if (ctx.target == w) self.tabAt(m.pos) else null;
                if (h != self.hot) {
                    self.hot = h;
                    w.invalidate();
                }
            },
            .pointer_leave => if (self.hot != null) {
                self.hot = null;
                w.invalidate();
            },
            .pointer_down => |b| if (ctx.target == w and b.button == .left) {
                if (self.tabAt(b.pos)) |i| {
                    self.userSelect(i);
                    ctx.handle();
                }
            },
            .key_down => |k| {
                const n = self.tabs.items.len;
                if (n == 0) return;
                // Ctrl+Tab works from anywhere inside the pages.
                if (k.key == .tab and k.mods.ctrl and !k.mods.alt) {
                    self.userSelect(if (k.mods.shift) (self.selected + n - 1) % n else (self.selected + 1) % n);
                    ctx.handle();
                    return;
                }
                if (ctx.target != w or !k.mods.only(.none)) return;
                const next: ?usize = switch (k.key) {
                    .left => (self.selected + n - 1) % n,
                    .right => (self.selected + 1) % n,
                    .home => 0,
                    .end => n - 1,
                    else => null,
                };
                if (next) |i| {
                    self.userSelect(i);
                    ctx.handle();
                }
            },
            else => {},
        }
    }

    fn accelerator(w: *Widget, ui: *Ui, k: platform.KeyEvent) bool {
        const self = w.as(TabView);
        if (!k.mods.only(.{ .alt = true })) return false;
        const ch = core.keyChar(k.key) orelse return false;
        for (self.tabs.items, 0..) |t, i| if (t.caption.key == ch) {
            ui.focus_visible = true;
            self.userSelect(i);
            ui.setFocus(w);
            return true;
        };
        return false;
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .tab, .selection = true };
    }

    // ------------------------------------------------------------ accessibility items
    // Item k is tab k - 1; the shown page follows the tabs as a child widget.

    const items_vt: core.a11y.Items = .{
        .navigate = itemNavigate,
        .exists = itemExists,
        .describe = itemDescribe,
        .rect = itemRect,
        .hit = itemHit,
        .act = itemAct,
        .focused = itemFocused,
        .selection = itemSelection,
    };

    fn itemNavigate(w: *Widget, item: u64, d: core.a11y.Dir) ?u64 {
        return core.a11y.flatNavigate(w.as(TabView).count(), item, d);
    }

    fn itemExists(w: *Widget, item: u64) bool {
        return item >= 1 and item <= w.as(TabView).count();
    }

    fn itemDescribe(w: *Widget, item: u64) core.a11y.Info {
        const self = w.as(TabView);
        const i: usize = @intCast(item - 1);
        const cap = self.tabs.items[i].caption;
        return .{
            .role = .tab_item,
            .name = cap.text,
            .access_key = cap.key,
            .selectable = true,
            .selected = i == self.selected,
            .position = i + 1,
            .set_size = self.count(),
        };
    }

    fn itemRect(w: *Widget, item: u64) ?gfx.Rect {
        const self = w.as(TabView);
        const t = self.tabs.items[@intCast(item - 1)];
        return .{ .x = t.x, .y = w.layout.padding.top, .w = t.w, .h = strip_h };
    }

    fn itemHit(w: *Widget, p: gfx.Point) ?u64 {
        return if (w.as(TabView).tabAt(p)) |i| i + 1 else null;
    }

    fn itemAct(w: *Widget, _: *Ui, item: u64, a: core.a11y.Action) bool {
        const self = w.as(TabView);
        switch (a) {
            .select, .add_to_selection, .focus => self.userSelect(@intCast(item - 1)),
            .scroll_into_view => {},
            else => return false,
        }
        return true;
    }

    fn itemFocused(w: *Widget) ?u64 {
        const self = w.as(TabView);
        return if (self.count() > 0) self.selected + 1 else null;
    }

    fn itemSelection(w: *Widget, out: []u64) usize {
        const self = w.as(TabView);
        if (self.count() == 0) return 0;
        if (out.len > 0) out[0] = self.selected + 1;
        return 1;
    }
};
