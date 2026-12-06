//! Menus: a menu model (items with captions, shortcuts, check marks and submenus), the
//! popup list that shows one menu, a controller that opens nested menus and drives them from
//! the keyboard, and the two hosts: MenuBar (a window's menu bar) and ContextMenu (right
//! click, Shift+F10 or the menu key).
//!
//! Each open menu is a popup window. Keyboard input stays with the main window, which hands
//! it to the open menu (`Ui.grabKeys`). A chosen item's on_click runs after the menus have
//! closed, once the current event is over (`Ui.post`), so it may open dialogs or close the
//! window.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const platform = @import("../platform/root.zig");
const Icon = @import("icon.zig").Icon;
const Widget = core.Widget;
const Ui = core.Ui;
const Popup = core.Popup;

// ---------------------------------------------------------------- shortcuts

/// A key with modifiers, as in "Ctrl+Shift+S".
pub const Shortcut = struct {
    key: platform.Key,
    mods: platform.Mods,

    /// Parses "Ctrl+S", "Ctrl+Shift+Z", "Alt+F4", "F5", "Delete", "Ctrl+Plus".
    pub fn parse(s: []const u8) ?Shortcut {
        var out: Shortcut = .{ .key = .unknown, .mods = .{} };
        var it = std.mem.splitScalar(u8, s, '+');
        var last: []const u8 = "";
        while (it.next()) |part| {
            if (it.peek() == null) {
                last = part;
                break;
            }
            if (std.ascii.eqlIgnoreCase(part, "ctrl") or std.ascii.eqlIgnoreCase(part, "control")) {
                out.mods.ctrl = true;
            } else if (std.ascii.eqlIgnoreCase(part, "shift")) {
                out.mods.shift = true;
            } else if (std.ascii.eqlIgnoreCase(part, "alt")) {
                out.mods.alt = true;
            } else if (std.ascii.eqlIgnoreCase(part, "win") or std.ascii.eqlIgnoreCase(part, "cmd")) {
                out.mods.super = true;
            } else return null;
        }
        out.key = keyNamed(last) orelse return null;
        return out;
    }

    pub fn matches(self: Shortcut, k: platform.KeyEvent) bool {
        const m = k.mods;
        return sameKey(k.key, self.key) and m.ctrl == self.mods.ctrl and m.shift == self.mods.shift and
            m.alt == self.mods.alt and m.super == self.mods.super;
    }
};

/// Plus and minus on the main keyboard and on the keypad count as the same key, so
/// "Ctrl+Plus" works with either.
fn sameKey(pressed: platform.Key, bound: platform.Key) bool {
    return pressed == bound or switch (bound) {
        .plus => pressed == .numpad_add,
        .minus => pressed == .numpad_subtract,
        else => false,
    };
}

test "Ctrl+Plus and Ctrl+Minus match the main keyboard and the keypad" {
    const plus = Shortcut.parse("Ctrl+Plus").?;
    try std.testing.expect(plus.matches(.{ .key = .plus, .mods = .{ .ctrl = true } }));
    try std.testing.expect(plus.matches(.{ .key = .numpad_add, .mods = .{ .ctrl = true } }));
    try std.testing.expect(!plus.matches(.{ .key = .plus, .mods = .{} }));
    const minus = Shortcut.parse("Ctrl+Minus").?;
    try std.testing.expect(minus.matches(.{ .key = .numpad_subtract, .mods = .{ .ctrl = true } }));
    try std.testing.expect(minus.matches(.{ .key = .minus, .mods = .{ .ctrl = true } }));
}

fn keyNamed(name: []const u8) ?platform.Key {
    if (name.len == 1) {
        const ch = std.ascii.toLower(name[0]);
        if (ch >= 'a' and ch <= 'z') return @enumFromInt(@backingInt(platform.Key.a) + (ch - 'a'));
        if (ch >= '0' and ch <= '9') return @enumFromInt(@backingInt(platform.Key.digit_0) + (ch - '0'));
        return null;
    }
    if ((name[0] == 'F' or name[0] == 'f') and name.len <= 3) {
        const n = std.fmt.parseInt(u8, name[1..], 10) catch return null;
        if (n >= 1 and n <= 12) return @enumFromInt(@backingInt(platform.Key.f1) + (n - 1));
    }
    const table = [_]struct { []const u8, platform.Key }{
        .{ "Enter", .enter },       .{ "Return", .enter },     .{ "Esc", .escape },
        .{ "Escape", .escape },     .{ "Tab", .tab },          .{ "Backspace", .backspace },
        .{ "Delete", .delete },     .{ "Del", .delete },       .{ "Insert", .insert },
        .{ "Ins", .insert },        .{ "Home", .home },        .{ "End", .end },
        .{ "PageUp", .page_up },    .{ "PgUp", .page_up },     .{ "PageDown", .page_down },
        .{ "PgDn", .page_down },    .{ "Left", .left },        .{ "Right", .right },
        .{ "Up", .up },             .{ "Down", .down },        .{ "Space", .space },
        .{ "Plus", .plus },         .{ "Minus", .minus },
    };
    for (table) |e| if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
    return null;
}

// ---------------------------------------------------------------- model

