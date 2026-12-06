//! Headless tests for the DataGrid (milestone 5): virtualized paint over a million rows,
//! header sorting, resizing, autofit, column moves, the current cell and scrolling.
//!
//! Layout used throughout: the grid fills a 600×400 window; its border is 1 DIP, the header
//! 32 tall, rows 32. Cells start at (1, 33); columns are Name 150, Value 100, Score 100,
//! Flag 80.

const std = @import("std");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const controls = @import("root.zig");
const dg = controls.datagrid;
const Ui = core.Ui;

const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expect = std.testing.expect;

/// Row r: "Item r", (r * 7919) % count, r / 4, r odd.
const Rows = struct {
    count: usize,
    cells_read: usize = 0,

    pub fn rowCount(self: *Rows) usize {
        return self.count;
    }
    pub fn cell(self: *Rows, row: usize, field: usize, scratch: []u8) dg.CellValue {
        self.cells_read += 1;
        return switch (field) {
            0 => .{ .text = std.fmt.bufPrint(scratch, "Item {d}", .{row}) catch "" },
            1 => .{ .int = @intCast((row * 7919) % self.count) },
            2 => .{ .float = @as(f64, @floatFromInt(row)) / 4 },
            else => .{ .boolean = row % 2 == 1 },
        };
    }
};

const columns = [_]dg.Column{
    .{ .title = "Name", .field = 0, .width = 150 },
    .{ .title = "Value", .field = 1, .width = 100 },
    .{ .title = "Score", .field = 2, .width = 100, .format = .{ .decimals = 2 } },
    .{ .title = "Flag", .field = 3, .width = 80 },
};

const Log = struct {
    sorts: u32 = 0,
    moves: u32 = 0,
    columns: u32 = 0,
    activates: u32 = 0,
    fn sort(self: *Log, _: *dg.DataGrid) void {
        self.sorts += 1;
    }
    fn move(self: *Log, _: *dg.DataGrid) void {
        self.moves += 1;
    }
    fn cols(self: *Log, _: *dg.DataGrid) void {
        self.columns += 1;
    }
    fn activate(self: *Log, _: *dg.DataGrid) void {
        self.activates += 1;
    }
};

