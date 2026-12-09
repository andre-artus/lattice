//! A tree of text nodes with expand/collapse chevrons and single selection.
//!
//! Virtualized like ListBox: the expanded part of the tree is flattened into a list of rows of
//! one height, and only the visible rows are drawn. Nodes are owned by the tree. A node can be
//! marked `lazy` to show a chevron before it has children; `on_expand` is the place to fill it.
//!
//! Keys: Up/Down, Home/End, Page Up/Down move; Right expands (or steps into the first child);
//! Left collapses (or steps to the parent); numpad * expands the selected node and everything
//! under it; Enter activates (or toggles a branch when `on_activate` is unset); typing jumps by
//! prefix. Double-clicking a branch toggles it; double-clicking a leaf calls `on_activate`. A
//! right click selects the row under the pointer before the context menu (if any) opens;
//! `context_click` tells `on_select` so.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const platform = @import("../platform/root.zig");
const scrollbar_mod = @import("scrollbar.zig");
const ScrollBar = scrollbar_mod.ScrollBar;
const ScrollMode = scrollbar_mod.ScrollMode;
const RevealDir = scrollbar_mod.RevealDir;
const icon_mod = @import("icon.zig");
const Widget = core.Widget;
const Ui = core.Ui;

pub const TreeNode = struct {
    text: []u8,
    parent: ?*TreeNode = null,
    children: std.ArrayList(*TreeNode) = .empty,
    expanded: bool = false,
    /// Show a chevron even without children (they're added when expanded).
    lazy: bool = false,
    /// For the application (an id, an index).
    tag: usize = 0,
    /// An icon before the text (see `icons`), e.g. `icons.folder`.
    icon: ?icon_mod.Icon = null,
    /// The icon while expanded (null: `icon`), e.g. `icons.folder_open`.
    icon_open: ?icon_mod.Icon = null,

    /// The glyph to draw now.
    pub fn currentIcon(self: *const TreeNode) ?icon_mod.Icon {
        if (self.expanded) if (self.icon_open) |i| return i;
        return self.icon;
    }

    pub fn hasChildren(self: *const TreeNode) bool {
        return self.children.items.len > 0 or self.lazy;
    }

    pub fn depth(self: *const TreeNode) usize {
        var d: usize = 0;
        var cur = self.parent;
        while (cur) |c| : (cur = c.parent) d += 1;
        return d;
    }

    fn free(self: *TreeNode, gpa: std.mem.Allocator) void {
        for (self.children.items) |c| c.free(gpa);
        self.children.deinit(gpa);
        gpa.free(self.text);
        gpa.destroy(self);
    }
};