pub const MenuItem = struct {
    caption: core.AccessText,
    /// As written in the options ("Ctrl+S"); shown right-aligned.
    shortcut_text: []u8,
    shortcut: ?Shortcut,
    on_click: core.Callback(*MenuItem),
    enabled: bool = true,
    separator: bool = false,
    /// Shows a check mark when `checked`; clicking flips `checked` before on_click.
    checkable: bool = false,
    checked: bool = false,
    submenu: ?*Menu = null,
    /// Drawn before the text (the check mark takes its place while checked).
    icon: ?Icon = null,
    /// For the application.
    tag: usize = 0,

    fn destroy(self: *MenuItem, gpa: std.mem.Allocator) void {
        if (self.submenu) |m| m.destroy();
        self.caption.deinit(gpa);
        gpa.free(self.shortcut_text);
        gpa.destroy(self);
    }

    fn selectable(self: *const MenuItem) bool {
        return !self.separator;
    }
};

pub const ItemOptions = struct {
    /// "&" marks the access key.
    text: []const u8,
    /// "Ctrl+S": shown, and run from anywhere in a window with a MenuBar.
    shortcut: []const u8 = "",
    on_click: core.Callback(*MenuItem) = .none,
    enabled: bool = true,
    checkable: bool = false,
    checked: bool = false,
    /// Drawn before the text, e.g. `icons.save`; best the same icon as the command's tool
    /// bar button.
    icon: ?Icon = null,
    tag: usize = 0,
};

/// A list of items. Items stay at one address for their lifetime.
pub const Menu = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(*MenuItem) = .empty,

    pub fn create(gpa: std.mem.Allocator) !*Menu {
        const self = try gpa.create(Menu);
        self.* = .{ .gpa = gpa };
        return self;
    }

    pub fn destroy(self: *Menu) void {
        for (self.items.items) |it| it.destroy(self.gpa);
        self.items.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn add(self: *Menu, opts: ItemOptions) !*MenuItem {
        const gpa = self.gpa;
        const item = try gpa.create(MenuItem);
        errdefer gpa.destroy(item);
        var caption = try core.AccessText.parse(gpa, opts.text);
        errdefer caption.deinit(gpa);
        const sc = try gpa.dupe(u8, opts.shortcut);
        errdefer gpa.free(sc);
        item.* = .{
            .caption = caption,
            .shortcut_text = sc,
            .shortcut = if (opts.shortcut.len > 0) Shortcut.parse(opts.shortcut) else null,
            .on_click = opts.on_click,
            .enabled = opts.enabled,
            .checkable = opts.checkable,
            .checked = opts.checked,
            .icon = opts.icon,
            .tag = opts.tag,
        };
        try self.items.append(gpa, item);
        return item;
    }

    /// Removes every item, so a list such as recent files can be built again. Call it while
    /// the menu is closed.
    pub fn clear(self: *Menu) void {
        for (self.items.items) |it| it.destroy(self.gpa);
        self.items.clearRetainingCapacity();
    }

    pub fn addSeparator(self: *Menu) !void {
        const item = try self.add(.{ .text = "" });
        item.separator = true;
    }

    /// Adds an item that opens a submenu (returned; owned by the item).
    pub fn addSubmenu(self: *Menu, text: []const u8) !*Menu {
        const sub = try Menu.create(self.gpa);
        errdefer sub.destroy();
        const item = try self.add(.{ .text = text });
        item.submenu = sub;
        return sub;
    }

    /// The enabled item (here or in a submenu) whose shortcut is `k`.
    pub fn findShortcut(self: *Menu, k: platform.KeyEvent) ?*MenuItem {
        for (self.items.items) |it| {
            if (!it.enabled or it.separator) continue;
            if (it.shortcut) |s| if (s.matches(k)) return it;
            if (it.submenu) |m| if (m.findShortcut(k)) |found| return found;
        }
        return null;
    }

    /// Some item has a check mark or an icon, so the list keeps a column for them.
    fn hasGutter(self: *const Menu) bool {
        for (self.items.items) |it| if (it.checkable or it.icon != null) return true;
        return false;
    }
};

// ---------------------------------------------------------------- the popup list

