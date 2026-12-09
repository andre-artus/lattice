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
        self.ui = try Ui.create(gpa, &self.platform, .{ .window = .{ .width = 500, .height = 450 }, .theme_mode = .light });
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
    fn paintHasFocusEllipse(win: *platform.Window, ring: @TypeOf(core.Theme.light.focus_ring)) bool {
        win.paint() catch return false;
        for (win.last_frame.items) |cmd| {
            if (cmd == .stroke_ellipse and std.meta.eql(cmd.stroke_ellipse.color, ring)) return true;
        }
        return false;
    }
    fn paintHasFocusRoundRect(win: *platform.Window, ring: @TypeOf(core.Theme.light.focus_ring)) bool {
        win.paint() catch return false;
        for (win.last_frame.items) |cmd| {
            if (cmd == .stroke_round_rect and std.meta.eql(cmd.stroke_round_rect.color, ring)) return true;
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

test "calendar: starts on today, keys, clicks, wheel, range, focus ring" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var log: Log = .{};
    const cal = try Calendar.create(gpa, .{ .on_pick = .of(Log, &log, Log.onPick) });
    try f.setup(cal.widget());
    try expect(Fixture.paintHas(f.window(), "September"));
    try expect(Fixture.paintHas(f.window(), "2026"));
    try expect(Fixture.paintHas(f.window(), "Mo")); // weeks from Monday
    try expect(Fixture.paintHas(f.window(), "Today"));
    try expectEqual(d(2026, 9, 5), cal.cursor);

    // Click Thursday 10 September (row 1, column 3).
    const c10 = cellCenter(10);
    f.click(c10[0], c10[1]);
    try expectEqual(d(2026, 9, 10), cal.selected.?);
    try expectEqual(1, log.picks);
    try expect(cal.base.flags.focused);

    // Arrowing after a mouse click reveals the focus ring on the active day.
    f.press(.right, .{});
    try expectEqual(d(2026, 9, 11), cal.cursor);
    try expect(f.ui.focus_visible);
    try expect(Fixture.paintHasFocusEllipse(f.window(), f.ui.theme.focus_ring));

    f.press(.down, .{});
    try expectEqual(d(2026, 9, 18), cal.cursor);
    f.press(.page_down, .{});
    try expectEqual(d(2026, 10, 18), cal.cursor);
    try expect(Fixture.paintHas(f.window(), "October"));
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

    // Ctrl+T jumps cursor to today; clicking "Today" picks today.
    f.press(.t, .{ .ctrl = true });
    try expectEqual(d(2026, 9, 5), cal.cursor);
    try expectEqual(d(2025, 10, 1), cal.selected.?);
    const tr = Calendar.todayRect().center();
    f.click(tr.x, tr.y);
    try expectEqual(d(2026, 9, 5), cal.selected.?);
    try expectEqual(3, log.picks);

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
    try expectEqual(3, log.picks);

    // Today button is disabled when today is outside min..max.
    cal.min = d(2026, 9, 10);
    f.click(tr.x, tr.y);
    try expect(cal.selected == null);
    try expectEqual(3, log.picks);
}

test "calendar: month and year selection via keyboard and mouse" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var log: Log = .{};
    const cal = try Calendar.create(gpa, .{ .date = d(2026, 9, 15), .on_pick = .of(Log, &log, Log.onPick) });
    try f.setup(cal.widget());
    f.ui.focus_visible = true;
    f.ui.setFocus(cal.widget());

    // Keyboard-only: Days -> Ctrl+Up -> Months -> Ctrl+Up -> Years -> navigate -> Enter -> Months -> Enter -> Days -> Enter.
    f.press(.up, .{ .ctrl = true });
    try expectEqual(Calendar.View.months, cal.view);
    try expect(Fixture.paintHas(f.window(), "Jan"));
    try expect(Fixture.paintHasFocusRoundRect(f.window(), f.ui.theme.focus_ring));

    f.press(.up, .{ .ctrl = true });
    try expectEqual(Calendar.View.years, cal.view);
    try expect(Fixture.paintHas(f.window(), "2020 \u{2013} 2029"));
    try expect(Fixture.paintHasFocusRoundRect(f.window(), f.ui.theme.focus_ring));

    // Move from 2026 to 2021 (-4 up -> 2022, -1 left -> 2021), press Enter -> Months.
    f.press(.up, .{});
    f.press(.left, .{});
    try expectEqual(@as(i32, 2021), cal.cursor.year);
    f.press(.enter, .{});
    try expectEqual(Calendar.View.months, cal.view);

    // Move from Sep (9) to Feb (2): Home -> Jan (1), Right -> Feb (2), press Enter -> Days.
    f.press(.home, .{});
    f.press(.right, .{});
    try expectEqual(@as(u8, 2), cal.cursor.month);
    f.press(.enter, .{});
    try expectEqual(Calendar.View.days, cal.view);
    try expectEqual(d(2021, 2, 15), cal.cursor);
    f.press(.enter, .{});
    try expectEqual(d(2021, 2, 15), cal.selected.?);
    try expectEqual(1, log.picks);

    // Mouse: separate Month and Year header buttons jump directly to Months or Years.
    const hdr = cal.headerRects();
    const yr = hdr.year.?.center();
    f.click(yr.x, yr.y);
    try expectEqual(Calendar.View.years, cal.view);

    // Click tile 5 (2020-1 + 5 = 2024) -> Months view for 2024.
    const t5 = Calendar.tileRect(5).center();
    f.click(t5.x, t5.y);
    try expectEqual(Calendar.View.months, cal.view);
    try expectEqual(@as(i32, 2024), cal.shown.year);

    // Click tile 11 (Dec) -> Days view for Dec 2024.
    const t11 = Calendar.tileRect(11).center();
    f.click(t11.x, t11.y);
    try expectEqual(Calendar.View.days, cal.view);
    try expectEqual(@as(u8, 12), cal.shown.month);

    // Clicking the Month header opens Months; Escape returns to Days.
    const mr = cal.headerRects().month.?.center();
    f.click(mr.x, mr.y);
    try expectEqual(Calendar.View.months, cal.view);
    f.press(.escape, .{});
    try expectEqual(Calendar.View.days, cal.view);

    // Out-of-range months cannot be clicked.
    cal.min = d(2024, 6, 1);
    cal.max = d(2024, 12, 31);
    f.press(.up, .{ .ctrl = true });
    try expectEqual(Calendar.View.months, cal.view);
    const jan = Calendar.tileRect(0).center();
    f.click(jan.x, jan.y);
    try expectEqual(Calendar.View.months, cal.view); // refused
}

