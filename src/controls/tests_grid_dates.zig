//! Headless tests for date and time cells in the DataGrid: display in the user's locale,
//! the date and time editors (typing, the calendar and the time list), empty cells, sorting
//! and paste. The headless platform says it's 2026-09-05 10:30 with ISO formats.
//!
//! Layout: the grid fills a 600×400 window; cells start at (1, 33), rows are 32 tall.
//! Columns: Name 150 (x 1–151), Due 140 (151–291), Start 120 (291–411).

const std = @import("std");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const controls = @import("root.zig");
const datetime = @import("../datetime.zig");
const dg = controls.datagrid;
const Ui = core.Ui;
const Date = datetime.Date;
const Time = datetime.Time;

const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expect = std.testing.expect;

fn d(y: i32, m: u8, day: u8) Date {
    return .{ .year = y, .month = m, .day = day };
}
fn tm(h: u8, m: u8) Time {
    return .{ .hour = h, .minute = m };
}

/// 20 rows: "Task i", due 2026-09-01 + 3i days (every fifth empty), start 08:00 + 25i min.
const Table = struct {
    const n = 20;
    due: [n]?Date = undefined,
    start: [n]Time = undefined,
    names: [n][12]u8 = undefined,
    name_lens: [n]usize = undefined,

    fn init(self: *Table) void {
        for (0..n) |i| {
            self.due[i] = if (i % 5 == 4) null else d(2026, 9, 1).addDays(@intCast(3 * i));
            self.start[i] = Time.fromMinutes(@intCast(8 * 60 + 25 * i));
            const s = std.fmt.bufPrint(&self.names[i], "Task {d}", .{i}) catch unreachable;
            self.name_lens[i] = s.len;
        }
    }
    pub fn rowCount(_: *Table) usize {
        return n;
    }
    pub fn cell(self: *Table, row: usize, field: usize, _: []u8) dg.CellValue {
        return switch (field) {
            0 => .{ .text = self.names[row][0..self.name_lens[row]] },
            1 => if (self.due[row]) |v| .{ .date = v } else .none,
            else => .{ .time = self.start[row] },
        };
    }
    pub fn setCell(self: *Table, row: usize, field: usize, v: dg.CellValue) bool {
        switch (field) {
            1 => self.due[row] = switch (v) {
                .date => |x| x,
                .none => null,
                else => return false,
            },
            2 => self.start[row] = if (v == .time) v.time else return false,
            else => return false,
        }
        return true;
    }
};

const columns = [_]dg.Column{
    .{ .title = "Name", .field = 0, .width = 150, .editor = .none },
    // Some due dates are empty, so the column says it holds dates.
    .{ .title = "Due", .field = 1, .width = 140, .editor = .date },
    .{ .title = "Start", .field = 2, .width = 120, .time_step = 15 },
};

