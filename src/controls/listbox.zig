//! A scrolling list of text items with single or multiple (Ctrl/Shift) selection.
//!
//! Virtualized: rows have one fixed height and only the visible ones are laid out and drawn,
//! so a million items cost the same as ten. Items come from a `Source` (any count + text
//! function) or from strings the list owns.
//!
//! In drop-down mode (inside a ComboBox popup) the list isn't focusable, highlights the row
//! under the pointer and activates on click.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Icon = @import("icon.zig").Icon;
const scrollbar_mod = @import("scrollbar.zig");
const ScrollBar = scrollbar_mod.ScrollBar;
const ScrollMode = scrollbar_mod.ScrollMode;
const RevealDir = scrollbar_mod.RevealDir;
const Widget = core.Widget;
const Ui = core.Ui;

/// Where list items come from: a count and the text of item i (borrowed until the next
/// call). Call `ListBox.itemsChanged` when the count changes.
pub const Source = struct {
    ctx: ?*anyopaque = null,
    count: *const fn (?*anyopaque) usize,
    text: *const fn (?*anyopaque, usize) []const u8,
    /// Each item's icon, drawn before its text (null: no icon column).
    icon: ?*const fn (?*anyopaque, usize) ?Icon = null,

    pub fn of(comptime T: type, ctx: *T, comptime count: fn (*T) usize, comptime text: fn (*T, usize) []const u8) Source {
        const S = struct {
            fn c(p: ?*anyopaque) usize {
                return count(@ptrCast(@alignCast(p.?)));
            }
            fn t(p: ?*anyopaque, i: usize) []const u8 {
                return text(@ptrCast(@alignCast(p.?)), i);
            }
        };
        return .{ .ctx = ctx, .count = S.c, .text = S.t };
    }

    /// Like `of`, with an icon per item (null for none; the column stays).
    pub fn ofIcons(comptime T: type, ctx: *T, comptime count: fn (*T) usize, comptime text: fn (*T, usize) []const u8, comptime icon: fn (*T, usize) ?Icon) Source {
        const S = struct {
            fn ic(p: ?*anyopaque, i: usize) ?Icon {
                return icon(@ptrCast(@alignCast(p.?)), i);
            }
        };
        var s = of(T, ctx, count, text);
        s.icon = S.ic;
        return s;
    }
};

/// Owned strings, usable as a Source.
pub const StringList = struct {
    items: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *StringList, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.items.deinit(gpa);
    }
    pub fn clear(self: *StringList, gpa: std.mem.Allocator) void {
        for (self.items.items) |s| gpa.free(s);
        self.items.clearRetainingCapacity();
    }
    pub fn append(self: *StringList, gpa: std.mem.Allocator, s: []const u8) !void {
        const copy = try gpa.dupe(u8, s);
        errdefer gpa.free(copy);
        try self.items.append(gpa, copy);
    }
    pub fn appendAll(self: *StringList, gpa: std.mem.Allocator, all: []const []const u8) !void {
        for (all) |s| try self.append(gpa, s);
    }
    pub fn len(self: *StringList) usize {
        return self.items.items.len;
    }
    pub fn get(self: *StringList, i: usize) []const u8 {
        return self.items.items[i];
    }
    pub fn source(self: *StringList) Source {
        return .of(StringList, self, len, get);
    }
};