/// The content of one menu's popup window.
pub const MenuList = struct {
    base: Widget,
    controller: *MenuController,
    depth: usize,
    menu: ?*Menu = null,
    hot: ?usize = null,

    const pad_y: f32 = 4;
    const item_h: f32 = 30;
    const sep_h: f32 = 9;
    const inset: f32 = 4;
    const text_pad: f32 = 12;
    const check_w: f32 = 28;
    const arrow_w: f32 = 20;
    const shortcut_gap: f32 = 32;

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .event = event,
        .describe = describe,
        .items = &list_items,
    };

    fn create(gpa: std.mem.Allocator, controller: *MenuController, depth: usize) !*MenuList {
        const self = try gpa.create(MenuList);
        self.* = .{ .base = .init(&vtable, gpa, .{}), .controller = controller, .depth = depth };
        return self;
    }

    fn items(self: *const MenuList) []*MenuItem {
        return if (self.menu) |m| m.items.items else &.{};
    }

    /// The row rectangle of item `i` (local).
    pub fn itemRect(self: *const MenuList, i: usize) gfx.Rect {
        var y: f32 = pad_y;
        for (self.items()[0..i]) |it| y += if (it.separator) sep_h else item_h;
        const h = if (self.items()[i].separator) sep_h else item_h;
        return .{ .x = 0, .y = y, .w = self.base.bounds.w, .h = h };
    }

    fn itemAt(self: *const MenuList, p: gfx.Point) ?usize {
        if (p.x < 0 or p.x >= self.base.bounds.w) return null;
        var y: f32 = pad_y;
        for (self.items(), 0..) |it, i| {
            const h = if (it.separator) sep_h else item_h;
            if (p.y >= y and p.y < y + h) return if (it.separator) null else i;
            y += h;
        }
        return null;
    }

    fn textStyle(ui: *Ui) gfx.TextStyle {
        return ui.theme.body;
    }

    fn textWidth(ui: *Ui, s: []const u8) f32 {
        if (s.len == 0) return 0;
        var l = gfx.TextLayout.init(ui.textSystem(), s, textStyle(ui), .{}) catch return 0;
        defer l.deinit();
        return l.size().w;
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(MenuList));
    }

    fn measure(w: *Widget, ui: *Ui, _: gfx.Size) gfx.Size {
        const self = w.as(MenuList);
        var text_w: f32 = 0;
        var sc_w: f32 = 0;
        var h: f32 = 2 * pad_y;
        var sub = false;
        for (self.items()) |it| {
            h += if (it.separator) sep_h else item_h;
            if (it.separator) continue;
            text_w = @max(text_w, textWidth(ui, it.caption.text));
            sc_w = @max(sc_w, textWidth(ui, it.shortcut_text));
            sub = sub or it.submenu != null;
        }
        const check: f32 = if (self.menu != null and self.menu.?.hasGutter()) check_w else 0;
        var wd = inset + text_pad + check + text_w + text_pad + inset;
        if (sc_w > 0) wd += shortcut_gap + sc_w;
        if (sub) wd += arrow_w;
        return .{ .w = @max(160, @ceil(wd)), .h = h };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(MenuList);
        const t = ctx.theme;
        const c = ctx.canvas;
        const b = w.localBounds();
        // Underline access keys while the host window shows them (menus opened by keyboard).
        if (self.controller.host) |h| if (h.ui) |hu| {
            ctx.ui.show_access_keys = hu.show_access_keys;
        };
        c.fillRect(b, t.popup_bg);
        c.strokeRect(b.inset(0.5), t.popup_border, 1);
        const check: f32 = if (self.menu != null and self.menu.?.hasGutter()) check_w else 0;
        for (self.items(), 0..) |it, i| {
            const r = self.itemRect(i);
            if (it.separator) {
                c.fillRect(.{ .x = r.x + inset, .y = r.y + r.h / 2, .w = r.w - 2 * inset, .h = 1 }, t.divider);
                continue;
            }
            const row: gfx.Rect = .{ .x = r.x + inset, .y = r.y + 1, .w = r.w - 2 * inset, .h = r.h - 2 };
            if (self.hot == i) c.fillRoundRect(row, t.radius, if (it.enabled) t.subtle_hover else t.subtle_hover.withAlpha(t.subtle_hover.a * 0.5));
            const fg = if (it.enabled) t.text else t.text_disabled;
            const muted = if (it.enabled) t.text_muted else t.text_disabled;
            if (it.checkable and it.checked) {
                const cx = row.x + text_pad + 6;
                const cy = row.y + row.h / 2;
                var path = gfx.Path.init(w.gpa);
                defer path.deinit();
                path.moveTo(.{ .x = cx - 5, .y = cy }) catch {};
                path.lineTo(.{ .x = cx - 1.5, .y = cy + 3.5 }) catch {};
                path.lineTo(.{ .x = cx + 5, .y = cy - 3.5 }) catch {};
                c.strokePath(&path, fg, .{ .width = 1.25, .cap = .round, .join = .round });
            } else if (it.icon) |ic| {
                const sz = t.icon_size;
                ic.draw(ctx.ui, c, sz, .{ .x = row.x + text_pad + 6 - sz / 2, .y = row.y, .w = sz, .h = row.h }, fg);
            }
            const tx = row.x + text_pad + check;
            if (gfx.TextLayout.init(ctx.ui.textSystem(), it.caption.text, textStyle(ctx.ui), .{})) |l| {
                var layout = l;
                defer layout.deinit();
                const s = layout.size();
                ctx.accessText(&layout, .{ .x = tx, .y = row.y + (row.h - s.h) / 2 }, fg, &it.caption);
            } else |_| {}
            const right_edge = row.right() - text_pad - (if (it.submenu != null) arrow_w - 8 else 0);
            if (it.shortcut_text.len > 0) {
                if (gfx.TextLayout.init(ctx.ui.textSystem(), it.shortcut_text, textStyle(ctx.ui), .{})) |l| {
                    var layout = l;
                    defer layout.deinit();
                    const s = layout.size();
                    c.drawText(&layout, .{ .x = right_edge - s.w, .y = row.y + (row.h - s.h) / 2 }, muted);
                } else |_| {}
            }
            if (it.submenu != null) {
                const ax = row.right() - text_pad;
                const ay = row.y + row.h / 2;
                const st: gfx.Stroke = .{ .width = 1.25, .cap = .round };
                c.drawLine(.{ .x = ax - 2, .y = ay - 4 }, .{ .x = ax + 2, .y = ay }, muted, st);
                c.drawLine(.{ .x = ax + 2, .y = ay }, .{ .x = ax - 2, .y = ay + 4 }, muted, st);
            }
        }
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(MenuList);
        if (ctx.target != w or !ctx.isTargetOrBubble()) return;
        const ctl = self.controller;
        switch (e) {
            .pointer_move => |m| {
                const i = self.itemAt(m.pos);
                if (i == self.hot) return;
                if (i) |idx| {
                    ctl.hover(self.depth, idx);
                } else if (ctl.depth <= self.depth + 1) {
                    // Off the items: keep the highlight on an open submenu's item.
                    self.hot = null;
                    w.invalidate();
                }
            },
            .pointer_leave => if (ctl.depth <= self.depth + 1 and self.hot != null) {
                self.hot = null;
                w.invalidate();
            },
            .pointer_down => ctx.handle(),
            .pointer_up => |b| if (b.button == .left or b.button == .right) {
                ctx.handle();
                if (self.itemAt(b.pos)) |i| ctl.invoke(self.depth, i, false);
            },
            else => {},
        }
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .menu };
    }

    // ------------------------------------------------------------ accessibility items
    // Item k is menu item k - 1.

    const list_items: core.a11y.Items = .{
        .navigate = itemNavigate,
        .exists = itemExists,
        .describe = itemDescribe,
        .rect = itemRectA11y,
        .hit = itemHit,
        .act = itemAct,
        .focused = itemFocused,
    };

    fn itemNavigate(w: *Widget, item: u64, d: core.a11y.Dir) ?u64 {
        return core.a11y.flatNavigate(w.as(MenuList).items().len, item, d);
    }

    fn itemExists(w: *Widget, item: u64) bool {
        return item >= 1 and item <= w.as(MenuList).items().len;
    }

    /// The submenu of item `i` is open.
    fn subOpen(self: *const MenuList, i: usize) bool {
        const sub = self.items()[i].submenu orelse return false;
        const ctl = self.controller;
        return ctl.depth > self.depth + 1 and ctl.levels[self.depth + 1].list.menu == sub;
    }

    fn itemDescribe(w: *Widget, item: u64) core.a11y.Info {
        const self = w.as(MenuList);
        const i: usize = @intCast(item - 1);
        const it = self.items()[i];
        if (it.separator) return .{ .role = .separator };
        var n: usize = 0;
        var pos: usize = 0;
        for (self.items(), 0..) |x, j| if (!x.separator) {
            n += 1;
            if (j == i) pos = n;
        };
        return .{
            .role = .menu_item,
            .name = it.caption.text,
            .access_key = it.caption.key,
            .invokable = it.submenu == null,
            .toggle = if (it.checkable) (if (it.checked) .on else .off) else .not_applicable,
            .expand = if (it.submenu != null) (if (self.subOpen(i)) .expanded else .collapsed) else .not_applicable,
            .disabled = !it.enabled,
            .focused = self.hot == i,
            .position = pos,
            .set_size = n,
        };
    }

    fn itemRectA11y(w: *Widget, item: u64) ?gfx.Rect {
        return w.as(MenuList).itemRect(@intCast(item - 1));
    }

    fn itemHit(w: *Widget, p: gfx.Point) ?u64 {
        return if (w.as(MenuList).itemAt(p)) |i| i + 1 else null;
    }

    fn itemAct(w: *Widget, _: *Ui, item: u64, a: core.a11y.Action) bool {
        const self = w.as(MenuList);
        const i: usize = @intCast(item - 1);
        const it = self.items()[i];
        if (!it.enabled or it.separator) return false;
        const ctl = self.controller;
        switch (a) {
            .invoke, .toggle => {
                if (it.submenu != null) return false;
                ctl.invoke(self.depth, i, true);
            },
            .expand => {
                if (it.submenu == null) return false;
                ctl.openSub(self.depth, i, true);
            },
            .collapse => {
                if (it.submenu == null) return false;
                ctl.hideFrom(self.depth + 1);
            },
            .focus => {
                self.hot = i;
                w.invalidate();
            },
            .scroll_into_view => {},
            else => return false,
        }
        return true;
    }

    fn itemFocused(w: *Widget) ?u64 {
        return if (w.as(MenuList).hot) |h| h + 1 else null;
    }
};

