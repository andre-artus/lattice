//! A scrolling grid of picture tiles (galleries, file browsers, icon pickers), each an
//! image with an optional caption below it.
//!
//! Virtualized: the view keeps no data and builds nothing per item. It asks a `Source` for
//! the tiles it is about to draw and tells it which range is on screen (plus a prefetch
//! margin), so the app can load pictures only for those and drop the rest. A million tiles
//! cost the same as ten.
//!
//! The column count follows the width: as many columns of at least `min_tile` as fit; tiles
//! then stretch to fill the row, up to `max_tile`. A tile's picture area is
//! `tile width / aspect` tall. Selection works like ListBox (single, or Ctrl/Shift for
//! several), and arrows move in both directions.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const platform = @import("../platform/root.zig");
const scrollbar_mod = @import("scrollbar.zig");
const ScrollBar = scrollbar_mod.ScrollBar;
const ScrollMode = scrollbar_mod.ScrollMode;
const RevealDir = scrollbar_mod.RevealDir;
const Widget = core.Widget;
const Ui = core.Ui;

/// What to draw for one tile; read during layout and paint only.
pub const Tile = struct {
    /// Borrowed until the next call to the source.
    caption: []const u8 = "",
    /// Borrowed: the source keeps it alive while it is in the visible range. null while
    /// loading (a placeholder is drawn).
    image: ?*gfx.Image = null,
    /// Loading failed: a "broken picture" mark is drawn instead of a placeholder.
    failed: bool = false,
    /// The picture's width / height, if known before it loads, so the placeholder has
    /// the right shape and nothing jumps when the image arrives.
    aspect: ?f32 = null,
};

/// Tile indices `first` (inclusive) to `end` (exclusive).
pub const Range = struct {
    first: usize = 0,
    end: usize = 0,

    pub fn contains(r: Range, i: usize) bool {
        return i >= r.first and i < r.end;
    }
    pub fn len(r: Range) usize {
        return r.end - r.first;
    }
};

/// Where tiles come from. Call `TileView.itemsChanged` when the count changes and
/// `TileView.tileChanged` when one tile's image arrives.
pub const Source = struct {
    ctx: ?*anyopaque = null,
    count: *const fn (?*anyopaque) usize,
    tile: *const fn (?*anyopaque, usize) Tile,
    /// Optional: the tiles on screen, and the wider range worth loading ahead (it
    /// contains the visible one). Called after layout and scrolling when either changes;
    /// load pictures for these and release the others. Don't change the count from here.
    visible: ?*const fn (?*anyopaque, Range, Range) void = null,

    pub fn of(
        comptime T: type,
        ctx: *T,
        comptime count: fn (*T) usize,
        comptime tile: fn (*T, usize) Tile,
        comptime visible: ?fn (*T, Range, Range) void,
    ) Source {
        const S = struct {
            fn c(p: ?*anyopaque) usize {
                return count(@ptrCast(@alignCast(p.?)));
            }
            fn t(p: ?*anyopaque, i: usize) Tile {
                return tile(@ptrCast(@alignCast(p.?)), i);
            }
            fn v(p: ?*anyopaque, vis: Range, pre: Range) void {
                visible.?(@ptrCast(@alignCast(p.?)), vis, pre);
            }
        };
        return .{ .ctx = ctx, .count = S.c, .tile = S.t, .visible = if (visible != null) S.v else null };
    }
};