const Fixture = struct {
    platform: platform.Platform = undefined,
    ui: *Ui = undefined,
    table: Table = .{},
    grid: *dg.DataGrid = undefined,
    changed: u32 = 0,

    fn onChanged(self: *Fixture, _: *dg.DataGrid) void {
        self.changed += 1;
    }

    fn init(self: *Fixture, loc: datetime.Locale) !void {
        if (platform.backend != .headless) return error.SkipZigTest;
        self.table.init();
        try self.platform.init(gpa, std.testing.io, .{});
        errdefer self.platform.deinit();
        self.platform.test_locale = loc;
        self.ui = try Ui.create(gpa, &self.platform, .{ .window = .{ .width = 600, .height = 400 }, .theme_mode = .light });
        errdefer self.ui.destroy();
        self.grid = try dg.DataGrid.create(gpa, .{
            .source = .of(Table, &self.table),
            .columns = &columns,
            .on_cells_changed = .of(Fixture, self, onChanged),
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
    fn click(self: *Fixture, x: f32, y: f32) void {
        const win = self.window();
        win.inject(.{ .pointer_move = .{ .pos = .{ .x = x, .y = y }, .mods = .{}, .buttons = .{} } });
        win.inject(.{ .pointer_down = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = .{}, .clicks = 1 } });
        win.inject(.{ .pointer_up = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = .{} } });
        self.ui.layoutIfNeeded();
    }
    fn clickCell(self: *Fixture, row: usize, col: usize) void {
        const mids = [_]f32{ 76, 221, 351 };
        self.click(mids[col], 33 + @as(f32, @floatFromInt(row)) * 32 + 16);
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
    /// Replaces the open editor's text with `s`.
    fn retype(self: *Fixture, s: []const u8) void {
        self.press(.a, .{ .ctrl = true });
        self.press(.delete, .{});
        self.typeText(s);
    }
    fn text(self: *Fixture, row: usize, col: usize) []const u8 {
        const S = struct {
            var buf: [512]u8 = undefined;
        };
        return self.grid.cellText(row, col, &S.buf);
    }
};

test "date and time cells show in the locale and pick their editors" {
    var f: Fixture = .{};
    try f.init(.iso);
    defer f.deinit();
    const g = f.grid;
    try expectEqualStrings("2026-09-04", f.text(1, 1));
    try expectEqualStrings("", f.text(4, 1));
    try expectEqualStrings("08:25", f.text(1, 2));
    try expectEqual(dg.Editor.date, g.editorAt(.{ .row = 4, .col = 1 }));
    try expectEqual(dg.Editor.time, g.editorAt(.{ .row = 0, .col = 2 }));
    try expectEqual(dg.Editor.none, g.editorAt(.{ .row = 0, .col = 0 }));
    // Dates and times are right-aligned like numbers.
    try expectEqual(@as(@TypeOf(dg.CellValue.defaultAlign(.none)), .trailing), dg.CellValue.defaultAlign(.{ .date = d(2026, 1, 1) }));
    try f.window().paint();
}

test "date cells: typing, Enter, invalid text, Escape, clearing" {
    var f: Fixture = .{};
    try f.init(.iso);
    defer f.deinit();
    const g = f.grid;

    // Typing on the cell starts the editor with that character.
    f.clickCell(0, 1);
    f.typeText("2027-01-31");
    try expect(g.isEditing());
    try expect(g.date_editor.base.isVisible());
    f.press(.enter, .{});
    try expect(!g.isEditing());
    try expect(f.table.due[0].?.eql(d(2027, 1, 31)));
    try expectEqual(dg.CellPos{ .row = 1, .col = 1 }, g.currentCell().?);
    try expectEqual(@as(u32, 1), f.changed);

    // Enter opens the editor on the value; invalid characters are blocked and incomplete text keeps it open; Escape drops it.
    f.press(.enter, .{});
    try expect(g.isEditing());
    try expectEqualStrings("2026-09-04", g.date_editor.box.text());
    f.retype("31 Febtember");
    try expectEqualStrings("31 m", g.date_editor.box.text()); // "Febte" blocked for day 31; 'm' matches Mar/May; "ber" blocked
    f.press(.enter, .{});
    try expect(g.isEditing());
    f.press(.escape, .{});
    try expect(!g.isEditing());
    try expect(f.table.due[1].?.eql(d(2026, 9, 4)));

    // A month and day take the year from the cell.
    f.press(.f2, .{});
    f.retype("12-25");
    f.press(.tab, .{});
    try expect(f.table.due[1].?.eql(d(2026, 12, 25)));
    try expectEqual(dg.CellPos{ .row = 1, .col = 2 }, g.currentCell().?);

    // An empty cell takes a date; empty text empties it again.
    f.clickCell(4, 1);
    f.press(.f2, .{});
    try expectEqualStrings("", g.date_editor.box.text());
    f.typeText("2026-10-01");
    f.clickCell(6, 0); // a click elsewhere commits
    try expect(!g.isEditing());
    try expect(f.table.due[4].?.eql(d(2026, 10, 1)));
    f.clickCell(4, 1);
    f.press(.f2, .{});
    f.retype("");
    f.press(.enter, .{});
    try expect(f.table.due[4] == null);
}

test "date cells: the calendar drop-down" {
    var f: Fixture = .{};
    try f.init(.iso);
    defer f.deinit();
    const g = f.grid;

    // Row 2 is due 2026-09-07. Alt+Down opens the calendar on it; Right, Enter picks the 8th.
    f.clickCell(2, 1);
    f.press(.f2, .{});
    f.press(.down, .{ .alt = true });
    try expect(g.date_editor.isOpen());
    try expect(g.date_editor.calendar.cursor.eql(d(2026, 9, 7)));
    f.press(.right, .{});
    f.press(.enter, .{});
    try expect(!g.isEditing());
    try expect(!g.date_editor.isOpen());
    try expect(f.table.due[2].?.eql(d(2026, 9, 8)));
    try expectEqual(dg.CellPos{ .row = 2, .col = 1 }, g.currentCell().?);

    // Escape closes the calendar first, then the editor, with no change.
    f.press(.enter, .{});
    f.press(.f4, .{});
    try expect(g.date_editor.isOpen());
    f.press(.page_down, .{});
    f.press(.escape, .{});
    try expect(!g.date_editor.isOpen());
    try expect(g.isEditing());
    f.press(.escape, .{});
    try expect(!g.isEditing());
    try expect(f.table.due[2].?.eql(d(2026, 9, 8)));

    // Up while the calendar is closed steps a day forward.
    f.press(.f2, .{});
    f.press(.up, .{});
    f.press(.enter, .{});
    try expect(f.table.due[2].?.eql(d(2026, 9, 9)));
}

test "time cells: typing, the list, stepping" {
    var f: Fixture = .{};
    try f.init(.iso);
    defer f.deinit();
    const g = f.grid;

    f.clickCell(0, 2);
    f.typeText("930");
    try expect(g.isEditing());
    f.press(.enter, .{});
    try expect(f.table.start[0].eql(tm(9, 30)));
    try expectEqualStrings("09:30", f.text(0, 2));

    // Row 1 starts 08:25. The popup (15-min step) opens focused on Min at nearest 08:30.
    f.press(.f2, .{});
    f.press(.down, .{ .alt = true });
    try expect(g.time_editor.isOpen());
    try expectEqual(@as(usize, 8), g.time_editor.panel.selectedRow(.hour));
    try expectEqual(@as(usize, 2), g.time_editor.panel.selectedRow(.minute)); // :30
    f.press(.down, .{});
    f.press(.enter, .{});
    try expect(!g.isEditing());
    try expect(f.table.start[1].eql(tm(8, 45)));

    // Up while closed steps forward; impossible ':' after 25 is blocked and incomplete "25" stays in the editor.
    f.press(.f2, .{});
    f.press(.a, .{ .ctrl = true });
    f.press(.up, .{});
    f.press(.enter, .{});
    try expect(f.table.start[1].eql(tm(9, 0)));
    f.press(.f2, .{});
    f.retype("25:");
    try expectEqualStrings("25", g.time_editor.text());
    f.press(.enter, .{});
    try expect(g.isEditing());
    f.press(.escape, .{});
    try expect(!g.isEditing());
    try expect(f.table.start[1].eql(tm(9, 0)));
}

test "date and time cells: sort, copy, paste" {
    var f: Fixture = .{};
    try f.init(.iso);
    defer f.deinit();
    const g = f.grid;

    // Descending by due date: the latest first, empty cells last.
    f.click(221, 16);
    f.click(221, 16);
    try expectEqualStrings("2026-10-25", f.text(0, 1));
    try expectEqualStrings("", f.text(Table.n - 1, 1));
    f.click(221, 16); // unsorted

    // Copy writes what's shown; paste reads dates and times (and skips what doesn't parse).
    f.clickCell(1, 1);
    f.press(.right, .{ .shift = true });
    const copied = (try g.selectionText(gpa)).?;
    defer gpa.free(copied);
    try expectEqualStrings("2026-09-04\t08:25\r\n", copied);
    f.clickCell(3, 1);
    try expectEqual(@as(usize, 1), g.pasteText("someday\t7:05 pm\r\n"));
    try expect(f.table.start[3].eql(tm(19, 5)));
    f.clickCell(4, 1);
    try expectEqual(@as(usize, 2), g.pasteText(copied));
    try expect(f.table.due[4].?.eql(d(2026, 9, 4)));
    try expect(f.table.start[4].eql(tm(8, 25)));
}

test "date and time cells in a US locale" {
    var f: Fixture = .{};
    try f.init(.en_us);
    defer f.deinit();
    const g = f.grid;
    try expectEqualStrings("9/4/2026", f.text(1, 1));
    try expectEqualStrings("8:25 AM", f.text(1, 2));
    f.clickCell(0, 1);
    f.typeText("12/25/2026");
    f.press(.enter, .{});
    try expect(f.table.due[0].?.eql(d(2026, 12, 25)));
    try expectEqual(@as(usize, 1), g.pasteText("3/4\r\n"));
    try expect(f.table.due[1].?.eql(d(2026, 3, 4)));
    try f.window().paint();
}