test "calendar: type-ahead for months, weekdays, day numbers and years" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var log: Log = .{};
    const cal = try Calendar.create(gpa, .{ .date = d(2026, 9, 5), .on_pick = .of(Log, &log, Log.onPick) });
    try f.setup(cal.widget());
    f.ui.focus_visible = true;
    f.ui.setFocus(cal.widget());

    // --- Days view: weekday type-ahead (strictly within September 2026, wrapping) ---
    // September 2026: Tue 1, Wed 2, Thu 3, Fri 4, Sat 5, Sun 6, Mon 7, Tue 8, Wed 9, Thu 10...
    // Repeated "m" cycles through Mondays: 7 -> 14 -> 21 -> 28 -> wraps to 7.
    f.typeText("m");
    try expectEqual(d(2026, 9, 7), cal.cursor);
    f.typeText("m");
    try expectEqual(d(2026, 9, 14), cal.cursor);
    f.typeText("m");
    try expectEqual(d(2026, 9, 21), cal.cursor);
    f.typeText("m");
    try expectEqual(d(2026, 9, 28), cal.cursor);
    f.typeText("m");
    try expectEqual(d(2026, 9, 7), cal.cursor);

    // Expire the type-ahead timer and start from Sat Sep 5.
    f.window().inject(.{ .timer = cal.search_timer });
    try expectEqual(@as(usize, 0), cal.search_len);
    cal.setView(d(2026, 9, 5), null);

    // "t" -> Tue 8; refining to "th" jumps to upcoming Thu 10 from anchor Sat 5.
    f.typeText("t");
    try expectEqual(d(2026, 9, 8), cal.cursor);
    f.typeText("h");
    try expectEqual(d(2026, 9, 10), cal.cursor);

    // "t" then "u" ("tu") from Sat 5 stays on Tue 8 (does not skip a week).
    cal.setView(d(2026, 9, 5), null);
    f.typeText("t");
    try expectEqual(d(2026, 9, 8), cal.cursor);
    f.typeText("u");
    try expectEqual(d(2026, 9, 8), cal.cursor);

    // Repeated "t" cycles Tuesdays and Thursdays within September (8 -> 10 -> 15 -> 17...).
    cal.setView(d(2026, 9, 5), null);
    f.typeText("t");
    try expectEqual(d(2026, 9, 8), cal.cursor);
    f.typeText("t");
    try expectEqual(d(2026, 9, 10), cal.cursor);
    f.typeText("t");
    try expectEqual(d(2026, 9, 15), cal.cursor);
    f.typeText("t");
    try expectEqual(d(2026, 9, 17), cal.cursor);

    // "th" near month end (Fri Sep 25) wraps within September to Thu Sep 3.
    cal.setView(d(2026, 9, 25), null);
    f.typeText("th");
    try expectEqual(d(2026, 9, 3), cal.cursor);

    // Switching from alpha to digits within 1s immediately enters day-number mode.
    f.typeText("1");
    try expectEqual(d(2026, 9, 1), cal.cursor);
    f.typeText("5");
    try expectEqual(d(2026, 9, 15), cal.cursor);
    // Leading zero ("07" -> day 7); invalid 2nd digit ("49" -> restarts as day 9).
    f.typeText("07");
    try expectEqual(d(2026, 9, 7), cal.cursor);
    f.typeText("49");
    try expectEqual(d(2026, 9, 9), cal.cursor);

    // --- Months view: month names ("j" -> Jan, "ju" -> Jun, "jul" -> Jul), cycling & digits ---
    f.press(.up, .{ .ctrl = true });
    try expectEqual(Calendar.View.months, cal.view);
    f.typeText("j");
    try expectEqual(@as(u8, 1), cal.cursor.month); // January
    f.typeText("u");
    try expectEqual(@as(u8, 6), cal.cursor.month); // June
    f.typeText("l");
    try expectEqual(@as(u8, 7), cal.cursor.month); // July
    // Non-matching follow-up ("d") falls back to fresh search -> December.
    f.typeText("d");
    try expectEqual(@as(u8, 12), cal.cursor.month);
    // Repeated "j" cycles Jan -> Jun -> Jul -> Jan.
    f.window().inject(.{ .timer = cal.search_timer });
    f.typeText("j");
    try expectEqual(@as(u8, 1), cal.cursor.month);
    f.typeText("j");
    try expectEqual(@as(u8, 6), cal.cursor.month);
    f.typeText("j");
    try expectEqual(@as(u8, 7), cal.cursor.month);
    f.typeText("j");
    try expectEqual(@as(u8, 1), cal.cursor.month);
    // Month numbers ("12" -> Dec, "04" -> Apr).
    f.typeText("12");
    try expectEqual(@as(u8, 12), cal.cursor.month);
    f.typeText("04");
    try expectEqual(@as(u8, 4), cal.cursor.month);

    // --- Years view: 4-digit year entry + prefix badge + Backspace ---
    f.press(.up, .{ .ctrl = true });
    try expectEqual(Calendar.View.years, cal.view);
    f.typeText("19");
    try expect(Fixture.paintHas(f.window(), "19__"));
    f.press(.backspace, .{});
    try expect(Fixture.paintHas(f.window(), "1___"));
    f.typeText("995");
    try expectEqual(@as(i32, 1995), cal.cursor.year);
    try expectEqual(@as(i32, 1995), cal.shown.year);
    // Full keyboard chain: Enter -> Months, type "jul", Enter -> Days, type "20", Enter -> picks 1995-07-20.
    f.press(.enter, .{});
    try expectEqual(Calendar.View.months, cal.view);
    f.typeText("jul");
    try expectEqual(@as(u8, 7), cal.cursor.month);
    f.press(.enter, .{});
    try expectEqual(Calendar.View.days, cal.view);
    f.typeText("20");
    try expectEqual(d(1995, 7, 20), cal.cursor);
    f.press(.enter, .{});
    try expectEqual(d(1995, 7, 20), cal.selected.?);
    try expectEqual(1, log.picks);
}

