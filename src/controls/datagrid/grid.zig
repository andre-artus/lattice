//! DataGrid: a virtualized table over a `DataSource`.
//!
//! The grid stores no data. It keeps columns (title, source field, width, alignment, format
//! and editor), a `View` (the sort permutation and groups), a selection and scroll offsets,
//! and asks the source for the cells it is about to draw, so paint cost depends on the
//! window size, not the row count.
//!
//! Columns: click a header to sort (again for descending, a third time to clear;
//! Shift+click sorts by several columns), drag a header edge to resize (double-click it to
//! fit), drag a header to move the column. The first `frozen_cols` columns and
//! `frozen_rows` rows stay put while the rest scrolls.
//!
//! Selection: click, Shift+click or drag for a rectangle, Ctrl+click to add one, Shift with
//! the arrow keys, Ctrl+A for everything. Ctrl+C copies it as tab-separated text, Ctrl+V
//! pastes (a single value fills the selection).
//!
//! Editing (when the source has `setCell`): F2, Enter, a double click or typing opens an
//! editor over the cell; Enter (down), Tab (right) or a click elsewhere commits, Escape
//! cancels. Boolean cells show check boxes that Space or a click toggles; columns with
//! `choices` edit through a drop-down list; dates and times through a date or time picker.
//!
//! Grouped by a field (`setGroupBy`), rows come in collapsible groups under header rows:
//! click the chevron, double-click, Enter/Space or Left/Right.
//!
//! Vertical offsets are f64, so rows stay exact at any count; text layouts of visible cells
//! are cached between frames, keyed by (source row, field, width).

const std = @import("std");
const gfx = @import("../../gfx/root.zig");
const core = @import("../../core/root.zig");
const platform = @import("../../platform/root.zig");
const scrollbar_mod = @import("../scrollbar.zig");
const ScrollBar = scrollbar_mod.ScrollBar;
const ScrollMode = scrollbar_mod.ScrollMode;
const RevealDir = scrollbar_mod.RevealDir;
const TextBox = @import("../textbox.zig").TextBox;
const ComboBox = @import("../combobox.zig").ComboBox;
const DatePicker = @import("../datepicker.zig").DatePicker;
const TimePicker = @import("../timepicker.zig").TimePicker;
const datetime = @import("../../datetime.zig");
const source_mod = @import("source.zig");
const view_mod = @import("view.zig");
const sel_mod = @import("selection.zig");
const tsv = @import("tsv.zig");
const Widget = core.Widget;
const Ui = core.Ui;

pub const DataSource = source_mod.DataSource;
pub const CellValue = source_mod.CellValue;
pub const Format = source_mod.Format;
pub const View = view_mod.View;
pub const SortKey = view_mod.SortKey;
pub const SortDirection = view_mod.SortDirection;
pub const CellPos = sel_mod.CellPos;
pub const Range = sel_mod.Range;
pub const Selection = sel_mod.Selection;

/// How a column's cells are edited.
pub const Editor = enum {
    /// Check boxes for booleans, a text field for everything else.
    auto,
    text,
    check,
    /// A drop-down list of the column's `choices`.
    choice,
    /// A date field with a calendar drop-down (`.auto` picks it for dates).
    date,
    /// A time field with a drop-down of times every `time_step` minutes (`.auto` picks it
    /// for times).
    time,
    /// Not editable.
    none,
};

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
    editor: Editor = .auto,
    /// For `.choice` (borrowed: must outlive the grid).
    choices: []const []const u8 = &.{},
    /// For `.time`: minutes between the times on its list.
    time_step: u16 = 30,
};