const Fixture = struct {
    platform: platform.Platform = undefined,
    ui: *Ui = undefined,
    rows: Rows = undefined,
    grid: *dg.DataGrid = undefined,
    log: Log = .{},

    fn init(self: *Fixture, count: usize) !void {
        if (platform.backend != .headless) return error.SkipZigTest;
        self.rows = .{ .count = count };
        self.log = .{};
        try self.platform.init(gpa, std.testing.io, .{});
        errdefer self.platform.deinit();
        self.ui = try Ui.create(gpa, &self.platform, .{ .window = .{ .width = 600, .height = 400 }, .theme_mode = .light });
        errdefer self.ui.destroy();
        self.grid = try dg.DataGrid.create(gpa, .{
            .source = .of(Rows, &self.rows),
            .columns = &columns,
            .on_sort = .of(Log, &self.log, Log.sort),
            .on_current_change = .of(Log, &self.log, Log.move),
            .on_columns_changed = .of(Log, &self.log, Log.cols),
            .on_activate = .of(Log, &self.log, Log.activate),
        });
        self.ui.setRoot(self.grid.widget());
        self.ui.layoutIfNeeded();
    }
    fn deinit(self: *Fixture) void {
        self.ui.destroy();
        self.platform.deinit();
    }
    fn window(self: *Fixture) *platform.Window {
        return self.ui.window.?;
    }
    fn move(self: *Fixture, x: f32, y: f32) void {
        self.window().inject(.{ .pointer_move = .{ .pos = .{ .x = x, .y = y }, .mods = .{}, .buttons = .{} } });
    }
    fn down(self: *Fixture, x: f32, y: f32, mods: platform.Mods, clicks: u8) void {
        self.move(x, y);
        self.window().inject(.{ .pointer_down = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = mods, .clicks = clicks } });
    }
    fn up(self: *Fixture, x: f32, y: f32) void {
        self.window().inject(.{ .pointer_up = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = .{} } });
    }
    fn click(self: *Fixture, x: f32, y: f32, mods: platform.Mods) void {
        self.down(x, y, mods, 1);
        self.up(x, y);
        self.ui.layoutIfNeeded();
    }
    fn press(self: *Fixture, key: platform.Key, mods: platform.Mods) void {
        self.window().inject(.{ .key_down = .{ .key = key, .mods = mods } });
        self.window().inject(.{ .key_up = .{ .key = key, .mods = mods } });
        self.ui.layoutIfNeeded();
    }
    fn wheel(self: *Fixture, dy: f32, mods: platform.Mods) void {
        self.window().inject(.{ .wheel = .{ .pos = .{ .x = 200, .y = 200 }, .delta = .{ .x = 0, .y = dy }, .mods = mods } });
    }
    /// Header centre of display column i (with the current widths, unscrolled).
    fn headerX(self: *Fixture, i: usize) f32 {
        var x: f32 = 1;
        for (self.grid.columns.items[0..i]) |c| x += c.width;
        return x + self.grid.columns.items[i].width / 2;
    }
    fn cellText(self: *Fixture, row: usize, col: usize) []const u8 {
        const S = struct {
            var buf: [512]u8 = undefined;
        };
        return self.grid.cellText(row, col, &S.buf);
    }
    fn painted(self: *Fixture, s: []const u8) !bool {
        try self.window().paint();
        for (self.window().last_frame.items) |cmd| {
            if (cmd == .text and std.mem.eql(u8, cmd.text.text, s)) return true;
        }
        return false;
    }
};

test "a million rows: only visible cells are read and drawn" {
    var f: Fixture = .{};
    try f.init(1_000_000);
    defer f.deinit();
    const g = f.grid;
    try expectEqual(@as(usize, 1_000_000), g.rowCount());
    try expectEqual(@as(f32, 586), g.body.w); // room for the vertical bar
    try expectEqual(@as(f32, 366), g.body.h);

    f.rows.cells_read = 0;
    try expect(try f.painted("Item 0"));
    try expect(try f.painted("Name"));
    try expect(!try f.painted("Item 20"));
    // 12 visible rows × 4 columns (plus the header's alignment samples).
    try expect(f.rows.cells_read < 100);
    try expect(g.cache.count() <= 12 * 4);

    // A repaint reuses the cached layouts.
    f.rows.cells_read = 0;
    try f.window().paint();
    try expect(f.rows.cells_read < 10);

    // Ctrl+End: the last row, exactly at the bottom.
    f.click(200, 33 + 16, .{});
    f.press(.end, .{ .ctrl = true });
    try expectEqual(dg.CellPos{ .row = 999_999, .col = 3 }, g.currentCell().?);
    try expectEqual(@as(f64, 1_000_000 * 32 - 366), g.offset_y);
    try expect(try f.painted("Item 999999"));
    try expect(g.cache.count() < 400);
    f.press(.home, .{ .ctrl = true });
    try expectEqual(@as(f64, 0), g.offset_y);
    try expectEqualStrings("0.25", f.cellText(1, 2));
    try expectEqualStrings("Yes", f.cellText(1, 3));
}