pub const TreeView = struct {
    base: Widget,
    roots: std.ArrayList(*TreeNode) = .empty,
    /// The expanded tree, flattened (rebuilt when `dirty`).
    rows: std.ArrayList(*TreeNode) = .empty,
    dirty: bool = true,
    selected: ?*TreeNode = null,
    hot: ?usize = null,
    offset: f32 = 0,
    scroll_mode: ScrollMode,
    reveal_pending: ?RevealDir = null,
    vbar: *ScrollBar,
    on_select: core.Callback(*TreeView),
    /// True while `on_select` runs for a right click (selecting what a context menu will act
    /// on), so an app that opens the selection on select can leave it until the menu says.
    context_click: bool = false,
    on_activate: core.Callback(*TreeView),
    /// A node is about to show its children (`expanding`); fill a lazy node here.
    on_expand: core.Callback(*TreeView),
    expanding: ?*TreeNode = null,
    /// Bumped whenever nodes are removed or cleared, so callbacks can't leave stale `*TreeNode`s.
    mutation_gen: u64 = 0,
    search: [32]u8 = undefined,
    search_len: usize = 0,
    search_timer: usize = 0,

    const indent: f32 = 20;
    const chevron_w: f32 = 20;
    const icon_w: f32 = 18;
    const pad_y: f32 = 4;
    const inset_x: f32 = 4;

    pub const Options = struct {
        /// The selected node changed; read `selected`.
        on_select: core.Callback(*TreeView) = .none,
        /// Enter on a node, or a double click on a leaf (double-clicking a branch toggles it).
        on_activate: core.Callback(*TreeView) = .none,
        /// A node is about to show its children; fill a `lazy` node here.
        on_expand: core.Callback(*TreeView) = .none,
        /// How vertical scrolling follows the selected row (`.edge`: only at the viewport
        /// edges; `.center`: keep it near the vertical middle).
        scroll_mode: ScrollMode = .edge,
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

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*TreeView {
        const self = try gpa.create(TreeView);
        errdefer gpa.destroy(self);
        const vbar = try ScrollBar.create(gpa, .{});
        errdefer vbar.base.destroy();
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .scroll_mode = opts.scroll_mode,
            .vbar = vbar,
            .on_select = opts.on_select,
            .on_activate = opts.on_activate,
            .on_expand = opts.on_expand,
        };
        try self.base.addChild(&vbar.base);
        vbar.on_scroll = .of(TreeView, self, onBar);
        self.base.flags.focusable = true;
        self.base.flags.enabled = opts.enabled;
        return self;
    }

    pub fn widget(self: *TreeView) *Widget {
        return &self.base;
    }

    // ------------------------------------------------------------ the tree

    /// Adds a node under `parent` (null: at the top level). The text is copied.
    pub fn add(self: *TreeView, parent: ?*TreeNode, text: []const u8) !*TreeNode {
        const gpa = self.base.gpa;
        const node = try gpa.create(TreeNode);
        errdefer gpa.destroy(node);
        node.* = .{ .text = try gpa.dupe(u8, text), .parent = parent };
        errdefer gpa.free(node.text);
        const list = if (parent) |p| &p.children else &self.roots;
        try list.append(gpa, node);
        self.changed();
        return node;
    }

    /// Adds a node under `parent` (null: at the top level) at position `index` among its
    /// siblings (clamped to the end). The text is copied. Use it to keep a sorted tree sorted
    /// when an item appears.
    pub fn insert(self: *TreeView, parent: ?*TreeNode, index: usize, text: []const u8) !*TreeNode {
        const gpa = self.base.gpa;
        const node = try gpa.create(TreeNode);
        errdefer gpa.destroy(node);
        node.* = .{ .text = try gpa.dupe(u8, text), .parent = parent };
        errdefer gpa.free(node.text);
        const list = if (parent) |p| &p.children else &self.roots;
        try list.insert(gpa, @min(index, list.items.len), node);
        self.hot = null;
        self.changed();
        return node;
    }

    /// The nodes at the top level, or `parent`'s children.
    pub fn childrenOf(self: *TreeView, parent: ?*TreeNode) []*TreeNode {
        return if (parent) |p| p.children.items else self.roots.items;
    }

    /// Changes `node`'s icons (null `icon_open`: `icon` while expanded too) and redraws.
    pub fn setIcon(self: *TreeView, node: *TreeNode, icon: ?icon_mod.Icon, icon_open: ?icon_mod.Icon) void {
        node.icon = icon;
        node.icon_open = icon_open;
        self.base.invalidate();
    }

    /// Removes `node` and everything under it.
    pub fn remove(self: *TreeView, node: *TreeNode) void {
        const list = if (node.parent) |p| &p.children else &self.roots;
        const i = std.mem.indexOfScalar(*TreeNode, list.items, node) orelse return;
        _ = list.orderedRemove(i);
        if (self.selected) |s| if (isUnder(s, node)) {
            self.selected = node.parent;
        };
        node.free(self.base.gpa);
        self.mutation_gen +%= 1;
        self.hot = null;
        self.changed();
    }

    /// Removes every child of `node` (to refill a lazy node, say).
    pub fn clearChildren(self: *TreeView, node: *TreeNode) void {
        while (node.children.items.len > 0) self.remove(node.children.items[node.children.items.len - 1]);
    }

    pub fn clear(self: *TreeView) void {
        for (self.roots.items) |r| r.free(self.base.gpa);
        self.roots.clearRetainingCapacity();
        self.mutation_gen +%= 1;
        self.selected = null;
        self.hot = null;
        self.offset = 0;
        self.reveal_pending = null;
        self.changed();
    }

    pub fn setText(self: *TreeView, node: *TreeNode, text: []const u8) !void {
        const copy = try self.base.gpa.dupe(u8, text);
        self.base.gpa.free(node.text);
        node.text = copy;
        self.base.invalidate();
    }

    fn isUnder(node: *const TreeNode, ancestor: *const TreeNode) bool {
        var cur: ?*const TreeNode = node;
        while (cur) |c| : (cur = c.parent) if (c == ancestor) return true;
        return false;
    }

    fn changed(self: *TreeView) void {
        self.dirty = true;
        self.base.invalidateLayout();
    }

    /// Expands or collapses `node` (no callbacks except on_expand when expanding).
    pub fn setExpanded(self: *TreeView, node: *TreeNode, on: bool) void {
        if (node.expanded == on) return;
        const gen = self.mutation_gen;
        if (on) {
            self.expanding = node;
            self.on_expand.call(self);
            self.expanding = null;
            if (self.mutation_gen != gen) return;
        }
        node.expanded = on;
        // Collapsing hides the selection: it moves up to the collapsed node.
        if (!on) if (self.selected) |s| if (s != node and isUnder(s, node)) {
            self.selected = node;
            self.base.a11yItemMoved();
            self.on_select.call(self);
        };
        self.changed();
        if (self.base.ui) |ui| {
            ui.a11yChanged(&self.base, @intFromPtr(node), .expand);
            ui.a11yNotify(.{ .children = ui.a11yNode(&self.base, @intFromPtr(node)) });
        }
    }

    /// Limits for `expandAll`. Lazy nodes fill themselves through `on_expand`, so expanding a
    /// big lazy tree (a disk, say) can be bounded.
    pub const ExpandLimit = struct {
        /// Levels below the starting node(s) to open: 0 opens only the starting node(s).
        max_depth: usize = std.math.maxInt(usize),
        /// Stop after opening this many nodes.
        max_nodes: usize = std.math.maxInt(usize),
    };

    /// Expands `node` and everything under it (null: the whole tree), depth first, within
    /// `limit`. Lazy nodes are filled first, through `on_expand`, as when the user opens
    /// them. The selection stays where it is. Returns the number of nodes it opened.
    pub fn expandAll(self: *TreeView, node: ?*TreeNode, limit: ExpandLimit) usize {
        var opened: usize = 0;
        if (node) |n| {
            self.expandTree(n, 0, limit, &opened);
        } else {
            // Index loop: on_expand may add top-level nodes.
            var i: usize = 0;
            while (i < self.roots.items.len) : (i += 1) self.expandTree(self.roots.items[i], 0, limit, &opened);
        }
        if (opened > 0) self.structureChanged();
        return opened;
    }

    fn expandTree(self: *TreeView, node: *TreeNode, level: usize, limit: ExpandLimit, opened: *usize) void {
        if (!node.hasChildren()) return;
        if (!node.expanded) {
            if (opened.* >= limit.max_nodes) return;
            const gen = self.mutation_gen;
            self.expanding = node;
            self.on_expand.call(self);
            self.expanding = null;
            if (self.mutation_gen != gen) return;
            node.expanded = true;
            opened.* += 1;
        }
        if (level >= limit.max_depth) return;
        var i: usize = 0;
        while (i < node.children.items.len) : (i += 1) self.expandTree(node.children.items[i], level + 1, limit, opened);
    }

    /// Collapses `node` and everything under it (null: the whole tree), so each node opens
    /// collapsed again later. A selection that becomes hidden moves up to the nearest node
    /// still showing, and `on_select` fires.
    pub fn collapseAll(self: *TreeView, node: ?*TreeNode) void {
        var any = false;
        if (node) |n| {
            collapseTree(n, &any);
        } else {
            for (self.roots.items) |r| collapseTree(r, &any);
        }
        if (!any) return;
        if (self.selected) |s| {
            const shown = self.shownAncestor(s);
            if (shown != s) {
                self.selected = shown;
                self.base.a11yItemMoved();
                self.on_select.call(self);
            }
        }
        self.structureChanged();
    }

    fn collapseTree(node: *TreeNode, any: *bool) void {
        if (node.expanded) {
            node.expanded = false;
            any.* = true;
        }
        for (node.children.items) |c| collapseTree(c, any);
    }

    /// `node` if every ancestor is expanded, else its topmost collapsed ancestor: the row
    /// that shows it.
    pub fn shownAncestor(_: *const TreeView, node: *TreeNode) *TreeNode {
        var shown = node;
        var cur = node.parent;
        while (cur) |c| : (cur = c.parent) if (!c.expanded) {
            shown = c;
        };
        return shown;
    }

    fn structureChanged(self: *TreeView) void {
        self.hot = null;
        self.changed();
        if (self.base.ui) |ui| ui.a11yNotify(.{ .children = ui.a11yNode(&self.base, 0) });
    }

    /// Expands every ancestor of `node` and scrolls its row into view, without changing the
    /// selection.
    pub fn reveal(self: *TreeView, node: *TreeNode) void {
        var cur = node.parent;
        while (cur) |c| : (cur = c.parent) self.setExpanded(c, true);
        self.scrollTo(node);
    }

    /// Expands every ancestor of `node`, selects it and scrolls to it (no callback).
    pub fn select(self: *TreeView, node: ?*TreeNode) void {
        self.selectDir(node, .any);
    }

    fn selectDir(self: *TreeView, node: ?*TreeNode, dir: RevealDir) void {
        if (node) |n| {
            var cur = n.parent;
            while (cur) |c| : (cur = c.parent) self.setExpanded(c, true);
        }
        self.selected = node;
        if (node) |n| self.scrollToDir(n, dir) else self.reveal_pending = null;
        self.base.invalidate();
        if (node != null) self.base.a11yItemMoved();
    }

    fn userSelect(self: *TreeView, node: *TreeNode) void {
        self.userSelectDir(node, .any);
    }

    fn userSelectDir(self: *TreeView, node: *TreeNode, dir: RevealDir) void {
        const was = self.selected;
        self.selectDir(node, dir);
        if (was != node) self.on_select.call(self);
    }

    // ------------------------------------------------------------ rows

    fn flatten(self: *TreeView) void {
        if (!self.dirty) return;
        self.dirty = false;
        self.rows.clearRetainingCapacity();
        for (self.roots.items) |r| self.addRows(r) catch return;
    }

    fn addRows(self: *TreeView, node: *TreeNode) !void {
        try self.rows.append(self.base.gpa, node);
        if (node.expanded) for (node.children.items) |c| try self.addRows(c);
    }

    /// The expanded tree's rows (visible nodes, in order).
    pub fn visibleRows(self: *TreeView) []const *TreeNode {
        self.flatten();
        return self.rows.items;
    }

    fn rowOf(self: *TreeView, node: *const TreeNode) ?usize {
        self.flatten();
        for (self.rows.items, 0..) |r, i| if (r == node) return i;
        return null;
    }

    fn rowHeight(self: *const TreeView) f32 {
        return if (self.base.ui) |ui| ui.theme.list_row_height else 32;
    }

    fn viewRect(self: *const TreeView) gfx.Rect {
        const r = self.base.contentRect();
        return .{ .x = r.x, .y = r.y + pad_y, .w = r.w, .h = @max(0, r.h - 2 * pad_y) };
    }

    fn extent(self: *TreeView) f32 {
        self.flatten();
        return @as(f32, @floatFromInt(self.rows.items.len)) * self.rowHeight();
    }

    fn setOffset(self: *TreeView, y: f32) void {
        const max = @max(0, self.extent() - self.viewRect().h);
        const v = std.math.clamp(if (self.base.ui) |ui| ui.snap(y) else y, 0, max);
        if (v == self.offset) return;
        self.offset = v;
        _ = self.vbar.setValue(v);
        self.base.invalidate();
    }

    /// Changes how vertical scrolling follows the selected row (takes effect on the next
    /// move, `select`, or `reveal`).
    pub fn setScrollMode(self: *TreeView, mode: ScrollMode) void {
        self.scroll_mode = mode;
    }

    /// Scrolls `node`'s row into view (if it is on a row).
    fn scrollTo(self: *TreeView, node: *const TreeNode) void {
        self.scrollToDir(node, .any);
    }

    fn scrollToDir(self: *TreeView, node: *const TreeNode, dir: RevealDir) void {
        const i = self.rowOf(node) orelse return;
        const view = self.viewRect().h;
        if (view <= 0) {
            if (self.selected == node) self.reveal_pending = dir;
            return;
        }
        self.reveal_pending = null;
        const rh = self.rowHeight();
        // The rows may have just grown: let the scroll range catch up first.
        self.vbar.setRange(self.extent(), view);
        const top = @as(f32, @floatFromInt(i)) * rh;
        self.setOffset(scrollbar_mod.revealOffset(f32, self.scroll_mode, dir, self.offset, top, rh, view));
    }

    fn rowAt(self: *TreeView, p: gfx.Point) ?usize {
        const v = self.viewRect();
        if (p.y < v.y or p.y >= v.bottom() or p.x < v.x or p.x >= v.right()) return null;
        const i: usize = @intFromFloat(@max(0, (p.y - v.y + self.offset) / self.rowHeight()));
        self.flatten();
        return if (i < self.rows.items.len) i else null;
    }

    fn chevronX(self: *const TreeView, node: *const TreeNode) f32 {
        return self.viewRect().x + inset_x + 4 + @as(f32, @floatFromInt(node.depth())) * indent;
    }

    fn onBar(self: *TreeView, bar: *ScrollBar) void {
        self.setOffset(bar.value);
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(TreeView);
        for (self.roots.items) |r| r.free(w.gpa);
        self.roots.deinit(w.gpa);
        self.rows.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(TreeView);
        _ = self.vbar.base.measure(ui, available);
        return .{ .w = 200, .h = 6 * ui.theme.list_row_height + 2 * pad_y };
    }

    fn arrange(w: *Widget, ui: *Ui, _: gfx.Rect) void {
        const self = w.as(TreeView);
        const v = self.viewRect();
        self.vbar.setRange(self.extent(), v.h);
        self.offset = std.math.clamp(self.offset, 0, @max(0, self.extent() - v.h));
        _ = self.vbar.setValue(self.offset);
        const b = w.localBounds();
        const t = ui.theme.scrollbar_size;
        self.vbar.base.arrange(ui, .{ .x = b.w - t - 1, .y = 1, .w = t, .h = b.h - 2 });
        if (self.reveal_pending) |dir| {
            self.reveal_pending = null;
            if (self.selected) |s| self.scrollToDir(s, dir);
        }
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(TreeView);
        const t = ctx.theme;
        const c = ctx.canvas;
        const b = w.localBounds();
        const enabled = w.isEnabled();
        c.fillRoundRect(b, t.radius, t.control_bg);
        c.strokeRoundRect(b, t.radius, t.control_border, 1);
        self.flatten();

        const v = self.viewRect();
        const rh = self.rowHeight();
        const n = self.rows.items.len;
        c.pushClip(.{ .x = 0, .y = v.y, .w = b.w, .h = v.h });
        defer c.popClip();
        const first: usize = @intFromFloat(self.offset / rh);
        const last: usize = @min(n, @as(usize, @intFromFloat(@ceil((self.offset + v.h) / rh))) + 1);
        var i = first;
        while (i < last) : (i += 1) {
            const node = self.rows.items[i];
            const y = v.y + @as(f32, @floatFromInt(i)) * rh - self.offset;
            const row: gfx.Rect = .{ .x = v.x + inset_x, .y = y + 2, .w = v.w - 2 * inset_x - t.scrollbar_size, .h = rh - 4 };
            const sel = self.selected == node;
            const hot = self.hot == i and enabled;
            if (hot) {
                c.fillRoundRect(row, t.radius, if (sel) t.subtle_selected.lerp(t.subtle_hover, 0.5) else t.subtle_hover);
            } else if (sel) {
                c.fillRoundRect(row, t.radius, t.subtle_selected);
            }
            if (sel) {
                const pill_h = @min(16, row.h - 8);
                c.fillRoundRect(.{ .x = row.x, .y = row.y + (row.h - pill_h) / 2, .w = 3, .h = pill_h }, 1.5, if (enabled) t.accent else t.text_disabled);
            }
            const cx = self.chevronX(node);
            const fg = if (enabled) t.text else t.text_disabled;
            if (node.hasChildren()) drawChevron(c, .{ .x = cx + chevron_w / 2, .y = y + rh / 2 }, node.expanded, if (enabled) t.text_muted else t.text_disabled);
            var tx = cx + chevron_w + 4;
            if (node.currentIcon()) |ic| {
                ic.draw(ctx.ui, c, t.icon_size, .{ .x = tx, .y = y, .w = icon_w, .h = rh }, if (enabled) t.text_muted else t.text_disabled);
                tx += icon_w + 4;
            }
            var layout = gfx.TextLayout.init(ctx.ui.textSystem(), node.text, t.body, .{ .max_width = @max(0, row.right() - tx - 8), .ellipsis = true }) catch continue;
            defer layout.deinit();
            const s = layout.size();
            c.drawText(&layout, .{ .x = tx, .y = y + (rh - s.h) / 2 }, fg);
            if (sel and w.flags.focused and ctx.ui.focus_visible and ctx.ui.window_focused) {
                c.strokeRoundRect(row, t.radius, t.focus_ring, 1);
            }
        }
        if (self.selected == null) ctx.focusRing(w, b, t.radius);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(TreeView);
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_move => |m| {
                const r = if (ctx.target == w) self.rowAt(m.pos) else null;
                if (r != self.hot) {
                    self.hot = r;
                    w.invalidate();
                }
            },
            .pointer_leave => {
                self.hot = null;
                w.invalidate();
            },
            .pointer_down => |b| {
                if (b.button == .right and ctx.target == w) {
                    // Select what the context menu will act on; leave the event unhandled so
                    // the menu still opens on release.
                    if (self.rowAt(b.pos)) |i| {
                        self.context_click = true;
                        defer self.context_click = false;
                        self.userSelectDir(self.rows.items[i], .edge);
                    }
                    return;
                }
                if (b.button != .left or ctx.target != w) return;
                const i = self.rowAt(b.pos) orelse return;
                const node = self.rows.items[i];
                ctx.handle();
                const cx = self.chevronX(node);
                if (node.hasChildren() and b.pos.x >= cx and b.pos.x < cx + chevron_w) {
                    self.setExpanded(node, !node.expanded);
                    return;
                }
                const gen = self.mutation_gen;
                self.userSelectDir(node, .edge);
                if (self.mutation_gen != gen) return;
                if (b.clicks == 2) {
                    if (node.hasChildren()) {
                        self.setExpanded(node, !node.expanded);
                    } else {
                        self.on_activate.call(self);
                    }
                }
            },
            .wheel => |wh| {
                const before = self.offset;
                self.setOffset(self.offset - wh.delta.y * 3 * self.rowHeight());
                if (self.offset != before) {
                    self.hot = self.rowAt(wh.pos);
                    ctx.handle();
                }
            },
            .key_down => |k| self.keyDown(ctx, k),
            .text => |cp| self.typeAhead(ctx, cp),
            .timer => |id| if (id == self.search_timer) {
                if (w.ui) |ui| ui.stopTimer(id);
                self.search_timer = 0;
                self.search_len = 0;
            },
            .focus_in, .focus_out => w.invalidate(),
            else => {},
        }
    }

    fn pageRows(self: *const TreeView) usize {
        return @max(1, @as(usize, @intFromFloat(self.viewRect().h / self.rowHeight())) -| 1);
    }

    fn keyDown(self: *TreeView, ctx: *core.EventContext, k: platform.KeyEvent) void {
        if (!k.mods.only(.none)) return;
        self.flatten();
        const n = self.rows.items.len;
        if (n == 0) return;
        const cur_row = if (self.selected) |s| self.rowOf(s) else null;
        const cur = cur_row orelse 0;
        const has = cur_row != null;
        const target: ?usize = switch (k.key) {
            .up => if (has) cur -| 1 else 0,
            .down => if (has) @min(n - 1, cur + 1) else 0,
            .home => 0,
            .end => n - 1,
            .page_up => cur -| self.pageRows(),
            .page_down => @min(n - 1, cur + self.pageRows()),
            else => null,
        };
        if (target) |i| {
            const dir: RevealDir = switch (k.key) {
                .up => .up,
                .down => .down,
                else => .any,
            };
            self.userSelectDir(self.rows.items[i], dir);
            ctx.handle();
            return;
        }
        const node = self.selected orelse return;
        switch (k.key) {
            .right => {
                if (node.hasChildren() and !node.expanded) {
                    self.setExpanded(node, true);
                } else if (node.expanded and node.children.items.len > 0) {
                    self.userSelectDir(node.children.items[0], .down);
                }
                ctx.handle();
            },
            .left => {
                if (node.expanded) {
                    self.setExpanded(node, false);
                } else if (node.parent) |p| {
                    self.userSelectDir(p, .up);
                }
                ctx.handle();
            },
            .enter => {
                if (self.on_activate.isSet()) {
                    self.on_activate.call(self);
                } else if (node.hasChildren()) {
                    self.setExpanded(node, !node.expanded);
                }
                ctx.handle();
            },
            .numpad_multiply => {
                _ = self.expandAll(node, .{});
                self.scrollToDir(node, .edge);
                ctx.handle();
            },
            else => {},
        }
    }

    fn typeAhead(self: *TreeView, ctx: *core.EventContext, cp: u21) void {
        if (cp < 0x20) return;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return;
        if (self.search_len + len > self.search.len) return;
        @memcpy(self.search[self.search_len..][0..len], buf[0..len]);
        self.search_len += len;
        const ui = self.base.ui orelse return;
        if (self.search_timer != 0) ui.stopTimer(self.search_timer);
        self.search_timer = ui.startTimer(&self.base, 1000);
        ctx.handle();

        self.flatten();
        const n = self.rows.items.len;
        if (n == 0) return;
        const prefix = self.search[0..self.search_len];
        const cur = if (self.selected) |s| self.rowOf(s) orelse 0 else 0;
        const start = if (self.search_len == len) cur + 1 else cur;
        for (0..n) |j| {
            const node = self.rows.items[(start + j) % n];
            if (node.text.len >= prefix.len and std.ascii.eqlIgnoreCase(node.text[0..prefix.len], prefix)) {
                self.userSelect(node);
                return;
            }
        }
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .tree, .selection = true };
    }

    // ------------------------------------------------------------ accessibility items
    // An item is a node's address; only nodes on visible rows count.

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

    fn nodeOf(item: u64) *TreeNode {
        return @ptrFromInt(@as(usize, @intCast(item)));
    }

    fn itemOf(node: *const TreeNode) u64 {
        return @intFromPtr(node);
    }

    fn siblingsOf(self: *TreeView, node: *const TreeNode) []*TreeNode {
        return if (node.parent) |p| p.children.items else self.roots.items;
    }

    fn itemNavigate(w: *Widget, item: u64, d: core.a11y.Dir) ?u64 {
        const self = w.as(TreeView);
        if (item == 0) {
            const top = self.roots.items;
            if (top.len == 0) return null;
            return switch (d) {
                .first_child => itemOf(top[0]),
                .last_child => itemOf(top[top.len - 1]),
                else => null,
            };
        }
        const node = nodeOf(item);
        const kids = node.children.items;
        switch (d) {
            .parent => return if (node.parent) |p| itemOf(p) else 0,
            .first_child => return if (node.expanded and kids.len > 0) itemOf(kids[0]) else null,
            .last_child => return if (node.expanded and kids.len > 0) itemOf(kids[kids.len - 1]) else null,
            .next, .prev => {
                const sibs = self.siblingsOf(node);
                const i = std.mem.indexOfScalar(*TreeNode, sibs, node) orelse return null;
                if (d == .next) return if (i + 1 < sibs.len) itemOf(sibs[i + 1]) else null;
                return if (i > 0) itemOf(sibs[i - 1]) else null;
            },
        }
    }

    fn itemExists(w: *Widget, item: u64) bool {
        const self = w.as(TreeView);
        self.flatten();
        for (self.rows.items) |r| if (itemOf(r) == item) return true;
        return false;
    }

    fn itemDescribe(w: *Widget, item: u64) core.a11y.Info {
        const self = w.as(TreeView);
        const node = nodeOf(item);
        const sibs = self.siblingsOf(node);
        return .{
            .role = .tree_item,
            .name = node.text,
            .expand = if (!node.hasChildren()) .leaf else if (node.expanded) .expanded else .collapsed,
            .selectable = true,
            .selected = self.selected == node,
            .level = node.depth() + 1,
            .position = (std.mem.indexOfScalar(*TreeNode, sibs, node) orelse 0) + 1,
            .set_size = sibs.len,
        };
    }

    fn itemRect(w: *Widget, item: u64) ?gfx.Rect {
        const self = w.as(TreeView);
        const i = self.rowOf(nodeOf(item)) orelse return null;
        const v = self.viewRect();
        const rh = self.rowHeight();
        const r: gfx.Rect = .{ .x = v.x, .y = v.y + @as(f32, @floatFromInt(i)) * rh - self.offset, .w = v.w, .h = rh };
        if (r.bottom() <= v.y or r.y >= v.bottom()) return null;
        return r;
    }

    fn itemHit(w: *Widget, p: gfx.Point) ?u64 {
        const self = w.as(TreeView);
        const i = self.rowAt(p) orelse return null;
        return itemOf(self.rows.items[i]);
    }

    fn itemAct(w: *Widget, _: *Ui, item: u64, a: core.a11y.Action) bool {
        const self = w.as(TreeView);
        const node = nodeOf(item);
        switch (a) {
            .select, .add_to_selection, .focus => self.userSelect(node),
            .expand => {
                if (!node.hasChildren()) return false;
                self.setExpanded(node, true);
            },
            .collapse => {
                if (!node.hasChildren()) return false;
                self.setExpanded(node, false);
            },
            .scroll_into_view => self.scrollTo(node),
            else => return false,
        }
        return true;
    }

    fn itemFocused(w: *Widget) ?u64 {
        return if (w.as(TreeView).selected) |s| itemOf(s) else null;
    }

    fn itemSelection(w: *Widget, out: []u64) usize {
        const s = w.as(TreeView).selected orelse return 0;
        if (out.len > 0) out[0] = itemOf(s);
        return 1;
    }
};

fn drawChevron(c: *gfx.Canvas, center: gfx.Point, down: bool, color: gfx.Color) void {
    const s: gfx.Stroke = .{ .width = 1.25, .cap = .round };
    if (down) {
        c.drawLine(.{ .x = center.x - 4, .y = center.y - 2 }, .{ .x = center.x, .y = center.y + 2 }, color, s);
        c.drawLine(.{ .x = center.x, .y = center.y + 2 }, .{ .x = center.x + 4, .y = center.y - 2 }, color, s);
    } else {
        c.drawLine(.{ .x = center.x - 2, .y = center.y - 4 }, .{ .x = center.x + 2, .y = center.y }, color, s);
        c.drawLine(.{ .x = center.x + 2, .y = center.y }, .{ .x = center.x - 2, .y = center.y + 4 }, color, s);
    }
}
