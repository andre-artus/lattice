//! Headless tests for Calendar, DatePicker and TimePicker. The headless platform says it's
//! 2026-09-05 10:30 (a Saturday) with ISO formats and weeks from Monday, unless a test
//! changes `test_locale`/`test_now`. September 2026 starts on a Tuesday, so its calendar
//! grid starts on Monday 31 August.

const std = @import("std");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const controls = @import("root.zig");
const datetime = @import("../datetime.zig");
const Ui = core.Ui;
const Calendar = controls.Calendar;
const DatePicker = controls.DatePicker;
const TimePicker = controls.TimePicker;
const Button = controls.Button;
const Stack = controls.Stack;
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

const Fixture = struct {
    platform: platform.Platform = undefined,
    ui: *Ui = undefined,

    fn init(self: *Fixture) !void {
        if (platform.backend != .headless) return error.SkipZigTest;
        try self.platform.init(gpa, std.testing.io, .{});
        errdefer self.platform.deinit();
        self.ui = try Ui.create(gpa, &self.platform, .{ .window = .{ .width = 500, .height = 400 }, .theme_mode = .light });
    }
    fn deinit(self: *Fixture) void {
        self.ui.destroy();
        self.platform.deinit();
    }
    /// The picker on top, a button under it (to move focus away).
    fn setup(self: *Fixture, picker: *core.Widget) !void {
        const other = try Button.create(gpa, .{ .text = "Other" });
        const stack = try Stack.create(gpa, .{ .spacing = 10, .children = &.{ picker, other.widget() } });
        self.ui.setRoot(stack.widget());
        self.ui.layoutIfNeeded();
    }
    fn window(self: *Fixture) *platform.Window {
        return self.ui.window.?;
    }
    fn clickIn(win: *platform.Window, x: f32, y: f32) void {
        win.inject(.{ .pointer_move = .{ .pos = .{ .x = x, .y = y }, .mods = .{}, .buttons = .{} } });
        win.inject(.{ .pointer_down = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = .{}, .clicks = 1 } });
        win.inject(.{ .pointer_up = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = .{} } });
    }
    fn click(self: *Fixture, x: f32, y: f32) void {
        clickIn(self.window(), x, y);
        self.ui.layoutIfNeeded();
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
    /// Replaces the focused field's text with `s` and presses Enter.
    fn enter(self: *Fixture, s: []const u8) void {
        self.press(.a, .{ .ctrl = true });
        self.press(.delete, .{});
        self.typeText(s);
        self.press(.enter, .{});
    }
    fn paintHas(win: *platform.Window, s: []const u8) bool {
        win.paint() catch return false;
        for (win.last_frame.items) |cmd| {
            if (cmd == .text and std.mem.eql(u8, cmd.text.text, s)) return true;
        }
        return false;
    }
    fn popupWindow(self: *Fixture) ?*platform.Window {
        for (self.platform.windows.items) |w| if (w.kind == .popup and w.visible) return w;
        return null;
    }
};

/// The middle of calendar cell `i` (0 = top left), in the calendar's own coordinates.
fn cellCenter(i: usize) [2]f32 {
    const col: f32 = @floatFromInt(i % 7);
    const row: f32 = @floatFromInt(i / 7);
    return .{
        Calendar.pad + col * Calendar.cell + Calendar.cell / 2,
        Calendar.pad + Calendar.header_h + Calendar.weekday_h + row * Calendar.cell + Calendar.cell / 2,
    };
}

const Log = struct {
    picks: u32 = 0,
    dates: u32 = 0,
    times: u32 = 0,
    fn onPick(self: *Log, _: *Calendar) void {
        self.picks += 1;
    }
    fn onDate(self: *Log, _: *DatePicker) void {
        self.dates += 1;
    }
    fn onTime(self: *Log, _: *TimePicker) void {
        self.times += 1;
    }
};

