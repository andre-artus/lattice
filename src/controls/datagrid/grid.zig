//! DataGrid: a virtualized table over a `DataSource`.
//!
//! The grid stores no data. It keeps columns (title, source field, width, alignment and
//! format), a `View` (the sort permutation) and scroll offsets, and asks the source for the
//! cells it is about to draw, so paint cost depends on the window size, not the row count.
//!
//! Stage A: click a header to sort (again for descending, a third time to clear;
//! Shift+click sorts by several columns), drag a header edge to resize (double-click it to
//! fit), drag a header to move the column. A current cell follows the arrow keys, Home/End,
//! Page Up/Down and Ctrl+Home/End. The wheel scrolls (Shift+wheel sideways).
//!
//! Vertical offsets are f64, so rows stay exact at any count; text layouts of visible cells
//! are cached between frames, keyed by (source row, field, width).

const std = @import("std");
const gfx = @import("../../gfx/root.zig");
const core = @import("../../core/root.zig");
const platform = @import("../../platform/root.zig");
const ScrollBar = @import("../scrollbar.zig").ScrollBar;
const source_mod = @import("source.zig");
const view_mod = @import("view.zig");
const Widget = core.Widget;
const Ui = core.Ui;

pub const DataSource = source_mod.DataSource;
pub const CellValue = source_mod.CellValue;
pub const Format = source_mod.Format;
pub const View = view_mod.View;
pub const SortKey = view_mod.SortKey;
pub const SortDirection = view_mod.SortDirection;

pub const Column = struct {
    /// Copied by the grid.
    title: []const u8 = "",
    /// What the source calls this column (passed to `DataSource.cell`).
    field: usize = 0,
    width: f32 = 120,
    min_width: f32 = 36,
    max_width: f32 = 2000,
    /// null: by value (numbers right, booleans centred, text left).
    align_x: ?gfx.TextAlign = null,
    sortable: bool = true,
    resizable: bool = true,
    format: Format = .{},
};

/// A cell in view coordinates: the view row and the display position of the column.
pub const CellPos = struct {
    row: usize,
    col: usize,

    pub fn eql(a: CellPos, b: CellPos) bool {
        return a.row == b.row and a.col == b.col;
    }
};