test "date picker popup: type-ahead day number, weekday, month and year" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const p = try DatePicker.create(gpa, .{ .value = d(2026, 9, 5) });
    try f.setup(p.widget());

    f.click(40, 16);
    f.press(.down, .{ .alt = true });
    try expect(p.isOpen());

    // Type a day number directly in the popup and press Enter to pick it.
    f.typeText("23");
    try expectEqual(d(2026, 9, 23), p.calendar.cursor);
    // Textbox behind the popup stays untouched while typing in the popup.
    try expectEqualStrings("2026-09-05", p.box.text());
    f.press(.enter, .{});
    try expect(!p.isOpen());
    try expectEqual(d(2026, 9, 23), p.date().?);
    try expectEqualStrings("2026-09-23", p.box.text());

    // Open popup again, drill up to years, type 2030 -> Enter -> "may" -> Enter -> "th" -> Enter.
    f.press(.f4, .{});
    f.press(.up, .{ .ctrl = true });
    f.press(.up, .{ .ctrl = true });
    f.typeText("2030");
    try expectEqual(@as(i32, 2030), p.calendar.cursor.year);
    f.press(.enter, .{});
    f.typeText("may");
    try expectEqual(@as(u8, 5), p.calendar.cursor.month);
    f.press(.enter, .{});
    // Cursor is on May 23, 2030 (a Thursday); "th" advances to next Thursday in May -> May 30, 2030.
    f.typeText("th");
    try expectEqual(d(2030, 5, 30), p.calendar.cursor);
    f.press(.enter, .{});
    try expect(!p.isOpen());
    try expectEqual(d(2030, 5, 30), p.date().?);
    try expectEqualStrings("2030-05-30", p.box.text());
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