pub const TileView = struct {
    base: Widget,
    source: Source,
    min_tile: f32,
    max_tile: ?f32,
    aspect: f32,
    spacing: f32,
    captions: bool,
    fit: gfx.Fit,
    prefetch_rows: usize,
    multiple: bool,
    scroll_mode: ScrollMode,
    selected: std.DynamicBitSetUnmanaged = .{},
    /// The keyboard focus tile.
    current: ?usize = null,
    anchor: ?usize = null,
    /// The tile under the pointer.
    hot: ?usize = null,
    pressed: ?usize = null,
    offset: f32 = 0,
    vbar: *ScrollBar,
    on_select: core.Callback(*TileView),
    on_activate: core.Callback(*TileView),
    /// Layout of the last arrange (see `geometry`).
    geo: Geometry = .{},
    /// What `Source.visible` was last told.
    reported: ?[2]Range = null,
    /// A tile to scroll into view once laid out (`ensureVisible` before then).
    reveal_pending: ?RevealPending = null,

    const RevealPending = struct { tile: usize, dir: RevealDir };

    pub const Options = struct {
        /// Required: the tiles. See `Source.of`.
        source: Source,
        /// The narrowest a tile gets, in DIPs; decides the column count.
        min_tile: f32 = 120,
        /// The widest a tile gets (null: tiles always fill the row).
        max_tile: ?f32 = null,
        /// Width / height of a tile's picture area.
        aspect: f32 = 1,
        /// Gap between tiles and around the edge, in DIPs.
        spacing: f32 = 8,
        /// Reserve a line under each picture for its caption.
        captions: bool = true,
        /// How pictures fill their area.
        fit: gfx.Fit = .contain,
        /// Rows above and below the visible ones included in the prefetch range.
        prefetch_rows: usize = 2,
        /// Ctrl+click and Shift+click select several tiles.
        multiple: bool = false,
        /// How vertical scrolling follows the current tile (`.edge`: only at the viewport
        /// edges; `.center`: keep its row near the vertical middle).
        scroll_mode: ScrollMode = .edge,
        selected: ?usize = null,
        /// The selection changed (click, arrows).
        on_select: core.Callback(*TileView) = .none,
        /// Double click or Enter.
        on_activate: core.Callback(*TileView) = .none,
        enabled: bool = true,
        layout: core.Layout = .{},
    };

    /// Where tiles go, from the width available.
    pub const Geometry = struct {
        cols: usize = 1,
        tile_w: f32 = 0,
        /// The picture area's height.
        image_h: f32 = 0,
        /// Picture plus caption.
        tile_h: f32 = 0,
        caption_h: f32 = 0,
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

    /// Space between a tile's edge and its picture.
    const inset: f32 = 4;

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*TileView {
        const self = try gpa.create(TileView);
        errdefer gpa.destroy(self);
        const vbar = try ScrollBar.create(gpa, .{});
        errdefer vbar.base.destroy();
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .source = opts.source,
            .min_tile = @max(16, opts.min_tile),
            .max_tile = if (opts.max_tile) |m| @max(@max(16, opts.min_tile), m) else null,
            .aspect = if (opts.aspect > 0) opts.aspect else 1,
            .spacing = @max(0, opts.spacing),
            .captions = opts.captions,
            .fit = opts.fit,
            .prefetch_rows = opts.prefetch_rows,
            .multiple = opts.multiple,
            .scroll_mode = opts.scroll_mode,
            .vbar = vbar,
            .on_select = opts.on_select,
            .on_activate = opts.on_activate,
        };
        errdefer self.selected.deinit(gpa);
        try self.selected.resize(gpa, self.count(), false);
        try self.base.addChild(&vbar.base);
        vbar.on_scroll = .of(TileView, self, onBar);
        self.base.flags.focusable = true;
        self.base.flags.enabled = opts.enabled;
        if (opts.selected) |i| self.setSelectedIndex(i);
        return self;
    }

    pub fn widget(self: *TileView) *Widget {
        return &self.base;
    }

    pub fn count(self: *const TileView) usize {
        return self.source.count(self.source.ctx);
    }

    pub fn tile(self: *const TileView, i: usize) Tile {
        return self.source.tile(self.source.ctx, i);
    }

    /// The source's count changed: keeps the selection in range and lays out again (the
    /// visible range is reported afresh).
    pub fn itemsChanged(self: *TileView) void {
        const n = self.count();
        self.selected.resize(self.base.gpa, n, false) catch {};
        if (self.current) |c| if (c >= n) {
            self.current = if (n == 0) null else n - 1;
        };
        if (self.anchor) |a| if (a >= n) {
            self.anchor = self.current;
        };
        self.hot = null;
        self.reported = null;
        self.base.invalidateLayout();
    }

    /// Tile `i` changed (its image arrived, say): redraws if it is on screen.
    pub fn tileChanged(self: *TileView, i: usize) void {
        if (self.visibleRange().contains(i)) self.base.invalidate();
    }

    /// Changes the minimum and maximum tile widths, and reflows.
    pub fn setTileSize(self: *TileView, min_tile: f32, max_tile: ?f32) void {
        self.min_tile = @max(16, min_tile);
        self.max_tile = if (max_tile) |m| @max(self.min_tile, m) else null;
        self.base.invalidateLayout();
    }

    pub fn isSelected(self: *const TileView, i: usize) bool {
        return i < self.selected.bit_length and self.selected.isSet(i);
    }

    /// The first selected tile.
    pub fn selectedIndex(self: *const TileView) ?usize {
        return self.selected.findFirstSet();
    }

    pub fn selectedCount(self: *const TileView) usize {
        return self.selected.count();
    }

    /// Selects only `i` (null: nothing) and makes it current; no callback.
    pub fn setSelectedIndex(self: *TileView, i: ?usize) void {
        self.syncCount();
        self.selected.unsetAll();
        self.current = null;
        self.anchor = null;
        if (i) |idx| if (idx < self.selected.bit_length) {
            self.selected.set(idx);
            self.current = idx;
            self.anchor = idx;
            self.ensureVisible(idx);
        };
        self.base.invalidate();
        if (self.current != null) self.base.a11yItemMoved();
    }

    /// The layout of the last arrange.
    pub fn geometry(self: *const TileView) Geometry {
        return self.geo;
    }

    /// Tile `i`'s rectangle in the view's local coordinates (scrolled).
    pub fn tileRect(self: *const TileView, i: usize) gfx.Rect {
        const v = self.viewRect();
        const g = self.geo;
        const col: f32 = @floatFromInt(i % g.cols);
        const row: f32 = @floatFromInt(i / g.cols);
        return .{
            .x = v.x + self.spacing + col * (g.tile_w + self.spacing),
            .y = v.y + self.spacing + row * self.stride() - self.offset,
            .w = g.tile_w,
            .h = g.tile_h,
        };
    }

    /// The tiles at least partly on screen.
    pub fn visibleRange(self: *const TileView) Range {
        return self.rowsRange(0);
    }

    /// Changes how vertical scrolling follows the current tile (takes effect on the next
    /// move or `ensureVisible` call).
    pub fn setScrollMode(self: *TileView, mode: ScrollMode) void {
        self.scroll_mode = mode;
    }

    /// Scrolls so tile `i` is visible (according to `scroll_mode`).
    pub fn ensureVisible(self: *TileView, i: usize) void {
        self.ensureVisibleDir(i, .any);
    }

    fn ensureVisibleDir(self: *TileView, i: usize, dir: RevealDir) void {
        const view = self.viewRect().h;
        if (view <= 0 or self.geo.tile_h <= 0) {
            self.reveal_pending = .{ .tile = i, .dir = dir }; // not laid out yet: arrange will do it
            return;
        }
        self.reveal_pending = null;
        const top = @as(f32, @floatFromInt(i / self.geo.cols)) * self.stride();
        const item_h = self.geo.tile_h + 2 * self.spacing;
        self.setOffset(scrollbar_mod.revealOffset(f32, self.scroll_mode, dir, self.offset, top, item_h, view));
    }

    pub fn setOffset(self: *TileView, y: f32) void {
        const max = @max(0, self.extent() - self.viewRect().h);
        const v = std.math.clamp(if (self.base.ui) |ui| ui.snap(y) else y, 0, max);
        if (v == self.offset) return;
        self.offset = v;
        _ = self.vbar.setValue(v);
        self.base.invalidate();
        self.reportVisible();
    }

    /// Moves the current tile as the keyboard would (`mods` decide how selection follows).
    pub fn moveCurrent(self: *TileView, i: usize, mods: platform.Mods) void {
        self.moveCurrentDir(i, mods, .any);
    }

    fn moveCurrentDir(self: *TileView, i: usize, mods: platform.Mods, dir: RevealDir) void {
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
            // Ctrl+arrows move the focus only.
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

    // ------------------------------------------------------------ geometry

    fn syncCount(self: *TileView) void {
        if (self.selected.bit_length != self.count()) self.selected.resize(self.base.gpa, self.count(), false) catch {};
    }

    /// The content area left of the scroll bar.
    fn viewRect(self: *const TileView) gfx.Rect {
        const r = self.base.contentRect();
        const t = if (self.base.ui) |ui| ui.theme.scrollbar_size else 12;
        return .{ .x = r.x, .y = r.y, .w = @max(0, r.w - t), .h = r.h };
    }

    fn compute(self: *const TileView, width: f32, caption_h: f32) Geometry {
        const sp = self.spacing;
        const avail = @max(0, width - 2 * sp);
        const fit: usize = @intFromFloat(@max(0, @floor((avail + sp) / (self.min_tile + sp))));
        const cols = @max(1, fit);
        const fcols: f32 = @floatFromInt(cols);
        var tw = @max(1, (avail - sp * (fcols - 1)) / fcols);
        if (self.max_tile) |m| tw = @min(tw, m);
        const ih = @max(1, tw / self.aspect);
        return .{ .cols = cols, .tile_w = tw, .image_h = ih, .tile_h = ih + caption_h, .caption_h = caption_h };
    }

    fn captionHeight(self: *const TileView, ui: *Ui) f32 {
        if (!self.captions) return 0;
        var l = gfx.TextLayout.init(ui.textSystem(), "Ag", ui.theme.body, .{}) catch return 24;
        defer l.deinit();
        return l.size().h + 2 * inset;
    }

    fn stride(self: *const TileView) f32 {
        return self.geo.tile_h + self.spacing;
    }

    fn rows(self: *const TileView) usize {
        return (self.count() + self.geo.cols - 1) / self.geo.cols;
    }

    fn extent(self: *const TileView) f32 {
        const r = self.rows();
        if (r == 0) return 0;
        return @as(f32, @floatFromInt(r)) * self.stride() + self.spacing;
    }

    /// The tiles in the visible rows, widened by `extra` rows each way.
    fn rowsRange(self: *const TileView, extra: usize) Range {
        const n = self.count();
        const s = self.stride();
        const view = self.viewRect().h;
        if (n == 0 or s <= 0 or view <= 0) return .{};
        // Row r spans [spacing + r * s, (r + 1) * s): it shows while its bottom is below the top.
        const first_row: usize = @intFromFloat(@max(0, @floor(self.offset / s)));
        const last_row: usize = @intFromFloat(@max(0, @ceil((self.offset + view - self.spacing) / s)));
        const cols = self.geo.cols;
        return .{
            .first = @min(n, (first_row -| extra) * cols),
            .end = @min(n, (last_row + extra) * cols),
        };
    }

    fn reportVisible(self: *TileView) void {
        const f = self.source.visible orelse return;
        const vis = self.rowsRange(0);
        const pre = self.rowsRange(self.prefetch_rows);
        if (self.reported) |r| if (std.meta.eql(r[0], vis) and std.meta.eql(r[1], pre)) return;
        self.reported = .{ vis, pre };
        f(self.source.ctx, vis, pre);
    }

    fn tileAt(self: *const TileView, p: gfx.Point) ?usize {
        const v = self.viewRect();
        if (p.x < v.x or p.x >= v.right() or p.y < v.y or p.y >= v.bottom()) return null;
        const g = self.geo;
        const lx = p.x - v.x - self.spacing;
        const ly = p.y - v.y - self.spacing + self.offset;
        if (lx < 0 or ly < 0) return null;
        const col: usize = @intFromFloat(lx / (g.tile_w + self.spacing));
        const row: usize = @intFromFloat(ly / self.stride());
        if (col >= g.cols) return null;
        // In the gap between tiles?
        if (lx - @as(f32, @floatFromInt(col)) * (g.tile_w + self.spacing) >= g.tile_w) return null;
        if (ly - @as(f32, @floatFromInt(row)) * self.stride() >= g.tile_h) return null;
        const i = row * g.cols + col;
        return if (i < self.count()) i else null;
    }

    fn pageRows(self: *const TileView) usize {
        const s = self.stride();
        if (s <= 0) return 1;
        return @max(1, @as(usize, @intFromFloat(self.viewRect().h / s)));
    }

    fn onBar(self: *TileView, bar: *ScrollBar) void {
        self.setOffset(bar.value);
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(TileView);
        self.selected.deinit(w.gpa);
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(TileView);
        _ = self.vbar.base.measure(ui, available);
        // One tile's worth; galleries are normally stretched to fill their slot.
        const g = self.compute(self.min_tile + 2 * self.spacing, self.captionHeight(ui));
        return .{ .w = g.tile_w + 2 * self.spacing + ui.theme.scrollbar_size, .h = g.tile_h + 2 * self.spacing };
    }

    fn arrange(w: *Widget, ui: *Ui, _: gfx.Rect) void {
        const self = w.as(TileView);
        self.syncCount();
        const v = self.viewRect();
        const old = self.geo;
        const new = self.compute(v.w, self.captionHeight(ui));
        // A reflow (new column count or tile size) keeps the tile at the top in place,
        // instead of the pixel offset, which would land somewhere else entirely.
        if (old.tile_h > 0 and (old.cols != new.cols or old.tile_h != new.tile_h)) {
            const pos = self.offset / (old.tile_h + self.spacing); // in rows
            const row = @floor(pos);
            const top: usize = @as(usize, @intFromFloat(row)) * old.cols;
            const new_row: f32 = @floatFromInt(top / new.cols);
            self.offset = (new_row + (pos - row)) * (new.tile_h + self.spacing);
        }
        self.geo = new;
        self.vbar.setRange(self.extent(), v.h);
        self.offset = std.math.clamp(self.offset, 0, @max(0, self.extent() - v.h));
        _ = self.vbar.setValue(self.offset);
        const t = ui.theme.scrollbar_size;
        self.vbar.base.arrange(ui, .{ .x = v.right(), .y = v.y, .w = t, .h = v.h });
        // Only a pending request: a relayout must not undo the user's scrolling.
        if (self.reveal_pending) |r| if (r.tile < self.count()) self.ensureVisibleDir(r.tile, r.dir);
        self.reportVisible();
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(TileView);
        const t = ctx.theme;
        const c = ctx.canvas;
        const v = self.viewRect();
        const enabled = w.isEnabled();
        const focus_shown = w.flags.focused and ctx.ui.focus_visible and ctx.ui.window_focused;
        c.pushClip(v);
        defer c.popClip();
        const range = self.visibleRange();
        var i = range.first;
        while (i < range.end) : (i += 1) {
            const r = self.tileRect(i);
            const info = self.tile(i);
            const sel = self.isSelected(i);
            const hot = self.hot == i and enabled;
            if (hot and self.pressed == i) {
                c.fillRoundRect(r, t.radius, t.subtle_pressed);
            } else if (hot) {
                c.fillRoundRect(r, t.radius, if (sel) t.subtle_selected.lerp(t.subtle_hover, 0.5) else t.subtle_hover);
            } else if (sel) {
                c.fillRoundRect(r, t.radius, t.subtle_selected);
            }

            const pic: gfx.Rect = .{ .x = r.x + inset, .y = r.y + inset, .w = @max(0, r.w - 2 * inset), .h = @max(0, self.geo.image_h - 2 * inset) };
            if (info.image) |img| {
                c.drawImage(img, pic, .{ .fit = self.fit, .opacity = if (enabled) 1 else 0.5 });
            } else {
                // Placeholder in the picture's shape when known.
                const ph = if (info.aspect) |a| (if (a > 0) placeholderRect(pic, a, self.fit) else pic) else pic;
                c.fillRoundRect(ph, t.radius, t.control_bg_hover);
                if (info.failed) {
                    const m = @min(ph.w, ph.h) * 0.2;
                    const cx = ph.x + ph.w / 2;
                    const cy = ph.y + ph.h / 2;
                    const stroke: gfx.Stroke = .{ .width = 1.5, .cap = .round };
                    c.drawLine(.{ .x = cx - m, .y = cy - m }, .{ .x = cx + m, .y = cy + m }, t.text_muted, stroke);
                    c.drawLine(.{ .x = cx + m, .y = cy - m }, .{ .x = cx - m, .y = cy + m }, t.text_muted, stroke);
                }
            }

            if (self.captions and info.caption.len > 0) {
                const cap_w = @max(0, r.w - 2 * inset);
                if (gfx.TextLayout.init(ctx.ui.textSystem(), info.caption, t.body, .{ .max_width = cap_w, .ellipsis = true, .align_x = .center })) |layout_| {
                    var layout = layout_;
                    defer layout.deinit();
                    const s = layout.size();
                    c.drawText(&layout, .{ .x = r.x + inset, .y = r.y + self.geo.image_h + (self.geo.caption_h - s.h) / 2 }, if (enabled) t.text else t.text_disabled);
                } else |_| {}
            }
            if (sel) c.strokeRoundRect(r, t.radius, if (enabled) t.accent else t.text_disabled, 2);
            if (self.current == i and focus_shown) {
                c.strokeRoundRect(.{ .x = r.x - 2, .y = r.y - 2, .w = r.w + 4, .h = r.h + 4 }, t.radius + 2, t.focus_ring, t.focus_ring_width);
            }
        }
    }

    /// Where a picture of aspect `a` would go in `area`, for its placeholder.
    fn placeholderRect(area: gfx.Rect, a: f32, fit: gfx.Fit) gfx.Rect {
        if (fit == .cover or fit == .stretch) return area;
        const h: u32 = 1000;
        const w: u32 = @intFromFloat(@max(1, @min(1_000_000, a * 1000)));
        return gfx.imagePlacement(w, h, area, .contain).dst;
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(TileView);
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_move => |m| {
                const r = self.tileAt(m.pos);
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
                if (b.button != .left) return;
                const i = self.tileAt(b.pos) orelse return;
                self.pressed = i;
                ctx.capture(w);
                ctx.handle();
                if (self.multiple and b.mods.ctrl and !b.mods.shift) {
                    self.syncCount();
                    self.selected.toggle(i);
                    self.current = i;
                    self.anchor = i;
                    self.base.a11yItemMoved();
                    self.on_select.call(self);
                } else {
                    self.moveCurrentDir(i, if (self.multiple) b.mods else .{}, .edge);
                }
                if (b.clicks == 2) self.on_activate.call(self);
                w.invalidate();
            },
            .pointer_up => |b| if (b.button == .left) {
                self.pressed = null;
                ctx.handle();
                w.invalidate();
            },
            .capture_lost => {
                self.pressed = null;
                w.invalidate();
            },
            .wheel => |wh| {
                const before = self.offset;
                const step = std.math.clamp(self.stride(), 48, 160);
                self.setOffset(self.offset - wh.delta.y * step);
                if (self.offset != before) {
                    self.hot = self.tileAt(wh.pos);
                    ctx.handle();
                }
            },
            .key_down => |k| self.keyDown(ctx, k),
            .focus_out => w.invalidate(),
            else => {},
        }
    }

    fn keyDown(self: *TileView, ctx: *core.EventContext, k: platform.KeyEvent) void {
        const n = self.count();
        if (n == 0 or k.mods.alt) return;
        const cur = self.current orelse 0;
        const has = self.current != null;
        const cols = self.geo.cols;
        const page = cols * self.pageRows();
        const mods: platform.Mods = .{ .shift = k.mods.shift, .ctrl = k.mods.ctrl };
        const target: ?usize = switch (k.key) {
            .left => if (!has) 0 else cur -| 1,
            .right => if (!has) 0 else @min(n - 1, cur + 1),
            .up => if (!has) 0 else (if (cur >= cols) cur - cols else cur),
            .down => if (!has) 0 else (if (cur + cols < n) cur + cols else if (cur / cols < (n - 1) / cols) n - 1 else cur),
            .home => 0,
            .end => n - 1,
            .page_up => if (cur >= page) cur - page else cur % cols,
            .page_down => if (cur + page < n) cur + page else n - 1,
            else => null,
        };
        if (target) |t| {
            const dir: RevealDir = switch (k.key) {
                .up => .up,
                .down => .down,
                .left => if (has and t / cols < cur / cols) .up else .edge,
                .right => if (has and t / cols > cur / cols) .down else .edge,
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

    fn describe(w: *Widget) core.a11y.Info {
        return .{ .role = .list, .selection = true, .multiple = w.as(TileView).multiple };
    }

    // ------------------------------------------------------------ accessibility items
    // Item k is tile k - 1, named by its caption.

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
        return core.a11y.flatNavigate(w.as(TileView).count(), item, d);
    }

    fn itemExists(w: *Widget, item: u64) bool {
        return item >= 1 and item <= w.as(TileView).count();
    }

    fn itemDescribe(w: *Widget, item: u64) core.a11y.Info {
        const self = w.as(TileView);
        const i: usize = @intCast(item - 1);
        return .{
            .role = .list_item,
            .name = self.tile(i).caption,
            .selectable = true,
            .selected = self.isSelected(i),
            .position = i + 1,
            .set_size = self.count(),
        };
    }

    fn itemRect(w: *Widget, item: u64) ?gfx.Rect {
        const self = w.as(TileView);
        const v = self.viewRect();
        const r = self.tileRect(@intCast(item - 1));
        if (r.bottom() <= v.y or r.y >= v.bottom()) return null;
        return r;
    }

    fn itemHit(w: *Widget, p: gfx.Point) ?u64 {
        return if (w.as(TileView).tileAt(p)) |i| i + 1 else null;
    }

    fn itemAct(w: *Widget, _: *Ui, item: u64, a: core.a11y.Action) bool {
        const self = w.as(TileView);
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
            .invoke => self.on_activate.call(self),
            else => return false,
        }
        return true;
    }

    fn itemFocused(w: *Widget) ?u64 {
        return if (w.as(TileView).current) |c| c + 1 else null;
    }

    fn itemSelection(w: *Widget, out: []u64) usize {
        const self = w.as(TileView);
        var n: usize = 0;
        var it = self.selected.iterator(.{});
        while (it.next()) |i| : (n += 1) {
            if (n < out.len) out[n] = i + 1;
        }
        return n;
    }
};