// ---------------------------------------------------------------- the controller

/// Opens a menu and its submenus in popup windows and drives them. Embedded in a host
/// (MenuBar, ContextMenu) that must stay at one address.
pub const MenuController = struct {
    gpa: std.mem.Allocator,
    /// The widget whose window owns the menus and whose Ui grabs the keyboard.
    host: ?*Widget = null,
    levels: [max_depth]Level = undefined,
    /// Levels whose popup exists (shown or hidden).
    created: usize = 0,
    /// Levels open now.
    depth: usize = 0,
    /// A press on the host closes the menu too (context menus).
    dismiss_on_owner: bool = false,
    /// The menus closed (all of them).
    on_closed: core.Callback(*MenuController) = .none,
    pending: ?*MenuItem = null,

    pub const max_depth = 8;
    const Level = struct { popup: Popup, list: *MenuList };

    pub fn deinit(self: *MenuController) void {
        // Deepest first: a submenu's popup belongs to its parent's list.
        var i = self.created;
        while (i > 0) {
            i -= 1;
            self.levels[i].popup.deinit();
        }
        self.created = 0;
        self.depth = 0;
    }

    pub fn isOpen(self: *const MenuController) bool {
        return self.depth > 0;
    }

    /// The list of open level `d`.
    pub fn list(self: *MenuController, d: usize) ?*MenuList {
        if (d >= self.depth) return null;
        return self.levels[d].list;
    }

    fn ensureLevel(self: *MenuController, d: usize, owner: *Widget) !*Level {
        if (d < self.created) {
            self.levels[d].popup.setOwner(owner);
            return &self.levels[d];
        }
        std.debug.assert(d == self.created);
        const l = try MenuList.create(self.gpa, self, d);
        self.levels[d] = .{ .popup = .init(owner, &l.base), .list = l };
        self.levels[d].popup.on_dismissed = .of(MenuController, self, onDismissed);
        self.created += 1;
        return &self.levels[d];
    }

    /// Opens `menu` as level `d` next to `anchor` (in `owner`'s local coordinates); closes
    /// anything open at `d` or deeper first.
    pub fn open(self: *MenuController, d: usize, menu: *Menu, owner: *Widget, anchor: gfx.Rect, placement: platform.Placement, select_first: bool) !void {
        if (d >= max_depth) return;
        self.hideFrom(d);
        const lvl = try self.ensureLevel(d, owner);
        lvl.list.menu = menu;
        lvl.list.hot = if (select_first) firstSelectable(menu, 0, true) else null;
        lvl.list.base.invalidateLayout();
        const ui = owner.ui orelse return error.NotInTree;
        const size = lvl.list.base.measure(ui, gfx.Size.infinite);
        _ = try lvl.popup.showWith(anchor, size, .{
            .placement = placement,
            .light_dismiss = d == 0,
            .dismiss_on_owner = self.dismiss_on_owner,
        });
        lvl.list.base.invalidate();
        self.depth = d + 1;
        if (lvl.list.base.ui) |pu| pu.a11yNotify(.{ .menu_opened = pu.a11yNode(&lvl.list.base, 0) });
        self.announce();
    }

    /// Tells screen readers which item is highlighted: menus never take keyboard focus, so
    /// the highlight stands in for it.
    fn announce(self: *MenuController) void {
        if (self.depth == 0) return;
        const l = self.levels[self.depth - 1].list;
        const h = l.hot orelse return;
        const ui = l.base.ui orelse return;
        ui.a11yNotify(.{ .focus = ui.a11yNode(&l.base, h + 1) });
    }

    fn hideFrom(self: *MenuController, d: usize) void {
        var i = self.depth;
        while (i > d) {
            i -= 1;
            const l = self.levels[i].list;
            if (l.base.ui) |ui| ui.a11yNotify(.{ .menu_closed = ui.a11yNode(&l.base, 0) });
            self.levels[i].popup.hide();
            l.hot = null;
        }
        self.depth = @min(self.depth, d);
    }

    /// Closes level `d` and deeper; closing level 0 ends the menu (on_closed).
    pub fn closeFrom(self: *MenuController, d: usize) void {
        const was_open = self.depth > 0;
        self.hideFrom(d);
        if (d == 0 and was_open) self.on_closed.call(self);
    }

    pub fn closeAll(self: *MenuController) void {
        self.closeFrom(0);
    }

    fn onDismissed(self: *MenuController, _: *Popup) void {
        self.closeAll();
    }

    /// The pointer is over item `i` of level `d`.
    fn hover(self: *MenuController, d: usize, i: usize) void {
        const l = self.list(d) orelse return;
        l.hot = i;
        l.base.invalidate();
        const it = l.items()[i];
        if (it.submenu != null and it.enabled) {
            self.openSub(d, i, false);
        } else self.hideFrom(d + 1);
    }

    fn openSub(self: *MenuController, d: usize, i: usize, select_first: bool) void {
        const l = self.list(d) orelse return;
        const it = l.items()[i];
        const sub = it.submenu orelse return;
        if (self.depth > d + 1 and self.levels[d + 1].list.menu == sub) {
            // Already open: just (re)select.
            if (select_first) {
                self.levels[d + 1].list.hot = firstSelectable(sub, 0, true);
                self.levels[d + 1].list.base.invalidate();
            }
            return;
        }
        const r = l.itemRect(i);
        self.open(d + 1, sub, &l.base, .{ .x = r.x, .y = r.y - MenuList.pad_y, .w = r.w, .h = r.h }, .right, select_first) catch {};
    }

    /// Chooses item `i` of level `d`: opens its submenu, or closes the menus and runs it.
    pub fn invoke(self: *MenuController, d: usize, i: usize, keyboard: bool) void {
        const l = self.list(d) orelse return;
        const it = l.items()[i];
        if (!it.enabled or it.separator) return;
        if (it.submenu != null) {
            self.openSub(d, i, keyboard);
            return;
        }
        const ui = if (self.host) |h| h.ui else null;
        self.closeAll();
        if (it.checkable) it.checked = !it.checked;
        self.pending = it;
        if (ui) |u| u.post(.of(MenuController, self, runPending)) else self.runPending(undefined);
    }

    fn runPending(self: *MenuController, _: *Ui) void {
        const it = self.pending orelse return;
        self.pending = null;
        it.on_click.call(it);
    }

    /// Handles a key for the open menus; false leaves it to the host.
    pub fn handleKey(self: *MenuController, k: platform.KeyEvent) bool {
        const before = self.highlight();
        const r = self.handleKeyInner(k);
        const after = self.highlight();
        if (after.depth != before.depth or after.hot != before.hot) self.announce();
        return r;
    }

    fn highlight(self: *const MenuController) struct { depth: usize, hot: ?usize } {
        if (self.depth == 0) return .{ .depth = 0, .hot = null };
        return .{ .depth = self.depth, .hot = self.levels[self.depth - 1].list.hot };
    }

    fn handleKeyInner(self: *MenuController, k: platform.KeyEvent) bool {
        if (self.depth == 0) return false;
        const d = self.depth - 1;
        const l = self.levels[d].list;
        const menu = l.menu orelse return false;
        if (k.mods.ctrl or k.mods.super) return true;
        switch (k.key) {
            .down, .up => {
                if (menu.items.items.len == 0) return true;
                const fwd = k.key == .down;
                const start = if (l.hot) |h| (if (fwd) h + 1 else h + menu.items.items.len - 1) else (if (fwd) 0 else menu.items.items.len - 1);
                l.hot = firstSelectable(menu, start, fwd);
                l.base.invalidate();
            },
            .home => {
                l.hot = firstSelectable(menu, 0, true);
                l.base.invalidate();
            },
            .end => {
                l.hot = firstSelectable(menu, menu.items.items.len -| 1, false);
                l.base.invalidate();
            },
            .right => {
                const h = l.hot orelse return false;
                const it = menu.items.items[h];
                if (it.submenu == null or !it.enabled) return false;
                self.openSub(d, h, true);
            },
            .left => {
                if (d == 0) return false;
                self.hideFrom(d);
            },
            .escape => {
                if (d == 0) return false;
                self.hideFrom(d);
            },
            .enter, .space => if (l.hot) |h| self.invoke(d, h, true),
            else => {
                const ch = core.keyChar(k.key) orelse return true;
                // Access keys: the first match runs; with several, they cycle.
                var matches: usize = 0;
                var first: ?usize = null;
                var after: ?usize = null;
                for (menu.items.items, 0..) |it, i| {
                    if (it.separator or it.caption.key != ch) continue;
                    matches += 1;
                    if (first == null) first = i;
                    if (after == null) if (l.hot) |h| if (i > h) {
                        after = i;
                    };
                }
                if (matches == 1) {
                    self.invoke(d, first.?, true);
                } else if (matches > 1) {
                    l.hot = after orelse first;
                    l.base.invalidate();
                }
            },
        }
        return true;
    }

    fn firstSelectable(menu: *Menu, start: usize, forward: bool) ?usize {
        const n = menu.items.items.len;
        if (n == 0) return null;
        var i = start % n;
        for (0..n) |_| {
            if (menu.items.items[i].selectable()) return i;
            i = if (forward) (i + 1) % n else (i + n - 1) % n;
        }
        return null;
    }
};

