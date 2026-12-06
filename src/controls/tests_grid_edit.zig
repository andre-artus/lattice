//! Headless tests for DataGrid stage B (milestone 6): selection, clipboard text, editing
//! (text, check boxes, choice lists), paste, frozen panes and grouping.
//!
//! Layout: the grid fills a 600×400 window; cells start at (1, 33), rows are 32 tall.
//! Columns: Name 150 (x 1–151), Qty 100 (151–251), Done 80 (251–331), Status 120 (331–451).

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

const statuses = [_][]const u8{ "New", "Open", "Closed" };

/// 50 editable rows: "Item i", i * 10, i % 3 == 0, statuses[i % 3].
const Table = struct {
    const n = 50;
    names: [n][24]u8 = undefined,
    name_lens: [n]usize = undefined,
    qty: [n]?i64 = undefined,
    done: [n]bool = undefined,
    status: [n]usize = undefined,
    sets: usize = 0,

    fn init(self: *Table) void {
        for (0..n) |i| {
            const s = std.fmt.bufPrint(&self.names[i], "Item {d}", .{i}) catch unreachable;
            self.name_lens[i] = s.len;
            self.qty[i] = @intCast(i * 10);
            self.done[i] = i % 3 == 0;
            self.status[i] = i % 3;
        }
        self.sets = 0;
    }
    pub fn rowCount(_: *Table) usize {
        return n;
    }
    pub fn cell(self: *Table, row: usize, field: usize, _: []u8) dg.CellValue {
        return switch (field) {
            0 => .{ .text = self.names[row][0..self.name_lens[row]] },
            1 => if (self.qty[row]) |q| .{ .int = q } else .none,
            2 => .{ .boolean = self.done[row] },
            else => .{ .text = statuses[self.status[row]] },
        };
    }
    pub fn setCell(self: *Table, row: usize, field: usize, v: dg.CellValue) bool {
        switch (field) {
            0 => {
                if (v != .text or v.text.len > 24) return false;
                @memcpy(self.names[row][0..v.text.len], v.text);
                self.name_lens[row] = v.text.len;
            },
            1 => self.qty[row] = switch (v) {
                .int => |i| i,
                .none => null,
                else => return false,
            },
            2 => self.done[row] = v.boolean,
            else => {
                const s = if (v == .text) v.text else return false;
                const i = for (statuses, 0..) |st, i| {
                    if (std.mem.eql(u8, st, s)) break i;
                } else return false;
                self.status[row] = i;
            },
        }
        self.sets += 1;
        return true;
    }
};

const columns = [_]dg.Column{
    .{ .title = "Name", .field = 0, .width = 150 },
    .{ .title = "Qty", .field = 1, .width = 100 },
    .{ .title = "Done", .field = 2, .width = 80 },
    .{ .title = "Status", .field = 3, .width = 120, .editor = .choice, .choices = &statuses },
};

const Log = struct {
    changed: u32 = 0,
    selections: u32 = 0,
    fn cells(self: *Log, _: *dg.DataGrid) void {
        self.changed += 1;
    }
    fn selection(self: *Log, _: *dg.DataGrid) void {
        self.selections += 1;
    }
};