test "header clicks sort; shift adds keys; the current row follows" {
    var f: Fixture = .{};
    try f.init(1000);
    defer f.deinit();
    const g = f.grid;

    // Current: source row 5 (value 5 * 7919 % 1000 = 595).
    f.click(f.headerX(0), 33 + 5 * 32 + 16, .{});
    try expectEqual(@as(usize, 5), g.currentCell().?.row);

    f.click(f.headerX(1), 17, .{});
    try expectEqual(@as(u32, 1), f.log.sorts);
    try expectEqual(@as(usize, 1), g.sortKeys().len);
    try expectEqual(dg.SortDirection.ascending, g.sortKeys()[0].direction);
    try expectEqualStrings("0", f.cellText(0, 1));
    try expectEqualStrings("1", f.cellText(1, 1));
    try expectEqual(@as(usize, 595), g.currentCell().?.row);
    try expectEqualStrings("Item 5", f.cellText(595, 0));
    // The current row was scrolled into view.
    try expect(g.offset_y <= 595 * 32 and g.offset_y + g.body.h >= 596 * 32);

    f.click(f.headerX(1), 17, .{});
    try expectEqual(dg.SortDirection.descending, g.sortKeys()[0].direction);
    try expectEqualStrings("999", f.cellText(0, 1));

    // Shift+click Flag: sorted by value desc, then flag.
    f.click(f.headerX(3), 17, .{ .shift = true });
    try expectEqual(@as(usize, 2), g.sortKeys().len);
    try expectEqual(@as(usize, 3), g.sortKeys()[1].field);

    // A plain click elsewhere replaces both keys; a third click on it clears the sort.
    f.click(f.headerX(0), 17, .{});
    try expectEqual(@as(usize, 1), g.sortKeys().len);
    f.click(f.headerX(0), 17, .{});
    f.click(f.headerX(0), 17, .{});
    try expectEqual(@as(usize, 0), g.sortKeys().len);
    try expectEqualStrings("Item 7", f.cellText(7, 0));
    try expectEqual(@as(usize, 5), g.currentCell().?.row);

    // Unsortable columns ignore clicks.
    g.column(3).sortable = false;
    f.click(f.headerX(3), 17, .{});
    try expectEqual(@as(usize, 0), g.sortKeys().len);
}

test "drag a header edge to resize; double-click it to fit" {
    var f: Fixture = .{};
    try f.init(100);
    defer f.deinit();
    const g = f.grid;

    f.move(151, 17);
    try expectEqual(@as(?platform.Cursor, .resize_ew), g.base.cursor);
    f.move(120, 17);
    try expectEqual(@as(?platform.Cursor, null), g.base.cursor);

    f.down(152, 17, .{}, 1);
    f.move(242, 17);
    f.ui.layoutIfNeeded();
    try expectEqual(@as(f32, 240), g.columns.items[0].width);
    f.move(-100, 17);
    try expectEqual(@as(f32, 36), g.columns.items[0].width); // min_width
    f.move(242, 17);
    f.up(242, 17);
    try expectEqual(@as(u32, 1), f.log.columns);
    try expectEqual(@as(usize, 0), g.sortKeys().len); // not a click
    f.ui.layoutIfNeeded();

    // Autofit "Value": widest cell is 2 digits (14) vs the title "Value" plus the indicator.
    const edge: f32 = 1 + 240 + 100;
    f.down(edge, 17, .{}, 1);
    f.up(edge, 17);
    f.down(edge, 17, .{}, 2);
    f.up(edge, 17);
    f.ui.layoutIfNeeded();
    try expectEqual(@as(u32, 3), f.log.columns);
    const fit = g.columns.items[1].width;
    try expect(fit < 100 and fit > 40);
}

test "drag a header to move the column" {
    var f: Fixture = .{};
    try f.init(100);
    defer f.deinit();
    const g = f.grid;

    // Current cell in "Name"; it moves with its column.
    f.click(f.headerX(0), 33 + 16, .{});
    f.down(f.headerX(0), 17, .{}, 1);
    f.move(f.headerX(0) + 2, 17);
    try expect(g.drag == .press);
    f.move(420, 17);
    try expect(g.drag == .reorder);
    try expectEqual(@as(usize, 4), g.drag.reorder.target);
    try f.window().paint(); // the ghost header and the drop line
    f.up(420, 17);
    f.ui.layoutIfNeeded();
    try expectEqual(@as(usize, 0), g.sortKeys().len);
    try expectEqualStrings("Value", g.columns.items[0].title);
    try expectEqualStrings("Name", g.columns.items[3].title);
    try expectEqual(@as(usize, 3), g.currentCell().?.col);
    try expectEqual(@as(u32, 1), f.log.columns);
    try expectEqualStrings("Item 0", f.cellText(0, 3));

    // And back to the front.
    g.moveColumn(3, 0);
    try expectEqualStrings("Name", g.columns.items[0].title);
    try expectEqual(@as(usize, 0), g.currentCell().?.col);
}