test "calendar: starts on today, keys, clicks, wheel, range" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var log: Log = .{};
    const cal = try Calendar.create(gpa, .{ .on_pick = .of(Log, &log, Log.onPick) });
    try f.setup(cal.widget());
    try expect(Fixture.paintHas(f.window(), "September 2026"));
    try expect(Fixture.paintHas(f.window(), "Mo")); // weeks from Monday
    try expectEqual(d(2026, 9, 5), cal.cursor);

    // Click Thursday 10 September (row 1, column 3).
    const c10 = cellCenter(10);
    f.click(c10[0], c10[1]);
    try expectEqual(d(2026, 9, 10), cal.selected.?);
    try expectEqual(1, log.picks);
    try expect(cal.base.flags.focused);

    f.press(.right, .{});
    try expectEqual(d(2026, 9, 11), cal.cursor);
    f.press(.down, .{});
    try expectEqual(d(2026, 9, 18), cal.cursor);
    f.press(.page_down, .{});
    try expectEqual(d(2026, 10, 18), cal.cursor);
    try expect(Fixture.paintHas(f.window(), "October 2026"));
    f.press(.page_up, .{ .ctrl = true });
    try expectEqual(d(2025, 10, 18), cal.cursor);
    f.press(.end, .{});
    try expectEqual(d(2025, 10, 31), cal.cursor);
    f.press(.home, .{});
    try expectEqual(d(2025, 10, 1), cal.cursor);
    f.press(.enter, .{});
    try expectEqual(d(2025, 10, 1), cal.selected.?);
    try expectEqual(2, log.picks);

    // The wheel and the header arrows change month.
    f.window().inject(.{ .wheel = .{ .pos = .{ .x = 100, .y = 150 }, .delta = .{ .x = 0, .y = -1 }, .mods = .{} } });
    try expectEqual(@as(u8, 11), cal.shown.month);
    f.click(Calendar.width - Calendar.pad - 16, Calendar.pad + 20); // next
    try expectEqual(@as(u8, 12), cal.shown.month);
    f.click(Calendar.width - Calendar.pad - 32 - 4 - 16, Calendar.pad + 20); // previous
    try expectEqual(@as(u8, 11), cal.shown.month);

    // A range: the keyboard stops at it and days past it can't be picked.
    cal.min = d(2026, 9, 3);
    cal.max = d(2026, 9, 20);
    cal.setView(d(2026, 9, 5), null);
    f.press(.page_down, .{});
    try expectEqual(d(2026, 9, 20), cal.cursor);
    f.press(.home, .{});
    try expectEqual(d(2026, 9, 3), cal.cursor);
    const c1 = cellCenter(2); // 2 September, before min
    f.click(c1[0], c1[1]);
    try expect(cal.selected == null);
    try expectEqual(2, log.picks);
}

test "calendar: first weekday follows the locale" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.platform.test_locale = datetime.Locale.en_us; // weeks from Sunday
    const cal = try Calendar.create(gpa, .{ .date = d(2026, 9, 5) });
    try f.setup(cal.widget());
    // Sunday 30 August is now top left; 5 September is cell 6.
    const c = cellCenter(6);
    f.click(c[0], c[1]);
    try expectEqual(d(2026, 9, 5), cal.selected.?);
}