const Fixture = struct {
    platform: platform.Platform = undefined,
    ui: *Ui = undefined,
    table: Table = .{},
    grid: *dg.DataGrid = undefined,
    log: Log = .{},

    fn init(self: *Fixture) !void {
        if (platform.backend != .headless) return error.SkipZigTest;
        self.table.init();
        try self.platform.init(gpa, std.testing.io, .{});
        errdefer self.platform.deinit();
        self.ui = try Ui.create(gpa, &self.platform, .{ .window = .{ .width = 600, .height = 400 }, .theme_mode = .light });
        errdefer self.ui.destroy();
        self.grid = try dg.DataGrid.create(gpa, .{
            .source = .of(Table, &self.table),
            .columns = &columns,
            .on_cells_changed = .of(Log, &self.log, Log.cells),
            .on_selection_change = .of(Log, &self.log, Log.selection),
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
    fn clickMods(self: *Fixture, x: f32, y: f32, mods: platform.Mods, clicks: u8) void {
        self.move(x, y);
        self.window().inject(.{ .pointer_down = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = mods, .clicks = clicks } });
        self.window().inject(.{ .pointer_up = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = mods } });
        self.ui.layoutIfNeeded();
    }
    /// Clicks the middle of cell (row, col) while unscrolled.
    fn clickCell(self: *Fixture, row: usize, col: usize, mods: platform.Mods) void {
        self.clickMods(cellX(col), 33 + @as(f32, @floatFromInt(row)) * 32 + 16, mods, 1);
    }
    fn cellX(col: usize) f32 {
        const lefts = [_]f32{ 1, 151, 251, 331, 451 };
        return (lefts[col] + lefts[col + 1]) / 2;
    }
    fn press(self: *Fixture, key: platform.Key, mods: platform.Mods) void {
        self.window().inject(.{ .key_down = .{ .key = key, .mods = mods } });
        self.window().inject(.{ .key_up = .{ .key = key, .mods = mods } });
        self.ui.layoutIfNeeded();
    }
    fn typeText(self: *Fixture, s: []const u8) void {
        for (s) |ch| self.window().inject(.{ .text = ch });
        self.ui.layoutIfNeeded();
    }
    fn text(self: *Fixture, row: usize, col: usize) []const u8 {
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
    fn copied(self: *Fixture) ![]u8 {
        return (try self.grid.selectionText(gpa)).?;
    }
};

test "selection: click, shift, ctrl, keys, select all, copy" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const g = f.grid;

    f.clickCell(1, 0, .{});
    try expect(g.selection.isSingleCell());
    f.clickCell(3, 1, .{ .shift = true });
    try expectEqual(dg.Range{ .top = 1, .left = 0, .bottom = 3, .right = 1 }, g.selection.bounds().?);
    try expectEqual(dg.CellPos{ .row = 3, .col = 1 }, g.currentCell().?);
    try expect(g.isSelected(2, 1) and !g.isSelected(4, 0));

    const block = try f.copied();
    defer gpa.free(block);
    try expectEqualStrings("Item 1\t10\r\nItem 2\t20\r\nItem 3\t30\r\n", block);

    // Ctrl+click adds a cell; the copy spans both with blanks between.
    f.clickCell(5, 2, .{ .ctrl = true });
    try expectEqual(@as(usize, 2), g.selection.ranges.items.len);
    try expect(g.isSelected(5, 2) and g.isSelected(2, 0));
    const sparse = try f.copied();
    defer gpa.free(sparse);
    try expect(std.mem.startsWith(u8, sparse, "Item 1\t10\t\r\n"));
    try expect(std.mem.endsWith(u8, sparse, "\r\n\t\tNo\r\n"));

    // Shift+arrows stretch from the anchor (the Ctrl-clicked cell).
    f.press(.down, .{ .shift = true });
    f.press(.right, .{ .shift = true });
    try expectEqual(dg.Range{ .top = 5, .left = 2, .bottom = 6, .right = 3 }, g.selection.ranges.items[1]);
    // A plain arrow collapses to one cell.
    f.press(.up, .{});
    try expect(g.selection.isSingleCell());
    try expectEqual(dg.CellPos{ .row = 5, .col = 3 }, g.currentCell().?);

    f.press(.a, .{ .ctrl = true });
    try expectEqual(dg.Range{ .top = 0, .left = 0, .bottom = 49, .right = 3 }, g.selection.bounds().?);
    try f.window().paint();
    f.press(.escape, .{});
    try expect(g.selection.isSingleCell());

    // Dragging selects a rectangle.
    f.move(Fixture.cellX(0), 33 + 16);
    f.window().inject(.{ .pointer_down = .{ .pos = .{ .x = Fixture.cellX(0), .y = 33 + 16 }, .button = .left, .mods = .{} } });
    f.move(Fixture.cellX(2), 33 + 2 * 32 + 16);
    f.window().inject(.{ .pointer_up = .{ .pos = .{ .x = Fixture.cellX(2), .y = 33 + 2 * 32 + 16 }, .button = .left, .mods = .{} } });
    try expectEqual(dg.Range{ .top = 0, .left = 0, .bottom = 2, .right = 2 }, g.selection.bounds().?);
    try expect(f.log.selections > 5);
}

test "text editing: F2, typing, Enter, Tab, Escape, invalid values, click away" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const g = f.grid;

    // F2 opens the editor with the value; Enter stores it and moves down.
    f.clickCell(2, 1, .{});
    f.press(.f2, .{});
    try expect(g.isEditing());
    try expect(f.ui.focused == &g.editor.base);
    try expectEqualStrings("20", g.editor.text());
    f.typeText("5");
    f.press(.enter, .{});
    try expect(!g.isEditing());
    try expectEqual(@as(?i64, 205), f.table.qty[2]);
    try expectEqual(dg.CellPos{ .row = 3, .col = 1 }, g.currentCell().?);
    try expect(f.ui.focused == g.widget());
    try expectEqual(@as(u32, 1), f.log.changed);
    try expect(try f.painted("205"));

    // Typing starts an edit that replaces the value; Tab stores it and moves right.
    f.typeText("1,234");
    try expect(g.isEditing());
    try expectEqualStrings("1,234", g.editor.text());
    f.press(.tab, .{});
    try expectEqual(@as(?i64, 1234), f.table.qty[3]);
    try expectEqual(dg.CellPos{ .row = 3, .col = 2 }, g.currentCell().?);

    // Escape cancels.
    f.press(.left, .{});
    f.typeText("99");
    f.press(.escape, .{});
    try expect(!g.isEditing());
    try expectEqual(@as(?i64, 1234), f.table.qty[3]);

    // Not a number: the editor stays open.
    f.typeText("abc");
    f.press(.enter, .{});
    try expect(g.isEditing());
    try expectEqual(@as(?i64, 1234), f.table.qty[3]);
    // Clicking another cell with an invalid value drops the edit.
    f.clickCell(0, 0, .{});
    try expect(!g.isEditing());
    try expectEqual(@as(?i64, 1234), f.table.qty[3]);

    // Double-click edits text; clicking elsewhere commits.
    f.clickMods(Fixture.cellX(0), 33 + 16, .{}, 2);
    try expect(g.isEditing());
    try expectEqualStrings("Item 0", g.editor.text());
    f.typeText("!");
    f.clickCell(4, 0, .{});
    try expect(!g.isEditing());
    try expectEqualStrings("Item 0!", f.text(0, 0));
    try expectEqual(dg.CellPos{ .row = 4, .col = 0 }, g.currentCell().?);

    // Emptying a number stores "none".
    f.clickCell(4, 1, .{});
    f.press(.enter, .{});
    f.press(.backspace, .{});
    f.press(.backspace, .{});
    f.press(.enter, .{});
    try expectEqual(@as(?i64, null), f.table.qty[4]);

    // Read-only grids don't edit.
    g.read_only = true;
    f.press(.f2, .{});
    try expect(!g.isEditing());
}