test "keyboard moves the current cell and scrolls" {
    var f: Fixture = .{};
    try f.init(1000);
    defer f.deinit();
    const g = f.grid;

    g.base.flags.focusable = true;
    f.ui.setFocus(g.widget());
    f.press(.down, .{});
    try expectEqual(dg.CellPos{ .row = 0, .col = 0 }, g.currentCell().?);
    f.press(.down, .{});
    f.press(.right, .{});
    try expectEqual(dg.CellPos{ .row = 1, .col = 1 }, g.currentCell().?);
    f.press(.end, .{});
    try expectEqual(@as(usize, 3), g.currentCell().?.col);
    f.press(.home, .{});
    try expectEqual(@as(usize, 0), g.currentCell().?.col);
    f.press(.left, .{});
    try expectEqual(@as(usize, 0), g.currentCell().?.col);

    // 366 / 32 = 11 full rows; a page is 10.
    f.press(.page_down, .{});
    try expectEqual(@as(usize, 11), g.currentCell().?.row);
    try expectEqual(@as(f64, 12 * 32 - 366), g.offset_y);
    f.press(.page_up, .{});
    try expectEqual(@as(usize, 1), g.currentCell().?.row);
    f.press(.down, .{ .ctrl = true });
    try expectEqual(@as(usize, 999), g.currentCell().?.row);
    f.press(.up, .{ .ctrl = true });
    try expectEqual(@as(usize, 0), g.currentCell().?.row);
    try expectEqual(@as(f64, 0), g.offset_y);

    f.press(.enter, .{});
    try expectEqual(@as(u32, 1), f.log.activates);
    try expect(f.log.moves >= 8);
}

test "wheel scrolling, horizontal scrolling and shrinking data" {
    var f: Fixture = .{};
    try f.init(1000);
    defer f.deinit();
    const g = f.grid;

    f.wheel(-1, .{});
    try expectEqual(@as(f64, 96), g.offset_y);
    f.wheel(5, .{});
    try expectEqual(@as(f64, 0), g.offset_y);

    // Wider columns than the view: Shift+wheel scrolls sideways.
    g.setColumnWidth(0, 500);
    f.ui.layoutIfNeeded();
    try expectEqual(@as(f32, 354), g.body.h); // room for the horizontal bar
    f.wheel(-1, .{ .shift = true });
    try expectEqual(@as(f32, 96), g.offset_x);
    // A click on the Score header (shifted by the scroll) sorts by it.
    f.click(1 + 650 - 96, 17, .{});
    try expectEqual(@as(usize, 2), g.sortKeys()[0].field);

    // Moving to the last column scrolls it into view.
    g.setCurrent(.{ .row = 0, .col = 3 });
    f.ui.layoutIfNeeded();
    try expectEqual(@as(f32, 780 - 586), g.offset_x);

    // Fewer rows: the current cell and the offset are clamped.
    g.setCurrent(.{ .row = 900, .col = 0 });
    f.ui.layoutIfNeeded();
    f.rows.count = 10;
    g.dataChanged();
    f.ui.layoutIfNeeded();
    try expectEqual(@as(usize, 9), g.currentCell().?.row);
    try expectEqual(@as(f64, 0), g.offset_y);
    try expect(try f.painted("Item 9"));

    f.rows.count = 0;
    g.dataChanged();
    f.ui.layoutIfNeeded();
    try expectEqual(@as(?dg.CellPos, null), g.currentCell());
    try f.window().paint();
}