test "date picker: typing, stepping, reverting, clearing" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var log: Log = .{};
    const p = try DatePicker.create(gpa, .{ .on_change = .of(Log, &log, Log.onDate) });
    try f.setup(p.widget());
    try expect(Fixture.paintHas(f.window(), "yyyy-mm-dd")); // the format as placeholder

    f.click(40, 16);
    try expect(p.box.base.flags.focused);
    f.typeText("2026-03-04");
    try expectEqual(null, p.date()); // not read until Enter
    f.press(.enter, .{});
    try expectEqual(d(2026, 3, 4), p.date().?);
    try expectEqual(1, log.dates);

    f.enter("5 sep");
    try expectEqual(d(2026, 9, 5), p.date().?);
    try expectEqualStrings("2026-09-05", p.box.text()); // written back in the format
    try expectEqual(2, log.dates);

    f.enter("nonsense");
    try expectEqual(d(2026, 9, 5), p.date().?);
    try expectEqualStrings("2026-09-05", p.box.text());
    try expectEqual(2, log.dates);

    f.press(.down, .{});
    try expectEqual(d(2026, 9, 6), p.date().?);
    f.press(.up, .{});
    f.press(.up, .{});
    try expectEqual(d(2026, 9, 4), p.date().?);
    try expectEqual(5, log.dates);

    // Leaving the field reads it.
    f.press(.a, .{ .ctrl = true });
    f.typeText("2027-01-31");
    f.click(30, 58); // the button below
    try expect(!p.box.base.flags.focused);
    try expectEqual(d(2027, 1, 31), p.date().?);

    // Empty clears; Down from empty starts on today.
    f.click(40, 16);
    f.enter("");
    try expectEqual(null, p.date());
    f.press(.down, .{});
    try expectEqual(d(2026, 9, 5), p.date().?);
}

test "date picker: the calendar drop-down" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var log: Log = .{};
    const p = try DatePicker.create(gpa, .{ .value = d(2026, 9, 5), .on_change = .of(Log, &log, Log.onDate) });
    try f.setup(p.widget());
    try expectEqualStrings("2026-09-05", p.box.text());

    f.click(40, 16);
    f.press(.down, .{ .alt = true });
    try expect(p.isOpen());
    const pop = f.popupWindow().?;
    try expect(Fixture.paintHas(pop, "September 2026"));
    try expect(p.box.base.flags.focused); // focus stays in the field

    // Keys drive the calendar; Enter picks and closes.
    f.press(.right, .{});
    f.press(.down, .{});
    try expectEqual(d(2026, 9, 13), p.calendar.cursor);
    f.press(.enter, .{});
    try expect(!p.isOpen());
    try expectEqual(d(2026, 9, 13), p.date().?);
    try expectEqual(1, log.dates);

    // Esc closes without picking.
    f.press(.f4, .{});
    try expect(p.isOpen());
    try expectEqual(d(2026, 9, 13), p.calendar.cursor); // opens on the value
    f.press(.page_down, .{});
    f.press(.escape, .{});
    try expect(!p.isOpen());
    try expectEqual(d(2026, 9, 13), p.date().?);

    // Space picks and suppresses the following WM_CHAR(' ') so the text isn't wiped.
    f.press(.f4, .{});
    try expect(p.isOpen());
    f.press(.right, .{});
    f.press(.space, .{});
    f.window().inject(.{ .text = ' ' });
    try expect(!p.isOpen());
    try expectEqual(d(2026, 9, 14), p.date().?);
    try expectEqualStrings("2026-09-14", p.box.text());
    try expectEqual(2, log.dates);

    // A click on a day picks it; the calendar opens on what's typed.
    f.enter("2026-02-10");
    try expectEqual(3, log.dates);
    f.press(.down, .{ .alt = true });
    try expect(Fixture.paintHas(f.popupWindow().?, "February 2026"));
    // February 2026 starts on a Sunday: the grid starts Monday 26 January; the 14th is cell 19.
    const c = cellCenter(19);
    Fixture.clickIn(f.popupWindow().?, c[0], c[1]);
    f.ui.layoutIfNeeded();
    try expect(!p.isOpen());
    try expectEqual(d(2026, 2, 14), p.date().?);
    try expectEqual(4, log.dates);

    // The button opens it too, and focuses the field.
    f.click(30, 58);
    try expect(!p.box.base.flags.focused);
    const b = p.button.base.bounds;
    f.click(b.x + b.w / 2, b.y + b.h / 2);
    try expect(p.isOpen() and p.box.base.flags.focused);
    f.press(.escape, .{});

    // A range: typed dates outside it are refused; the calendar won't go past it.
    p.setRange(d(2026, 1, 1), d(2026, 12, 31));
    f.enter("2027-03-01");
    try expectEqual(d(2026, 2, 14), p.date().?);
    f.press(.f4, .{});
    f.press(.page_down, .{ .ctrl = true });
    try expectEqual(d(2026, 12, 31), p.calendar.cursor);
    f.press(.escape, .{});
}