test "check boxes and choice lists" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const g = f.grid;

    // Done (row 1) is false: Space toggles it, a click on the box toggles it back.
    f.clickMods(258, 33 + 32 + 16, .{}, 1); // beside the box
    try expect(!f.table.done[1]);
    try expectEqual(dg.Editor.check, g.editorAt(.{ .row = 1, .col = 2 }));
    f.press(.space, .{});
    try expect(f.table.done[1]);
    f.clickCell(1, 2, .{});
    try expect(!f.table.done[1]);
    try expect(!g.isEditing());
    try f.window().paint();

    // Status edits through the list: picking an item stores it.
    f.clickCell(1, 3, .{});
    f.press(.enter, .{});
    try expect(g.isEditing());
    try expect(g.chooser.isOpen());
    try expectEqual(@as(?usize, 1), g.chooser.selectedIndex());
    g.chooser.setSelected(2);
    g.chooser.on_change.call(g.chooser);
    try expect(!g.isEditing());
    try expectEqual(@as(usize, 2), f.table.status[1]);
    try expectEqualStrings("Closed", f.text(1, 3));
    try expect(!g.chooser.isOpen());

    // Escape closes the list without a change.
    f.press(.f2, .{});
    try expect(g.isEditing());
    f.press(.escape, .{});
    try expect(!g.isEditing());
    try expectEqual(@as(usize, 2), f.table.status[1]);
    try expectEqual(@as(u32, 3), f.log.changed);
}

test "paste a block, fill a selection, skip what doesn't fit" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const g = f.grid;

    f.clickCell(2, 0, .{});
    const n = g.pasteText("Apple\t7\r\nPear\tx\r\nPlum\t9\textra\tOpen\tbeyond\r\n");
    // Apple, 7, Pear, Plum, 9, "extra" → Done (invalid, skipped), Open; "beyond" is past the last column.
    try expectEqual(@as(usize, 6), n);
    try expectEqualStrings("Apple", f.text(2, 0));
    try expectEqual(@as(?i64, 7), f.table.qty[2]);
    try expectEqual(@as(?i64, 30), f.table.qty[3]); // "x" isn't a number
    try expectEqualStrings("Plum", f.text(4, 0));
    try expectEqualStrings("Open", f.text(4, 3));
    try expectEqual(dg.Range{ .top = 2, .left = 0, .bottom = 4, .right = 3 }, g.selection.bounds().?);
    try expectEqual(@as(u32, 1), f.log.changed);

    // One value fills the selection.
    f.clickCell(0, 1, .{});
    f.clickCell(1, 1, .{ .shift = true });
    try expectEqual(@as(usize, 2), g.pasteText("42\r\n"));
    try expectEqual(@as(?i64, 42), f.table.qty[0]);
    try expectEqual(@as(?i64, 42), f.table.qty[1]);

    // Copy and paste back round-trips the text.
    const copied = try f.copied();
    defer gpa.free(copied);
    f.clickCell(6, 1, .{});
    try expectEqual(@as(usize, 2), g.pasteText(copied));
    try expectEqual(@as(?i64, 42), f.table.qty[7]);
}

