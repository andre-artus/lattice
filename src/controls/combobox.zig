//! A drop-down: pick one item from a list shown in a popup window. Optionally editable (a
//! text field plus the list, for suggestions).
//!
//! Click or Alt+Down/F4/Space opens the list; arrows move through it; Enter, Tab or a click
//! picks; Esc closes without picking. While closed, arrows and typing change the selection
//! directly. Clicking or scrolling elsewhere, or switching windows, closes the list.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const listbox = @import("listbox.zig");
const ListBox = listbox.ListBox;
const scrollbar_mod = @import("scrollbar.zig");
const ScrollMode = scrollbar_mod.ScrollMode;
const RevealDir = scrollbar_mod.RevealDir;
const TextBox = @import("textbox.zig").TextBox;
const Widget = core.Widget;
const Ui = core.Ui;

/// A drop-down list, optionally editable. Create with `ComboBox.create`.
pub const ComboBox = struct {
    base: Widget,
    items: listbox.StringList = .{},
    selected: ?usize = null,
    editable: bool,
    placeholder: []u8,
    max_rows: usize,
    on_change: core.Callback(*ComboBox),
    on_blur: core.Callback(*ComboBox),
    on_opened: core.Callback(*ComboBox),
    /// An item was chosen from the open list (after on_change, if it changed).
    on_pick: core.Callback(*ComboBox) = .none,
    list: *ListBox,
    popup: core.Popup = undefined,
    text_box: ?*TextBox = null,
    chevron: ?*Chevron = null,
    cache: core.TextCache = .{},
    hint_cache: core.TextCache = .{},
    /// Cached widest item/placeholder width for `measured_style` (null: recompute on measure).
    measured_widest: ?f32 = null,
    measured_style: gfx.TextStyle = .{},
    /// Ignore the text box's on_change while we set its text.
    setting_text: bool = false,

    pub const Options = struct {
        /// The choices (copied).
        items: []const []const u8 = &.{},
        /// The initially selected item; null shows the placeholder.
        selected: ?usize = null,
        /// A text field the user can type into; the list offers suggestions.
        editable: bool = false,
        /// Muted text shown while nothing is selected (or, editable, nothing typed).
        placeholder: []const u8 = "",
        /// The most rows the open list shows before it scrolls.
        max_rows: usize = 10,
        /// How vertical scrolling follows the highlighted row in the open drop-down list.
        scroll_mode: ScrollMode = .edge,
        /// The selection changed (editable: or the text did).
        on_change: core.Callback(*ComboBox) = .none,
        /// The (drop-down list) combo box lost keyboard focus.
        on_blur: core.Callback(*ComboBox) = .none,
        /// The list just opened (to move its highlight, say).
        on_opened: core.Callback(*ComboBox) = .none,
        /// Disabled combo boxes are greyed out, ignore input and are skipped by Tab.
        enabled: bool = true,
        /// Combo boxes default to their natural width (start-aligned) rather than stretching.
        layout: core.Layout = .{ .align_x = .start, .align_y = .start },
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .event = event,
        .activate = activate,
        .describe = describe,
        .act = act,
    };

    const chevron_w: f32 = 32;

    /// Creates a combo box (items are copied). The caller owns it until it is added to a
    /// container.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*ComboBox {
        const self = try gpa.create(ComboBox);
        errdefer gpa.destroy(self);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .editable = opts.editable,
            .placeholder = try gpa.dupe(u8, opts.placeholder),
            .max_rows = @max(1, opts.max_rows),
            .on_change = opts.on_change,
            .on_blur = opts.on_blur,
            .on_opened = opts.on_opened,
            .list = undefined,
        };
        errdefer gpa.free(self.placeholder);
        errdefer self.items.deinit(gpa);
        try self.items.appendAll(gpa, opts.items);
        self.list = try ListBox.create(gpa, .{
            .source = self.items.source(),
            .scroll_mode = opts.scroll_mode,
            .dropdown = true,
            .on_activate = .of(ComboBox, self, onPick),
        });
        self.popup = .init(&self.base, &self.list.base);
        errdefer self.popup.deinit();
        self.popup.on_dismissed = .of(ComboBox, self, onDismissed);
        if (opts.selected) |i| if (i < self.items.len()) {
            self.selected = i;
        };

        if (opts.editable) {
            const tb = try TextBox.create(gpa, .{
                .text = if (self.selected) |i| self.items.get(i) else "",
                .placeholder = opts.placeholder,
                .on_change = .of(ComboBox, self, onText),
            });
            tb.trailing = chevron_w;
            self.base.addChild(&tb.base) catch |e| {
                tb.base.destroy();
                return e;
            };
            self.text_box = tb;
            errdefer {
                self.base.removeChild(&tb.base);
                tb.base.destroy();
                self.base.children.deinit(gpa);
            }
            const ch = try gpa.create(Chevron);
            ch.* = .{ .base = .init(&Chevron.vtable, gpa, .{}), .combo = self };
            self.base.addChild(&ch.base) catch |e| {
                gpa.destroy(ch);
                return e;
            };
            self.chevron = ch;
        } else {
            self.base.flags.focusable = true;
        }
        self.base.flags.enabled = opts.enabled;
        return self;
    }

    /// The combo box's tree node, for containers and the `Widget` methods.
    pub fn widget(self: *ComboBox) *Widget {
        return &self.base;
    }

    /// The selected item's index, or null.
    pub fn selectedIndex(self: *const ComboBox) ?usize {
        return self.selected;
    }

    /// The selected item's text, or null. Valid until `setItems`.
    pub fn selectedText(self: *ComboBox) ?[]const u8 {
        return if (self.selected) |i| self.items.get(i) else null;
    }

    /// The text shown: the selected item, or what was typed into an editable combo box.
    pub fn text(self: *ComboBox) []const u8 {
        if (self.text_box) |tb| return tb.text();
        return self.selectedText() orelse "";
    }

    /// Selects item `i` (null: none) without calling on_change.
    pub fn setSelected(self: *ComboBox, i: ?usize) void {
        self.selected = if (i) |idx| (if (idx < self.items.len()) idx else null) else null;
        if (self.text_box) |tb| {
            self.setting_text = true;
            defer self.setting_text = false;
            tb.setText(if (self.selected) |idx| self.items.get(idx) else "") catch {};
        }
        self.cache.drop();
        self.base.invalidate();
        self.base.a11yChanged(.value);
    }

    /// Replaces the choices (copied), closes the list and clears the selection (without
    /// calling on_change).
    pub fn setItems(self: *ComboBox, items: []const []const u8) !void {
        self.close();
        self.items.clear(self.base.gpa);
        try self.items.appendAll(self.base.gpa, items);
        if (self.popup.content() != null) self.list.itemsChanged();
        self.measured_widest = null;
        self.setSelected(null);
        self.base.invalidateLayout();
    }

    /// Whether the list is showing.
    pub fn isOpen(self: *const ComboBox) bool {
        return self.popup.isOpen();
    }

    /// Changes how vertical scrolling follows the highlighted row in the open drop-down list.
    pub fn setScrollMode(self: *ComboBox, mode: ScrollMode) void {
        self.list.setScrollMode(mode);
    }

    /// Opens the list under the combo box.
    pub fn open(self: *ComboBox) void {
        if (self.popup.isOpen() or !self.base.isEnabled()) return;
        const ui = self.base.ui orelse return;
        const n = self.items.len();
        if (n == 0 or self.popup.content() == null) return;
        self.list.itemsChanged();
        self.list.hot = null;
        self.list.offset = 0;
        self.list.setSelectedIndex(self.matchIndex());
        const rows: f32 = @floatFromInt(@min(n, self.max_rows));
        const h = rows * ui.theme.list_row_height + 8;
        const w = @max(self.base.bounds.w, 120);
        _ = self.popup.show(self.base.localBounds(), .{ .w = w, .h = h }) catch return;
        self.base.invalidate();
        self.base.a11yChanged(.expand);
        self.on_opened.call(self);
    }

    /// Closes the list without picking.
    pub fn close(self: *ComboBox) void {
        if (!self.popup.isOpen()) return;
        self.popup.hide();
        self.base.invalidate();
        self.base.a11yChanged(.expand);
    }

    /// Opens the list if it is closed, closes it if it is open.
    pub fn toggle(self: *ComboBox) void {
        if (self.popup.isOpen()) self.close() else self.open();
    }

    /// The item the list should start on: the selection, or (editable) the first item that
    /// starts with the typed text.
    fn matchIndex(self: *ComboBox) ?usize {
        if (self.selected) |i| return i;
        const tb = self.text_box orelse return null;
        return self.findPrefix(tb.text(), 0);
    }

    fn findPrefix(self: *ComboBox, prefix: []const u8, start: usize) ?usize {
        if (prefix.len == 0) return null;
        const n = self.items.len();
        for (0..n) |k| {
            const i = (start + k) % n;
            const s = self.items.get(i);
            if (s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix)) return i;
        }
        return null;
    }

    /// Picks `i` (if it's a change, on_change runs) and closes the list.
    fn commit(self: *ComboBox, i: ?usize) void {
        self.close();
        const idx = i orelse return;
        const changed = self.selected != idx or self.text_box != null;
        self.setSelected(idx);
        if (self.text_box) |tb| tb.selectAll();
        if (changed) self.on_change.call(self);
        self.on_pick.call(self);
    }

    fn onPick(self: *ComboBox, list: *ListBox) void {
        self.commit(list.selectedIndex());
    }

    fn onDismissed(self: *ComboBox, _: *core.Popup) void {
        self.base.invalidate();
        self.base.a11yChanged(.expand);
    }

    fn onText(self: *ComboBox, tb: *TextBox) void {
        if (self.setting_text) return;
        // The selection follows an exact match of the typed text.
        const t = tb.text();
        self.selected = null;
        for (self.items.items.items, 0..) |s, i| if (std.ascii.eqlIgnoreCase(s, t)) {
            self.selected = i;
            break;
        };
        if (self.popup.isOpen()) {
            if (self.findPrefix(t, 0)) |i| self.list.setSelectedIndex(i);
        }
        self.on_change.call(self);
    }

    /// Moves through the items: the open list's highlight, or (closed) the selection.
    fn step(self: *ComboBox, key: platform.Key) bool {
        const n = self.items.len();
        if (n == 0) return false;
        const open_ = self.popup.isOpen();
        const cur: ?usize = if (open_) self.list.current else self.selected;
        const page: usize = if (open_) self.max_rows - 1 else 1;
        const has = cur != null;
        const c = cur orelse 0;
        const next: usize = switch (key) {
            .up => if (has) c -| 1 else 0,
            .down => if (has) @min(n - 1, c + 1) else 0,
            .home => 0,
            .end => n - 1,
            .page_up => c -| @max(1, page),
            .page_down => @min(n - 1, c + @max(1, page)),
            else => return false,
        };
        if (open_) {
            const dir: RevealDir = switch (key) {
                .up => .up,
                .down => .down,
                else => .any,
            };
            self.list.moveCurrentDir(next, .{}, dir);
        } else if (next != self.selected) {
            self.setSelected(next);
            if (self.text_box) |tb| tb.selectAll();
            self.on_change.call(self);
        }
        return true;
    }

    /// Returns whether the key was used.
    fn keyDown(self: *ComboBox, k: platform.KeyEvent) bool {
        const open_ = self.popup.isOpen();
        if ((k.key == .down or k.key == .up) and k.mods.only(.{ .alt = true }) or k.key == .f4 and k.mods.only(.none)) {
            if (open_) self.commit(self.list.current) else self.open();
            return true;
        }
        if (k.mods.alt or k.mods.ctrl) return false;
        switch (k.key) {
            .escape => if (open_) {
                self.close();
                return true;
            },
            .enter => if (open_) {
                self.commit(self.list.current);
                return true;
            },
            .tab => if (open_) {
                self.commit(self.list.current);
                return false; // focus still moves
            },
            .space => if (!self.editable and !open_) {
                self.open();
                return true;
            },
            // Editable: Home and End belong to the text field.
            .home, .end => if (self.editable and !open_) return false,
            else => {},
        }
        return self.step(k.key);
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(ComboBox);
        const gpa = w.gpa;
        self.popup.deinit();
        self.items.deinit(gpa);
        self.cache.drop();
        self.hint_cache.drop();
        gpa.free(self.placeholder);
        gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(ComboBox);
        for (w.children.items) |c| _ = c.measure(ui, available);
        const widest = if (self.measured_widest != null and self.measured_style.eql(ui.theme.body))
            self.measured_widest.?
        else blk: {
            var max_w: f32 = 0;
            for (self.items.items.items[0..@min(self.items.len(), 200)]) |s| {
                var l = gfx.TextLayout.init(ui.textSystem(), s, ui.theme.body, .{}) catch continue;
                defer l.deinit();
                max_w = @max(max_w, l.size().w);
            }
            if (self.placeholder.len > 0) {
                var l = gfx.TextLayout.init(ui.textSystem(), self.placeholder, ui.theme.body, .{}) catch return .{ .w = 120, .h = ui.theme.control_height };
                defer l.deinit();
                max_w = @max(max_w, l.size().w);
            }
            self.measured_widest = max_w;
            self.measured_style = ui.theme.body;
            break :blk max_w;
        };
        return .{ .w = @max(120, widest + ui.theme.control_padding_x + chevron_w + 4), .h = ui.theme.control_height };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(ComboBox);
        if (self.text_box) |tb| tb.base.arrange(ui, r);
        if (self.chevron) |ch| ch.base.arrange(ui, .{ .x = r.right() - chevron_w + 2, .y = r.y + 3, .w = chevron_w - 5, .h = @max(0, r.h - 6) });
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(ComboBox);
        if (self.editable) return; // the text box and chevron draw themselves
        const t = ctx.theme;
        const c = ctx.canvas;
        const b = w.localBounds();
        const enabled = w.isEnabled();
        const pressed = w.flags.pressed or self.popup.isOpen();
        const bg = if (!enabled) t.control_bg_disabled else if (pressed) t.control_bg_pressed else if (w.flags.hovered) t.control_bg_hover else t.control_bg;
        c.fillRoundRect(b, t.radius, bg);
        c.strokeRoundRect(b, t.radius, t.control_border, 1);

        const max_w = @max(0, b.w - t.control_padding_x - chevron_w);
        const opts: gfx.TextOptions = .{ .max_width = max_w, .ellipsis = true };
        if (self.selected) |i| {
            if (self.cache.get(ctx.ui, self.items.get(i), t.body, opts)) |l| {
                c.drawText(l, .{ .x = t.control_padding_x, .y = (b.h - l.size().h) / 2 }, if (enabled) t.text else t.text_disabled);
            }
        } else if (self.placeholder.len > 0) {
            if (self.hint_cache.get(ctx.ui, self.placeholder, t.body, opts)) |l| {
                c.drawText(l, .{ .x = t.control_padding_x, .y = (b.h - l.size().h) / 2 }, if (enabled) t.text_muted else t.text_disabled);
            }
        }
        drawChevron(c, .{ .x = b.w - chevron_w / 2 - 4, .y = b.h / 2 }, if (enabled) t.text_muted else t.text_disabled);
        ctx.focusRing(w, b, t.radius);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(ComboBox);
        if (self.editable) {
            // Keys typed into the text field pass by here first.
            if (ctx.phase == .tunnel) switch (e) {
                .key_down => |k| if (self.keyDown(k)) ctx.handle(),
                else => {},
            };
            return;
        }
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_enter, .pointer_leave => w.invalidate(),
            .pointer_down => |b| if (b.button == .left) {
                w.flags.pressed = true;
                self.toggle();
                ctx.capture(w);
                ctx.handle();
            },
            .pointer_up => |b| if (b.button == .left) {
                w.flags.pressed = false;
                w.invalidate();
                ctx.handle();
            },
            .capture_lost => w.flags.pressed = false,
            .key_down => |k| if (self.keyDown(k)) ctx.handle(),
            .text => |cp| {
                // Typing picks the next item starting with that letter.
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return;
                const start = if (self.popup.isOpen()) (self.list.current orelse 0) + 1 else (if (self.selected) |s| s + 1 else 0);
                if (self.findPrefix(buf[0..n], start)) |i| {
                    if (self.popup.isOpen()) {
                        self.list.moveCurrent(i, .{});
                    } else if (i != self.selected) {
                        self.setSelected(i);
                        self.on_change.call(self);
                    }
                }
                ctx.handle();
            },
            .focus_out => {
                self.close();
                self.on_blur.call(self);
            },
            .wheel => {}, // don't let a scroll view under it move while hovering
            else => {},
        }
    }

    fn activate(w: *Widget, ui: *Ui) void {
        const self = w.as(ComboBox);
        if (self.text_box) |tb| ui.setFocus(&tb.base) else ui.setFocus(w);
        self.open();
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(ComboBox);
        return .{
            .role = .combo_box,
            .name = self.placeholder,
            .value = self.text(),
            .read_only = self.text_box == null,
            .expand = if (self.isOpen()) .expanded else .collapsed,
        };
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        const self = w.as(ComboBox);
        switch (a) {
            .expand => self.open(),
            .collapse => self.close(),
            .set_value => {
                const tb = self.text_box orelse return false;
                return tb.base.vtable.act.?(&tb.base, w.ui.?, a);
            },
            else => return false,
        }
        return true;
    }
};