pub const ListBox = struct {
    base: Widget,
    owned: StringList = .{},
    source: Source,
    multiple: bool,
    dropdown: bool,
    selected: std.DynamicBitSetUnmanaged = .{},
    /// The keyboard focus row (and the anchor's partner for Shift ranges).
    current: ?usize = null,
    anchor: ?usize = null,
    /// The row under the pointer.
    hot: ?usize = null,
    pressed: ?usize = null,
    offset: f32 = 0,
    /// Scroll the current row to the middle at the next arrange (see `centerOn`).
    center_pending: bool = false,
    /// An item to scroll into view once the list is laid out (`ensureVisible` before then).
    reveal_pending: ?RevealPending = null,
    vbar: *ScrollBar,
    row_height: ?f32,
    visible_rows: usize,
    scroll_mode: ScrollMode,
    on_select: core.Callback(*ListBox),
    on_activate: core.Callback(*ListBox),
    search: [32]u8 = undefined,
    search_len: usize = 0,
    search_timer: usize = 0,
    /// Cached widest item width for `measured_style` and `measured_count` (null: recompute).
    measured_widest: ?f32 = null,
    measured_style: gfx.TextStyle = .{},
    measured_count: usize = 0,

    const RevealPending = struct { row: usize, dir: RevealDir };

    pub const Options = struct {
        /// Copied; ignored when `source` is set.
        items: []const []const u8 = &.{},
        /// Items read on demand from the app's data (nothing copied); see `Source.of`.
        /// Call `itemsChanged` when the count changes.
        source: ?Source = null,
        /// Ctrl+click and Shift+click select several items.
        multiple: bool = false,
        /// The initially selected item.
        selected: ?usize = null,
        /// Rows tall when sized to content.
        visible_rows: usize = 6,
        /// Overrides the theme's row height.
        row_height: ?f32 = null,
        /// How vertical scrolling follows the current row (`.edge`: only at the viewport
        /// edges; `.center`: keep it near the vertical middle).
        scroll_mode: ScrollMode = .edge,
        /// Used inside ComboBox's popup: hover highlights and a click picks.
        dropdown: bool = false,
        /// The selection changed (click, arrows, typing).
        on_select: core.Callback(*ListBox) = .none,
        /// Double click or Enter (a click in drop-down mode).
        on_activate: core.Callback(*ListBox) = .none,
        /// Disabled controls are greyed out, ignore input and are skipped by Tab.
        enabled: bool = true,
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .event = event,
        .describe = describe,
        .items = &items_vt,
    };

    const pad_y: f32 = 4;
    const inset_x: f32 = 4;
    const text_x: f32 = 16;

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*ListBox {
        const self = try gpa.create(ListBox);
        errdefer gpa.destroy(self);
        const vbar = try ScrollBar.create(gpa, .{});
        errdefer vbar.base.destroy();
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .source = undefined,
            .multiple = opts.multiple and !opts.dropdown,
            .dropdown = opts.dropdown,
            .vbar = vbar,
            .row_height = opts.row_height,
            .visible_rows = opts.visible_rows,
            .scroll_mode = opts.scroll_mode,
            .on_select = opts.on_select,
            .on_activate = opts.on_activate,
        };
        errdefer self.owned.deinit(gpa);
        if (opts.source) |s| {
            self.source = s;
        } else {
            try self.owned.appendAll(gpa, opts.items);
            self.source = self.owned.source();
        }
        errdefer self.selected.deinit(gpa);
        try self.selected.resize(gpa, self.count(), false);
        try self.base.addChild(&vbar.base);
        vbar.on_scroll = .of(ListBox, self, onBar);
        self.base.flags.focusable = !opts.dropdown;
        self.base.flags.enabled = opts.enabled;
        if (opts.selected) |i| self.setSelectedIndex(i);
        return self;
    }

    pub fn widget(self: *ListBox) *Widget {
        return &self.base;
    }

    pub fn count(self: *const ListBox) usize {
        return self.source.count(self.source.ctx);
    }

    /// Where item text starts: after the icon column when the source has icons.
    fn textX(self: *const ListBox, ui: *Ui) f32 {
        return if (self.source.icon != null) text_x + ui.theme.icon_size + icon_gap else text_x;
    }
    const icon_gap: f32 = 8;

    pub fn itemText(self: *const ListBox, i: usize) []const u8 {
        return self.source.text(self.source.ctx, i);
    }

    /// The source's items changed (count or text): keeps the selection in range.
    pub fn itemsChanged(self: *ListBox) void {
        const n = self.count();
        self.selected.resize(self.base.gpa, n, false) catch {};
        if (self.current) |c| if (c >= n) {
            self.current = if (n == 0) null else n - 1;
        };
        if (self.anchor) |a| if (a >= n) {
            self.anchor = self.current;
        };
        self.hot = null;
        self.measured_widest = null;
        self.base.invalidateLayout();
    }

    /// Replaces the owned items (switches to owned items if a source was set).
    pub fn setItems(self: *ListBox, items: []const []const u8) !void {
        self.owned.clear(self.base.gpa);
        try self.owned.appendAll(self.base.gpa, items);
        self.source = self.owned.source();
        self.selected.unsetAll();
        self.current = null;
        self.anchor = null;
        self.offset = 0;
        self.itemsChanged();
    }

    pub fn isSelected(self: *const ListBox, i: usize) bool {
        return i < self.selected.bit_length and self.selected.isSet(i);
    }

    /// The first selected item.
    pub fn selectedIndex(self: *const ListBox) ?usize {
        return self.selected.findFirstSet();
    }

    pub fn selectedCount(self: *const ListBox) usize {
        return self.selected.count();
    }

    /// Selects only `i` (null: nothing) and makes it current; no callback.
    pub fn setSelectedIndex(self: *ListBox, i: ?usize) void {
        self.syncCount();
        self.selected.unsetAll();
        if (i) |idx| if (idx < self.selected.bit_length) {
            self.selected.set(idx);
            self.current = idx;
            self.anchor = idx;
            self.ensureVisible(idx);
        };
        if (i == null) {
            self.current = null;
            self.anchor = null;
        }
        self.base.invalidate();
        if (i != null) self.base.a11yItemMoved();
    }

    /// Changes how vertical scrolling follows the current row (takes effect on the next move
    /// or `ensureVisible` call).
    pub fn setScrollMode(self: *ListBox, mode: ScrollMode) void {
        self.scroll_mode = mode;
    }

    /// Scrolls so item `i` is visible (according to `scroll_mode`).
    pub fn ensureVisible(self: *ListBox, i: usize) void {
        self.ensureVisibleDir(i, .any);
    }

    fn ensureVisibleDir(self: *ListBox, i: usize, dir: RevealDir) void {
        const rh = self.rowHeight();
        const view = self.viewHeight();
        if (view <= 0) {
            self.reveal_pending = .{ .row = i, .dir = dir }; // not laid out yet: arrange will do it
            return;
        }
        self.reveal_pending = null;
        const top = @as(f32, @floatFromInt(i)) * rh;
        self.setOffset(scrollbar_mod.revealOffset(f32, self.scroll_mode, dir, self.offset, top, rh, view));
    }

    /// Makes `i` the current row and scrolls it to the middle of the view (now, or once the
    /// list is laid out), as a drop-down opening on its value does.
    pub fn centerOn(self: *ListBox, i: usize) void {
        self.moveCurrent(i, .{});
        self.center_pending = true;
        self.centerCurrent();
    }

    fn centerCurrent(self: *ListBox) void {
        const c = self.current orelse return;
        const view = self.viewHeight();
        if (view <= 0) return;
        self.center_pending = false;
        self.reveal_pending = null;
        const rh = self.rowHeight();
        self.setOffset(@as(f32, @floatFromInt(c)) * rh - (view - rh) / 2);
    }

    pub fn setOffset(self: *ListBox, y: f32) void {
        const max = @max(0, self.extent() - self.viewHeight());
        const v = std.math.clamp(if (self.base.ui) |ui| ui.snap(y) else y, 0, max);
        if (v == self.offset) return;
        self.offset = v;
        _ = self.vbar.setValue(v);
        self.base.invalidate();
    }

    /// The row height in use.
    pub fn rowHeight(self: *const ListBox) f32 {
        if (self.row_height) |h| return h;
        return if (self.base.ui) |ui| ui.theme.list_row_height else 32;
    }

    /// Moves the current row as the keyboard would (`mods` decide how selection follows).
    pub fn moveCurrent(self: *ListBox, i: usize, mods: @import("../platform/root.zig").Mods) void {
        self.moveCurrentDir(i, mods, .any);
    }

    /// Like `moveCurrent`, with a reveal direction hint for `.center` scroll mode.
    pub fn moveCurrentDir(self: *ListBox, i: usize, mods: @import("../platform/root.zig").Mods, dir: RevealDir) void {
        const n = self.count();
        if (n == 0) return;
        const idx = @min(i, n - 1);
        self.syncCount();
        var changed = false;
        if (self.multiple and mods.shift) {
            const a = self.anchor orelse idx;
            if (!mods.ctrl) self.selected.unsetAll();
            self.selected.setRangeValue(.{ .start = @min(a, idx), .end = @max(a, idx) + 1 }, true);
            self.anchor = a;
            changed = true;
        } else if (self.multiple and mods.ctrl) {
            // Ctrl+arrows move the focus row only.
        } else {
            changed = !(self.selected.count() == 1 and self.selected.isSet(idx));
            self.selected.unsetAll();
            self.selected.set(idx);
            self.anchor = idx;
        }
        self.current = idx;
        self.ensureVisibleDir(idx, dir);
        self.base.invalidate();
        self.base.a11yItemMoved();
        if (changed) self.on_select.call(self);
    }

    fn syncCount(self: *ListBox) void {
        if (self.selected.bit_length != self.count()) self.selected.resize(self.base.gpa, self.count(), false) catch {};
    }

    fn extent(self: *const ListBox) f32 {
        return @as(f32, @floatFromInt(self.count())) * self.rowHeight();
    }

    fn viewRect(self: *const ListBox) gfx.Rect {
        const r = self.base.contentRect();
        return .{ .x = r.x, .y = r.y + pad_y, .w = r.w, .h = @max(0, r.h - 2 * pad_y) };
    }

    fn viewHeight(self: *const ListBox) f32 {
        return self.viewRect().h;
    }

    /// The item at `p` (window coordinates), or null over padding or past the last item:
    /// for a right-click menu or a tooltip over a row.
    pub fn itemAt(self: *const ListBox, p: gfx.Point) ?usize {
        return self.rowAt(p.sub(self.base.absoluteOrigin()));
    }

    fn rowAt(self: *const ListBox, p: gfx.Point) ?usize {
        const v = self.viewRect();
        if (p.y < v.y or p.y >= v.bottom() or p.x < v.x or p.x >= v.right()) return null;
        const i: usize = @intFromFloat(@max(0, (p.y - v.y + self.offset) / self.rowHeight()));
        return if (i < self.count()) i else null;
    }

    fn pageRows(self: *const ListBox) usize {
        return @max(1, @as(usize, @intFromFloat(self.viewHeight() / self.rowHeight())) -| 1);
    }

    fn onBar(self: *ListBox, bar: *ScrollBar) void {
        self.setOffset(bar.value);
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(ListBox);
        self.owned.deinit(w.gpa);
        self.selected.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(ListBox);
        _ = self.vbar.base.measure(ui, available);
        const n = self.count();
        const widest = if (self.measured_widest != null and self.measured_count == n and self.measured_style.eql(ui.theme.body))
            self.measured_widest.?
        else blk: {
            var max_w: f32 = 0;
            for (0..@min(n, 200)) |i| {
                var l = gfx.TextLayout.init(ui.textSystem(), self.itemText(i), ui.theme.body, .{}) catch continue;
                defer l.deinit();
                max_w = @max(max_w, l.size().w);
            }
            self.measured_widest = max_w;
            self.measured_count = n;
            self.measured_style = ui.theme.body;
            break :blk max_w;
        };
        const rows: f32 = @floatFromInt(@max(1, @min(n, self.visible_rows)));
        return .{ .w = widest + self.textX(ui) + 12 + ui.theme.scrollbar_size, .h = rows * self.rowHeight() + 2 * pad_y };
    }

    fn arrange(w: *Widget, ui: *Ui, _: gfx.Rect) void {
        const self = w.as(ListBox);
        self.syncCount();
        const v = self.viewRect();
        self.vbar.setRange(self.extent(), v.h);
        self.offset = std.math.clamp(self.offset, 0, @max(0, self.extent() - v.h));
        _ = self.vbar.setValue(self.offset);
        const b = w.localBounds();
        const t = ui.theme.scrollbar_size;
        self.vbar.base.arrange(ui, .{ .x = b.w - t - 1, .y = 1, .w = t, .h = b.h - 2 });
        if (self.center_pending) self.centerCurrent();
        // Only a pending request: a relayout must not undo the user's scrolling.
        if (self.reveal_pending) |r| if (r.row < self.count()) self.ensureVisibleDir(r.row, r.dir);
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(ListBox);
        const t = ctx.theme;
        const c = ctx.canvas;
        const b = w.localBounds();
        const enabled = w.isEnabled();
        if (self.dropdown) {
            c.fillRect(b, t.popup_bg);
            c.strokeRect(b, t.popup_border, 1);
        } else {
            c.fillRoundRect(b, t.radius, t.control_bg);
            c.strokeRoundRect(b, t.radius, t.control_border, 1);
        }

        const v = self.viewRect();
        const rh = self.rowHeight();
        const n = self.count();
        c.pushClip(.{ .x = 0, .y = v.y, .w = b.w, .h = v.h });
        defer c.popClip();
        const first: usize = @intFromFloat(self.offset / rh);
        const last: usize = @min(n, @as(usize, @intFromFloat(@ceil((self.offset + v.h) / rh))) + 1);
        const tx = self.textX(ctx.ui);
        const text_w = @max(0, v.w - tx - 8 - t.scrollbar_size);
        var i = first;
        while (i < last) : (i += 1) {
            const y = v.y + @as(f32, @floatFromInt(i)) * rh - self.offset;
            const row: gfx.Rect = .{ .x = v.x + inset_x, .y = y + 2, .w = v.w - 2 * inset_x, .h = rh - 4 };
            const sel = self.isSelected(i);
            const hot = self.hot == i and enabled;
            if (hot and self.pressed == i) {
                c.fillRoundRect(row, t.radius, t.subtle_pressed);
            } else if (hot) {
                c.fillRoundRect(row, t.radius, if (sel) t.subtle_selected.lerp(t.subtle_hover, 0.5) else t.subtle_hover);
            } else if (sel) {
                c.fillRoundRect(row, t.radius, t.subtle_selected);
            }
            if (sel) {
                const pill_h = @min(16, row.h - 8);
                c.fillRoundRect(.{ .x = row.x, .y = row.y + (row.h - pill_h) / 2, .w = 3, .h = pill_h }, 1.5, if (enabled) t.accent else t.text_disabled);
            }
            var layout = gfx.TextLayout.init(ctx.ui.textSystem(), self.itemText(i), t.body, .{ .max_width = text_w, .ellipsis = true }) catch continue;
            defer layout.deinit();
            const s = layout.size();
            const fg = if (enabled) t.text else t.text_disabled;
            if (self.source.icon) |icon_of| if (icon_of(self.source.ctx, i)) |ic| {
                ic.draw(ctx.ui, c, t.icon_size, .{ .x = v.x + text_x, .y = y, .w = t.icon_size, .h = rh }, fg);
            };
            c.drawText(&layout, .{ .x = v.x + tx, .y = y + (rh - s.h) / 2 }, fg);
            if (self.current == i and w.flags.focused and ctx.ui.focus_visible and ctx.ui.window_focused) {
                c.strokeRoundRect(row, t.radius, t.focus_ring, 1);
            }
        }
        if (!self.dropdown) ctx.focusRing(w, b, t.radius);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(ListBox);
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_move => |m| {
                const r = if (ctx.target == w) self.rowAt(m.pos) else null;
                if (r != self.hot) {
                    self.hot = r;
                    w.invalidate();
                }
                // Dragging with the button down moves a single selection along.
                if (self.pressed != null and !self.dropdown and !self.multiple and m.buttons.left) {
                    if (r) |row| if (row != self.current) self.moveCurrentDir(row, .{}, .edge);
                }
            },
            .pointer_leave => {
                self.hot = null;
                w.invalidate();
            },
            .pointer_down => |b| {
                if (b.button != .left) return;
                const row = self.rowAt(b.pos) orelse return;
                self.pressed = row;
                ctx.capture(w);
                ctx.handle();
                if (!self.dropdown) {
                    if (self.multiple and b.mods.ctrl and !b.mods.shift) {
                        self.syncCount();
                        self.selected.toggle(row);
                        self.current = row;
                        self.anchor = row;
                        self.base.a11yItemMoved();
                        self.on_select.call(self);
                    } else {
                        self.moveCurrentDir(row, if (self.multiple) b.mods else .{}, .edge);
                    }
                    if (b.clicks == 2) self.on_activate.call(self);
                }
                w.invalidate();
            },
            .pointer_up => |b| if (b.button == .left) {
                const pressed = self.pressed;
                self.pressed = null;
                ctx.handle();
                w.invalidate();
                if (self.dropdown) if (self.rowAt(b.pos)) |row| if (pressed != null) {
                    self.setSelectedIndex(row);
                    self.on_activate.call(self);
                };
            },
            .capture_lost => {
                self.pressed = null;
                w.invalidate();
            },
            .wheel => |wh| {
                const before = self.offset;
                self.setOffset(self.offset - wh.delta.y * 3 * self.rowHeight());
                if (self.offset != before) {
                    // The row under the pointer changed.
                    self.hot = self.rowAt(wh.pos);
                    ctx.handle();
                }
            },
            .key_down => |k| if (!self.dropdown) self.keyDown(ctx, k),
            .text => |cp| if (!self.dropdown) self.typeAhead(ctx, cp),
            .timer => |id| if (id == self.search_timer) {
                if (w.ui) |ui| ui.stopTimer(id);
                self.search_timer = 0;
                self.search_len = 0;
            },
            .focus_out => w.invalidate(),
            else => {},
        }
    }

    fn keyDown(self: *ListBox, ctx: *core.EventContext, k: @import("../platform/root.zig").KeyEvent) void {
        const n = self.count();
        if (n == 0) return;
        const cur = self.current orelse 0;
        const has = self.current != null;
        const mods: @import("../platform/root.zig").Mods = .{ .shift = k.mods.shift, .ctrl = k.mods.ctrl };
        if (k.mods.alt) return;
        const target: ?usize = switch (k.key) {
            .up => if (!has) 0 else cur -| 1,
            .down => if (!has) 0 else @min(n - 1, cur + 1),
            .home => 0,
            .end => n - 1,
            .page_up => cur -| self.pageRows(),
            .page_down => @min(n - 1, cur + self.pageRows()),
            else => null,
        };
        if (target) |t| {
            const dir: RevealDir = switch (k.key) {
                .up => .up,
                .down => .down,
                else => .any,
            };
            self.moveCurrentDir(t, mods, dir);
            ctx.handle();
            return;
        }
        switch (k.key) {
            .space => if (self.multiple and has) {
                self.syncCount();
                if (k.mods.ctrl) self.selected.toggle(cur) else self.selected.set(cur);
                self.anchor = cur;
                self.base.invalidate();
                self.on_select.call(self);
                ctx.handle();
            },
            .a => if (self.multiple and k.mods.only(.{ .ctrl = true })) {
                self.syncCount();
                self.selected.setRangeValue(.{ .start = 0, .end = n }, true);
                self.base.invalidate();
                self.on_select.call(self);
                ctx.handle();
            },
            .enter => if (has) {
                self.on_activate.call(self);
                ctx.handle();
            },
            else => {},
        }
    }

    /// Typing jumps to the next item that starts with what was typed (within a second).
    fn typeAhead(self: *ListBox, ctx: *core.EventContext, cp: u21) void {
        if (cp == ' ' and self.search_len == 0) return; // Space selects
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return;
        if (self.search_len + len > self.search.len) return;
        @memcpy(self.search[self.search_len..][0..len], buf[0..len]);
        self.search_len += len;
        const ui = self.base.ui orelse return;
        if (self.search_timer != 0) ui.stopTimer(self.search_timer);
        self.search_timer = ui.startTimer(&self.base, 1000);
        ctx.handle();

        const prefix = self.search[0..self.search_len];
        const n = self.count();
        if (n == 0) return;
        // A repeated single letter cycles through the items starting with it.
        const cycling = self.search_len == len * 2 and std.mem.eql(u8, prefix[0..len], prefix[len..]);
        const needle = if (cycling) prefix[0..len] else prefix;
        if (cycling) self.search_len = len;
        const start = if (self.current) |c| (if (cycling or self.search_len == len) c + 1 else c) else 0;
        for (0..n) |k| {
            const i = (start + k) % n;
            if (startsWithIgnoreCase(self.itemText(i), needle)) {
                self.moveCurrent(i, .{});
                return;
            }
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        return .{ .role = .list, .selection = true, .multiple = w.as(ListBox).multiple };
    }

    // ------------------------------------------------------------ accessibility items
    // Item k is row k - 1.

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
        return core.a11y.flatNavigate(w.as(ListBox).count(), item, d);
    }

    fn itemExists(w: *Widget, item: u64) bool {
        return item >= 1 and item <= w.as(ListBox).count();
    }

    fn itemDescribe(w: *Widget, item: u64) core.a11y.Info {
        const self = w.as(ListBox);
        const i: usize = @intCast(item - 1);
        return .{
            .role = .list_item,
            .name = self.itemText(i),
            .selectable = true,
            .selected = self.isSelected(i),
            .position = i + 1,
            .set_size = self.count(),
        };
    }

    fn itemRect(w: *Widget, item: u64) ?gfx.Rect {
        const self = w.as(ListBox);
        const v = self.viewRect();
        const rh = self.rowHeight();
        const r: gfx.Rect = .{ .x = v.x, .y = v.y + @as(f32, @floatFromInt(item - 1)) * rh - self.offset, .w = v.w, .h = rh };
        if (r.bottom() <= v.y or r.y >= v.bottom()) return null;
        return r;
    }

    fn itemHit(w: *Widget, p: gfx.Point) ?u64 {
        return if (w.as(ListBox).rowAt(p)) |i| i + 1 else null;
    }

    fn itemAct(w: *Widget, _: *Ui, item: u64, a: core.a11y.Action) bool {
        const self = w.as(ListBox);
        const i: usize = @intCast(item - 1);
        switch (a) {
            .select => self.moveCurrent(i, .{}),
            .add_to_selection, .remove_from_selection => {
                const on = a == .add_to_selection;
                if (!self.multiple) {
                    if (!on or self.selectedCount() > 1) return false;
                    if (self.selectedIndex()) |s| if (s != i) return false;
                    self.moveCurrent(i, .{});
                    return true;
                }
                self.syncCount();
                if (self.isSelected(i) == on) return true;
                self.selected.setValue(i, on);
                self.base.invalidate();
                if (w.ui) |ui| ui.a11yChanged(w, item, .selected);
                self.on_select.call(self);
            },
            .focus => self.moveCurrent(i, .{ .ctrl = self.multiple }),
            .scroll_into_view => self.ensureVisible(i),
            else => return false,
        }
        return true;
    }

    fn itemFocused(w: *Widget) ?u64 {
        return if (w.as(ListBox).current) |c| c + 1 else null;
    }

    fn itemSelection(w: *Widget, out: []u64) usize {
        const self = w.as(ListBox);
        var n: usize = 0;
        var it = self.selected.iterator(.{});
        while (it.next()) |i| : (n += 1) {
            if (n < out.len) out[n] = i + 1;
        }
        return n;
    }
};

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    if (s.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}