test "date picker: typing, segment stepping, wheel, reverting, clearing" {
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

    // Typing impossible letters ("nonsense" -> only "no" is a valid month prefix) reverts on Enter.
    f.enter("nonsense");
    try expectEqual(d(2026, 9, 5), p.date().?);
    try expectEqualStrings("2026-09-05", p.box.text());
    try expectEqual(2, log.dates);

    // Whole text selected: Up increments day (+1), Down decrements day (-1), keeping day selected.
    f.press(.up, .{});
    try expectEqual(d(2026, 9, 6), p.date().?);
    try expectEqualStrings("06", p.box.edit.selectedText());
    f.press(.down, .{});
    f.press(.down, .{});
    try expectEqual(d(2026, 9, 4), p.date().?);
    try expectEqualStrings("04", p.box.edit.selectedText());
    try expectEqual(5, log.dates);

    // Caret in year segment ("2026-09-04"): Up/Down changes year and selects only year.
    p.box.select(2, 2);
    f.press(.up, .{});
    try expectEqual(d(2027, 9, 4), p.date().?);
    try expectEqualStrings("2027", p.box.edit.selectedText());
    // Repeated Up keeps stepping year.
    f.press(.up, .{});
    try expectEqual(d(2028, 9, 4), p.date().?);
    try expectEqualStrings("2028", p.box.edit.selectedText());

    // Caret in month segment: Up/Down changes month and selects only month.
    p.box.select(6, 6);
    f.press(.up, .{});
    try expectEqual(d(2028, 10, 4), p.date().?);
    try expectEqualStrings("10", p.box.edit.selectedText());
    // Mouse wheel while focused steps the active segment (month).
    f.window().inject(.{ .wheel = .{ .pos = .{ .x = 40, .y = 16 }, .delta = .{ .x = 0, .y = 1 }, .mods = .{} } });
    try expectEqual(d(2028, 11, 4), p.date().?);
    try expectEqualStrings("11", p.box.edit.selectedText());

    // Feb 29 + 1 year clamps to Feb 28.
    f.enter("2024-02-29");
    p.box.select(1, 1);
    f.press(.up, .{});
    try expectEqual(d(2025, 2, 28), p.date().?);
    try expectEqualStrings("2025", p.box.edit.selectedText());

    // Leaving the field reads it.
    f.press(.a, .{ .ctrl = true });
    f.typeText("2027-01-31");
    f.click(30, 58); // the button below
    try expect(!p.box.base.flags.focused);
    try expectEqual(d(2027, 1, 31), p.date().?);

    // Empty clears; Up from empty starts on today.
    f.click(40, 16);
    f.enter("");
    try expectEqual(null, p.date());
    f.press(.up, .{});
    try expectEqual(d(2026, 9, 5), p.date().?);
}