test "date picker: day-first locale" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.platform.test_locale = .{ .date_order = .dmy, .date_separator = '/' };
    const p = try DatePicker.create(gpa, .{ .value = d(2026, 9, 5) });
    try f.setup(p.widget());
    try expectEqualStrings("05/09/2026", p.box.text());
    f.click(40, 16);
    f.enter("1/2/2026");
    try expectEqual(d(2026, 2, 1), p.date().?);
    try expectEqualStrings("01/02/2026", p.box.text());
    f.enter("2026-02-03"); // ISO still works
    try expectEqual(d(2026, 2, 3), p.date().?);
    p.setDate(null);
    try expect(Fixture.paintHas(f.window(), "dd/mm/yyyy"));
}

test "time picker: typing, list, stepping, 12-hour locale" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var log: Log = .{};
    const p = try TimePicker.create(gpa, .{ .on_change = .of(Log, &log, Log.onTime) });
    try f.setup(p.widget());
    try expectEqual(@as(usize, 48), p.combo.items.len());
    try expect(Fixture.paintHas(f.window(), "hh:mm"));

    f.click(40, 16);
    f.typeText("930");
    try expectEqual(null, p.time());
    f.press(.enter, .{});
    try expectEqual(tm(9, 30), p.time().?);
    try expectEqualStrings("09:30", p.combo.text());
    try expectEqual(1, log.times);

    f.enter("2:15 pm");
    try expectEqual(tm(14, 15), p.time().?);
    try expectEqualStrings("14:15", p.combo.text());
    f.press(.down, .{});
    try expectEqual(tm(14, 30), p.time().?); // next on the list
    f.press(.up, .{});
    f.press(.up, .{});
    try expectEqual(tm(13, 30), p.time().?);
    try expectEqual(5, log.times);

    f.enter("lunch");
    try expectEqual(tm(13, 30), p.time().?);
    try expectEqualStrings("13:30", p.combo.text());

    // The list opens at the nearest time; Down and Enter pick the next.
    f.enter("10:10");
    f.press(.down, .{ .alt = true });
    try expect(p.isOpen());
    try expectEqual(@as(?usize, 20), p.combo.list.current); // 10:00
    f.press(.down, .{});
    f.press(.enter, .{});
    try expect(!p.isOpen());
    try expectEqual(tm(10, 30), p.time().?);

    // Leaving the field reads it; empty clears.
    f.press(.a, .{ .ctrl = true });
    f.typeText("7");
    f.click(30, 58);
    try expectEqual(tm(7, 0), p.time().?);
    f.click(40, 16);
    f.enter("");
    try expectEqual(null, p.time());
}

test "time picker: 12-hour locale and a 15-minute step" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.platform.test_locale = datetime.Locale.en_us;
    const p = try TimePicker.create(gpa, .{ .value = tm(14, 30), .step = 15 });
    try f.setup(p.widget());
    try expectEqualStrings("2:30 PM", p.combo.text());
    try expectEqual(@as(usize, 96), p.combo.items.len());
    try expectEqualStrings("12:00 AM", p.combo.items.get(0));
    try expectEqualStrings("12:15 PM", p.combo.items.get(49));
    f.click(40, 16);
    f.enter("0915");
    try expectEqualStrings("9:15 AM", p.combo.text());
    f.press(.down, .{});
    try expectEqual(tm(9, 30), p.time().?);
}