test "frozen rows and columns stay while the rest scrolls" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const g = f.grid;

    g.setColumnWidth(0, 400);
    g.setFrozen(1, 1);
    f.ui.layoutIfNeeded();
    // Columns: Name 400 (frozen), Qty 100, Done 80, Status 120 → 700 wide; body 586.
    try expectEqual(@as(f32, 700 - 586), g.hbar.maxValue());
    g.setOffsetX(100);
    g.setOffsetY(32 * 10);
    f.ui.layoutIfNeeded();

    // The frozen name column and first row didn't move.
    try expect(try f.painted("Item 0"));
    try expect(try f.painted("Item 11"));
    try expect(!try f.painted("Item 5"));
    // Clicks: x 200 is still Name; x 451 (400 + 100 - 50 + 1) is Done; y 33 + 16 is row 0;
    // y 33 + 32 + 16 is row 11.
    f.clickMods(200, 33 + 32 + 16, .{}, 1);
    try expectEqual(dg.CellPos{ .row = 11, .col = 0 }, g.currentCell().?);
    f.clickMods(461, 33 + 16, .{}, 1);
    try expectEqual(dg.CellPos{ .row = 0, .col = 2 }, g.currentCell().?);

    // Moving to Qty (scrolled under the frozen column) brings it back into view.
    f.press(.left, .{});
    try expectEqual(@as(f32, 0), g.offset_x);
    // Ctrl+End then Ctrl+Home: frozen rows stay put, the scrolled ones return.
    f.press(.end, .{ .ctrl = true });
    try expectEqual(@as(f64, 49 * 32 - (354 - 32)), g.offset_y); // the horizontal bar takes 12
    f.press(.home, .{ .ctrl = true });
    try expectEqual(@as(f64, 0), g.offset_y);
}

test "grouping: header rows, collapse, expand, current row kept" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const g = f.grid;

    // Current: row 4 ("Item 4", status Open).
    f.clickCell(4, 0, .{});
    g.setGroupBy(3); // by Status: Closed (16), New (17), Open (17)
    f.ui.layoutIfNeeded();
    try expectEqual(@as(usize, 3 + 50), g.rowCount());
    try expect(g.groupAt(0) != null);
    try expectEqualStrings("", f.text(0, 0));
    // The grid scrolled to the current row, under the Open header.
    try expect(try f.painted("Status: Open"));
    try expect(try f.painted("17 rows"));
    // "Item 4" is the second row of Open (after the headers of Closed and New and their rows).
    const open = 2 + 16 + 17;
    try expectEqual(@as(usize, open), g.view.groups.items[2].view_row);
    try expectEqual(dg.CellPos{ .row = open + 2, .col = 0 }, g.currentCell().?);
    try expectEqualStrings("Item 4", f.text(open + 2, 0));

    // Collapse Closed from its header with Left; the current cell follows "Item 4".
    g.setCurrent(.{ .row = 0, .col = 0 });
    f.press(.left, .{});
    try expect(!g.groupAt(0).?.expanded);
    try expectEqual(@as(usize, 3 + 34), g.rowCount());
    try expectEqualStrings("Item 0", f.text(2, 0)); // New's first row
    // Right expands; a click on the chevron collapses again.
    f.press(.right, .{});
    try expectEqual(@as(usize, 53), g.rowCount());
    f.clickMods(10, 33 + 16, .{}, 1);
    try expectEqual(@as(usize, 37), g.rowCount());
    // Double-click on a header toggles too.
    f.clickMods(200, 33 + 16, .{}, 2);
    try expectEqual(@as(usize, 53), g.rowCount());

    // Copy skips header rows; editing them does nothing.
    f.clickCell(0, 0, .{});
    f.clickCell(2, 1, .{ .shift = true });
    const t = try f.copied();
    defer gpa.free(t);
    try expectEqual(@as(usize, 2), std.mem.count(u8, t, "\r\n"));
    f.clickCell(0, 0, .{});
    f.press(.f2, .{});
    try expect(!g.isEditing());

    // Sorting within groups keeps them; ungrouping restores plain rows.
    try g.sortBy(1, .descending);
    try expectEqual(@as(usize, 53), g.rowCount());
    try expectEqualStrings("Item 47", f.text(1, 0)); // Closed: 2, 5, ... 47 descending by qty
    g.setAllGroupsExpanded(false);
    try expectEqual(@as(usize, 3), g.rowCount());
    g.setGroupBy(null);
    try expectEqual(@as(usize, 50), g.rowCount());
}