test "date picker: the calendar drop-down, focus ring, drill-down" {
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
    try expect(Fixture.paintHas(pop, "September"));
    try expect(Fixture.paintHas(pop, "2026"));
    // Focus ring is painted on the active day even though focus stays in the text field.
    try expect(Fixture.paintHasFocusEllipse(pop, f.ui.theme.focus_ring));
    try expect(p.box.base.flags.focused);

    // Keyboard-only year/month/day drill-down inside the popup:
    // Ctrl+Up -> Months, Ctrl+Up -> Years, Esc -> Months, Esc -> Days, Esc -> closes.
    f.press(.up, .{ .ctrl = true });
    try expectEqual(Calendar.View.months, p.calendar.view);
    f.press(.up, .{ .ctrl = true });
    try expectEqual(Calendar.View.years, p.calendar.view);
    f.press(.escape, .{});
    try expect(p.isOpen());
    try expectEqual(Calendar.View.months, p.calendar.view);
    f.press(.escape, .{});
    try expect(p.isOpen());
    try expectEqual(Calendar.View.days, p.calendar.view);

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
    try expect(Fixture.paintHas(f.popupWindow().?, "February"));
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

test "date picker: day-first and US locales with segment stepping" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.platform.test_locale = .{ .date_order = .dmy, .date_separator = '/' };
    const p = try DatePicker.create(gpa, .{ .value = d(2026, 9, 5) });
    try f.setup(p.widget());
    try expectEqualStrings("05/09/2026", p.box.text());
    f.click(40, 16);
    // In dmy, caret at start (day) steps day; at end (year) steps year.
    p.box.select(1, 1);
    f.press(.up, .{});
    try expectEqual(d(2026, 9, 6), p.date().?);
    try expectEqualStrings("06", p.box.edit.selectedText());
    p.box.select(8, 8);
    f.press(.up, .{});
    try expectEqual(d(2027, 9, 6), p.date().?);
    try expectEqualStrings("2027", p.box.edit.selectedText());

    f.enter("1/2/2026");
    try expectEqual(d(2026, 2, 1), p.date().?);
    try expectEqualStrings("01/02/2026", p.box.text());
    f.enter("2026-02-03"); // ISO still works
    try expectEqual(d(2026, 2, 3), p.date().?);
    p.setDate(null);
    try expect(Fixture.paintHas(f.window(), "dd/mm/yyyy"));

    // Unpadded en_us ("9/5/2026"): stepping month from 9 -> 10 tracks dynamic segment width.
    p.setLocale(datetime.Locale.en_us);
    p.setDate(d(2026, 9, 5));
    try expectEqualStrings("9/5/2026", p.box.text());
    p.box.select(0, 0);
    f.press(.up, .{});
    try expectEqual(d(2026, 10, 5), p.date().?);
    try expectEqualStrings("10/5/2026", p.box.text());
    try expectEqualStrings("10", p.box.edit.selectedText());
}