pub const DataGrid = struct {
    base: Widget,
    source: DataSource,
    view: View = .{},
    /// In display order.
    columns: std.ArrayList(Column) = .empty,
    offset_x: f32 = 0,
    offset_y: f64 = 0,
    vbar: *ScrollBar,
    hbar: *ScrollBar,
    row_height: ?f32,
    header_height: f32,
    gridlines: bool,
    current: ?CellPos = null,
    hot_row: ?usize = null,
    hot_header: ?usize = null,
    drag: Drag = .none,
    /// The cells' area (local coordinates), set by arrange.
    body: gfx.Rect = .{},
    /// Scroll the current cell into view at the next arrange.
    reveal_pending: bool = false,
    cache: Cache = .empty,
    cache_style: gfx.TextStyle = .{},
    frame: u32 = 0,
    on_sort: core.Callback(*DataGrid),
    on_current_change: core.Callback(*DataGrid),
    /// A column was resized or moved by the user.
    on_columns_changed: core.Callback(*DataGrid),
    /// Enter or a double click on a cell.
    on_activate: core.Callback(*DataGrid),

    pub const Options = struct {
        source: DataSource = .empty,
        /// Copied.
        columns: []const Column = &.{},
        /// Overrides the theme's list row height.
        row_height: ?f32 = null,
        header_height: f32 = 32,
        gridlines: bool = true,
        on_sort: core.Callback(*DataGrid) = .none,
        on_current_change: core.Callback(*DataGrid) = .none,
        on_columns_changed: core.Callback(*DataGrid) = .none,
        on_activate: core.Callback(*DataGrid) = .none,
        enabled: bool = true,
        layout: core.Layout = .{},
    };

    const Drag = union(enum) {
        none,
        /// Dragging the right edge of `col`; `grab` is the pointer's distance from that edge.
        resize: struct { col: usize, grab: f32 },
        /// Pressed on a header; a click sorts, moving turns it into `reorder`.
        press: struct { col: usize, x: f32, shift: bool },
        /// Moving `col`: the pointer is at `x`, `grab` from the header's left edge; it
        /// would land before display position `target` (0...columns.len).
        reorder: struct { col: usize, x: f32, grab: f32, target: usize },
        /// Pressed in the cells: dragging moves the current cell.
        cells,
    };

    const Hit = union(enum) {
        none,
        header: usize,
        /// The right edge of a column's header.
        edge: usize,
        cell: CellPos,
    };

    const CacheKey = struct { row: u32, field: u32, width: u32 };
    const CacheEntry = struct { layout: gfx.TextLayout, frame: u32 };
    const Cache = std.AutoHashMapUnmanaged(CacheKey, CacheEntry);

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    pub const cell_pad: f32 = 10;
    const edge_grab: f32 = 4;
    const drag_threshold: f32 = 4;
    const indicator_w: f32 = 18;

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*DataGrid {
        const self = try gpa.create(DataGrid);
        errdefer gpa.destroy(self);
        const vbar = try ScrollBar.create(gpa, .{ .axis = .vertical });
        errdefer vbar.base.destroy();
        const hbar = try ScrollBar.create(gpa, .{ .axis = .horizontal });
        errdefer hbar.base.destroy();
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .source = opts.source,
            .vbar = vbar,
            .hbar = hbar,
            .row_height = opts.row_height,
            .header_height = opts.header_height,
            .gridlines = opts.gridlines,
            .on_sort = opts.on_sort,
            .on_current_change = opts.on_current_change,
            .on_columns_changed = opts.on_columns_changed,
            .on_activate = opts.on_activate,
        };
        errdefer self.freeColumns();
        for (opts.columns) |c| try self.addColumn(c);
        errdefer self.view.deinit(gpa);
        try self.view.rebuild(gpa, self.source);
        // With room reserved, adding the bars can't fail; from here the widget owns them.
        try self.base.children.ensureTotalCapacity(gpa, 2);
        self.base.addChild(&vbar.base) catch unreachable;
        self.base.addChild(&hbar.base) catch unreachable;
        vbar.on_scroll = .of(DataGrid, self, onVBar);
        hbar.on_scroll = .of(DataGrid, self, onHBar);
        self.base.flags.focusable = true;
        self.base.flags.clip = true;
        self.base.flags.enabled = opts.enabled;
        return self;
    }

    pub fn widget(self: *DataGrid) *Widget {
        return &self.base;
    }

    // ------------------------------------------------------------ data

    /// Shows another source (scrolls to the top, clears the current cell; keeps the sort).
    pub fn setSource(self: *DataGrid, src: DataSource) void {
        self.source = src;
        self.offset_y = 0;
        self.current = null;
        self.dataChanged();
    }

    /// The source's rows changed (count or values): re-reads the count, re-sorts and redraws.
    pub fn dataChanged(self: *DataGrid) void {
        self.rebuildView();
        self.clearCache();
        const n = self.rowCount();
        if (self.current) |*c| {
            if (n == 0 or self.columns.items.len == 0) {
                self.current = null;
            } else {
                c.row = @min(c.row, n - 1);
                c.col = @min(c.col, self.columns.items.len - 1);
            }
        }
        self.hot_row = null;
        self.base.invalidateLayout();
    }

    /// Rows in the view.
    pub fn rowCount(self: *const DataGrid) usize {
        return self.view.len;
    }

    /// The value of the cell at view row `row`, display column `col`.
    pub fn cellValue(self: *const DataGrid, row: usize, col: usize, scratch: []u8) CellValue {
        const c = self.columns.items[col];
        return self.source.cell(self.view.sourceRow(row), c.field, scratch);
    }

    /// The cell's text as drawn. `buf` holds at least `DataSource.scratch_len` bytes.
    pub fn cellText(self: *const DataGrid, row: usize, col: usize, buf: []u8) []const u8 {
        std.debug.assert(buf.len >= DataSource.scratch_len);
        const half = buf.len / 2;
        const v = self.cellValue(row, col, buf[0..half]);
        return source_mod.formatValue(v, self.columns.items[col].format, buf[half..]);
    }

    // ------------------------------------------------------------ columns

    pub fn columnCount(self: *const DataGrid) usize {
        return self.columns.items.len;
    }

    /// Adds a column at the end (the title is copied).
    pub fn addColumn(self: *DataGrid, col: Column) !void {
        try self.insertColumn(self.columns.items.len, col);
    }

    pub fn insertColumn(self: *DataGrid, at: usize, col: Column) !void {
        var c = col;
        c.title = try self.base.gpa.dupe(u8, col.title);
        errdefer self.base.gpa.free(c.title);
        c.width = std.math.clamp(c.width, c.min_width, @max(c.min_width, c.max_width));
        try self.columns.insert(self.base.gpa, at, c);
        if (self.current) |*cur| if (cur.col >= at and self.columns.items.len > 1) {
            cur.col += 1;
        };
        self.clearCache();
        self.base.invalidateLayout();
    }

    pub fn removeColumn(self: *DataGrid, at: usize) void {
        const c = self.columns.orderedRemove(at);
        self.base.gpa.free(c.title);
        if (self.current) |*cur| {
            if (self.columns.items.len == 0) {
                self.current = null;
            } else if (cur.col > at or cur.col == self.columns.items.len) {
                cur.col -= 1;
            }
        }
        self.hot_header = null;
        self.drag = .none;
        self.clearCache();
        self.base.invalidateLayout();
    }

    /// The column at display position `i`. Call `columnsChanged` after changing it.
    pub fn column(self: *DataGrid, i: usize) *Column {
        return &self.columns.items[i];
    }

    /// Widths, formats or alignment were changed through `column`.
    pub fn columnsChanged(self: *DataGrid) void {
        for (self.columns.items) |*c| c.width = std.math.clamp(c.width, c.min_width, @max(c.min_width, c.max_width));
        self.clearCache();
        self.base.invalidateLayout();
    }

    pub fn setColumnWidth(self: *DataGrid, i: usize, width: f32) void {
        const c = &self.columns.items[i];
        const w = std.math.clamp(width, c.min_width, @max(c.min_width, c.max_width));
        if (w == c.width) return;
        c.width = w;
        self.base.invalidateLayout();
    }

    /// Moves the column at display position `from` so it ends up at `to`.
    pub fn moveColumn(self: *DataGrid, from: usize, to: usize) void {
        const n = self.columns.items.len;
        if (from >= n or to >= n or from == to) return;
        const c = self.columns.orderedRemove(from);
        self.columns.insertAssumeCapacity(to, c);
        if (self.current) |*cur| {
            if (cur.col == from) {
                cur.col = to;
            } else if (from < cur.col and cur.col <= to) {
                cur.col -= 1;
            } else if (to <= cur.col and cur.col < from) {
                cur.col += 1;
            }
        }
        self.base.invalidate();
    }

    /// The display position of the column showing `field`.
    pub fn columnOfField(self: *const DataGrid, field: usize) ?usize {
        for (self.columns.items, 0..) |c, i| if (c.field == field) return i;
        return null;
    }

    /// Sizes column `i` to its title and the cells in view.
    pub fn autofit(self: *DataGrid, i: usize) void {
        const ui = self.base.ui orelse return;
        const c = &self.columns.items[i];
        var widest: f32 = 0;
        if (gfx.TextLayout.init(ui.textSystem(), c.title, ui.theme.body_strong, .{})) |l| {
            var layout = l;
            defer layout.deinit();
            widest = layout.size().w + indicator_w;
        } else |_| {}
        const range = self.visibleRows();
        var buf: [DataSource.scratch_len * 2]u8 = undefined;
        for (range.first..range.end) |row| {
            const text = self.cellText(row, i, &buf);
            var layout = gfx.TextLayout.init(ui.textSystem(), text, ui.theme.body, .{}) catch continue;
            defer layout.deinit();
            widest = @max(widest, layout.size().w);
        }
        self.setColumnWidth(i, @ceil(widest + 2 * cell_pad + 2));
    }

    fn freeColumns(self: *DataGrid) void {
        for (self.columns.items) |c| self.base.gpa.free(c.title);
        self.columns.deinit(self.base.gpa);
    }

    // ------------------------------------------------------------ sorting

    /// The current sort, most significant first.
    pub fn sortKeys(self: *const DataGrid) []const SortKey {
        return self.view.keys.items;
    }

    /// Sorts by `field` alone.
    pub fn sortBy(self: *DataGrid, field: usize, direction: SortDirection) !void {
        try self.setSort(&.{.{ .field = field, .direction = direction }});
    }

    /// Sorts by several keys (empty: unsorted, the source's order).
    pub fn setSort(self: *DataGrid, keys: []const SortKey) !void {
        std.debug.assert(keys.len <= View.max_keys);
        const keep = self.currentSourceRow();
        self.view.keys.clearRetainingCapacity();
        try self.view.keys.appendSlice(self.base.gpa, keys);
        self.resort(keep);
    }

    pub fn clearSort(self: *DataGrid) void {
        self.setSort(&.{}) catch unreachable;
    }

    /// What a click on column `col`'s header does (Shift: `add`).
    pub fn sortClick(self: *DataGrid, col: usize, add: bool) void {
        const c = self.columns.items[col];
        if (!c.sortable) return;
        const keep = self.currentSourceRow();
        self.view.cycle(self.base.gpa, c.field, add) catch return;
        self.resort(keep);
        self.on_sort.call(self);
    }

    fn currentSourceRow(self: *const DataGrid) ?usize {
        const c = self.current orelse return null;
        return if (c.row < self.view.len) self.view.sourceRow(c.row) else null;
    }

    /// Re-sorts and keeps the current cell on the same source row.
    fn resort(self: *DataGrid, keep: ?usize) void {
        self.rebuildView();
        if (keep) |r| if (self.current) |*c| {
            c.row = self.view.viewRow(r) orelse 0;
            self.revealCurrent();
        };
        self.base.invalidate();
    }

    fn rebuildView(self: *DataGrid) void {
        self.view.rebuild(self.base.gpa, self.source) catch {
            // Out of memory (or too many rows to sort): show the source's order.
            self.view.keys.clearRetainingCapacity();
            self.view.rebuild(self.base.gpa, self.source) catch unreachable;
        };
    }

    // ------------------------------------------------------------ current cell, scrolling

    pub fn currentCell(self: *const DataGrid) ?CellPos {
        return self.current;
    }

    /// Makes `pos` current (clamped) and scrolls it into view; no callback.
    pub fn setCurrent(self: *DataGrid, pos: ?CellPos) void {
        _ = self.changeCurrent(pos);
    }

    fn changeCurrent(self: *DataGrid, pos: ?CellPos) bool {
        var p = pos;
        if (p) |*c| {
            const n = self.rowCount();
            const m = self.columns.items.len;
            if (n == 0 or m == 0) {
                p = null;
            } else {
                c.row = @min(c.row, n - 1);
                c.col = @min(c.col, m - 1);
            }
        }
        const same = if (p == null or self.current == null) (p == null and self.current == null) else p.?.eql(self.current.?);
        self.current = p;
        if (p != null) self.revealCurrent();
        self.base.invalidate();
        return !same;
    }

    /// Moves the current cell as the user would (calls `on_current_change`).
    pub fn moveCurrent(self: *DataGrid, pos: CellPos) void {
        if (self.changeCurrent(pos)) self.on_current_change.call(self);
    }

    pub fn rowHeight(self: *const DataGrid) f32 {
        if (self.row_height) |h| return h;
        return if (self.base.ui) |ui| ui.theme.list_row_height else 32;
    }

    pub fn setOffsetY(self: *DataGrid, y: f64) void {
        const max = @max(0, self.extentY() - self.body.h);
        const v = std.math.clamp(y, 0, max);
        if (v == self.offset_y) return;
        self.offset_y = v;
        _ = self.vbar.setValue(@floatCast(v));
        self.hot_row = null;
        self.base.invalidate();
    }

    pub fn setOffsetX(self: *DataGrid, x: f32) void {
        const max = @max(0, self.totalWidth() - self.body.w);
        const v = std.math.clamp(x, 0, max);
        if (v == self.offset_x) return;
        self.offset_x = v;
        _ = self.hbar.setValue(v);
        self.base.invalidate();
    }

    /// Scrolls so view row `row` is visible (at the top if it was above, at the bottom if
    /// below).
    pub fn scrollToRow(self: *DataGrid, row: usize) void {
        if (self.body.h <= 0) return;
        const rh: f64 = self.rowHeight();
        const top = @as(f64, @floatFromInt(row)) * rh;
        if (top < self.offset_y) {
            self.setOffsetY(top);
        } else if (top + rh > self.offset_y + self.body.h) {
            self.setOffsetY(top + rh - self.body.h);
        }
    }

    /// Scrolls so column `col` is visible (its left edge, if it is wider than the view).
    pub fn scrollToColumn(self: *DataGrid, col: usize) void {
        if (self.body.w <= 0) return;
        const left = self.colLeft(col);
        const right = left + self.columns.items[col].width;
        if (left < self.offset_x) {
            self.setOffsetX(left);
        } else if (right > self.offset_x + self.body.w) {
            self.setOffsetX(@min(left, right - self.body.w));
        }
    }

    fn revealCurrent(self: *DataGrid) void {
        const c = self.current orelse return;
        if (self.body.h <= 0 or (if (self.base.ui) |ui| ui.needs_layout else true)) {
            self.reveal_pending = true;
            return;
        }
        self.scrollToRow(c.row);
        self.scrollToColumn(c.col);
    }

    // ------------------------------------------------------------ geometry

    fn extentY(self: *const DataGrid) f64 {
        return @as(f64, @floatFromInt(self.rowCount())) * self.rowHeight();
    }

    pub fn totalWidth(self: *const DataGrid) f32 {
        var w: f32 = 0;
        for (self.columns.items) |c| w += c.width;
        return w;
    }

    /// Left edge of display column `i`, in content coordinates.
    fn colLeft(self: *const DataGrid, i: usize) f32 {
        var x: f32 = 0;
        for (self.columns.items[0..i]) |c| x += c.width;
        return x;
    }

    /// The display column at content x.
    fn colAt(self: *const DataGrid, x: f32) ?usize {
        if (x < 0) return null;
        var left: f32 = 0;
        for (self.columns.items, 0..) |c, i| {
            if (x < left + c.width) return i;
            left += c.width;
        }
        return null;
    }

    /// Content x → local x.
    fn toLocalX(self: *const DataGrid, x: f32) f32 {
        return self.body.x + x - self.offset_x;
    }

    fn headerRect(self: *const DataGrid) gfx.Rect {
        return .{ .x = self.body.x, .y = self.body.y - self.header_height, .w = self.body.w, .h = self.header_height };
    }

    const RowRange = struct { first: usize, end: usize };

    /// View rows at least partly visible.
    fn visibleRows(self: *const DataGrid) RowRange {
        const n = self.rowCount();
        if (n == 0 or self.body.h <= 0) return .{ .first = 0, .end = 0 };
        const rh: f64 = self.rowHeight();
        const first: usize = @intFromFloat(@floor(self.offset_y / rh));
        const last: usize = @intFromFloat(@ceil((self.offset_y + self.body.h) / rh));
        return .{ .first = @min(first, n), .end = @min(n, last) };
    }

    fn pageRows(self: *const DataGrid) usize {
        return @max(1, @as(usize, @intFromFloat(self.body.h / self.rowHeight())) -| 1);
    }

    fn hitAt(self: *const DataGrid, p: gfx.Point) Hit {
        const hr = self.headerRect();
        if (p.x < self.body.x or p.x >= self.body.right() + edge_grab) return .none;
        const cx = p.x - self.body.x + self.offset_x;
        if (p.y >= hr.y and p.y < hr.bottom()) {
            // The nearest right edge within reach wins over the header under the pointer.
            var right: f32 = 0;
            var best: ?usize = null;
            var best_d: f32 = edge_grab + 1;
            for (self.columns.items, 0..) |c, i| {
                right += c.width;
                const d = @abs(cx - right);
                if (c.resizable and d <= edge_grab and d < best_d) {
                    best = i;
                    best_d = d;
                }
            }
            if (best) |i| return .{ .edge = i };
            if (p.x >= self.body.right()) return .none;
            return if (self.colAt(cx)) |i| .{ .header = i } else .none;
        }
        if (p.y < self.body.y or p.y >= self.body.bottom() or p.x >= self.body.right()) return .none;
        const row: usize = @intFromFloat(@floor((@as(f64, p.y - self.body.y) + self.offset_y) / self.rowHeight()));
        if (row >= self.rowCount()) return .none;
        const col = self.colAt(cx) orelse return .none;
        return .{ .cell = .{ .row = row, .col = col } };
    }

    /// Where a column dragged to local x would land (0...columns.len).
    fn dropTarget(self: *const DataGrid, x: f32) usize {
        const cx = x - self.body.x + self.offset_x;
        var left: f32 = 0;
        for (self.columns.items, 0..) |c, i| {
            if (cx < left + c.width / 2) return i;
            left += c.width;
        }
        return self.columns.items.len;
    }

    // ------------------------------------------------------------ text cache

    fn clearCache(self: *DataGrid) void {
        var it = self.cache.valueIterator();
        while (it.next()) |e| e.layout.deinit();
        self.cache.clearRetainingCapacity();
    }

    /// The layout of a cell's text, from the cache when possible. Valid until the next call.
    fn cellLayout(self: *DataGrid, ui: *Ui, src_row: usize, col: *const Column, width: f32) ?*gfx.TextLayout {
        if (src_row > std.math.maxInt(u32)) return null;
        const key: CacheKey = .{ .row = @intCast(src_row), .field = @truncate(col.field), .width = @bitCast(width) };
        const gop = self.cache.getOrPut(self.base.gpa, key) catch return null;
        if (gop.found_existing) {
            gop.value_ptr.frame = self.frame;
            return &gop.value_ptr.layout;
        }
        var scratch: [DataSource.scratch_len]u8 = undefined;
        var fbuf: [DataSource.scratch_len]u8 = undefined;
        const v = self.source.cell(src_row, col.field, &scratch);
        const text = source_mod.formatValue(v, col.format, &fbuf);
        const layout = gfx.TextLayout.init(ui.textSystem(), text, ui.theme.body, .{
            .max_width = width,
            .ellipsis = true,
            .align_x = col.align_x orelse v.defaultAlign(),
        }) catch {
            self.cache.removeByPtr(gop.key_ptr);
            return null;
        };
        gop.value_ptr.* = .{ .layout = layout, .frame = self.frame };
        return &gop.value_ptr.layout;
    }

    /// Drops layouts not used this frame once the cache outgrows what is on screen.
    fn evict(self: *DataGrid, in_use: usize) void {
        if (self.cache.count() <= in_use * 2 + 256) return;
        var stale: std.ArrayList(CacheKey) = .empty;
        defer stale.deinit(self.base.gpa);
        var it = self.cache.iterator();
        while (it.next()) |e| if (e.value_ptr.frame != self.frame) {
            stale.append(self.base.gpa, e.key_ptr.*) catch break;
        };
        for (stale.items) |k| if (self.cache.fetchRemove(k)) |kv| {
            var l = kv.value.layout;
            l.deinit();
        };
    }

    /// The alignment column `col` shows its values with (sampled from the first row in view).
    fn columnAlign(self: *const DataGrid, col: *const Column) gfx.TextAlign {
        if (col.align_x) |a| return a;
        const range = self.visibleRows();
        if (range.first >= range.end) return .leading;
        var scratch: [DataSource.scratch_len]u8 = undefined;
        return self.source.cell(self.view.sourceRow(range.first), col.field, &scratch).defaultAlign();
    }

    fn onVBar(self: *DataGrid, bar: *ScrollBar) void {
        self.setOffsetY(bar.value);
    }

    fn onHBar(self: *DataGrid, bar: *ScrollBar) void {
        self.setOffsetX(bar.value);
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(DataGrid);
        self.clearCache();
        self.cache.deinit(w.gpa);
        self.view.deinit(w.gpa);
        self.freeColumns();
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(DataGrid);
        _ = self.vbar.base.measure(ui, available);
        _ = self.hbar.base.measure(ui, available);
        const sb = ui.theme.scrollbar_size;
        const want: gfx.Size = .{
            .w = self.totalWidth() + sb + 2,
            .h = self.header_height + 10 * self.rowHeight() + sb + 2,
        };
        return .{ .w = @min(want.w, available.w), .h = @min(want.h, available.h) };
    }

    fn arrange(w: *Widget, ui: *Ui, _: gfx.Rect) void {
        const self = w.as(DataGrid);
        const inner = w.localBounds().inset(1);
        const sb = ui.theme.scrollbar_size;
        const avail_w = @max(0, inner.w);
        const avail_h = @max(0, inner.h - self.header_height);
        const ey = self.extentY();
        const tw = self.totalWidth();
        var need_v = ey > avail_h;
        const need_h = tw > avail_w - (if (need_v) sb else 0);
        if (need_h and !need_v) need_v = ey > avail_h - sb;
        self.body = .{
            .x = inner.x,
            .y = inner.y + self.header_height,
            .w = @max(0, avail_w - (if (need_v) sb else 0)),
            .h = @max(0, avail_h - (if (need_h) sb else 0)),
        };
        // The bars' f32 range is coarse for huge extents; the grid keeps its own f64 offset.
        self.vbar.setRange(@floatCast(ey), self.body.h);
        self.hbar.setRange(tw, self.body.w);
        self.vbar.base.arrange(ui, .{ .x = self.body.right(), .y = self.body.y, .w = sb, .h = self.body.h });
        self.hbar.base.arrange(ui, .{ .x = self.body.x, .y = self.body.bottom(), .w = self.body.w, .h = sb });
        self.offset_y = std.math.clamp(self.offset_y, 0, @max(0, ey - self.body.h));
        self.offset_x = std.math.clamp(self.offset_x, 0, @max(0, tw - self.body.w));
        _ = self.vbar.setValue(@floatCast(self.offset_y));
        _ = self.hbar.setValue(self.offset_x);
        if (self.reveal_pending) {
            self.reveal_pending = false;
            if (self.current) |c| {
                self.scrollToRow(c.row);
                self.scrollToColumn(c.col);
            }
        }
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(DataGrid);
        const t = ctx.theme;
        const c = ctx.canvas;
        const b = w.localBounds();
        const enabled = w.isEnabled();
        const text_color = if (enabled) t.text else t.text_disabled;
        self.frame +%= 1;
        if (!self.cache_style.eql(t.body)) {
            self.clearCache();
            self.cache_style = t.body;
        }

        c.fillRoundRect(b, t.radius, t.control_bg);
        const inner = b.inset(1);
        c.pushClip(inner);
        defer c.popClip();

        const hr = self.headerRect();
        const rh = self.rowHeight();
        const range = self.visibleRows();
        const frac: f32 = @floatCast(self.offset_y - @as(f64, @floatFromInt(range.first)) * rh);
        const rows_bottom = @min(self.body.bottom(), self.body.y - frac + @as(f32, @floatFromInt(range.end - range.first)) * rh);

        // ---- cells
        c.pushClip(self.body);
        var cells_drawn: usize = 0;
        var row = range.first;
        while (row < range.end) : (row += 1) {
            const y = self.body.y - frac + @as(f32, @floatFromInt(row - range.first)) * rh;
            const row_rect: gfx.Rect = .{ .x = self.body.x, .y = y, .w = self.body.w, .h = rh };
            const is_current_row = if (self.current) |cur| cur.row == row else false;
            if (is_current_row) {
                c.fillRect(row_rect, if (w.flags.focused) t.subtle_selected else t.subtle_selected.lerp(t.control_bg, 0.5));
            } else if (self.hot_row == row and enabled and self.drag == .none) {
                c.fillRect(row_rect, t.subtle_hover);
            }
            const src_row = self.view.sourceRow(row);
            var left: f32 = 0;
            for (self.columns.items) |*col| {
                const x = self.toLocalX(left);
                left += col.width;
                if (x + col.width <= self.body.x) continue;
                if (x >= self.body.right()) break;
                const text_w = @max(0, col.width - 2 * cell_pad);
                if (text_w <= 0) continue;
                const layout = self.cellLayout(ctx.ui, src_row, col, text_w) orelse continue;
                cells_drawn += 1;
                const s = layout.size();
                c.pushClip(.{ .x = x, .y = y, .w = col.width, .h = rh });
                c.drawText(layout, .{ .x = x + cell_pad, .y = y + (rh - s.h) / 2 }, text_color);
                c.popClip();
            }
            if (self.gridlines) c.fillRect(.{ .x = self.body.x, .y = y + rh - 1, .w = @min(self.body.w, self.toLocalX(left) - self.body.x), .h = 1 }, t.divider);
        }
        if (self.gridlines) {
            var left: f32 = 0;
            for (self.columns.items) |col| {
                left += col.width;
                const x = self.toLocalX(left) - 1;
                if (x < self.body.x) continue;
                if (x >= self.body.right()) break;
                c.fillRect(.{ .x = x, .y = self.body.y, .w = 1, .h = rows_bottom - self.body.y }, t.divider);
            }
        }
        // The current cell.
        if (self.current) |cur| if (cur.row >= range.first and cur.row < range.end and w.flags.focused) {
            const y = self.body.y - frac + @as(f32, @floatFromInt(cur.row - range.first)) * rh;
            const x = self.toLocalX(self.colLeft(cur.col));
            const r: gfx.Rect = .{ .x = x + 1, .y = y + 1, .w = self.columns.items[cur.col].width - 3, .h = rh - 3 };
            c.strokeRect(r, if (enabled) t.accent else t.text_disabled, 2);
        };
        c.popClip();
        self.evict(cells_drawn);

        // ---- header
        c.fillRect(.{ .x = inner.x, .y = hr.y, .w = inner.w, .h = hr.h }, t.surface);
        c.fillRect(.{ .x = inner.x, .y = hr.bottom() - 1, .w = inner.w, .h = 1 }, t.control_border);
        c.pushClip(hr);
        var left: f32 = 0;
        for (self.columns.items, 0..) |*col, i| {
            const x = self.toLocalX(left);
            left += col.width;
            if (x + col.width <= hr.x) continue;
            if (x >= hr.right()) break;
            self.paintHeader(ctx, col, i, .{ .x = x, .y = hr.y, .w = col.width, .h = hr.h - 1 }, false);
        }
        c.popClip();

        // ---- a column being moved: its header under the pointer, and where it would land
        if (self.drag == .reorder) {
            const d = self.drag.reorder;
            const col = &self.columns.items[d.col];
            const gx = d.x - d.grab;
            const ghost: gfx.Rect = .{ .x = gx, .y = hr.y, .w = col.width, .h = hr.h - 1 };
            self.paintHeader(ctx, col, d.col, ghost, true);
            const tx = self.toLocalX(self.colLeft(d.target));
            const lx = std.math.clamp(tx - 1, self.body.x, self.body.right() - 2);
            c.fillRect(.{ .x = lx, .y = hr.y, .w = 2, .h = rows_bottom - hr.y }, t.accent);
        }
        ctx.focusRing(w, b, t.radius);
        c.strokeRoundRect(b, t.radius, t.control_border, 1);
    }

    fn paintHeader(self: *DataGrid, ctx: *core.PaintContext, col: *const Column, i: usize, r: gfx.Rect, ghost: bool) void {
        const t = ctx.theme;
        const c = ctx.canvas;
        const enabled = self.base.isEnabled();
        const pressed = switch (self.drag) {
            .press => |p| p.col == i,
            else => false,
        };
        if (ghost) {
            c.fillRect(r, t.surface.withAlpha(0.92));
            c.strokeRect(r, t.accent, 1);
        } else if (pressed and col.sortable) {
            c.fillRect(r, t.subtle_pressed);
        } else if (self.hot_header == i and enabled and col.sortable and self.drag == .none) {
            c.fillRect(r, t.subtle_hover);
        }
        if (!ghost) c.fillRect(.{ .x = r.right() - 1, .y = r.y + 6, .w = 1, .h = r.h - 12 }, t.divider);

        const key_index = self.view.keyIndex(col.field);
        const ind_w: f32 = if (key_index != null) indicator_w else 0;
        const align_x = self.columnAlign(col);
        const text_w = @max(0, r.w - 2 * cell_pad - ind_w);
        const color = if (enabled) t.text else t.text_disabled;
        if (text_w > 0) {
            if (gfx.TextLayout.init(ctx.ui.textSystem(), col.title, t.body_strong, .{ .max_width = text_w, .ellipsis = true, .align_x = align_x })) |l| {
                var layout = l;
                defer layout.deinit();
                const s = layout.size();
                // Right-aligned titles keep the sort indicator on their left.
                const tx = if (align_x == .trailing) r.x + cell_pad + ind_w else r.x + cell_pad;
                c.drawText(&layout, .{ .x = tx, .y = r.y + (r.h - s.h) / 2 }, color);
            } else |_| {}
        }
        if (key_index) |k| {
            const dir = self.view.keys.items[k].direction;
            const cx = if (align_x == .trailing) r.x + cell_pad + 4 else r.right() - cell_pad - 6;
            const cy = r.y + r.h / 2;
            const muted = if (enabled) t.text_muted else t.text_disabled;
            const s: gfx.Stroke = .{ .width = 1.25, .cap = .round };
            const up = dir == .ascending;
            const dy: f32 = if (up) 2 else -2;
            c.drawLine(.{ .x = cx - 4, .y = cy + dy }, .{ .x = cx, .y = cy - dy }, muted, s);
            c.drawLine(.{ .x = cx, .y = cy - dy }, .{ .x = cx + 4, .y = cy + dy }, muted, s);
            if (self.view.keys.items.len > 1) {
                var nb: [4]u8 = undefined;
                const num = std.fmt.bufPrint(&nb, "{d}", .{k + 1}) catch "";
                if (gfx.TextLayout.init(ctx.ui.textSystem(), num, t.caption, .{})) |l| {
                    var layout = l;
                    defer layout.deinit();
                    c.drawText(&layout, .{ .x = cx + 5, .y = cy - layout.size().h + 2 }, muted);
                } else |_| {}
            }
        }
    }

    fn setHot(self: *DataGrid, hit: Hit) void {
        const row: ?usize = switch (hit) {
            .cell => |p| p.row,
            else => null,
        };
        const header: ?usize = switch (hit) {
            .header => |h| h,
            else => null,
        };
        const cursor: ?platform.Cursor = if (hit == .edge) .resize_ew else null;
        if (row != self.hot_row or header != self.hot_header) {
            self.hot_row = row;
            self.hot_header = header;
            self.base.invalidate();
        }
        if (cursor != self.base.cursor) {
            self.base.cursor = cursor;
            if (self.base.ui) |ui| ui.updateCursor();
        }
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(DataGrid);
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_move => |m| self.pointerMove(m.pos),
            .pointer_leave => if (self.drag == .none) self.setHot(.none),
            .pointer_down => |pd| {
                if (pd.button != .left) return;
                const hit = self.hitAt(pd.pos);
                switch (hit) {
                    .none => return,
                    .edge => |i| {
                        if (pd.clicks == 2) {
                            self.autofit(i);
                            self.on_columns_changed.call(self);
                            self.drag = .none;
                        } else {
                            const right = self.toLocalX(self.colLeft(i) + self.columns.items[i].width);
                            self.drag = .{ .resize = .{ .col = i, .grab = pd.pos.x - right } };
                        }
                    },
                    .header => |i| self.drag = .{ .press = .{ .col = i, .x = pd.pos.x, .shift = pd.mods.shift } },
                    .cell => |p| {
                        self.moveCurrent(p);
                        self.drag = .cells;
                        if (pd.clicks == 2) self.on_activate.call(self);
                    },
                }
                ctx.capture(w);
                ctx.handle();
                w.invalidate();
            },
            .pointer_up => |pu| if (pu.button == .left) {
                const d = self.drag;
                self.drag = .none;
                ctx.handle();
                switch (d) {
                    .press => |p| self.sortClick(p.col, p.shift),
                    .reorder => |r| {
                        const to = if (r.target > r.col) r.target - 1 else r.target;
                        if (to != r.col) {
                            self.moveColumn(r.col, to);
                            self.on_columns_changed.call(self);
                        }
                    },
                    .resize => self.on_columns_changed.call(self),
                    else => {},
                }
                self.setHot(self.hitAt(pu.pos));
                w.invalidate();
            },
            .capture_lost => {
                self.drag = .none;
                w.invalidate();
            },
            .wheel => |wh| {
                const before_x = self.offset_x;
                const before_y = self.offset_y;
                if (wh.mods.shift) {
                    self.setOffsetX(self.offset_x - wh.delta.y * 3 * self.rowHeight());
                } else {
                    if (wh.delta.x != 0) self.setOffsetX(self.offset_x + wh.delta.x * 3 * self.rowHeight());
                    if (wh.delta.y != 0) self.setOffsetY(self.offset_y - @as(f64, wh.delta.y) * 3 * self.rowHeight());
                }
                if (self.offset_x != before_x or self.offset_y != before_y) {
                    self.setHot(self.hitAt(wh.pos));
                    ctx.handle();
                }
            },
            .key_down => |k| self.keyDown(ctx, k),
            .focus_in, .focus_out => w.invalidate(),
            else => {},
        }
    }

    fn pointerMove(self: *DataGrid, p: gfx.Point) void {
        switch (self.drag) {
            .none => self.setHot(self.hitAt(p)),
            .resize => |r| {
                const left = self.toLocalX(self.colLeft(r.col));
                self.setColumnWidth(r.col, p.x - r.grab - left);
            },
            .press => |pr| if (@abs(p.x - pr.x) > drag_threshold and self.columns.items.len > 1) {
                const left = self.toLocalX(self.colLeft(pr.col));
                self.drag = .{ .reorder = .{ .col = pr.col, .x = p.x, .grab = pr.x - left, .target = self.dropTarget(p.x) } };
                self.hot_header = null;
                self.base.invalidate();
            },
            .reorder => |*r| {
                r.x = p.x;
                r.target = self.dropTarget(p.x);
                self.base.invalidate();
            },
            .cells => switch (self.hitAt(p)) {
                .cell => |cp| self.moveCurrent(cp),
                else => {},
            },
        }
    }

    fn keyDown(self: *DataGrid, ctx: *core.EventContext, k: platform.KeyEvent) void {
        if (k.mods.alt) return;
        const n = self.rowCount();
        const m = self.columns.items.len;
        if (n == 0 or m == 0) return;
        const has = self.current != null;
        const cur = self.current orelse CellPos{ .row = 0, .col = 0 };
        const ctrl = k.mods.ctrl;
        const target: ?CellPos = switch (k.key) {
            .up => if (!has) cur else .{ .row = if (ctrl) 0 else cur.row -| 1, .col = cur.col },
            .down => if (!has) cur else .{ .row = if (ctrl) n - 1 else @min(n - 1, cur.row + 1), .col = cur.col },
            .left => if (!has) cur else .{ .row = cur.row, .col = if (ctrl) 0 else cur.col -| 1 },
            .right => if (!has) cur else .{ .row = cur.row, .col = if (ctrl) m - 1 else @min(m - 1, cur.col + 1) },
            .home => if (ctrl) .{ .row = 0, .col = 0 } else .{ .row = cur.row, .col = 0 },
            .end => if (ctrl) .{ .row = n - 1, .col = m - 1 } else .{ .row = cur.row, .col = m - 1 },
            .page_up => .{ .row = cur.row -| self.pageRows(), .col = cur.col },
            .page_down => .{ .row = @min(n - 1, cur.row + self.pageRows()), .col = cur.col },
            else => null,
        };
        if (target) |t| {
            self.moveCurrent(t);
            ctx.handle();
            return;
        }
        if (k.key == .enter and has and k.mods.only(.none)) {
            self.on_activate.call(self);
            ctx.handle();
        }
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .grid };
    }
};