pub const DataGrid = struct {
    base: Widget,
    source: DataSource,
    view: View = .{},
    /// In display order.
    columns: std.ArrayList(Column) = .empty,
    /// Scroll offsets of the scrolling part (past the frozen rows and columns).
    offset_x: f32 = 0,
    offset_y: f64 = 0,
    vbar: *ScrollBar,
    hbar: *ScrollBar,
    editor: *TextBox,
    chooser: *ComboBox,
    date_editor: *DatePicker,
    time_editor: *TimePicker,
    /// The user's regional settings, read once a frame (for dates and times).
    locale_cache: ?datetime.Locale = null,
    /// The locale the cached cell text was laid out in.
    locale_cache_painted: ?datetime.Locale = null,
    row_height: ?f32,
    header_height: f32,
    gridlines: bool,
    frozen_rows: usize,
    frozen_cols: usize,
    multi_select: bool,
    read_only: bool,
    scroll_mode: ScrollMode,
    current: ?CellPos = null,
    /// Where Shift+click and Shift+arrows extend from.
    anchor: ?CellPos = null,
    selection: Selection = .{},
    editing: ?Editing = null,
    hot_row: ?usize = null,
    hot_header: ?usize = null,
    drag: Drag = .none,
    /// The cells' area (local coordinates), frozen panes included; set by arrange.
    body: gfx.Rect = .{},
    /// Scroll the current cell into view at the next arrange.
    reveal_pending: ?RevealDir = null,
    cache: Cache = .empty,
    cache_style: gfx.TextStyle = .{},
    frame: u32 = 0,
    /// Text handed to assistive technology (a cell's or a group header's).
    a11y_buf: [3 * DataSource.scratch_len]u8 = undefined,
    on_sort: core.Callback(*DataGrid),
    on_current_change: core.Callback(*DataGrid),
    on_selection_change: core.Callback(*DataGrid),
    /// A column was resized or moved by the user.
    on_columns_changed: core.Callback(*DataGrid),
    /// Enter or a double click on a cell that isn't editable.
    on_activate: core.Callback(*DataGrid),
    /// Cells were edited, toggled or pasted (the source has the new values).
    on_cells_changed: core.Callback(*DataGrid),

    pub const Options = struct {
        /// Where the rows come from; see `DataSource.of`. The grid stores no data.
        source: DataSource = .empty,
        /// Copied.
        columns: []const Column = &.{},
        /// Overrides the theme's list row height.
        row_height: ?f32 = null,
        /// Height of the column header row, in DIPs.
        header_height: f32 = 32,
        /// Draw lines between cells.
        gridlines: bool = true,
        /// Rows at the top that stay put while scrolling vertically.
        frozen_rows: usize = 0,
        /// Columns at the left that stay put while scrolling sideways.
        frozen_cols: usize = 0,
        /// Shift and Ctrl select several cells.
        multi_select: bool = true,
        /// No editing even if the source takes it.
        read_only: bool = false,
        /// How vertical scrolling follows the current row (`.edge`: only at the viewport
        /// edges; `.center`: keep it near the vertical middle).
        scroll_mode: ScrollMode = .edge,
        /// The sort changed (header click or `sortBy`/`setSort`).
        on_sort: core.Callback(*DataGrid) = .none,
        /// The current (keyboard) cell moved.
        on_current_change: core.Callback(*DataGrid) = .none,
        /// The selected cells changed.
        on_selection_change: core.Callback(*DataGrid) = .none,
        /// A column was resized or moved by the user.
        on_columns_changed: core.Callback(*DataGrid) = .none,
        /// Enter or a double click on a cell that isn't editable.
        on_activate: core.Callback(*DataGrid) = .none,
        /// Cells were edited, toggled or pasted (the source has the new values).
        on_cells_changed: core.Callback(*DataGrid) = .none,
        /// Disabled controls are greyed out, ignore input and are skipped by Tab.
        enabled: bool = true,
        layout: core.Layout = .{},
    };

    const Editing = struct {
        pos: CellPos,
        kind: enum { text, choice, date, time },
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
        /// Pressed in the cells: dragging extends the selection.
        cells,
    };

    const Hit = union(enum) {
        none,
        header: usize,
        /// The right edge of a column's header.
        edge: usize,
        cell: CellPos,
    };

    /// A run of rows or columns drawn with one offset, inside [lo, hi).
    const Band = struct { first: usize, end: usize, start: f32, lo: f32, hi: f32 };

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
        .items = &items_vt,
    };

    pub const cell_pad: f32 = 10;
    const edge_grab: f32 = 4;
    const drag_threshold: f32 = 4;
    const indicator_w: f32 = 18;
    const group_chevron_w: f32 = 28;
    const check_size: f32 = 16;

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*DataGrid {
        const self = try gpa.create(DataGrid);
        errdefer gpa.destroy(self);
        const vbar = try ScrollBar.create(gpa, .{ .axis = .vertical });
        errdefer vbar.base.destroy();
        const hbar = try ScrollBar.create(gpa, .{ .axis = .horizontal });
        errdefer hbar.base.destroy();
        const editor = try TextBox.create(gpa, .{});
        errdefer editor.base.destroy();
        const chooser = try ComboBox.create(gpa, .{ .layout = .{} });
        errdefer chooser.base.destroy();
        const date_editor = try DatePicker.create(gpa, .{ .layout = .{} });
        errdefer date_editor.base.destroy();
        const time_editor = try TimePicker.create(gpa, .{ .layout = .{} });
        errdefer time_editor.base.destroy();
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .source = opts.source,
            .vbar = vbar,
            .hbar = hbar,
            .editor = editor,
            .chooser = chooser,
            .date_editor = date_editor,
            .time_editor = time_editor,
            .row_height = opts.row_height,
            .header_height = opts.header_height,
            .gridlines = opts.gridlines,
            .frozen_rows = opts.frozen_rows,
            .frozen_cols = opts.frozen_cols,
            .multi_select = opts.multi_select,
            .read_only = opts.read_only,
            .scroll_mode = opts.scroll_mode,
            .on_sort = opts.on_sort,
            .on_current_change = opts.on_current_change,
            .on_selection_change = opts.on_selection_change,
            .on_columns_changed = opts.on_columns_changed,
            .on_activate = opts.on_activate,
            .on_cells_changed = opts.on_cells_changed,
        };
        errdefer self.freeColumns();
        for (opts.columns) |c| try self.addColumn(c);
        errdefer self.view.deinit(gpa);
        try self.view.rebuild(gpa, self.source);
        // With room reserved, adding the children can't fail; from here the widget owns them.
        try self.base.children.ensureTotalCapacity(gpa, 6);
        self.base.addChild(&editor.base) catch unreachable;
        self.base.addChild(&chooser.base) catch unreachable;
        self.base.addChild(&date_editor.base) catch unreachable;
        self.base.addChild(&time_editor.base) catch unreachable;
        self.base.addChild(&vbar.base) catch unreachable;
        self.base.addChild(&hbar.base) catch unreachable;
        editor.base.flags.visible = false;
        chooser.base.flags.visible = false;
        date_editor.base.flags.visible = false;
        time_editor.base.flags.visible = false;
        date_editor.on_pick = .of(DataGrid, self, onDatePick);
        date_editor.on_blur = .of(DataGrid, self, onDateBlur);
        time_editor.on_pick = .of(DataGrid, self, onTimePick);
        time_editor.on_blur = .of(DataGrid, self, onTimeBlur);
        editor.on_blur = .of(DataGrid, self, onEditorBlur);
        chooser.on_change = .of(DataGrid, self, onChoice);
        chooser.on_blur = .of(DataGrid, self, onChooserBlur);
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
        self.cancelEdit();
        self.source = src;
        self.offset_y = 0;
        self.current = null;
        self.dataChanged();
    }

    /// The source's rows changed (count or values): re-reads the count, re-sorts and redraws.
    pub fn dataChanged(self: *DataGrid) void {
        self.cancelEdit();
        self.rebuildView();
        self.clearCache();
        self.clampCurrent();
        self.hot_row = null;
        self.base.invalidateLayout();
    }

    /// Values changed but rows didn't move: redraws without re-sorting.
    pub fn valuesChanged(self: *DataGrid) void {
        self.clearCache();
        self.base.invalidate();
    }

    fn clampCurrent(self: *DataGrid) void {
        const n = self.rowCount();
        const m = self.columns.items.len;
        if (self.current) |*c| {
            if (n == 0 or m == 0) {
                self.current = null;
            } else {
                c.row = @min(c.row, n - 1);
                c.col = @min(c.col, m - 1);
            }
        }
        self.selection.clamp(n, m);
        self.anchor = self.current;
    }

    /// Rows in the view (group headers included).
    pub fn rowCount(self: *const DataGrid) usize {
        return self.view.len;
    }

    /// The value of the cell at view row `row`, display column `col` (none on group rows).
    pub fn cellValue(self: *const DataGrid, row: usize, col: usize, scratch: []u8) CellValue {
        const src_row = self.view.sourceRow(row) orelse return .none;
        return self.source.cell(src_row, self.columns.items[col].field, scratch);
    }

    /// The cell's text as drawn. `buf` holds at least `2 * DataSource.scratch_len` bytes.
    pub fn cellText(self: *const DataGrid, row: usize, col: usize, buf: []u8) []const u8 {
        std.debug.assert(buf.len >= 2 * DataSource.scratch_len);
        const half = buf.len / 2;
        const v = self.cellValue(row, col, buf[0..half]);
        return source_mod.formatValue(v, self.formatOf(&self.columns.items[col]), buf[half..]);
    }

    /// The column's format, with the user's locale where it names none.
    fn formatOf(self: *const DataGrid, col: *const Column) Format {
        var f = col.format;
        if (f.locale == null) f.locale = self.userLocale();
        return f;
    }

    fn userLocale(self: *const DataGrid) datetime.Locale {
        if (self.locale_cache) |l| return l;
        if (self.base.ui) |u| return u.platform.locale();
        return .iso;
    }

    fn today(self: *const DataGrid) datetime.Date {
        if (self.base.ui) |u| return u.platform.now().date;
        return .{ .year = 2000, .month = 1, .day = 1 };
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
        self.cancelEdit();
        var c = col;
        c.title = try self.base.gpa.dupe(u8, col.title);
        errdefer self.base.gpa.free(c.title);
        c.width = std.math.clamp(c.width, c.min_width, @max(c.min_width, c.max_width));
        try self.columns.insert(self.base.gpa, at, c);
        if (self.current) |*cur| if (cur.col >= at and self.columns.items.len > 1) {
            cur.col += 1;
        };
        self.selection.clear();
        self.anchor = self.current;
        self.clearCache();
        self.base.invalidateLayout();
    }

    pub fn removeColumn(self: *DataGrid, at: usize) void {
        self.cancelEdit();
        const c = self.columns.orderedRemove(at);
        self.base.gpa.free(c.title);
        if (self.current) |*cur| {
            if (self.columns.items.len == 0) {
                self.current = null;
            } else if (cur.col > at or cur.col == self.columns.items.len) {
                cur.col -= 1;
            }
        }
        self.selection.clear();
        self.anchor = self.current;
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
        self.cancelEdit();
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
        self.selection.clear();
        self.anchor = self.current;
        self.base.invalidateLayout();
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
        var buf: [DataSource.scratch_len * 2]u8 = undefined;
        for (self.rowBands()) |band| {
            for (band.first..band.end) |row| {
                if (self.view.sourceRow(row) == null) continue;
                const text = self.cellText(row, i, &buf);
                var layout = gfx.TextLayout.init(ui.textSystem(), text, ui.theme.body, .{}) catch continue;
                defer layout.deinit();
                widest = @max(widest, layout.size().w);
            }
        }
        self.setColumnWidth(i, @ceil(widest + 2 * cell_pad + 2));
    }

    /// Keeps the first `rows` view rows and `cols` columns in place while the rest scrolls.
    pub fn setFrozen(self: *DataGrid, rows: usize, cols: usize) void {
        self.frozen_rows = rows;
        self.frozen_cols = cols;
        self.offset_x = 0;
        self.offset_y = 0;
        self.base.invalidateLayout();
    }

    fn freeColumns(self: *DataGrid) void {
        for (self.columns.items) |c| self.base.gpa.free(c.title);
        self.columns.deinit(self.base.gpa);
    }

    // ------------------------------------------------------------ sorting and grouping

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
        _ = self.commitOrCancel();
        const keep = self.keepCurrent();
        self.view.keys.clearRetainingCapacity();
        try self.view.keys.appendSlice(self.base.gpa, keys);
        self.reorder(keep);
    }

    pub fn clearSort(self: *DataGrid) void {
        self.setSort(&.{}) catch unreachable;
    }

    /// What a click on column `col`'s header does (Shift: `add`).
    pub fn sortClick(self: *DataGrid, col: usize, add: bool) void {
        const c = self.columns.items[col];
        if (!c.sortable) return;
        _ = self.commitOrCancel();
        const keep = self.keepCurrent();
        self.view.cycle(self.base.gpa, c.field, add) catch return;
        self.reorder(keep);
        self.on_sort.call(self);
    }

    /// Groups rows by `field` (null: no groups).
    pub fn setGroupBy(self: *DataGrid, field: ?usize) void {
        _ = self.commitOrCancel();
        const keep = self.keepCurrent();
        self.view.setGroupField(self.base.gpa, field);
        self.offset_y = 0;
        self.reorder(keep);
    }

    pub fn groupBy(self: *const DataGrid) ?usize {
        return self.view.group_field;
    }

    /// Expands or collapses the group whose header is at view row `row`.
    pub fn setGroupExpanded(self: *DataGrid, row: usize, expanded: bool) void {
        const gi = switch (self.view.entry(row)) {
            .group => |g| g,
            .row => return,
        };
        _ = self.commitOrCancel();
        const keep = self.keepCurrent();
        self.view.setExpanded(self.base.gpa, gi, expanded);
        self.restoreCurrent(keep);
        self.base.invalidateLayout();
        if (self.base.ui) |ui| {
            ui.a11yChanged(&self.base, Item.ofRow(row), .expand);
            ui.a11yNotify(.{ .children = ui.a11yNode(&self.base, 0) });
        }
    }

    pub fn setAllGroupsExpanded(self: *DataGrid, expanded: bool) void {
        _ = self.commitOrCancel();
        const keep = self.keepCurrent();
        self.view.setAllExpanded(self.base.gpa, expanded);
        self.restoreCurrent(keep);
        self.base.invalidateLayout();
    }

    /// The group header at view row `row`, if it is one: (expanded, row count).
    pub fn groupAt(self: *const DataGrid, row: usize) ?view_mod.Group {
        return switch (self.view.entry(row)) {
            .group => |g| self.view.groups.items[g],
            .row => null,
        };
    }

    /// What the current cell shows, to find it again after the view changes.
    const Keep = union(enum) { none, row: usize, group: u64 };

    fn keepCurrent(self: *const DataGrid) Keep {
        const c = self.current orelse return .none;
        if (c.row >= self.view.len) return .none;
        return switch (self.view.entry(c.row)) {
            .row => |r| .{ .row = r },
            .group => |g| .{ .group = self.view.groups.items[g].key },
        };
    }

    fn restoreCurrent(self: *DataGrid, keep: Keep) void {
        self.selection.clear();
        if (self.current) |*c| {
            c.row = switch (keep) {
                .none => @min(c.row, self.view.len -| 1),
                .row => |r| self.view.viewRow(r) orelse 0,
                .group => |k| blk: {
                    for (self.view.groups.items) |g| if (g.key == k) break :blk g.view_row;
                    break :blk 0;
                },
            };
            if (self.view.len == 0) self.current = null;
        }
        self.anchor = self.current;
        if (self.current != null) self.revealCurrent();
    }

    /// Re-sorts or regroups and keeps the current cell on what it showed.
    fn reorder(self: *DataGrid, keep: Keep) void {
        self.rebuildView();
        self.restoreCurrent(keep);
        self.base.invalidateLayout();
    }

    fn rebuildView(self: *DataGrid) void {
        // Sorting or grouping a few hundred thousand rows takes long enough to notice: show
        // the wait cursor meanwhile (the call blocks the message loop, so no repaint between).
        const slow = self.source.rowCount() > 200_000 and (self.view.keys.items.len > 0 or self.view.group_field != null);
        const ui = self.base.ui;
        if (slow) if (ui) |u| if (u.window) |w| w.setCursor(.wait);
        defer if (slow) if (ui) |u| u.updateCursor();
        self.view.rebuild(self.base.gpa, self.source) catch {
            // Out of memory (or too many rows to sort): show the source's order.
            self.view.keys.clearRetainingCapacity();
            self.view.group_field = null;
            self.view.rebuild(self.base.gpa, self.source) catch unreachable;
        };
    }

    // ------------------------------------------------------------ current cell, selection

    pub fn currentCell(self: *const DataGrid) ?CellPos {
        return self.current;
    }

    /// Makes `pos` current (clamped), selects it and scrolls it into view; no callbacks.
    pub fn setCurrent(self: *DataGrid, pos: ?CellPos) void {
        self.setCurrentDir(pos, .any);
    }

    fn setCurrentDir(self: *DataGrid, pos: ?CellPos, dir: RevealDir) void {
        _ = self.changeCurrentDir(pos, dir);
        self.selection.clear();
        if (self.current) |c| self.selection.set(self.base.gpa, .cell(c));
        self.anchor = self.current;
    }

    fn changeCurrentDir(self: *DataGrid, pos: ?CellPos, dir: RevealDir) bool {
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
        if (p != null) self.revealCurrentDir(dir);
        self.base.invalidate();
        if (!same and p != null) self.base.a11yItemMoved();
        return !same;
    }

    /// Moves the current cell as a plain click or arrow key would (selects only it).
    pub fn moveCurrent(self: *DataGrid, pos: CellPos) void {
        self.selectToDir(pos, .{}, .any);
    }

    fn moveCurrentDir(self: *DataGrid, pos: CellPos, dir: RevealDir) void {
        self.selectToDir(pos, .{}, dir);
    }

    /// Moves the current cell to `pos`; with Shift the selection stretches from the anchor
    /// to it, with Ctrl a new rectangle starts there, otherwise only `pos` is selected.
    pub fn selectTo(self: *DataGrid, pos: CellPos, mods: platform.Mods) void {
        self.selectToDir(pos, mods, .any);
    }

    fn selectToDir(self: *DataGrid, pos: CellPos, mods: platform.Mods, dir: RevealDir) void {
        const gpa = self.base.gpa;
        const moved = self.changeCurrentDir(pos, dir);
        const p = self.current orelse return;
        if (self.multi_select and mods.shift and self.anchor != null) {
            self.selection.setLast(gpa, .of(self.anchor.?, p));
        } else if (self.multi_select and mods.ctrl) {
            self.selection.add(gpa, .cell(p));
            self.anchor = p;
        } else {
            self.selection.set(gpa, .cell(p));
            self.anchor = p;
        }
        if (moved) self.on_current_change.call(self);
        self.on_selection_change.call(self);
    }

    /// Selects every cell.
    pub fn selectAll(self: *DataGrid) void {
        const n = self.rowCount();
        const m = self.columns.items.len;
        if (n == 0 or m == 0 or !self.multi_select) return;
        self.selection.set(self.base.gpa, .{ .top = 0, .left = 0, .bottom = n - 1, .right = m - 1 });
        self.base.invalidate();
        self.on_selection_change.call(self);
    }

    pub fn isSelected(self: *const DataGrid, row: usize, col: usize) bool {
        return self.selection.contains(row, col);
    }

    // ------------------------------------------------------------ scrolling

    pub fn rowHeight(self: *const DataGrid) f32 {
        if (self.row_height) |h| return h;
        return if (self.base.ui) |ui| ui.theme.list_row_height else 32;
    }

    pub fn setOffsetY(self: *DataGrid, y: f64) void {
        const max = @max(0, self.scrollExtentY() - self.scrollViewH());
        const v = std.math.clamp(if (self.base.ui) |ui| ui.snap64(y) else y, 0, max);
        if (v == self.offset_y) return;
        self.offset_y = v;
        _ = self.vbar.setValue(@floatCast(v));
        self.hot_row = null;
        self.scrolled();
    }

    pub fn setOffsetX(self: *DataGrid, x: f32) void {
        const max = @max(0, self.scrollExtentX() - self.scrollViewW());
        const v = std.math.clamp(if (self.base.ui) |ui| ui.snap(x) else x, 0, max);
        if (v == self.offset_x) return;
        self.offset_x = v;
        _ = self.hbar.setValue(v);
        self.scrolled();
    }

    fn scrolled(self: *DataGrid) void {
        // An open editor follows its cell.
        if (self.editing != null) self.base.invalidateLayout() else self.base.invalidate();
    }

    /// Changes how vertical scrolling follows the current row (takes effect on the next move
    /// or `scrollToRow` call).
    pub fn setScrollMode(self: *DataGrid, mode: ScrollMode) void {
        self.scroll_mode = mode;
    }

    /// Scrolls so view row `row` is visible (according to `scroll_mode`). Frozen rows are
    /// always visible.
    pub fn scrollToRow(self: *DataGrid, row: usize) void {
        self.scrollToRowDir(row, .any);
    }

    fn scrollToRowDir(self: *DataGrid, row: usize, dir: RevealDir) void {
        if (self.body.h <= 0) return;
        const fr = self.frozenRows();
        if (row < fr) return;
        const rh: f64 = self.rowHeight();
        const view_h: f64 = self.scrollViewH();
        if (view_h <= 0) return;
        const top = @as(f64, @floatFromInt(row - fr)) * rh;
        self.setOffsetY(scrollbar_mod.revealOffset(f64, self.scroll_mode, dir, self.offset_y, top, rh, view_h));
    }

    /// Scrolls so column `col` is visible (its left edge, if it is wider than the view).
    pub fn scrollToColumn(self: *DataGrid, col: usize) void {
        if (self.body.w <= 0 or col < self.frozenCols()) return;
        const left = self.colLeft(col) - self.frozenW();
        const right = left + self.columns.items[col].width;
        const view_w = self.scrollViewW();
        if (left < self.offset_x) {
            self.setOffsetX(left);
        } else if (right > self.offset_x + view_w) {
            self.setOffsetX(@min(left, right - view_w));
        }
    }

    fn revealCurrent(self: *DataGrid) void {
        self.revealCurrentDir(.any);
    }

    fn revealCurrentDir(self: *DataGrid, dir: RevealDir) void {
        const c = self.current orelse return;
        if (self.body.h <= 0 or (if (self.base.ui) |ui| ui.needs_layout else true)) {
            self.reveal_pending = dir;
            return;
        }
        self.reveal_pending = null;
        self.scrollToRowDir(c.row, dir);
        self.scrollToColumn(c.col);
    }

    // ------------------------------------------------------------ geometry

    fn frozenRows(self: *const DataGrid) usize {
        return @min(self.frozen_rows, self.rowCount());
    }

    fn frozenCols(self: *const DataGrid) usize {
        return @min(self.frozen_cols, self.columns.items.len);
    }

    fn frozenH(self: *const DataGrid) f32 {
        return @as(f32, @floatFromInt(self.frozenRows())) * self.rowHeight();
    }

    fn frozenW(self: *const DataGrid) f32 {
        return self.colLeft(self.frozenCols());
    }

    pub fn scrollExtentY(self: *const DataGrid) f64 {
        return @as(f64, @floatFromInt(self.rowCount() - self.frozenRows())) * self.rowHeight();
    }

    pub fn scrollViewH(self: *const DataGrid) f32 {
        return @max(0, self.body.h - self.frozenH());
    }

    fn scrollExtentX(self: *const DataGrid) f32 {
        return self.totalWidth() - self.frozenW();
    }

    fn scrollViewW(self: *const DataGrid) f32 {
        return @max(0, self.body.w - self.frozenW());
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

    /// Local x of column `i`'s left edge.
    fn colX(self: *const DataGrid, i: usize) f32 {
        const x = self.body.x + self.colLeft(i);
        return if (i < self.frozenCols()) x else x - self.offset_x;
    }

    /// Local y of view row `row`'s top.
    fn rowY(self: *const DataGrid, row: usize) f32 {
        const rh = self.rowHeight();
        const fr = self.frozenRows();
        if (row < fr) return self.body.y + @as(f32, @floatFromInt(row)) * rh;
        const rel: f64 = @as(f64, @floatFromInt(row - fr)) * rh - self.offset_y;
        return self.body.y + self.frozenH() + @as(f32, @floatCast(rel));
    }

    /// The column at local x.
    fn colAtLocal(self: *const DataGrid, x: f32) ?usize {
        if (x < self.body.x or x >= self.body.right()) return null;
        const fw = self.frozenW();
        if (x < self.body.x + fw) return self.colAt(x - self.body.x);
        return self.colAt(x - self.body.x + self.offset_x);
    }

    /// The view row at local y.
    fn rowAtLocal(self: *const DataGrid, y: f32) ?usize {
        if (y < self.body.y or y >= self.body.bottom()) return null;
        const rh: f64 = self.rowHeight();
        const fh = self.frozenH();
        const row: usize = if (y < self.body.y + fh)
            @intFromFloat(@floor(@as(f64, y - self.body.y) / rh))
        else
            self.frozenRows() + @as(usize, @intFromFloat(@floor((@as(f64, y - self.body.y - fh) + self.offset_y) / rh)));
        return if (row < self.rowCount()) row else null;
    }

    /// The local rectangle of a cell (may be outside the view).
    fn cellRect(self: *const DataGrid, p: CellPos) gfx.Rect {
        return .{ .x = self.colX(p.col), .y = self.rowY(p.row), .w = self.columns.items[p.col].width, .h = self.rowHeight() };
    }

    /// The clip of the pane holding cell `p`.
    fn paneClip(self: *const DataGrid, p: CellPos) gfx.Rect {
        const fw = self.frozenW();
        const fh = self.frozenH();
        const x0 = if (p.col < self.frozenCols()) self.body.x else self.body.x + fw;
        const x1 = if (p.col < self.frozenCols()) self.body.x + fw else self.body.right();
        const y0 = if (p.row < self.frozenRows()) self.body.y else self.body.y + fh;
        const y1 = if (p.row < self.frozenRows()) self.body.y + fh else self.body.bottom();
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }

    fn headerRect(self: *const DataGrid) gfx.Rect {
        return .{ .x = self.body.x, .y = self.body.y - self.header_height, .w = self.body.w, .h = self.header_height };
    }

    /// The frozen rows, then the visible scrolling rows.
    fn rowBands(self: *const DataGrid) [2]Band {
        const n = self.rowCount();
        const fr = self.frozenRows();
        const fh = self.frozenH();
        const rh: f64 = self.rowHeight();
        const frozen: Band = .{ .first = 0, .end = fr, .start = self.body.y, .lo = self.body.y, .hi = self.body.y + fh };
        if (self.body.h <= 0) return .{ frozen, .{ .first = fr, .end = fr, .start = 0, .lo = 0, .hi = 0 } };
        const skip = @floor(self.offset_y / rh);
        const frac: f32 = @floatCast(self.offset_y - skip * rh);
        const first = @min(n, fr + @as(usize, @intFromFloat(skip)));
        const shown: usize = @intFromFloat(@ceil((@as(f64, self.scrollViewH()) + frac) / rh));
        return .{ frozen, .{
            .first = first,
            .end = @min(n, first + shown),
            .start = self.body.y + fh - frac,
            .lo = self.body.y + fh,
            .hi = self.body.bottom(),
        } };
    }

    /// The frozen columns, then the visible scrolling columns.
    fn colBands(self: *const DataGrid) [2]Band {
        const m = self.columns.items.len;
        const fc = self.frozenCols();
        const fw = self.frozenW();
        const frozen: Band = .{ .first = 0, .end = fc, .start = self.body.x, .lo = self.body.x, .hi = self.body.x + fw };
        var x = self.body.x + fw - self.offset_x;
        var first = fc;
        while (first < m and x + self.columns.items[first].width <= self.body.x + fw) : (first += 1) x += self.columns.items[first].width;
        const start = x;
        var end = first;
        while (end < m and x < self.body.right()) : (end += 1) x += self.columns.items[end].width;
        return .{ frozen, .{ .first = first, .end = end, .start = start, .lo = self.body.x + fw, .hi = self.body.right() } };
    }

    fn pageRows(self: *const DataGrid) usize {
        return @max(1, @as(usize, @intFromFloat(self.scrollViewH() / self.rowHeight())) -| 1);
    }

    fn hitAt(self: *const DataGrid, p: gfx.Point) Hit {
        const hr = self.headerRect();
        if (p.x < self.body.x or p.x >= self.body.right() + edge_grab) return .none;
        if (p.y >= hr.y and p.y < hr.bottom()) {
            // The nearest right edge within reach wins over the header under the pointer.
            const fw = self.frozenW();
            var best: ?usize = null;
            var best_d: f32 = edge_grab + 1;
            for (self.columns.items, 0..) |c, i| {
                if (!c.resizable) continue;
                const right = self.colX(i) + c.width;
                // Scrolled columns hidden under the frozen ones don't count.
                if (i >= self.frozenCols() and right <= self.body.x + fw) continue;
                const d = @abs(p.x - right);
                if (d <= edge_grab and d < best_d) {
                    best = i;
                    best_d = d;
                }
            }
            if (best) |i| return .{ .edge = i };
            return if (self.colAtLocal(p.x)) |i| .{ .header = i } else .none;
        }
        const row = self.rowAtLocal(p.y) orelse return .none;
        if (p.x >= self.body.right()) return .none;
        if (self.view.sourceRow(row) == null) {
            // Group headers span the whole width.
            return .{ .cell = .{ .row = row, .col = self.colAtLocal(p.x) orelse if (self.current) |c| c.col else 0 } };
        }
        const col = self.colAtLocal(p.x) orelse return .none;
        return .{ .cell = .{ .row = row, .col = col } };
    }

    /// Where a column dragged to local x would land (0...columns.len).
    fn dropTarget(self: *const DataGrid, x: f32) usize {
        const m = self.columns.items.len;
        if (x < self.body.x) return 0;
        const c = self.colAtLocal(@min(x, self.body.right() - 1)) orelse return m;
        const mid = self.colX(c) + self.columns.items[c].width / 2;
        return if (x < mid) c else c + 1;
    }

    // ------------------------------------------------------------ editing

    /// How the cell at `p` is edited (`.none`: not at all).
    pub fn editorAt(self: *const DataGrid, p: CellPos) Editor {
        if (p.row >= self.rowCount() or p.col >= self.columns.items.len) return .none;
        const src_row = self.view.sourceRow(p.row) orelse return .none;
        var scratch: [DataSource.scratch_len]u8 = undefined;
        return self.editorFor(&self.columns.items[p.col], self.source.cell(src_row, self.columns.items[p.col].field, &scratch));
    }

    fn editorFor(self: *const DataGrid, col: *const Column, v: CellValue) Editor {
        if (self.read_only or !self.source.canSet()) return .none;
        return switch (col.editor) {
            .auto => switch (v) {
                .boolean => .check,
                .date => .date,
                .time => .time,
                else => .text,
            },
            .choice => if (col.choices.len > 0) .choice else .text,
            else => col.editor,
        };
    }

    /// Columns whose cells may draw as check boxes.
    fn mayBeCheck(self: *const DataGrid, col: *const Column) bool {
        if (self.read_only or !self.source.canSet()) return false;
        return col.editor == .auto or col.editor == .check;
    }

    pub fn isEditing(self: *const DataGrid) bool {
        return self.editing != null;
    }

    /// Opens the editor on `pos` (null: the current cell). `initial` replaces the text (the
    /// first typed character); otherwise the caret goes after the value. Check cells toggle.
    /// Returns whether editing started (or the check box toggled).
    pub fn beginEdit(self: *DataGrid, pos: ?CellPos, initial: ?[]const u8) bool {
        if (self.editing != null and !self.commitEdit()) return false;
        const p = pos orelse self.current orelse return false;
        const kind = self.editorAt(p);
        if (kind == .none) return false;
        const src_row = self.view.sourceRow(p.row).?;
        const col = &self.columns.items[p.col];
        var scratch: [DataSource.scratch_len]u8 = undefined;
        const v = self.source.cell(src_row, col.field, &scratch);
        if (!(self.current != null and self.current.?.eql(p))) self.setCurrent(p);
        const ui = self.base.ui orelse return false;
        switch (kind) {
            .check => return self.store(p, .{ .boolean = !(v == .boolean and v.boolean) }, true),
            .text, .auto => {
                var buf: [DataSource.scratch_len]u8 = undefined;
                const text = initial orelse editText(v, self.formatOf(col), &buf);
                self.editor.setText(text) catch return false;
                self.editor.select(text.len, text.len);
                self.editing = .{ .pos = p, .kind = .text };
                self.editor.base.setVisible(true);
                self.revealCurrentDir(.edge);
                ui.setFocus(&self.editor.base);
            },
            .choice => {
                self.chooser.setItems(col.choices) catch return false;
                var buf: [DataSource.scratch_len]u8 = undefined;
                const text = source_mod.formatValue(v, self.formatOf(col), &buf);
                var sel: ?usize = null;
                for (col.choices, 0..) |c, i| if (std.mem.eql(u8, c, text)) {
                    sel = i;
                    break;
                };
                self.chooser.setSelected(sel);
                self.editing = .{ .pos = p, .kind = .choice };
                self.chooser.base.setVisible(true);
                self.revealCurrentDir(.edge);
                ui.setFocus(&self.chooser.base);
                ui.layoutIfNeeded();
                self.chooser.open();
            },
            .date => {
                const de = self.date_editor;
                de.setLocale(col.format.locale);
                de.setDate(if (v == .date) v.date else null);
                if (initial) |t| de.box.setText(t) catch return false;
                const n = de.box.text().len;
                de.box.select(n, n);
                self.editing = .{ .pos = p, .kind = .date };
                de.base.setVisible(true);
                self.revealCurrentDir(.edge);
                ui.setFocus(&de.box.base);
            },
            .time => {
                const te = self.time_editor;
                te.setStep(col.time_step);
                te.setLocale(col.format.locale);
                te.prepare();
                te.setTime(if (v == .time) v.time else null);
                const tb = te.combo.text_box.?;
                if (initial) |t| tb.setText(t) catch return false;
                const n = tb.text().len;
                tb.select(n, n);
                self.editing = .{ .pos = p, .kind = .time };
                te.base.setVisible(true);
                self.revealCurrentDir(.edge);
                ui.setFocus(&tb.base);
            },
            .none => unreachable,
        }
        self.base.invalidate();
        return true;
    }

    /// Stores the editor's value. False (and the editor stays open) if the source refused
    /// it or it isn't a valid value for the cell.
    pub fn commitEdit(self: *DataGrid) bool {
        const e = self.editing orelse return true;
        const text = switch (e.kind) {
            .text => self.editor.text(),
            .choice => self.chooser.selectedText() orelse return blk: {
                self.endEdit();
                break :blk true;
            },
            .date => self.date_editor.box.text(),
            .time => self.time_editor.combo.text(),
        };
        if (!self.storeText(e.pos, text, true)) return false;
        self.endEdit();
        return true;
    }

    /// Closes the editor without storing anything.
    pub fn cancelEdit(self: *DataGrid) void {
        self.endEdit();
    }

    fn commitOrCancel(self: *DataGrid) bool {
        if (self.editing == null) return true;
        if (self.commitEdit()) return true;
        self.cancelEdit();
        return false;
    }

    fn endEdit(self: *DataGrid) void {
        if (self.editing == null) return;
        self.editing = null; // first: the focus change below must not commit again
        if (self.base.ui) |ui| {
            if (ui.focused) |f| if (self.isEditorWidget(f)) ui.setFocus(&self.base);
        }
        self.chooser.close();
        self.date_editor.close();
        self.time_editor.combo.close();
        self.editor.base.setVisible(false);
        self.chooser.base.setVisible(false);
        self.date_editor.base.setVisible(false);
        self.time_editor.base.setVisible(false);
        self.base.invalidate();
    }

    fn onEditorBlur(self: *DataGrid, _: *TextBox) void {
        if (self.editing) |e| if (e.kind == .text) {
            _ = self.commitOrCancel();
        };
    }

    fn onDatePick(self: *DataGrid, _: *DatePicker) void {
        if (self.editing) |e| if (e.kind == .date) {
            _ = self.commitOrCancel();
        };
    }

    fn onDateBlur(self: *DataGrid, _: *DatePicker) void {
        if (self.editing) |e| if (e.kind == .date) {
            _ = self.commitOrCancel();
        };
    }

    fn onTimePick(self: *DataGrid, _: *TimePicker) void {
        if (self.editing) |e| if (e.kind == .time) {
            _ = self.commitOrCancel();
        };
    }

    fn onTimeBlur(self: *DataGrid, _: *TimePicker) void {
        if (self.editing) |e| if (e.kind == .time) {
            _ = self.commitOrCancel();
        };
    }

    fn onChooserBlur(self: *DataGrid, _: *ComboBox) void {
        if (self.editing) |e| if (e.kind == .choice) {
            _ = self.commitOrCancel();
        };
    }

    fn onChoice(self: *DataGrid, _: *ComboBox) void {
        if (self.editing) |e| if (e.kind == .choice) {
            _ = self.commitOrCancel();
        };
    }

    /// Text for the editor: the value without thousands separators or a custom format.
    fn editText(v: CellValue, f: Format, buf: []u8) []const u8 {
        return switch (v) {
            .none => "",
            .text => |s| s,
            .boolean => |b| if (b) f.true_text else f.false_text,
            .int => |i| std.fmt.bufPrint(buf, "{d}", .{i}) catch "",
            .float => |x| std.fmt.bufPrint(buf, "{d}", .{x}) catch "",
            .date, .time => source_mod.formatValue(v, f, buf),
        };
    }

    /// Parses `text` as the cell's kind of value and stores it.
    fn storeText(self: *DataGrid, p: CellPos, text: []const u8, notify: bool) bool {
        const src_row = self.view.sourceRow(p.row) orelse return false;
        const col = &self.columns.items[p.col];
        var scratch: [DataSource.scratch_len]u8 = undefined;
        var v = self.source.cell(src_row, col.field, &scratch);
        // An empty cell reads text as its editor's kind of value.
        if (v == .none) switch (self.editorFor(col, v)) {
            .date => v = .{ .date = self.today() },
            .time => v = .{ .time = .{ .hour = 0, .minute = 0 } },
            else => {},
        };
        var buf: [DataSource.scratch_len]u8 = undefined;
        const parsed = source_mod.parseValue(text, v, self.formatOf(col), &buf) orelse return false;
        return self.store(p, parsed, notify);
    }

    fn store(self: *DataGrid, p: CellPos, v: CellValue, notify: bool) bool {
        const src_row = self.view.sourceRow(p.row) orelse return false;
        if (!self.source.setCell(src_row, self.columns.items[p.col].field, v)) return false;
        self.dropCached(src_row, self.columns.items[p.col].field);
        self.base.invalidate();
        if (notify) self.on_cells_changed.call(self);
        return true;
    }

    // ------------------------------------------------------------ clipboard

    /// The selection (or the current cell) as tab-separated text, in `gpa`. Group header
    /// rows are left out; unselected cells inside the selection's bounds are empty.
    pub fn selectionText(self: *DataGrid, gpa: std.mem.Allocator) !?[]u8 {
        const b = self.selection.bounds() orelse if (self.current) |c| Range.cell(c) else return null;
        const single = self.selection.ranges.items.len <= 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var buf: [DataSource.scratch_len * 2]u8 = undefined;
        var row = b.top;
        while (row <= b.bottom) : (row += 1) {
            if (self.view.sourceRow(row) == null) continue;
            for (b.left..b.right + 1) |col| {
                if (col > b.left) try out.append(gpa, '\t');
                if (single or self.selection.contains(row, col)) try tsv.appendField(&out, gpa, self.cellText(row, col, &buf));
            }
            try out.appendSlice(gpa, "\r\n");
        }
        return try out.toOwnedSlice(gpa);
    }

    /// Ctrl+C.
    pub fn copy(self: *DataGrid) void {
        const ui = self.base.ui orelse return;
        const text = (self.selectionText(self.base.gpa) catch return) orelse return;
        defer self.base.gpa.free(text);
        ui.platform.setClipboardText(text) catch {};
    }

    /// Ctrl+V: pastes the clipboard's text (see `pasteText`).
    pub fn paste(self: *DataGrid) void {
        const ui = self.base.ui orelse return;
        const text = (ui.platform.clipboardText(self.base.gpa) catch return) orelse return;
        defer self.base.gpa.free(text);
        _ = self.pasteText(text);
    }

    /// Writes tab-separated `text` into the grid from the selection's top-left cell (a
    /// single value fills the whole selection), skipping cells that can't be edited or
    /// don't accept the value. Returns how many cells changed.
    pub fn pasteText(self: *DataGrid, text: []const u8) usize {
        if (self.read_only or !self.source.canSet()) return 0;
        const n = self.rowCount();
        const m = self.columns.items.len;
        if (n == 0 or m == 0) return 0;
        _ = self.commitOrCancel();
        var arena_state: std.heap.ArenaAllocator = .init(self.base.gpa);
        defer arena_state.deinit();
        const rows = tsv.parse(arena_state.allocator(), text) catch return 0;
        if (rows.len == 0) return 0;
        const origin: CellPos = if (self.selection.bounds()) |b| .{ .row = b.top, .col = b.left } else self.current orelse .{ .row = 0, .col = 0 };
        var changed: usize = 0;

        if (rows.len == 1 and rows[0].len == 1 and !self.selection.isEmpty() and !self.selection.isSingleCell()) {
            // One value into every selected cell.
            for (self.selection.ranges.items) |r| {
                var row = r.top;
                while (row <= r.bottom) : (row += 1) {
                    for (r.left..r.right + 1) |col| {
                        const p: CellPos = .{ .row = row, .col = col };
                        if (self.pasteable(p) and self.storeText(p, rows[0][0], false)) changed += 1;
                    }
                }
            }
        } else {
            var row = origin.row;
            var last: CellPos = origin;
            for (rows) |fields| {
                while (row < n and self.view.sourceRow(row) == null) row += 1;
                if (row >= n) break;
                for (fields, 0..) |f, j| {
                    const col = origin.col + j;
                    if (col >= m) break;
                    const p: CellPos = .{ .row = row, .col = col };
                    if (self.pasteable(p) and self.storeText(p, f, false)) changed += 1;
                    last.col = @max(last.col, col);
                }
                last.row = row;
                row += 1;
            }
            self.selection.set(self.base.gpa, .of(origin, last));
            self.anchor = origin;
        }
        self.base.invalidate();
        if (changed > 0) self.on_cells_changed.call(self);
        return changed;
    }

    fn pasteable(self: *const DataGrid, p: CellPos) bool {
        return switch (self.editorAt(p)) {
            .none => false,
            else => true,
        };
    }

    // ------------------------------------------------------------ text cache

    fn clearCache(self: *DataGrid) void {
        var it = self.cache.valueIterator();
        while (it.next()) |e| e.layout.deinit();
        self.cache.clearRetainingCapacity();
    }

    /// Forgets the layouts of one cell (any width).
    fn dropCached(self: *DataGrid, src_row: usize, field: usize) void {
        var stale: [8]CacheKey = undefined;
        var count: usize = 0;
        var it = self.cache.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.row == src_row and e.key_ptr.field == field and count < stale.len) {
                stale[count] = e.key_ptr.*;
                count += 1;
            }
        }
        for (stale[0..count]) |k| if (self.cache.fetchRemove(k)) |kv| {
            var l = kv.value.layout;
            l.deinit();
        };
    }

    /// The layout of a cell's text, from the cache when possible. Valid until the next call.
    fn cellLayout(self: *DataGrid, ui: *Ui, src_row: usize, col: *const Column, width: f32, value: ?CellValue) ?*gfx.TextLayout {
        if (src_row > std.math.maxInt(u32)) return null;
        const key: CacheKey = .{ .row = @intCast(src_row), .field = @truncate(col.field), .width = @bitCast(width) };
        const gop = self.cache.getOrPut(self.base.gpa, key) catch return null;
        if (gop.found_existing) {
            gop.value_ptr.frame = self.frame;
            return &gop.value_ptr.layout;
        }
        var scratch: [DataSource.scratch_len]u8 = undefined;
        var fbuf: [DataSource.scratch_len]u8 = undefined;
        const v = value orelse self.source.cell(src_row, col.field, &scratch);
        const text = source_mod.formatValue(v, self.formatOf(col), &fbuf);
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

    /// The alignment column `col` shows its values with (sampled from a data row in view).
    fn columnAlign(self: *const DataGrid, col: *const Column) gfx.TextAlign {
        if (col.align_x) |a| return a;
        var scratch: [DataSource.scratch_len]u8 = undefined;
        for (self.rowBands()) |band| {
            for (band.first..@min(band.end, band.first + 4)) |row| {
                const src_row = self.view.sourceRow(row) orelse continue;
                return self.source.cell(src_row, col.field, &scratch).defaultAlign();
            }
        }
        return .leading;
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
        self.selection.deinit(w.gpa);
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
        const ey = @as(f64, @floatFromInt(self.rowCount())) * self.rowHeight();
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
        // The bars cover the scrolling part. Their f32 range is coarse for huge extents; the
        // grid keeps its own f64 offset.
        const fh = self.frozenH();
        const fw = self.frozenW();
        self.vbar.setRange(@floatCast(self.scrollExtentY()), self.scrollViewH());
        self.hbar.setRange(self.scrollExtentX(), self.scrollViewW());
        self.vbar.base.arrange(ui, .{ .x = self.body.right(), .y = self.body.y + fh, .w = sb, .h = @max(0, self.body.h - fh) });
        self.hbar.base.arrange(ui, .{ .x = self.body.x + fw, .y = self.body.bottom(), .w = @max(0, self.body.w - fw), .h = sb });
        // Snap again: the scale may have changed since the offsets were set (WM_DPICHANGED).
        self.offset_y = std.math.clamp(ui.snap64(self.offset_y), 0, @max(0, self.scrollExtentY() - self.scrollViewH()));
        self.offset_x = std.math.clamp(ui.snap(self.offset_x), 0, @max(0, self.scrollExtentX() - self.scrollViewW()));
        _ = self.vbar.setValue(@floatCast(self.offset_y));
        _ = self.hbar.setValue(self.offset_x);
        if (self.reveal_pending) |dir| {
            self.reveal_pending = null;
            if (self.current) |c| {
                self.scrollToRowDir(c.row, dir);
                self.scrollToColumn(c.col);
            }
        }
        // The editor sits on its cell.
        if (self.editing) |e| {
            const r = self.cellRect(e.pos);
            const ed: *Widget = switch (e.kind) {
                .text => &self.editor.base,
                .choice => &self.chooser.base,
                .date => &self.date_editor.base,
                .time => &self.time_editor.base,
            };
            _ = ed.measure(ui, r.size());
            ed.arrange(ui, r);
        }
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(DataGrid);
        const t = ctx.theme;
        const c = ctx.canvas;
        const b = w.localBounds();
        self.frame +%= 1;
        // The user's locale, read once a frame; cached cell text is redone when it changes.
        self.locale_cache = null;
        const loc = self.userLocale();
        if (self.locale_cache_painted == null or !std.meta.eql(self.locale_cache_painted.?, loc)) {
            self.clearCache();
            self.locale_cache_painted = loc;
        }
        self.locale_cache = loc;
        if (!self.cache_style.eql(t.body)) {
            self.clearCache();
            self.cache_style = t.body;
        }

        c.fillRoundRect(b, t.radius, t.control_bg);
        const inner = b.inset(1);
        c.pushClip(inner);
        defer c.popClip();

        const hr = self.headerRect();
        const rows = self.rowBands();
        const cols = self.colBands();
        const rh = self.rowHeight();
        const last_row_bottom = blk: {
            const band = if (rows[1].end > rows[1].first) rows[1] else rows[0];
            if (band.end == band.first) break :blk self.body.y;
            break :blk @min(band.hi, band.start + @as(f32, @floatFromInt(band.end - band.first)) * rh);
        };

        // ---- cells, pane by pane
        var cells_drawn: usize = 0;
        for (rows) |rb| for (cols) |cb| {
            cells_drawn += self.paintPane(ctx, rb, cb);
        };
        // ---- group header rows, across the whole width
        for (rows) |rb| self.paintGroupRows(ctx, rb);
        // ---- the current cell
        if (self.current) |cur| if (w.flags.focused or self.editing != null) {
            const clip = self.paneClip(cur);
            c.pushClip(clip);
            if (self.view.sourceRow(cur.row) == null) {
                const y = self.rowY(cur.row);
                c.strokeRect(.{ .x = self.body.x + 1, .y = y + 1, .w = self.body.w - 3, .h = rh - 3 }, t.accent, 2);
            } else if (self.editing == null) {
                const r = self.cellRect(cur);
                c.strokeRect(.{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 3, .h = r.h - 3 }, if (w.isEnabled()) t.accent else t.text_disabled, 2);
            }
            c.popClip();
        };
        self.evict(cells_drawn);

        // ---- header
        c.fillRect(.{ .x = inner.x, .y = hr.y, .w = inner.w, .h = hr.h }, t.surface);
        c.fillRect(.{ .x = inner.x, .y = hr.bottom() - 1, .w = inner.w, .h = 1 }, t.control_border);
        for (cols) |cb| {
            if (cb.hi <= cb.lo) continue;
            c.pushClip(.{ .x = cb.lo, .y = hr.y, .w = cb.hi - cb.lo, .h = hr.h });
            var x = cb.start;
            for (cb.first..cb.end) |i| {
                const col = &self.columns.items[i];
                self.paintHeader(ctx, col, i, .{ .x = x, .y = hr.y, .w = col.width, .h = hr.h - 1 }, false);
                x += col.width;
            }
            c.popClip();
        }

        // ---- the freeze lines
        const fw = self.frozenW();
        const fh = self.frozenH();
        if (self.frozenCols() > 0) c.fillRect(.{ .x = self.body.x + fw - 1, .y = hr.y, .w = 1, .h = @max(last_row_bottom, self.body.y) - hr.y }, t.control_border_strong);
        if (self.frozenRows() > 0) c.fillRect(.{ .x = self.body.x, .y = self.body.y + fh - 1, .w = @min(self.body.w, self.totalWidth()), .h = 1 }, t.control_border_strong);

        // ---- a column being moved: its header under the pointer, and where it would land
        if (self.drag == .reorder) {
            const d = self.drag.reorder;
            const col = &self.columns.items[d.col];
            const ghost: gfx.Rect = .{ .x = d.x - d.grab, .y = hr.y, .w = col.width, .h = hr.h - 1 };
            self.paintHeader(ctx, col, d.col, ghost, true);
            const m = self.columns.items.len;
            const tx = if (d.target < m) self.colX(d.target) else self.colX(m - 1) + self.columns.items[m - 1].width;
            const lx = std.math.clamp(tx - 1, self.body.x, self.body.right() - 2);
            c.fillRect(.{ .x = lx, .y = hr.y, .w = 2, .h = @max(last_row_bottom, self.body.y) - hr.y }, t.accent);
        }
        ctx.focusRing(w, b, t.radius);
        c.strokeRoundRect(b, t.radius, t.control_border, 1);
    }

    /// The data cells of one pane. Returns how many were drawn.
    fn paintPane(self: *DataGrid, ctx: *core.PaintContext, rb: Band, cb: Band) usize {
        if (rb.end <= rb.first or cb.end <= cb.first or rb.hi <= rb.lo or cb.hi <= cb.lo) return 0;
        const t = ctx.theme;
        const c = ctx.canvas;
        const w = &self.base;
        const enabled = w.isEnabled();
        const text_color = if (enabled) t.text else t.text_disabled;
        const rh = self.rowHeight();
        const show_selection = !self.selection.isSingleCell() and !self.selection.isEmpty();
        const sel_color = if (w.flags.focused or self.editing != null) t.subtle_selected else t.subtle_selected.lerp(t.control_bg, 0.5);
        c.pushClip(.{ .x = cb.lo, .y = rb.lo, .w = cb.hi - cb.lo, .h = rb.hi - rb.lo });
        defer c.popClip();
        var drawn: usize = 0;
        var y = rb.start;
        var row = rb.first;
        while (row < rb.end) : ({
            row += 1;
            y += rh;
        }) {
            const src_row = self.view.sourceRow(row) orelse continue;
            const is_current_row = if (self.current) |cur| cur.row == row else false;
            const row_w = @min(cb.hi, cb.start + self.bandWidth(cb)) - cb.lo;
            const row_rect: gfx.Rect = .{ .x = cb.lo, .y = y, .w = row_w, .h = rh };
            if (is_current_row and !show_selection) {
                c.fillRect(row_rect, sel_color.lerp(t.control_bg, 0.4));
            } else if (self.hot_row == row and enabled and self.drag == .none) {
                c.fillRect(row_rect, t.subtle_hover);
            }
            var x = cb.start;
            for (cb.first..cb.end) |ci| {
                const col = &self.columns.items[ci];
                defer x += col.width;
                const cell: gfx.Rect = .{ .x = x, .y = y, .w = col.width, .h = rh };
                if (show_selection and self.selection.contains(row, ci)) c.fillRect(cell, sel_color);
                if (self.gridlines) {
                    c.fillRect(.{ .x = x, .y = y + rh - 1, .w = col.width, .h = 1 }, t.divider);
                    c.fillRect(.{ .x = x + col.width - 1, .y = y, .w = 1, .h = rh }, t.divider);
                }
                if (self.editing) |e| if (e.pos.row == row and e.pos.col == ci) continue;
                // Editable booleans draw as check boxes.
                var value: ?CellValue = null;
                var scratch: [DataSource.scratch_len]u8 = undefined;
                if (self.mayBeCheck(col)) {
                    const v = self.source.cell(src_row, col.field, &scratch);
                    value = v;
                    if (self.editorFor(col, v) == .check) {
                        drawCheck(c, t, checkRect(cell), v == .boolean and v.boolean, enabled);
                        drawn += 1;
                        continue;
                    }
                }
                const text_w = @max(0, col.width - 2 * cell_pad);
                if (text_w <= 0) continue;
                const layout = self.cellLayout(ctx.ui, src_row, col, text_w, value) orelse continue;
                drawn += 1;
                const s = layout.size();
                c.pushClip(cell.intersect(.{ .x = cb.lo, .y = rb.lo, .w = cb.hi - cb.lo, .h = rb.hi - rb.lo }));
                c.drawText(layout, .{ .x = x + cell_pad, .y = y + (rh - s.h) / 2 }, text_color);
                c.popClip();
            }
        }
        return drawn;
    }

    fn bandWidth(self: *const DataGrid, cb: Band) f32 {
        var wsum: f32 = 0;
        for (self.columns.items[cb.first..cb.end]) |col| wsum += col.width;
        return wsum;
    }

    fn checkRect(cell: gfx.Rect) gfx.Rect {
        return .{ .x = cell.x + (cell.w - check_size) / 2, .y = cell.y + (cell.h - check_size) / 2, .w = check_size, .h = check_size };
    }

    fn drawCheck(c: *gfx.Canvas, t: *const core.Theme, r: gfx.Rect, on: bool, enabled: bool) void {
        if (on) {
            c.fillRoundRect(r, 3, if (enabled) t.accent else t.accent_disabled);
            const s: gfx.Stroke = .{ .width = 1.5, .cap = .round };
            const col = if (enabled) t.on_accent else t.on_accent_disabled;
            c.drawLine(.{ .x = r.x + 4, .y = r.y + 8.5 }, .{ .x = r.x + 7, .y = r.y + 11.5 }, col, s);
            c.drawLine(.{ .x = r.x + 7, .y = r.y + 11.5 }, .{ .x = r.x + 12, .y = r.y + 5 }, col, s);
        } else {
            c.fillRoundRect(r, 3, t.control_bg);
            c.strokeRoundRect(r.inset(0.5), 3, if (enabled) t.control_border_strong else t.text_disabled, 1);
        }
    }

    /// "Column: value" for a group header.
    fn groupLabel(self: *const DataGrid, g: view_mod.Group, gf: usize, gcol: ?usize, out: *[DataSource.scratch_len * 3]u8) []const u8 {
        var scratch: [DataSource.scratch_len]u8 = undefined;
        const fbuf = out[2 * DataSource.scratch_len ..];
        const first_row = self.view.order.items[g.start];
        const v = self.source.cell(first_row, gf, &scratch);
        const fmt: Format = if (gcol) |ci| self.formatOf(&self.columns.items[ci]) else .{ .locale = self.userLocale() };
        var value_text = source_mod.formatValue(v, fmt, fbuf);
        if (value_text.len == 0) value_text = "(blank)";
        const title = if (gcol) |ci| self.columns.items[ci].title else "Group";
        return std.fmt.bufPrint(out[0 .. 2 * DataSource.scratch_len], "{s}: {s}", .{ title, value_text }) catch value_text;
    }

    /// Group header rows in one row band: chevron, "Column: value" and the row count.
    fn paintGroupRows(self: *DataGrid, ctx: *core.PaintContext, rb: Band) void {
        if (!self.view.isGrouped() or rb.end <= rb.first or rb.hi <= rb.lo) return;
        const t = ctx.theme;
        const c = ctx.canvas;
        const rh = self.rowHeight();
        const enabled = self.base.isEnabled();
        const gf = self.view.group_field.?;
        const gcol = self.columnOfField(gf);
        const width = @min(self.body.w, self.totalWidth());
        c.pushClip(.{ .x = self.body.x, .y = rb.lo, .w = self.body.w, .h = rb.hi - rb.lo });
        defer c.popClip();
        var y = rb.start;
        var row = rb.first;
        while (row < rb.end) : ({
            row += 1;
            y += rh;
        }) {
            const gi = switch (self.view.entry(row)) {
                .group => |g| g,
                .row => continue,
            };
            const g = self.view.groups.items[gi];
            const r: gfx.Rect = .{ .x = self.body.x, .y = y, .w = width, .h = rh };
            c.fillRect(r, if (self.hot_row == row and enabled and self.drag == .none) t.subtle_hover.lerp(t.surface, 0.3) else t.surface);
            if (self.selection.contains(row, 0) and !self.selection.isSingleCell()) c.fillRect(r, t.subtle_selected);
            c.fillRect(.{ .x = r.x, .y = y + rh - 1, .w = r.w, .h = 1 }, t.control_border);
            const muted = if (enabled) t.text_muted else t.text_disabled;
            drawChevron(c, .{ .x = r.x + group_chevron_w / 2, .y = y + rh / 2 }, g.expanded, muted);

            var label_buf: [DataSource.scratch_len * 3]u8 = undefined;
            const label = self.groupLabel(g, gf, gcol, &label_buf);
            var x = r.x + group_chevron_w;
            if (gfx.TextLayout.init(ctx.ui.textSystem(), label, t.body_strong, .{ .max_width = @max(0, r.w - group_chevron_w - 100), .ellipsis = true })) |l| {
                var layout = l;
                defer layout.deinit();
                const s = layout.size();
                c.drawText(&layout, .{ .x = x, .y = y + (rh - s.h) / 2 }, if (enabled) t.text else t.text_disabled);
                x += s.w + 10;
            } else |_| {}
            var count_buf: [32]u8 = undefined;
            const count = std.fmt.bufPrint(&count_buf, "{d} rows", .{g.count}) catch "";
            if (gfx.TextLayout.init(ctx.ui.textSystem(), count, t.caption, .{})) |l| {
                var layout = l;
                defer layout.deinit();
                c.drawText(&layout, .{ .x = x, .y = y + (rh - layout.size().h) / 2 }, muted);
            } else |_| {}
        }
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

    /// The event's target is the editor or the choice list (or inside them).
    fn targetIsEditor(self: *const DataGrid, ctx: *const core.EventContext) bool {
        return self.isEditorWidget(ctx.target);
    }

    /// `w` is one of the cell editors or inside one.
    fn isEditorWidget(self: *const DataGrid, w: *const Widget) bool {
        return self.editor.base.isAncestorOrSelf(w) or self.chooser.base.isAncestorOrSelf(w) or
            self.date_editor.base.isAncestorOrSelf(w) or self.time_editor.base.isAncestorOrSelf(w);
    }

    /// The editor's own drop-down (calendar, list) is open.
    fn editorDropDownOpen(self: *const DataGrid) bool {
        const e = self.editing orelse return false;
        return switch (e.kind) {
            .text => false,
            .choice => self.chooser.isOpen(),
            .date => self.date_editor.isOpen(),
            .time => self.time_editor.isOpen(),
        };
    }

    /// Kinds of cell that Enter, F2 or a double click open an editor on.
    fn opensEditor(kind: Editor) bool {
        return switch (kind) {
            .text, .choice, .date, .time => true,
            else => false,
        };
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(DataGrid);
        if (ctx.phase == .tunnel) {
            // Enter, Tab and Escape end an edit before the editor sees them.
            if (self.editing != null and self.targetIsEditor(ctx)) switch (e) {
                .key_down => |k| self.editKey(ctx, k),
                else => {},
            };
            return;
        }
        if (self.targetIsEditor(ctx) and e != .wheel) return;
        switch (e) {
            .pointer_move => |m| self.pointerMove(m.pos),
            .pointer_leave => if (self.drag == .none) self.setHot(.none),
            .pointer_down => |pd| self.pointerDown(ctx, pd),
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
            .text => |cp| self.typed(ctx, cp),
            .focus_in, .focus_out => w.invalidate(),
            else => {},
        }
    }

    fn pointerDown(self: *DataGrid, ctx: *core.EventContext, pd: platform.ButtonEvent) void {
        const w = &self.base;
        if (pd.button != .left) return;
        // A click outside an open editor commits it (or drops it if the value is invalid).
        if (self.editing != null) _ = self.commitOrCancel();
        const hit = self.hitAt(pd.pos);
        switch (hit) {
            .none => return,
            .edge => |i| {
                if (pd.clicks == 2) {
                    self.autofit(i);
                    self.on_columns_changed.call(self);
                    self.drag = .none;
                } else {
                    const right = self.colX(i) + self.columns.items[i].width;
                    self.drag = .{ .resize = .{ .col = i, .grab = pd.pos.x - right } };
                }
            },
            .header => |i| self.drag = .{ .press = .{ .col = i, .x = pd.pos.x, .shift = pd.mods.shift } },
            .cell => |p| {
                if (self.groupAt(p.row)) |g| {
                    self.selectToDir(p, pd.mods, .edge);
                    if (pd.clicks == 2 or pd.pos.x < self.body.x + group_chevron_w) self.setGroupExpanded(p.row, !g.expanded);
                    ctx.handle();
                    w.invalidate();
                    return;
                }
                const was_current = if (self.current) |cur| cur.eql(p) else false;
                self.selectToDir(p, pd.mods, .edge);
                self.drag = .cells;
                const kind = self.editorAt(p);
                if (kind == .check and checkRect(self.cellRect(p)).inset(-3).contains(pd.pos) and pd.mods.only(.none)) {
                    _ = self.beginEdit(p, null);
                    self.drag = .none;
                } else if (pd.clicks == 2) {
                    self.drag = .none;
                    if (opensEditor(kind)) {
                        _ = self.beginEdit(p, null);
                    } else self.on_activate.call(self);
                } else if (was_current and kind == .choice and pd.mods.only(.none)) {
                    // A second click on a choice cell opens its list.
                    self.drag = .none;
                    _ = self.beginEdit(p, null);
                }
                if (self.editing != null) {
                    ctx.handle();
                    return;
                }
            },
        }
        ctx.capture(w);
        ctx.handle();
        w.invalidate();
    }

    fn pointerMove(self: *DataGrid, p: gfx.Point) void {
        switch (self.drag) {
            .none => self.setHot(self.hitAt(p)),
            .resize => |r| self.setColumnWidth(r.col, p.x - r.grab - self.colX(r.col)),
            .press => |pr| if (@abs(p.x - pr.x) > drag_threshold and self.columns.items.len > 1) {
                const left = self.colX(pr.col);
                self.drag = .{ .reorder = .{ .col = pr.col, .x = p.x, .grab = pr.x - left, .target = self.dropTarget(p.x) } };
                self.hot_header = null;
                self.base.invalidate();
            },
            .reorder => |*r| {
                r.x = p.x;
                r.target = self.dropTarget(p.x);
                self.base.invalidate();
            },
            .cells => {
                // Dragging extends the selection (and scrolls at the edges).
                const q: gfx.Point = .{
                    .x = std.math.clamp(p.x, self.body.x, self.body.right() - 1),
                    .y = std.math.clamp(p.y, self.body.y, self.body.bottom() - 1),
                };
                if (p.y >= self.body.bottom()) self.setOffsetY(self.offset_y + self.rowHeight());
                if (p.y < self.body.y + self.frozenH()) if (self.current) |cur| if (cur.row >= self.frozenRows()) self.setOffsetY(self.offset_y - self.rowHeight());
                if (p.x >= self.body.right()) self.setOffsetX(self.offset_x + 24);
                if (p.x < self.body.x + self.frozenW()) if (self.current) |cur| if (cur.col >= self.frozenCols()) self.setOffsetX(self.offset_x - 24);
                switch (self.hitAt(q)) {
                    .cell => |cp| if (self.current == null or !self.current.?.eql(cp)) self.selectToDir(cp, .{ .shift = true }, .edge),
                    else => {},
                }
            },
        }
    }

    /// Keys for an open editor (seen before the editor itself).
    fn editKey(self: *DataGrid, ctx: *core.EventContext, k: platform.KeyEvent) void {
        const e = self.editing orelse return;
        switch (k.key) {
            .escape => {
                // An open calendar or time list closes first (a choice list's edit is
                // over at once: there's nothing typed to keep).
                if (e.kind != .choice and self.editorDropDownOpen()) return;
                self.cancelEdit();
                ctx.handle();
            },
            .enter => {
                // An open drop-down picks its highlighted item itself.
                if (self.editorDropDownOpen()) return;
                ctx.handle();
                if (!self.commitEdit()) return;
                const n = self.rowCount();
                const row = if (k.mods.shift) e.pos.row -| 1 else @min(n - 1, e.pos.row + 1);
                self.moveCurrentDir(.{ .row = row, .col = e.pos.col }, if (k.mods.shift) .up else .down);
            },
            .tab => {
                ctx.handle();
                if (!self.commitEdit()) return;
                const m = self.columns.items.len;
                const col = if (k.mods.shift) e.pos.col -| 1 else @min(m - 1, e.pos.col + 1);
                self.moveCurrentDir(.{ .row = e.pos.row, .col = col }, .edge);
            },
            else => {},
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
        const group = if (has) self.groupAt(cur.row) else null;

        // Group rows: Left/Right collapse and expand.
        if (group) |g| if (!ctrl and !k.mods.shift) switch (k.key) {
            .left, .right => {
                const want = k.key == .right;
                if (g.expanded != want) {
                    self.setGroupExpanded(cur.row, want);
                    ctx.handle();
                    return;
                }
            },
            .enter, .space => {
                self.setGroupExpanded(cur.row, !g.expanded);
                ctx.handle();
                return;
            },
            else => {},
        };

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
            const dir: RevealDir = switch (k.key) {
                .up => if (ctrl) .any else .up,
                .down => if (ctrl) .any else .down,
                .left, .right => .edge,
                .home, .end => if (ctrl) .any else .edge,
                else => .any,
            };
            self.selectToDir(t, .{ .shift = k.mods.shift }, dir);
            // Moving up or left into the frozen panes also brings the rest back to its start.
            if (t.row < self.frozenRows() and (k.key == .up or k.key == .page_up or (k.key == .home and ctrl))) self.setOffsetY(0);
            if (t.col < self.frozenCols() and (k.key == .left or k.key == .home)) self.setOffsetX(0);
            ctx.handle();
            return;
        }
        const plain = k.mods.only(.none);
        switch (k.key) {
            .a => if (k.mods.only(.{ .ctrl = true })) {
                self.selectAll();
                ctx.handle();
            },
            .c => if (k.mods.only(.{ .ctrl = true })) {
                self.copy();
                ctx.handle();
            },
            .v => if (k.mods.only(.{ .ctrl = true })) {
                self.paste();
                ctx.handle();
            },
            .f2 => if (plain and has) {
                _ = self.beginEdit(cur, null);
                ctx.handle();
            },
            .enter => if (plain and has) {
                ctx.handle();
                const kind = self.editorAt(cur);
                if (opensEditor(kind)) {
                    _ = self.beginEdit(cur, null);
                } else self.on_activate.call(self);
            },
            .space => if (plain and has and self.editorAt(cur) == .check) {
                _ = self.beginEdit(cur, null);
                ctx.handle();
            },
            .escape => if (plain and !self.selection.isSingleCell() and has) {
                self.setCurrentDir(cur, .edge);
                self.on_selection_change.call(self);
                ctx.handle();
            },
            else => {},
        }
    }

    /// Typing on a cell starts editing it with what was typed.
    fn typed(self: *DataGrid, ctx: *core.EventContext, cp: u21) void {
        if (cp < 0x20 or cp == 0x7f) return;
        const cur = self.current orelse return;
        switch (self.editorAt(cur)) {
            .text, .date, .time => {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch return;
                if (self.beginEdit(cur, buf[0..len])) ctx.handle();
            },
            .choice => if (cp != ' ') {
                if (self.beginEdit(cur, null)) ctx.handle();
            },
            else => {},
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(DataGrid);
        return .{
            .role = .grid,
            .grid = .{ .rows = self.rowCount(), .cols = self.columnCount() },
            .selection = true,
            .multiple = self.multi_select,
        };
    }

    // ------------------------------------------------------------ accessibility items
    // The header (with a column header per column), then a row per view row (group
    // headers included), each holding its cells. See `Item` for the numbering.

    const Item = struct {
        const Kind = enum(u2) { none, header, row, cell };
        kind: Kind,
        row: usize = 0,
        /// For the header: 0 is the header itself, c + 1 column c's header.
        col: usize = 0,

        const col_bits = 20;
        const row_bits = 62 - col_bits;

        fn decode(x: u64) Item {
            return .{
                .kind = @enumFromInt(@as(u2, @intCast(x >> 62))),
                .row = @intCast((x >> col_bits) & ((@as(u64, 1) << row_bits) - 1)),
                .col = @intCast(x & ((@as(u64, 1) << col_bits) - 1)),
            };
        }

        fn encode(it: Item) u64 {
            return (@as(u64, @intFromEnum(it.kind)) << 62) | (@as(u64, @intCast(it.row)) << col_bits) | @as(u64, @intCast(it.col));
        }

        const header: u64 = encode(.{ .kind = .header });
        fn colHeader(c: usize) u64 {
            return encode(.{ .kind = .header, .col = c + 1 });
        }
        fn ofRow(r: usize) u64 {
            return encode(.{ .kind = .row, .row = r });
        }
        fn ofCell(r: usize, c: usize) u64 {
            return encode(.{ .kind = .cell, .row = r, .col = c });
        }
    };

    const items_vt: core.a11y.Items = .{
        .navigate = itemNavigate,
        .exists = itemExists,
        .describe = itemDescribe,
        .rect = itemRect,
        .hit = itemHit,
        .act = itemAct,
        .focused = itemFocused,
        .cell = itemCell,
        .column_header = itemColumnHeader,
        .selection = itemSelection,
    };

    fn isGroupRow(self: *const DataGrid, r: usize) bool {
        return self.view.sourceRow(r) == null;
    }

    fn itemNavigate(w: *Widget, x: u64, d: core.a11y.Dir) ?u64 {
        const self = w.as(DataGrid);
        const n = self.rowCount();
        const m = self.columnCount();
        if (x == 0) return switch (d) {
            .first_child => Item.header,
            .last_child => if (n > 0) Item.ofRow(n - 1) else Item.header,
            else => null,
        };
        const it = Item.decode(x);
        switch (it.kind) {
            .none => return null,
            .header => if (it.col == 0) return switch (d) {
                .parent, .prev => if (d == .parent) 0 else null,
                .next => if (n > 0) Item.ofRow(0) else null,
                .first_child => if (m > 0) Item.colHeader(0) else null,
                .last_child => if (m > 0) Item.colHeader(m - 1) else null,
            } else {
                const c = it.col - 1;
                return switch (d) {
                    .parent => Item.header,
                    .next => if (c + 1 < m) Item.colHeader(c + 1) else null,
                    .prev => if (c > 0) Item.colHeader(c - 1) else null,
                    else => null,
                };
            },
            .row => {
                const has_cells = m > 0 and !self.isGroupRow(it.row);
                return switch (d) {
                    .parent => 0,
                    .next => if (it.row + 1 < n) Item.ofRow(it.row + 1) else null,
                    .prev => if (it.row > 0) Item.ofRow(it.row - 1) else Item.header,
                    .first_child => if (has_cells) Item.ofCell(it.row, 0) else null,
                    .last_child => if (has_cells) Item.ofCell(it.row, m - 1) else null,
                };
            },
            .cell => return switch (d) {
                .parent => Item.ofRow(it.row),
                .next => if (it.col + 1 < m) Item.ofCell(it.row, it.col + 1) else null,
                .prev => if (it.col > 0) Item.ofCell(it.row, it.col - 1) else null,
                else => null,
            },
        }
    }

    fn itemExists(w: *Widget, x: u64) bool {
        const self = w.as(DataGrid);
        const it = Item.decode(x);
        return switch (it.kind) {
            .none => false,
            .header => it.col <= self.columnCount(),
            .row => it.row < self.rowCount(),
            .cell => it.row < self.rowCount() and it.col < self.columnCount() and !self.isGroupRow(it.row),
        };
    }

    fn cellEditable(self: *const DataGrid, p: CellPos) bool {
        return !self.read_only and !self.isGroupRow(p.row) and self.editorAt(p) != .none;
    }

    fn itemDescribe(w: *Widget, x: u64) core.a11y.Info {
        const self = w.as(DataGrid);
        const it = Item.decode(x);
        switch (it.kind) {
            .none => return .{},
            .header => {
                if (it.col == 0) return .{ .role = .header };
                const c = it.col - 1;
                const col = &self.columns.items[c];
                return .{ .role = .column_header, .name = col.title, .invokable = col.sortable, .position = it.col, .set_size = self.columnCount() };
            },
            .row => {
                if (self.isGroupRow(it.row)) {
                    const gi = switch (self.view.entry(it.row)) {
                        .group => |g| g,
                        .row => unreachable,
                    };
                    const g = self.view.groups.items[gi];
                    const gf = self.view.group_field.?;
                    return .{
                        .role = .data_item,
                        .name = self.groupLabel(g, gf, self.columnOfField(gf), &self.a11y_buf),
                        .expand = if (g.expanded) .expanded else .collapsed,
                        .position = it.row + 1,
                        .set_size = self.rowCount(),
                    };
                }
                const name = if (self.columnCount() > 0) self.cellText(it.row, 0, self.a11y_buf[0 .. 2 * DataSource.scratch_len]) else "";
                return .{ .role = .data_item, .name = name, .position = it.row + 1, .set_size = self.rowCount() };
            },
            .cell => {
                const p: CellPos = .{ .row = it.row, .col = it.col };
                const text = self.cellText(it.row, it.col, self.a11y_buf[0 .. 2 * DataSource.scratch_len]);
                return .{
                    .role = .grid_cell,
                    .name = text,
                    .value = text,
                    .read_only = !self.cellEditable(p),
                    .cell = .{ .row = it.row, .col = it.col },
                    .selectable = true,
                    .selected = self.isSelected(it.row, it.col),
                };
            },
        }
    }

    fn itemRect(w: *Widget, x: u64) ?gfx.Rect {
        const self = w.as(DataGrid);
        const it = Item.decode(x);
        const r: gfx.Rect = switch (it.kind) {
            .none => return null,
            .header => blk: {
                const hr = self.headerRect();
                if (it.col == 0) break :blk hr;
                const c = it.col - 1;
                const clip: gfx.Rect = if (c < self.frozenCols()) .{ .x = self.body.x, .y = hr.y, .w = self.frozenW(), .h = hr.h } else .{ .x = self.body.x + self.frozenW(), .y = hr.y, .w = @max(0, self.body.w - self.frozenW()), .h = hr.h };
                break :blk (gfx.Rect{ .x = self.colX(c), .y = hr.y, .w = self.columns.items[c].width, .h = hr.h }).intersect(clip);
            },
            .row => blk: {
                const y = self.rowY(it.row);
                const clip_top = if (it.row < self.frozenRows()) self.body.y else self.body.y + self.frozenH();
                const row_r: gfx.Rect = .{ .x = self.body.x, .y = y, .w = @min(self.body.w, self.totalWidth()), .h = self.rowHeight() };
                break :blk row_r.intersect(.{ .x = self.body.x, .y = clip_top, .w = self.body.w, .h = @max(0, self.body.bottom() - clip_top) });
            },
            .cell => blk: {
                const p: CellPos = .{ .row = it.row, .col = it.col };
                break :blk self.cellRect(p).intersect(self.paneClip(p));
            },
        };
        return if (r.w <= 0 or r.h <= 0) null else r;
    }

    fn itemHit(w: *Widget, p: gfx.Point) ?u64 {
        const self = w.as(DataGrid);
        return switch (self.hitAt(p)) {
            .header, .edge => |c| Item.colHeader(c),
            .cell => |c| if (self.isGroupRow(c.row)) Item.ofRow(c.row) else Item.ofCell(c.row, c.col),
            else => null,
        };
    }

    fn itemAct(w: *Widget, _: *Ui, x: u64, a: core.a11y.Action) bool {
        const self = w.as(DataGrid);
        const it = Item.decode(x);
        switch (it.kind) {
            .none => return false,
            .header => {
                if (it.col == 0) return a == .scroll_into_view;
                const c = it.col - 1;
                switch (a) {
                    .invoke => {
                        if (!self.columns.items[c].sortable) return false;
                        self.sortClick(c, false);
                    },
                    .scroll_into_view => self.scrollToColumn(c),
                    else => return false,
                }
            },
            .row => switch (a) {
                .scroll_into_view => self.scrollToRow(it.row),
                .select, .focus => self.moveCurrent(.{ .row = it.row, .col = if (self.current) |cur| cur.col else 0 }),
                .expand, .collapse => {
                    if (!self.isGroupRow(it.row)) return false;
                    self.setGroupExpanded(it.row, a == .expand);
                },
                else => return false,
            },
            .cell => {
                const p: CellPos = .{ .row = it.row, .col = it.col };
                switch (a) {
                    .select, .focus => self.moveCurrent(p),
                    .add_to_selection => {
                        if (self.isSelected(p.row, p.col)) return true;
                        if (!self.multi_select) return false;
                        self.selectTo(p, .{ .ctrl = true });
                    },
                    .scroll_into_view => {
                        self.scrollToRow(p.row);
                        self.scrollToColumn(p.col);
                    },
                    .set_value => |s| {
                        if (!self.cellEditable(p)) return false;
                        if (self.isEditing()) self.cancelEdit();
                        if (!self.storeText(p, s, true)) return false;
                        if (self.base.ui) |ui| ui.a11yChanged(&self.base, x, .value);
                    },
                    else => return false,
                }
            },
        }
        return true;
    }

    fn itemFocused(w: *Widget) ?u64 {
        const self = w.as(DataGrid);
        const c = self.current orelse return null;
        return if (self.isGroupRow(c.row)) Item.ofRow(c.row) else Item.ofCell(c.row, c.col);
    }

    fn itemCell(w: *Widget, row: usize, col: usize) ?u64 {
        const self = w.as(DataGrid);
        if (row >= self.rowCount() or col >= self.columnCount()) return null;
        return if (self.isGroupRow(row)) Item.ofRow(row) else Item.ofCell(row, col);
    }

    fn itemColumnHeader(w: *Widget, col: usize) ?u64 {
        return if (col < w.as(DataGrid).columnCount()) Item.colHeader(col) else null;
    }

    fn itemSelection(w: *Widget, out: []u64) usize {
        const self = w.as(DataGrid);
        var total: usize = 0;
        for (self.selection.ranges.items) |r| {
            var row = r.top;
            while (row <= r.bottom) : (row += 1) {
                if (self.isGroupRow(row)) continue;
                var col = r.left;
                while (col <= r.right) : (col += 1) {
                    if (total < out.len) out[total] = Item.ofCell(row, col);
                    total += 1;
                }
                // Past what fits: count the rest without walking every row.
                if (total >= out.len) {
                    total += (r.bottom - row) * r.cols();
                    break;
                }
            }
        }
        return total;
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