test "time picker: typing, segment stepping, multi-column popup, range" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var log: Log = .{};
    const p = try TimePicker.create(gpa, .{ .on_change = .of(Log, &log, Log.onTime) });
    try f.setup(p.widget());
    try expect(Fixture.paintHas(f.window(), "hh:mm"));

    f.click(40, 16);
    f.typeText("930");
    try expectEqual(null, p.time());
    f.press(.enter, .{});
    try expectEqual(tm(9, 30), p.time().?);
    try expectEqualStrings("09:30", p.text());
    try expectEqual(1, log.times);

    f.enter("2:15 pm");
    try expectEqual(tm(14, 15), p.time().?);
    try expectEqualStrings("14:15", p.text());

    // Segment stepping: caret in hour steps hour; caret in minute steps minute; Up = +1, Down = -1.
    p.box.select(1, 1);
    f.press(.up, .{});
    try expectEqual(tm(15, 15), p.time().?);
    try expectEqualStrings("15", p.box.edit.selectedText());
    p.box.select(4, 4);
    f.press(.down, .{});
    f.press(.down, .{});
    try expectEqual(tm(15, 13), p.time().?);
    try expectEqualStrings("13", p.box.edit.selectedText());

    // Wheel while focused steps active segment (minute).
    f.window().inject(.{ .wheel = .{ .pos = .{ .x = 40, .y = 16 }, .delta = .{ .x = 0, .y = 1 }, .mods = .{} } });
    try expectEqual(tm(15, 14), p.time().?);
    try expectEqualStrings("14", p.box.edit.selectedText());

    // Invalid letters ("lunch") are blocked; typing an incomplete prefix reverts on Enter.
    f.press(.a, .{ .ctrl = true });
    f.press(.delete, .{});
    f.typeText("lunch");
    try expectEqualStrings("", p.text());
    f.press(.enter, .{});
    try expectEqual(null, p.time());
    f.enter("15:14");
    try expectEqual(tm(15, 14), p.time().?);
    try expectEqualStrings("15:14", p.text());

    // Multi-column popup: opens on current time, focus ring shown, Left/Right switch cols,
    // Up/Down move rows, Enter confirms, Escape reverts.
    f.enter("10:10");
    f.press(.down, .{ .alt = true });
    try expect(p.isOpen());
    const pop = f.popupWindow().?;
    try expect(Fixture.paintHas(pop, "Hour"));
    try expect(Fixture.paintHas(pop, "Min"));
    try expect(Fixture.paintHas(pop, "Now"));
    try expect(Fixture.paintHas(pop, "OK"));
    try expect(Fixture.paintHasFocusRoundRect(pop, f.ui.theme.focus_ring));
    try expectEqual(@as(usize, 10), p.panel.selectedRow(.hour));
    try expectEqual(@as(usize, 10), p.panel.selectedRow(.minute));

    // Down in Hour (10 -> 11), Right to Min, Down (10 -> 11), Enter confirms 11:11.
    f.press(.down, .{});
    f.press(.right, .{});
    f.press(.down, .{});
    f.press(.enter, .{});
    try expect(!p.isOpen());
    try expectEqual(tm(11, 11), p.time().?);
    try expectEqualStrings("11:11", p.text());

    // Escape in popup reverts live preview back to 11:11.
    f.press(.f4, .{});
    try expect(p.isOpen());
    f.press(.down, .{});
    try expectEqualStrings("12:11", p.text()); // live preview
    f.press(.escape, .{});
    try expect(!p.isOpen());
    try expectEqual(tm(11, 11), p.time().?);
    try expectEqualStrings("11:11", p.text());

    // Clicking "Now" picks platform now (10:30).
    f.press(.f4, .{});
    const nr = p.panel.nowRect().center();
    Fixture.clickIn(f.popupWindow().?, nr.x, nr.y);
    f.ui.layoutIfNeeded();
    try expect(!p.isOpen());
    try expectEqual(tm(10, 30), p.time().?);

    // Min/max range: out-of-range typed time rejected; stepping clamps instead of wrapping.
    p.setRange(tm(9, 0), tm(17, 0));
    f.enter("18:30");
    try expectEqual(tm(10, 30), p.time().?);
    f.enter("16:45");
    try expectEqual(tm(16, 45), p.time().?);
    p.box.select(1, 1);
    f.press(.up, .{});
    try expectEqual(tm(17, 0), p.time().?);

    // Leaving the field reads it; empty clears.
    p.setRange(null, null);
    f.press(.a, .{ .ctrl = true });
    f.typeText("7");
    f.click(30, 58);
    try expectEqual(tm(7, 0), p.time().?);
    f.click(40, 16);
    f.enter("");
    try expectEqual(null, p.time());
}