// ---------------------------------------------------------------- MenuBar

/// A window's menu bar. Alt+letter opens a menu; Alt alone or F10 moves the keyboard to
/// the bar; shortcuts of every item work anywhere in the window.
pub const MenuBar = struct {
    base: Widget,
    menus: std.ArrayList(Entry) = .empty,
    controller: MenuController,
    /// The bar has the keyboard (menu mode).
    active: bool = false,
    /// The bar item highlighted from the keyboard.
    bar_hot: ?usize = null,
    /// The bar item whose menu is open.
    open: ?usize = null,
    /// The bar item under the pointer.
    hover: ?usize = null,
    /// Escape closed the menu: stay in menu mode.
    keep_active: bool = false,

    pub const Entry = struct {
        caption: core.AccessText,
        menu: *Menu,
        cache: core.TextCache = .{},
        x: f32 = 0,
        w: f32 = 0,
    };

    const height: f32 = 36;
    const item_pad: f32 = 10;

    pub const Options = struct {
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .event = event,
        .accelerator = accelerator,
        .menu_key = menuKey,
        .describe = describe,
        .items = &bar_items,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*MenuBar {
        const self = try gpa.create(MenuBar);
        self.* = .{ .base = .init(&vtable, gpa, opts.layout), .controller = .{ .gpa = gpa } };
        self.controller.host = &self.base;
        self.controller.on_closed = .of(MenuBar, self, onClosed);
        return self;
    }

    pub fn widget(self: *MenuBar) *Widget {
        return &self.base;
    }

    /// Adds a top-level menu ("&File"); returns it to fill.
    pub fn addMenu(self: *MenuBar, text: []const u8) !*Menu {
        const gpa = self.base.gpa;
        const menu = try Menu.create(gpa);
        errdefer menu.destroy();
        var caption = try core.AccessText.parse(gpa, text);
        errdefer caption.deinit(gpa);
        try self.menus.append(gpa, .{ .caption = caption, .menu = menu });
        self.base.invalidateLayout();
        return menu;
    }

    fn entryRect(self: *const MenuBar, i: usize) gfx.Rect {
        const e = self.menus.items[i];
        return .{ .x = e.x, .y = self.base.layout.padding.top + 2, .w = e.w, .h = height - 4 };
    }

    fn entryAt(self: *const MenuBar, p: gfx.Point) ?usize {
        for (self.menus.items, 0..) |_, i| if (self.entryRect(i).contains(p)) return i;
        return null;
    }

    fn openMenu(self: *MenuBar, i: usize, keyboard: bool) void {
        if (i >= self.menus.items.len) return;
        self.enter();
        self.open = i;
        self.bar_hot = i;
        self.controller.open(0, self.menus.items[i].menu, &self.base, self.entryRect(i), .below, keyboard) catch {
            self.open = null;
        };
        self.base.invalidate();
    }

    /// Enters menu mode: the bar takes the keyboard.
    fn enter(self: *MenuBar) void {
        if (self.active) return;
        const ui = self.base.ui orelse return;
        self.active = true;
        ui.grabKeys(&self.base, .of(MenuBar, self, onKey));
    }

    /// Leaves menu mode.
    fn exit(self: *MenuBar) void {
        self.keep_active = false;
        if (self.controller.isOpen()) self.controller.closeAll();
        self.active = false;
        self.open = null;
        self.bar_hot = null;
        if (self.base.ui) |ui| {
            ui.releaseKeys(&self.base);
            ui.show_access_keys = false;
        }
        self.base.invalidate();
    }

    fn onClosed(self: *MenuBar, _: *MenuController) void {
        self.open = null;
        if (self.keep_active) {
            self.keep_active = false;
        } else if (self.active) self.exit();
        self.base.invalidate();
    }

    fn onKey(self: *MenuBar, e: core.Event) void {
        switch (e) {
            .key_down => |k| self.keyDown(k),
            .key_grab_lost => self.exit(),
            else => {},
        }
    }

    fn keyDown(self: *MenuBar, k: platform.KeyEvent) void {
        const before = self.bar_hot;
        self.keyDownInner(k);
        if (self.open == null and self.active and self.bar_hot != before) self.announce();
    }

    /// Tells screen readers which bar item is highlighted (the bar has the keyboard but
    /// not focus).
    fn announce(self: *MenuBar) void {
        const h = self.bar_hot orelse return;
        const ui = self.base.ui orelse return;
        ui.a11yNotify(.{ .focus = ui.a11yNode(&self.base, h + 1) });
    }

    fn keyDownInner(self: *MenuBar, k: platform.KeyEvent) void {
        const n = self.menus.items.len;
        if (n == 0) return self.exit();
        if (k.key == .alt or k.key == .f10) return self.exit();
        if (self.controller.handleKey(k)) return;
        const cur = self.open orelse self.bar_hot orelse 0;
        switch (k.key) {
            .escape => if (self.open != null) {
                self.keep_active = true;
                self.controller.closeAll();
                self.bar_hot = cur;
                self.base.invalidate();
            } else self.exit(),
            .left, .right => {
                const next = if (k.key == .right) (cur + 1) % n else (cur + n - 1) % n;
                if (self.open != null) {
                    self.openMenu(next, true);
                } else {
                    self.bar_hot = next;
                    self.base.invalidate();
                }
            },
            .down, .up, .enter, .space => if (self.open == null) self.openMenu(cur, true),
            else => if (self.open == null) {
                if (core.keyChar(k.key)) |ch| {
                    for (self.menus.items, 0..) |m, i| if (m.caption.key == ch) {
                        self.openMenu(i, true);
                        return;
                    };
                }
            },
        }
    }

    fn destroy(w: *Widget) void {
        const self = w.as(MenuBar);
        self.controller.deinit();
        for (self.menus.items) |*m| {
            m.cache.drop();
            m.caption.deinit(w.gpa);
            m.menu.destroy();
        }
        self.menus.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, _: gfx.Size) gfx.Size {
        const self = w.as(MenuBar);
        var x: f32 = 0;
        for (self.menus.items) |*m| {
            if (m.cache.get(ui, m.caption.text, ui.theme.body, .{})) |l| x += l.size().w + 2 * item_pad;
        }
        return .{ .w = x, .h = height };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(MenuBar);
        var x = r.x;
        for (self.menus.items) |*m| {
            const tw = if (m.cache.get(ui, m.caption.text, ui.theme.body, .{})) |l| l.size().w else 0;
            m.x = x;
            m.w = tw + 2 * item_pad;
            x += m.w;
        }
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(MenuBar);
        const t = ctx.theme;
        const c = ctx.canvas;
        const enabled = w.isEnabled();
        for (self.menus.items, 0..) |*m, i| {
            const r = self.entryRect(i);
            const is_open = self.open == i;
            if (is_open) {
                c.fillRoundRect(r, t.radius, t.subtle_pressed);
            } else if (enabled and (self.hover == i or (self.active and self.bar_hot == i))) {
                c.fillRoundRect(r, t.radius, t.subtle_hover);
            }
            const l = m.cache.get(ctx.ui, m.caption.text, t.body, .{}) orelse continue;
            const s = l.size();
            ctx.accessText(l, .{ .x = r.x + item_pad, .y = r.y + (r.h - s.h) / 2 }, if (enabled) t.text else t.text_disabled, &m.caption);
            if (self.active and self.open == null and self.bar_hot == i and ctx.ui.window_focused) {
                c.strokeRoundRect(r, t.radius, t.focus_ring, 1);
            }
        }
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(MenuBar);
        if (ctx.target != w or !ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_move => |m| {
                const i = self.entryAt(m.pos);
                if (i != self.hover) {
                    self.hover = i;
                    w.invalidate();
                }
                // Sliding along the bar with a menu open switches menus.
                if (i) |idx| if (self.open) |o| if (o != idx) self.openMenu(idx, false);
            },
            .pointer_leave => if (self.hover != null) {
                self.hover = null;
                w.invalidate();
            },
            .pointer_down => |b| if (b.button == .left) {
                ctx.handle();
                const i = self.entryAt(b.pos) orelse {
                    if (self.active) self.exit();
                    return;
                };
                if (self.open == i) {
                    self.exit();
                } else self.openMenu(i, false);
            },
            else => {},
        }
    }

    fn accelerator(w: *Widget, ui: *Ui, k: platform.KeyEvent) bool {
        const self = w.as(MenuBar);
        if (k.mods.only(.{ .alt = true })) {
            if (core.keyChar(k.key)) |ch| {
                for (self.menus.items, 0..) |m, i| if (m.caption.key == ch) {
                    ui.show_access_keys = true;
                    self.openMenu(i, true);
                    return true;
                };
            }
        }
        for (self.menus.items) |m| {
            if (m.menu.findShortcut(k)) |it| {
                if (it.checkable) it.checked = !it.checked;
                it.on_click.call(it);
                return true;
            }
        }
        return false;
    }

    fn menuKey(w: *Widget, ui: *Ui) bool {
        const self = w.as(MenuBar);
        if (self.menus.items.len == 0) return false;
        self.enter();
        self.bar_hot = 0;
        ui.show_access_keys = true;
        w.invalidate();
        self.announce();
        return true;
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .menu_bar };
    }

    // ------------------------------------------------------------ accessibility items
    // Item k is top-level menu k - 1.

    const bar_items: core.a11y.Items = .{
        .navigate = barNavigate,
        .exists = barExists,
        .describe = barDescribe,
        .rect = barRect,
        .hit = barHit,
        .act = barAct,
        .focused = barFocused,
    };

    fn barNavigate(w: *Widget, item: u64, d: core.a11y.Dir) ?u64 {
        return core.a11y.flatNavigate(w.as(MenuBar).menus.items.len, item, d);
    }

    fn barExists(w: *Widget, item: u64) bool {
        return item >= 1 and item <= w.as(MenuBar).menus.items.len;
    }

    fn barDescribe(w: *Widget, item: u64) core.a11y.Info {
        const self = w.as(MenuBar);
        const i: usize = @intCast(item - 1);
        const e = self.menus.items[i];
        return .{
            .role = .menu_item,
            .name = e.caption.text,
            .access_key = e.caption.key,
            .expand = if (self.open == i) .expanded else .collapsed,
            .focused = self.active and self.open == null and self.bar_hot == i,
            .position = i + 1,
            .set_size = self.menus.items.len,
        };
    }

    fn barRect(w: *Widget, item: u64) ?gfx.Rect {
        return w.as(MenuBar).entryRect(@intCast(item - 1));
    }

    fn barHit(w: *Widget, p: gfx.Point) ?u64 {
        return if (w.as(MenuBar).entryAt(p)) |i| i + 1 else null;
    }

    fn barAct(w: *Widget, _: *Ui, item: u64, a: core.a11y.Action) bool {
        const self = w.as(MenuBar);
        const i: usize = @intCast(item - 1);
        switch (a) {
            .expand, .invoke => self.openMenu(i, true),
            .collapse => if (self.open == i) self.exit(),
            .scroll_into_view => {},
            else => return false,
        }
        return true;
    }

    fn barFocused(w: *Widget) ?u64 {
        const self = w.as(MenuBar);
        if (!self.active or self.open != null) return null;
        return if (self.bar_hot) |h| h + 1 else null;
    }
};