fn drawChevron(c: *gfx.Canvas, center: gfx.Point, color: gfx.Color) void {
    const s: gfx.Stroke = .{ .width = 1.25, .cap = .round };
    c.drawLine(.{ .x = center.x - 4.5, .y = center.y - 2 }, .{ .x = center.x, .y = center.y + 2.5 }, color, s);
    c.drawLine(.{ .x = center.x, .y = center.y + 2.5 }, .{ .x = center.x + 4.5, .y = center.y - 2 }, color, s);
}

/// The drop button of an editable combo box.
const Chevron = struct {
    base: Widget,
    combo: *ComboBox,

    const vtable: core.VTable = .{ .destroy = destroy, .measure = measure, .paint = paint, .event = event };

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(Chevron));
    }

    fn measure(_: *Widget, _: *Ui, _: gfx.Size) gfx.Size {
        return .{ .w = ComboBox.chevron_w, .h = 24 };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const t = ctx.theme;
        const r = w.localBounds();
        const enabled = w.isEnabled();
        if (enabled and (w.flags.hovered or w.as(Chevron).combo.isOpen())) {
            ctx.canvas.fillRoundRect(r, t.radius, if (w.flags.pressed) t.subtle_pressed else t.subtle_hover);
        }
        drawChevron(ctx.canvas, r.center(), if (enabled) t.text_muted else t.text_disabled);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(Chevron);
        if (ctx.target != w or !ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_enter, .pointer_leave => w.invalidate(),
            .pointer_down => |b| if (b.button == .left) {
                w.flags.pressed = true;
                if (self.combo.text_box) |tb| ctx.focus(&tb.base);
                self.combo.toggle();
                ctx.capture(w);
                ctx.handle();
            },
            .pointer_up => |b| if (b.button == .left) {
                w.flags.pressed = false;
                w.invalidate();
                ctx.handle();
            },
            .capture_lost => w.flags.pressed = false,
            else => {},
        }
    }
};