test "time picker: 12-hour locale, AM/PM stepping and 15-minute step" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.platform.test_locale = datetime.Locale.en_us;
    const p = try TimePicker.create(gpa, .{ .value = tm(14, 30), .step = 15 });
    try f.setup(p.widget());
    try expectEqualStrings("2:30 PM", p.text());

    f.click(40, 16);
    // Caret in AM/PM segment: Up toggles PM -> AM; pressing 'p' sets PM directly.
    p.box.select(6, 6);
    f.press(.up, .{});
    try expectEqual(tm(2, 30), p.time().?);
    try expectEqualStrings("2:30 AM", p.text());
    try expectEqualStrings("AM", p.box.edit.selectedText());
    f.press(.p, .{});
    f.window().inject(.{ .text = 'p' });
    try expectEqual(tm(14, 30), p.time().?);
    try expectEqualStrings("2:30 PM", p.text());
    try expectEqualStrings("PM", p.box.edit.selectedText());

    // Whole text selected with step=15: Up steps +15 minutes.
    f.enter("0915");
    try expectEqualStrings("9:15 AM", p.text());
    f.press(.up, .{});
    try expectEqual(tm(9, 30), p.time().?);

    // Popup has 3 columns (Hour, Min with 4 rows, AM/PM).
    f.press(.down, .{ .alt = true });
    try expect(p.isOpen());
    try expectEqual(@as(usize, 12), p.panel.colCount(.hour));
    try expectEqual(@as(usize, 4), p.panel.colCount(.minute));
    try expect(Fixture.paintHas(f.popupWindow().?, "AM/PM"));
    // Switch to AM/PM column (Right, Right), move Down to PM, Enter -> 9:30 PM (21:30).
    f.press(.right, .{});
    f.press(.right, .{});
    f.press(.down, .{});
    f.press(.enter, .{});
    try expect(!p.isOpen());
    try expectEqual(tm(21, 30), p.time().?);
    try expectEqualStrings("9:30 PM", p.text());
}

test "date picker: delimiter jumping and live input blocking" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.platform.test_locale = .{ .date_order = .ymd, .date_separator = '/' };
    const p = try DatePicker.create(gpa, .{ .value = d(1994, 12, 13) });
    try f.setup(p.widget());
    try expectEqualStrings("1994/12/13", p.box.text());

    // Tab/selectAll then '/' jumps to month ("12"), '/' again jumps to day ("13"),
    // '/' again stays on day ("13").
    f.click(40, 16);
    f.press(.a, .{ .ctrl = true });
    f.typeText("/");
    try expectEqualStrings("1994/12/13", p.box.text());
    try expectEqualStrings("12", p.box.edit.selectedText());
    f.typeText("/");
    try expectEqualStrings("13", p.box.edit.selectedText());
    f.typeText("/");
    try expectEqualStrings("13", p.box.edit.selectedText());

    // Edit year -> '/' -> edit month -> '/' -> edit day seamlessly.
    p.box.select(0, 4);
    f.typeText("2025/07/21");
    try expectEqualStrings("2025/07/21", p.box.text());
    f.press(.enter, .{});
    try expectEqual(d(2025, 7, 21), p.date().?);

    // Live blocking: impossible letters, months > 12, days > daysInMonth, extra digits/delims.
    f.press(.a, .{ .ctrl = true });
    f.press(.delete, .{});
    f.typeText("xyz!");
    try expectEqualStrings("", p.box.text());
    f.typeText("20261"); // 5th year digit blocked
    try expectEqualStrings("2026", p.box.text());
    f.typeText("/13"); // month 13 blocked (leaves "1")
    try expectEqualStrings("2026/1", p.box.text());
    f.press(.backspace, .{});
    f.typeText("02/29"); // 2026 is not a leap year -> '9' blocked (leaves "2026/02/2")
    try expectEqualStrings("2026/02/2", p.box.text());
    f.typeText("8");
    try expectEqualStrings("2026/02/28", p.box.text());
    f.press(.enter, .{});
    try expectEqual(d(2026, 2, 28), p.date().?);

    // Editing month on Jan 31 (2026/01/31 -> select 01 -> type 02 -> '/' -> type 15) works.
    f.enter("2026/01/31");
    try expectEqual(d(2026, 1, 31), p.date().?);
    f.typeText("/");
    try expectEqualStrings("01", p.box.edit.selectedText());
    f.typeText("02/15");
    try expectEqualStrings("2026/02/15", p.box.text());
    f.press(.enter, .{});
    try expectEqual(d(2026, 2, 15), p.date().?);

    // Clipboard paste: invalid date blocked, valid date accepted.
    try f.platform.setClipboardText("not-a-date");
    f.press(.a, .{ .ctrl = true });
    f.press(.v, .{ .ctrl = true });
    try expectEqualStrings("2026/02/15", p.box.text());
    try f.platform.setClipboardText("2024-02-29");
    f.press(.a, .{ .ctrl = true });
    f.press(.v, .{ .ctrl = true });
    try expectEqualStrings("2024-02-29", p.box.text());
    f.press(.enter, .{});
    try expectEqual(d(2024, 2, 29), p.date().?);
}