// ---------------------------------------------------------------- ContextMenu

/// A menu that opens at the pointer on a right click (or Shift+F10 / the menu key) over the
/// widgets it is attached to. Owned by the application; destroy it after the widgets it is
/// attached to (or detach them), and use it within one window.
pub const ContextMenu = struct {
    gpa: std.mem.Allocator,
    menu: *Menu,
    controller: MenuController,
    owner: ?*Widget = null,

    pub fn create(gpa: std.mem.Allocator) !*ContextMenu {
        const self = try gpa.create(ContextMenu);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .menu = try Menu.create(gpa), .controller = .{ .gpa = gpa, .dismiss_on_owner = true } };
        self.controller.on_closed = .of(ContextMenu, self, onClosed);
        return self;
    }

    pub fn destroy(self: *ContextMenu) void {
        self.controller.deinit();
        self.menu.destroy();
        self.gpa.destroy(self);
    }

    pub fn add(self: *ContextMenu, opts: ItemOptions) !*MenuItem {
        return self.menu.add(opts);
    }

    pub fn addSeparator(self: *ContextMenu) !void {
        return self.menu.addSeparator();
    }

    pub fn addSubmenu(self: *ContextMenu, text: []const u8) !*Menu {
        return self.menu.addSubmenu(text);
    }

    /// Opens this menu for `w` (and its descendants without a menu of their own).
    pub fn attach(self: *ContextMenu, w: *Widget) void {
        w.context_menu = .{ .ctx = self, .show = showThunk };
    }

    fn showThunk(ctx: *anyopaque, owner: *Widget, pos: gfx.Point) void {
        const self: *ContextMenu = @ptrCast(@alignCast(ctx));
        self.showAt(owner, pos);
    }

    /// Opens the menu at `pos` (window coordinates) on behalf of `owner`.
    pub fn showAt(self: *ContextMenu, owner: *Widget, pos: gfx.Point) void {
        const ui = owner.ui orelse return;
        if (self.controller.isOpen()) self.controller.closeAll();
        self.owner = owner;
        self.controller.host = owner;
        const o = owner.absoluteOrigin();
        const anchor: gfx.Rect = .{ .x = pos.x - o.x, .y = pos.y - o.y, .w = 0, .h = 0 };
        self.controller.open(0, self.menu, owner, anchor, .below, false) catch return;
        ui.grabKeys(owner, .of(ContextMenu, self, onKey));
    }

    pub fn isOpen(self: *const ContextMenu) bool {
        return self.controller.isOpen();
    }

    pub fn close(self: *ContextMenu) void {
        self.controller.closeAll();
    }

    fn onClosed(self: *ContextMenu, _: *MenuController) void {
        if (self.owner) |o| if (o.ui) |ui| ui.releaseKeys(o);
    }

    fn onKey(self: *ContextMenu, e: core.Event) void {
        switch (e) {
            .key_down => |k| switch (k.key) {
                .alt, .f10, .tab => self.controller.closeAll(),
                // Escape (and Left) close a submenu, or the whole menu at the top level.
                .escape => if (!self.controller.handleKey(k)) self.controller.closeAll(),
                else => _ = self.controller.handleKey(k),
            },
            .key_grab_lost => self.controller.closeAll(),
            else => {},
        }
    }
};

test Shortcut {
    const s = Shortcut.parse("Ctrl+Shift+S").?;
    try std.testing.expectEqual(platform.Key.s, s.key);
    try std.testing.expect(s.mods.ctrl and s.mods.shift and !s.mods.alt);
    try std.testing.expect(s.matches(.{ .key = .s, .mods = .{ .ctrl = true, .shift = true } }));
    try std.testing.expect(!s.matches(.{ .key = .s, .mods = .{ .ctrl = true } }));
    try std.testing.expectEqual(platform.Key.f5, Shortcut.parse("F5").?.key);
    try std.testing.expectEqual(platform.Key.delete, Shortcut.parse("Delete").?.key);
    try std.testing.expectEqual(platform.Key.digit_1, Shortcut.parse("Alt+1").?.key);
    try std.testing.expectEqual(null, Shortcut.parse("Hyper+X"));
}