test "time picker: delimiter jumping and live input blocking" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const p = try TimePicker.create(gpa, .{ .value = tm(9, 30) });
    try f.setup(p.widget());
    try expectEqualStrings("09:30", p.text());

    // ':' jumps from hour (or full selection) to minute and stays on minute in 24h.
    f.click(40, 16);
    f.press(.a, .{ .ctrl = true });
    f.typeText(":");
    try expectEqualStrings("09:30", p.text());
    try expectEqualStrings("30", p.box.edit.selectedText());
    f.typeText(":");
    try expectEqualStrings("30", p.box.edit.selectedText());

    // Edit hour -> ':' -> edit minute seamlessly.
    p.box.select(0, 2);
    f.typeText("14:45");
    try expectEqualStrings("14:45", p.text());
    f.press(.enter, .{});
    try expectEqual(tm(14, 45), p.time().?);

    // Live blocking: impossible hours, minutes > 59, nonsense letters, invalid AM/PM.
    f.press(.a, .{ .ctrl = true });
    f.press(.delete, .{});
    f.typeText("25:"); // ':' blocked after 25 (> 23)
    try expectEqualStrings("25", p.text());
    f.press(.a, .{ .ctrl = true });
    f.press(.delete, .{});
    f.typeText("14:75"); // '5' blocked (75 > 59)
    try expectEqualStrings("14:7", p.text());
    f.press(.a, .{ .ctrl = true });
    f.press(.delete, .{});
    f.typeText("13p"); // 'p' blocked (13 > 12)
    try expectEqualStrings("13", p.text());
    // Clipboard paste: invalid blocked, valid accepted.
    try f.platform.setClipboardText("99:99");
    f.press(.a, .{ .ctrl = true });
    f.press(.v, .{ .ctrl = true });
    try expectEqualStrings("13", p.text());
    try f.platform.setClipboardText("08:15");
    f.press(.a, .{ .ctrl = true });
    f.press(.v, .{ .ctrl = true });
    try expectEqualStrings("08:15", p.text());
    f.press(.enter, .{});
    try expectEqual(tm(8, 15), p.time().?);

    // 12-hour locale: ':' jumps hour -> minute -> AM/PM, and space jumps minute -> AM/PM.
    p.setLocale(datetime.Locale.en_us);
    try expectEqualStrings("8:15 AM", p.text());
    f.press(.a, .{ .ctrl = true });
    f.typeText(":");
    try expectEqualStrings("15", p.box.edit.selectedText());
    f.typeText(" ");
    try expectEqualStrings("AM", p.box.edit.selectedText());
    f.typeText(":");
    try expectEqualStrings("AM", p.box.edit.selectedText());
}
