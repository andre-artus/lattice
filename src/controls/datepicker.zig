//! Picking a date: `Calendar`, a month/year/day picker to click or navigate with the
//! keyboard, and `DatePicker`, a text field for typing a date with a calendar drop-down.
//!
//! Calendar keys:
//! - Days view: arrows move a day or a week, Page Up/Down a month (Ctrl: a year), Home/End
//!   the start/end of the month, Ctrl+Up opens Months view, Ctrl+T jumps to today, Enter or
//!   Space picks. Typing weekday letters ("m", "t", "th") jumps/cycles within the shown
//!   month; typing 1–2 digits jumps to that day number.
//! - Months view: arrows move through the 4×3 grid, Page Up/Down a year, Home/End Jan/Dec,
//!   Ctrl+Up opens Years view, Enter/Space/Ctrl+Down/Esc returns to Days view. Typing month
//!   names ("j", "ju", "jul") or numbers (1–12) highlights the matching month.
//! - Years view: arrows move through the 4×3 decade grid, Page Up/Down a decade, Home/End
//!   the start/end of the decade, Enter/Space/Ctrl+Down/Esc returns to Months view. Typing a
//!   4-digit year jumps directly to that year.
//! The wheel or the header arrows step the current view. Clicking the month or year in the
//! header jumps directly to Months or Years view; "Today" picks today.
//!
//! DatePicker: type a date in the user's format (or ISO, or "5 Sep"; see
//! `datetime.parseDate`), Enter or leaving the field reads it. While closed, Up/Down (or the
//! mouse wheel while focused) increment or decrement whichever segment (year, month, day) the
//! caret is in (Up increases, Down decreases) and keep that segment selected. Alt+Down, F4 or
//! the button opens the calendar; while open the keys above drive it and Esc steps back or
//! closes it.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const datetime = @import("../datetime.zig");
const TextBox = @import("textbox.zig").TextBox;
const Widget = core.Widget;
const Ui = core.Ui;
const Date = datetime.Date;
const Locale = datetime.Locale;
const Weekday = datetime.Weekday;

const min_year: i32 = 1;
const max_year: i32 = 9999;

fn today(ui: ?*Ui) Date {
    if (ui) |u| return u.platform.now().date;
    return .{ .year = 2000, .month = 1, .day = 1 };
}

fn localeOf(ui: ?*Ui, override: ?Locale) Locale {
    if (override) |l| return l;
    if (ui) |u| return u.platform.locale();
    return .iso;
}

fn clampCalendarDate(d: Date, min: ?Date, max: ?Date) Date {
    var out = d;
    if (out.year < min_year) {
        out = .{ .year = min_year, .month = 1, .day = 1 };
    } else if (out.year > max_year) {
        out = .{ .year = max_year, .month = 12, .day = 31 };
    }
    return out.clamp(min, max);
}

fn decadeStart(year: i32) i32 {
    return @divFloor(year, 10) * 10;
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    if (s.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

fn parseAsciiDigits(s: []const u8) u32 {
    var v: u32 = 0;
    for (s) |ch| v = v * 10 + (ch - '0');
    return v;
}

fn firstLine(s: []const u8) []const u8 {
    for (s, 0..) |c, i| if (c == '\r' or c == '\n') return s[0..i];
    return s;
}

fn simulateInsert(buf: []u8, cur: []const u8, s0: usize, s1: usize, ins: []const u8) ?[]const u8 {
    const new_len = s0 + ins.len + (cur.len - s1);
    if (new_len > buf.len) return null;
    @memcpy(buf[0..s0], cur[0..s0]);
    @memcpy(buf[s0 .. s0 + ins.len], ins);
    @memcpy(buf[s0 + ins.len .. new_len], cur[s1..]);
    return buf[0..new_len];
}

fn isDateDelimiter(cp: u21, l: Locale) bool {
    return cp == '/' or cp == '-' or cp == '.' or cp == l.date_separator;
}

pub const Calendar = struct {
    base: Widget,
    /// Which drill-down level is currently displayed.
    view: View = .days,
    /// The first day of the month on show.
    shown: Date,
    /// The keyboard's active date (year/month/day cursor).
    cursor: Date,
    selected: ?Date,
    min: ?Date,
    max: ?Date,
    /// The weeks' first column (null: the user's setting).
    first_weekday: ?Weekday,
    /// Drawn as a drop-down (popup background and border) rather than a framed control.
    in_popup: bool,
    on_pick: core.Callback(*Calendar),
    hot: Hot = .none,
    /// Created without a date: show today once the platform can say what day it is.
    needs_today: bool = false,
    day_text: [31]core.TextCache = @splat(.{}),
    weekday_text: [7]core.TextCache = @splat(.{}),
    month_text: [12]core.TextCache = @splat(.{}),
    today_text: core.TextCache = .{},
    search: [8]u8 = undefined,
    search_len: usize = 0,
    search_kind: SearchKind = .none,
    search_anchor: Date = .{ .year = 2000, .month = 1, .day = 1 },
    search_timer: usize = 0,

    pub const View = enum { days, months, years };
    const SearchKind = enum { none, alpha, digits };

    const Hot = union(enum) {
        none,
        header_month,
        header_year,
        prev,
        next,
        today_btn,
        day: Date,
        month: u8,
        year: i32,
    };

    pub const pad: f32 = 8;
    pub const header_h: f32 = 40;
    pub const weekday_h: f32 = 28;
    pub const cell: f32 = 38;
    pub const footer_h: f32 = 34;
    pub const width: f32 = 7 * cell + 2 * pad;
    pub const height: f32 = pad + header_h + weekday_h + 6 * cell + footer_h + pad;

    const body_top: f32 = pad + header_h;
    const body_h: f32 = weekday_h + 6 * cell;
    const grid_margin_y: f32 = 12;

    pub const Options = struct {
        /// The month shown first and the keyboard's day (null: today).
        date: ?Date = null,
        /// The day drawn as picked (null: none).
        selected: ?Date = null,
        /// The earliest day that can be picked (null: no limit).
        min: ?Date = null,
        /// The latest day that can be picked (null: no limit).
        max: ?Date = null,
        /// The weeks' first column (null: the user's regional setting).
        first_weekday: ?Weekday = null,
        /// A day was picked (click, Enter or Space); read `selected`.
        on_pick: core.Callback(*Calendar) = .none,
        layout: core.Layout = .{ .align_x = .start, .align_y = .start },
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*Calendar {
        const self = try gpa.create(Calendar);
        const start = opts.date orelse opts.selected orelse Date{ .year = 2000, .month = 1, .day = 1 };
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .shown = start.firstOfMonth(),
            .cursor = start,
            .selected = opts.selected,
            .min = opts.min,
            .max = opts.max,
            .first_weekday = opts.first_weekday,
            .in_popup = false,
            .on_pick = opts.on_pick,
        };
        self.base.flags.focusable = true;
        if (opts.date == null and opts.selected == null) self.needs_today = true;
        return self;
    }

    pub fn widget(self: *Calendar) *Widget {
        return &self.base;
    }

    /// Shows `cursor`'s month in days view with `cursor` as the keyboard's active day.
    pub fn setView(self: *Calendar, cursor: Date, selected: ?Date) void {
        self.clearSearch();
        self.view = .days;
        self.cursor = clampCalendarDate(cursor, self.min, self.max);
        self.shown = self.cursor.firstOfMonth();
        self.selected = selected;
        self.hot = .none;
        self.needs_today = false;
        self.base.invalidate();
    }

    fn armSearchTimer(self: *Calendar) void {
        const ui = self.base.ui orelse return;
        if (self.search_timer != 0) ui.stopTimer(self.search_timer);
        self.search_timer = ui.startTimer(&self.base, 1000);
    }

    pub fn clearSearch(self: *Calendar) void {
        if (self.search_timer != 0) {
            if (self.base.ui) |ui| ui.stopTimer(self.search_timer);
            self.search_timer = 0;
        }
        self.search_len = 0;
        self.search_kind = .none;
    }

    pub fn inRange(self: *const Calendar, d: Date) bool {
        if (d.year < min_year or d.year > max_year) return false;
        if (self.min) |lo| if (d.order(lo) == .lt) return false;
        if (self.max) |hi| if (d.order(hi) == .gt) return false;
        return true;
    }

    pub fn monthInRange(self: *const Calendar, year: i32, month: u8) bool {
        if (year < min_year or year > max_year or month < 1 or month > 12) return false;
        const first: Date = .{ .year = year, .month = month, .day = 1 };
        const last: Date = .{ .year = year, .month = month, .day = Date.daysInMonth(year, month) };
        if (self.min) |lo| if (last.order(lo) == .lt) return false;
        if (self.max) |hi| if (first.order(hi) == .gt) return false;
        return true;
    }

    pub fn yearInRange(self: *const Calendar, year: i32) bool {
        if (year < min_year or year > max_year) return false;
        const first: Date = .{ .year = year, .month = 1, .day = 1 };
        const last: Date = .{ .year = year, .month = 12, .day = 31 };
        if (self.min) |lo| if (last.order(lo) == .lt) return false;
        if (self.max) |hi| if (first.order(hi) == .gt) return false;
        return true;
    }

    fn firstWeekday(self: *const Calendar) Weekday {
        if (self.first_weekday) |w| return w;
        return localeOf(self.base.ui, null).first_weekday;
    }

    /// The date in the top-left cell of the days grid.
    fn gridStart(self: *const Calendar) Date {
        const offset = @mod(@as(i64, @intFromEnum(self.shown.weekday())) - @intFromEnum(self.firstWeekday()), 7);
        return self.shown.addDays(-offset);
    }

    fn moveCursor(self: *Calendar, d: Date) void {
        self.cursor = clampCalendarDate(d, self.min, self.max);
        self.shown = self.cursor.firstOfMonth();
        self.base.invalidate();
    }

    /// Shows the next (`n` > 0) or previous month; the keyboard's day follows.
    pub fn changeMonth(self: *Calendar, n: i64) void {
        self.moveCursor(self.cursor.addMonths(n));
    }

    /// Picks `d` (when it's in range): selects it, switches to days view, and runs on_pick.
    pub fn pick(self: *Calendar, d: Date) void {
        if (!self.inRange(d)) return;
        self.clearSearch();
        self.view = .days;
        self.selected = d;
        self.cursor = d;
        self.shown = d.firstOfMonth();
        self.hot = .none;
        self.base.invalidate();
        self.on_pick.call(self);
    }

    fn setMode(self: *Calendar, v: View) void {
        self.clearSearch();
        if (self.view == v) return;
        self.view = v;
        self.hot = .none;
        self.base.invalidate();
    }

    fn stepPage(self: *Calendar, dir: i64) void {
        self.clearSearch();
        switch (self.view) {
            .days => self.changeMonth(dir),
            .months => self.moveCursor(self.cursor.addYears(dir)),
            .years => self.moveCursor(self.cursor.addYears(dir * 10)),
        }
    }

    fn findWeekdayInMonth(self: *const Calendar, prefix: []const u8, anchor: Date) ?Date {
        const dim = Date.daysInMonth(self.shown.year, self.shown.month);
        const start_day: usize = if (anchor.year == self.shown.year and anchor.month == self.shown.month)
            anchor.day
        else
            dim;
        for (1..@as(usize, dim) + 1) |step| {
            const day: u8 = @intCast(((start_day - 1 + step) % dim) + 1);
            const cand: Date = .{ .year = self.shown.year, .month = self.shown.month, .day = day };
            if (!self.inRange(cand)) continue;
            const name = datetime.weekday_names[@intFromEnum(cand.weekday())];
            if (startsWithIgnoreCase(name, prefix)) return cand;
        }
        return null;
    }

    fn typeDayAlpha(self: *Calendar, c: u8) bool {
        if (self.search_kind != .alpha) {
            self.search_kind = .alpha;
            self.search_len = 0;
        }
        if (self.search_len == 0) self.search_anchor = self.cursor;
        if (self.search_len < self.search.len) {
            self.search[self.search_len] = c;
            self.search_len += 1;
        }
        self.armSearchTimer();

        // Repeated single letter cycles forward through matching weekdays in the shown month.
        if (self.search_len == 2 and self.search[0] == self.search[1]) {
            self.search_len = 1;
            self.search_anchor = self.cursor;
        }
        if (self.findWeekdayInMonth(self.search[0..self.search_len], self.search_anchor)) |found| {
            self.moveCursor(found);
            return true;
        }
        if (self.search_len > 1) {
            // Unmatched multi-letter refinement: fall back to a fresh single-letter search.
            self.search[0] = c;
            self.search_len = 1;
            self.search_anchor = self.cursor;
            if (self.findWeekdayInMonth(self.search[0..1], self.search_anchor)) |found| {
                self.moveCursor(found);
            }
        }
        return true;
    }

    fn typeDayDigit(self: *Calendar, c: u8) bool {
        if (self.search_kind != .digits or self.search_len >= 2) {
            self.search_kind = .digits;
            self.search_len = 0;
        }
        self.search[self.search_len] = c;
        self.search_len += 1;
        self.armSearchTimer();

        const dim = Date.daysInMonth(self.shown.year, self.shown.month);
        const v = parseAsciiDigits(self.search[0..self.search_len]);
        if (self.search_len == 1 and v == 0) return true; // allow leading zero ("05")
        if (v >= 1 and v <= dim) {
            const cand: Date = .{ .year = self.shown.year, .month = self.shown.month, .day = @intCast(v) };
            if (self.inRange(cand)) self.moveCursor(cand);
            return true;
        }
        if (self.search_len == 2) {
            self.search[0] = c;
            self.search_len = 1;
            const d1 = c - '0';
            if (d1 >= 1 and d1 <= dim) {
                const cand: Date = .{ .year = self.shown.year, .month = self.shown.month, .day = d1 };
                if (self.inRange(cand)) self.moveCursor(cand);
            }
        }
        return true;
    }

    fn findMonthByPrefix(self: *const Calendar, prefix: []const u8, start_month: u8) ?u8 {
        for (0..12) |k| {
            const m: u8 = @intCast(((@as(usize, start_month) - 1 + k) % 12) + 1);
            if (!self.monthInRange(self.shown.year, m)) continue;
            if (startsWithIgnoreCase(datetime.month_names[m - 1], prefix)) return m;
        }
        return null;
    }

    fn moveToMonth(self: *Calendar, m: u8) void {
        const day = @min(self.cursor.day, Date.daysInMonth(self.shown.year, m));
        self.moveCursor(.{ .year = self.shown.year, .month = m, .day = day });
    }

    fn typeMonthAlpha(self: *Calendar, c: u8) bool {
        if (self.search_kind != .alpha) {
            self.search_kind = .alpha;
            self.search_len = 0;
        }
        if (self.search_len < self.search.len) {
            self.search[self.search_len] = c;
            self.search_len += 1;
        }
        self.armSearchTimer();

        const cycling = self.search_len == 2 and self.search[0] == self.search[1];
        if (cycling) self.search_len = 1;
        const start: u8 = if (cycling) (self.cursor.month % 12) + 1 else 1;
        if (self.findMonthByPrefix(self.search[0..self.search_len], start)) |m| {
            self.moveToMonth(m);
            return true;
        }
        if (self.search_len > 1) {
            self.search[0] = c;
            self.search_len = 1;
            if (self.findMonthByPrefix(self.search[0..1], 1)) |m| {
                self.moveToMonth(m);
            }
        }
        return true;
    }

    fn typeMonthDigit(self: *Calendar, c: u8) bool {
        if (self.search_kind != .digits or self.search_len >= 2) {
            self.search_kind = .digits;
            self.search_len = 0;
        }
        self.search[self.search_len] = c;
        self.search_len += 1;
        self.armSearchTimer();

        const v = parseAsciiDigits(self.search[0..self.search_len]);
        if (self.search_len == 1 and v == 0) return true; // allow leading zero ("09")
        if (v >= 1 and v <= 12) {
            const m: u8 = @intCast(v);
            if (self.monthInRange(self.shown.year, m)) self.moveToMonth(m);
            return true;
        }
        if (self.search_len == 2) {
            self.search[0] = c;
            self.search_len = 1;
            const m1 = c - '0';
            if (m1 >= 1 and m1 <= 12 and self.monthInRange(self.shown.year, m1)) self.moveToMonth(m1);
        }
        return true;
    }

    fn typeYearDigit(self: *Calendar, c: u8) bool {
        if (self.search_kind != .digits or self.search_len >= 4) {
            self.search_kind = .digits;
            self.search_len = 0;
        }
        self.search[self.search_len] = c;
        self.search_len += 1;
        self.armSearchTimer();
        if (self.search_len == 4) {
            const y: i32 = @intCast(parseAsciiDigits(self.search[0..4]));
            self.clearSearch();
            if (self.yearInRange(y)) {
                const day = @min(self.cursor.day, Date.daysInMonth(y, self.cursor.month));
                self.moveCursor(.{ .year = y, .month = self.cursor.month, .day = day });
            } else {
                self.base.invalidate();
            }
        } else {
            self.base.invalidate();
        }
        return true;
    }

    /// Incremental keyboard type-ahead; returns whether `cp` was handled.
    pub fn typed(self: *Calendar, cp: u21) bool {
        if (cp > 127) return false;
        const ch: u8 = @intCast(cp);
        const is_alpha = std.ascii.isAlphabetic(ch);
        const is_digit = std.ascii.isDigit(ch);
        if (!is_alpha and !is_digit) return false;
        return switch (self.view) {
            .days => if (is_alpha) self.typeDayAlpha(std.ascii.toLower(ch)) else self.typeDayDigit(ch),
            .months => if (is_alpha) self.typeMonthAlpha(std.ascii.toLower(ch)) else self.typeMonthDigit(ch),
            .years => if (is_digit) self.typeYearDigit(ch) else false,
        };
    }

    /// The calendar keys; returns whether `k` was one.
    pub fn key(self: *Calendar, k: platform.KeyEvent) bool {
        if (k.mods.alt) return false;
        if (k.key == .backspace and k.mods.only(.none)) {
            if (self.search_len > 0) {
                self.search_len -= 1;
                if (self.search_len == 0) self.clearSearch() else self.armSearchTimer();
                self.base.invalidate();
                return true;
            }
            return self.in_popup;
        }
        const c = self.cursor;
        if (k.key == .t and k.mods.only(.{ .ctrl = true })) {
            self.clearSearch();
            self.view = .days;
            self.hot = .none;
            self.moveCursor(today(self.base.ui));
            return true;
        }
        switch (self.view) {
            .days => {
                if (k.key == .up and k.mods.only(.{ .ctrl = true })) {
                    self.setMode(.months);
                    return true;
                }
                const next: Date = switch (k.key) {
                    .left => c.addDays(-1),
                    .right => c.addDays(1),
                    .up => c.addDays(-7),
                    .down => c.addDays(7),
                    .page_up => c.addMonths(if (k.mods.ctrl) -12 else -1),
                    .page_down => c.addMonths(if (k.mods.ctrl) 12 else 1),
                    .home => c.firstOfMonth(),
                    .end => .{ .year = c.year, .month = c.month, .day = Date.daysInMonth(c.year, c.month) },
                    .enter, .space => {
                        self.pick(c);
                        return true;
                    },
                    else => return false,
                };
                self.clearSearch();
                self.moveCursor(next);
                return true;
            },
            .months => {
                if (k.key == .up and k.mods.only(.{ .ctrl = true })) {
                    self.setMode(.years);
                    return true;
                }
                if ((k.key == .down and k.mods.only(.{ .ctrl = true })) or
                    ((k.key == .enter or k.key == .space or k.key == .escape) and k.mods.only(.none)))
                {
                    self.setMode(.days);
                    return true;
                }
                const next: Date = switch (k.key) {
                    .left => c.addMonths(-1),
                    .right => c.addMonths(1),
                    .up => c.addMonths(-4),
                    .down => c.addMonths(4),
                    .page_up => c.addYears(-1),
                    .page_down => c.addYears(1),
                    .home => .{ .year = c.year, .month = 1, .day = @min(c.day, 31) },
                    .end => .{ .year = c.year, .month = 12, .day = @min(c.day, 31) },
                    else => return false,
                };
                self.clearSearch();
                self.moveCursor(next);
                return true;
            },
            .years => {
                if ((k.key == .down and k.mods.only(.{ .ctrl = true })) or
                    ((k.key == .enter or k.key == .space or k.key == .escape) and k.mods.only(.none)))
                {
                    self.setMode(.months);
                    return true;
                }
                const dec = decadeStart(c.year);
                const next: Date = switch (k.key) {
                    .left => c.addYears(-1),
                    .right => c.addYears(1),
                    .up => c.addYears(-4),
                    .down => c.addYears(4),
                    .page_up => c.addYears(-10),
                    .page_down => c.addYears(10),
                    .home => .{ .year = dec, .month = c.month, .day = @min(c.day, Date.daysInMonth(dec, c.month)) },
                    .end => .{ .year = dec + 9, .month = c.month, .day = @min(c.day, Date.daysInMonth(dec + 9, c.month)) },
                    else => return false,
                };
                self.clearSearch();
                self.moveCursor(next);
                return true;
            },
        }
    }

    // ------------------------------------------------------------ geometry & hit-testing

    fn prevRect() gfx.Rect {
        return .{ .x = width - pad - 2 * 32 - 4, .y = pad + 4, .w = 32, .h = 32 };
    }
    fn nextRect() gfx.Rect {
        return .{ .x = width - pad - 32, .y = pad + 4, .w = 32, .h = 32 };
    }

    pub fn todayRect() gfx.Rect {
        const fy = body_top + body_h;
        return .{ .x = pad + 2, .y = fy + 6, .w = 64, .h = 26 };
    }

    const HeaderRects = struct {
        month: ?gfx.Rect = null,
        year: ?gfx.Rect = null,
    };

    fn measureHeaderText(self: *const Calendar, text: []const u8) f32 {
        if (self.base.ui) |ui| {
            if (gfx.TextLayout.init(ui.textSystem(), text, ui.theme.body_strong, .{})) |l| {
                var layout = l;
                defer layout.deinit();
                return layout.size().w;
            } else |_| {}
        }
        return @as(f32, @floatFromInt(text.len)) * 8.0;
    }

    pub fn headerRects(self: *const Calendar) HeaderRects {
        const btn_pad_x: f32 = 7;
        const max_right = prevRect().x - 4;
        var ybuf: [16]u8 = undefined;
        const year_str = std.fmt.bufPrint(&ybuf, "{d}", .{self.shown.year}) catch "2000";
        switch (self.view) {
            .days => {
                const m_str = datetime.month_names[self.shown.month - 1];
                const mw = @min(self.measureHeaderText(m_str) + 2 * btn_pad_x, max_right - (pad + 2) - 48);
                const mr: gfx.Rect = .{ .x = pad + 2, .y = pad + 4, .w = @max(24, mw), .h = 32 };
                const yx = mr.right() + 2;
                const yw = @min(self.measureHeaderText(year_str) + 2 * btn_pad_x, @max(0, max_right - yx));
                const yr: gfx.Rect = .{ .x = yx, .y = pad + 4, .w = @max(24, yw), .h = 32 };
                return .{ .month = mr, .year = yr };
            },
            .months => {
                const yw = @min(self.measureHeaderText(year_str) + 2 * btn_pad_x, max_right - (pad + 2));
                const yr: gfx.Rect = .{ .x = pad + 2, .y = pad + 4, .w = @max(24, yw), .h = 32 };
                return .{ .month = null, .year = yr };
            },
            .years => return .{},
        }
    }

    fn cellRect(i: usize) gfx.Rect {
        const col: f32 = @floatFromInt(i % 7);
        const row: f32 = @floatFromInt(i / 7);
        return .{ .x = pad + col * cell, .y = pad + header_h + weekday_h + row * cell, .w = cell, .h = cell };
    }

    /// Cell `i` (0..11) in the 4×3 month or year grid.
    pub fn tileRect(i: usize) gfx.Rect {
        const col: f32 = @floatFromInt(i % 4);
        const row: f32 = @floatFromInt(i / 4);
        const tw = (7 * cell) / 4.0;
        const th = (body_h - 2 * grid_margin_y) / 3.0;
        return .{
            .x = pad + col * tw,
            .y = body_top + grid_margin_y + row * th,
            .w = tw,
            .h = th,
        };
    }

    fn hitTest(self: *const Calendar, p: gfx.Point) Hot {
        if (prevRect().contains(p)) return .prev;
        if (nextRect().contains(p)) return .next;
        const hdr = self.headerRects();
        if (hdr.month) |mr| if (mr.contains(p)) return .header_month;
        if (hdr.year) |yr| if (yr.contains(p)) return .header_year;
        if (todayRect().contains(p)) return .today_btn;
        switch (self.view) {
            .days => {
                const top = pad + header_h + weekday_h;
                if (p.x < pad or p.x >= pad + 7 * cell or p.y < top or p.y >= top + 6 * cell) return .none;
                const col: usize = @intFromFloat((p.x - pad) / cell);
                const row: usize = @intFromFloat((p.y - top) / cell);
                return .{ .day = self.gridStart().addDays(@intCast(row * 7 + col)) };
            },
            .months, .years => {
                const top = body_top + grid_margin_y;
                const gh = body_h - 2 * grid_margin_y;
                if (p.x < pad or p.x >= pad + 7 * cell or p.y < top or p.y >= top + gh) return .none;
                const col: usize = @min(3, @as(usize, @intFromFloat((p.x - pad) / ((7 * cell) / 4.0))));
                const row: usize = @min(2, @as(usize, @intFromFloat((p.y - top) / (gh / 3.0))));
                const idx = row * 4 + col;
                if (self.view == .months) return .{ .month = @intCast(idx + 1) };
                return .{ .year = decadeStart(self.shown.year) - 1 + @as(i32, @intCast(idx)) };
            },
        }
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(Calendar);
        self.clearSearch();
        for (&self.day_text) |*c| c.drop();
        for (&self.weekday_text) |*c| c.drop();
        for (&self.month_text) |*c| c.drop();
        self.today_text.drop();
        w.gpa.destroy(self);
    }

    fn measure(_: *Widget, _: *Ui, _: gfx.Size) gfx.Size {
        return .{ .w = width, .h = height };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(Calendar);
        const t = ctx.theme;
        const c = ctx.canvas;
        const b = w.localBounds();
        if (self.needs_today) {
            // Created without a date: start on today once the platform can tell.
            self.needs_today = false;
            self.setView(today(ctx.ui), self.selected);
        }
        if (self.in_popup) {
            c.fillRect(b, t.popup_bg);
            c.strokeRect(b.inset(0.5), t.popup_border, 1);
        } else {
            c.fillRoundRect(b, t.card_radius, t.control_bg);
            c.strokeRoundRect(b.inset(0.5), t.card_radius, t.control_border, 1);
        }

        // Header: clickable Month / Year buttons (or decade range) and prev/next arrows.
        const hdr = self.headerRects();
        var ybuf: [32]u8 = undefined;
        switch (self.view) {
            .days => {
                if (hdr.month) |mr| {
                    if (self.hot == .header_month) c.fillRoundRect(mr, t.radius, t.subtle_hover);
                    const m_str = datetime.month_names[self.shown.month - 1];
                    if (gfx.TextLayout.init(ctx.ui.textSystem(), m_str, t.body_strong, .{})) |l| {
                        var layout = l;
                        defer layout.deinit();
                        c.drawText(&layout, .{ .x = mr.x + (mr.w - layout.size().w) / 2, .y = mr.y + (mr.h - layout.size().h) / 2 }, t.text);
                    } else |_| {}
                }
                if (hdr.year) |yr| {
                    if (self.hot == .header_year) c.fillRoundRect(yr, t.radius, t.subtle_hover);
                    const y_str = std.fmt.bufPrint(&ybuf, "{d}", .{self.shown.year}) catch "";
                    if (gfx.TextLayout.init(ctx.ui.textSystem(), y_str, t.body_strong, .{})) |l| {
                        var layout = l;
                        defer layout.deinit();
                        c.drawText(&layout, .{ .x = yr.x + (yr.w - layout.size().w) / 2, .y = yr.y + (yr.h - layout.size().h) / 2 }, t.text);
                    } else |_| {}
                }
            },
            .months => {
                if (hdr.year) |yr| {
                    if (self.hot == .header_year) c.fillRoundRect(yr, t.radius, t.subtle_hover);
                    const y_str = std.fmt.bufPrint(&ybuf, "{d}", .{self.shown.year}) catch "";
                    if (gfx.TextLayout.init(ctx.ui.textSystem(), y_str, t.body_strong, .{})) |l| {
                        var layout = l;
                        defer layout.deinit();
                        c.drawText(&layout, .{ .x = yr.x + (yr.w - layout.size().w) / 2, .y = yr.y + (yr.h - layout.size().h) / 2 }, t.text);
                    } else |_| {}
                }
            },
            .years => {
                const dec = decadeStart(self.shown.year);
                const dec_str = std.fmt.bufPrint(&ybuf, "{d} \u{2013} {d}", .{ dec, dec + 9 }) catch "";
                var dec_w: f32 = 84;
                if (gfx.TextLayout.init(ctx.ui.textSystem(), dec_str, t.body_strong, .{})) |l| {
                    var layout = l;
                    defer layout.deinit();
                    dec_w = layout.size().w;
                    c.drawText(&layout, .{ .x = pad + 8, .y = pad + (header_h - layout.size().h) / 2 }, t.text);
                } else |_| {}
                if (self.search_kind == .digits and self.search_len > 0 and self.search_len < 4) {
                    var pbuf: [4]u8 = .{ '_', '_', '_', '_' };
                    @memcpy(pbuf[0..self.search_len], self.search[0..self.search_len]);
                    if (gfx.TextLayout.init(ctx.ui.textSystem(), &pbuf, t.caption, .{})) |l| {
                        var layout = l;
                        defer layout.deinit();
                        const pw = layout.size().w + 10;
                        const ph = layout.size().h + 6;
                        const px = pad + 8 + dec_w + 8;
                        const pr: gfx.Rect = .{ .x = px, .y = pad + (header_h - ph) / 2, .w = pw, .h = ph };
                        if (pr.right() <= prevRect().x - 4) {
                            c.fillRoundRect(pr, t.radius, t.subtle_selected);
                            c.drawText(&layout, .{ .x = pr.x + 5, .y = pr.y + 3 }, t.text_muted);
                        }
                    } else |_| {}
                }
            },
        }
        for ([_]struct { r: gfx.Rect, hot: bool, dir: f32 }{
            .{ .r = prevRect(), .hot = self.hot == .prev, .dir = -1 },
            .{ .r = nextRect(), .hot = self.hot == .next, .dir = 1 },
        }) |a| {
            if (a.hot) c.fillRoundRect(a.r, t.radius, t.subtle_hover);
            const m = a.r.center();
            const s: gfx.Stroke = .{ .width = 1.25, .cap = .round };
            c.drawLine(.{ .x = m.x + 2 * a.dir * -1, .y = m.y - 4.5 }, .{ .x = m.x + 2.5 * a.dir, .y = m.y }, t.text_muted, s);
            c.drawLine(.{ .x = m.x + 2.5 * a.dir, .y = m.y }, .{ .x = m.x + 2 * a.dir * -1, .y = m.y + 4.5 }, t.text_muted, s);
        }

        const now = today(ctx.ui);
        const show_cursor = self.in_popup or (w.flags.focused and ctx.ui.focus_visible and ctx.ui.window_focused);

        switch (self.view) {
            .days => self.paintDays(ctx, now, show_cursor),
            .months => self.paintMonths(ctx, now, show_cursor),
            .years => self.paintYears(ctx, now, show_cursor),
        }

        // Footer: divider and "Today" button.
        const fy = body_top + body_h;
        c.fillRect(.{ .x = pad, .y = fy + 2, .w = width - 2 * pad, .h = 1 }, t.divider);
        const tr = todayRect();
        const today_ok = self.inRange(now);
        if (today_ok and self.hot == .today_btn) c.fillRoundRect(tr, t.radius, t.subtle_hover);
        if (self.today_text.get(ctx.ui, "Today", t.body, .{})) |l| {
            const tc = if (today_ok) t.accent else t.text_disabled;
            c.drawText(l, .{ .x = tr.x + (tr.w - l.size().w) / 2, .y = tr.y + (tr.h - l.size().h) / 2 }, tc);
        }
    }

    fn paintDays(self: *Calendar, ctx: *core.PaintContext, now: Date, show_cursor: bool) void {
        const t = ctx.theme;
        const c = ctx.canvas;
        // Weekday names.
        const first = @intFromEnum(self.firstWeekday());
        for (0..7) |col| {
            const wd = (first + col) % 7;
            const r: gfx.Rect = .{ .x = pad + @as(f32, @floatFromInt(col)) * cell, .y = pad + header_h, .w = cell, .h = weekday_h };
            if (self.weekday_text[wd].get(ctx.ui, datetime.weekday_short[wd], t.caption, .{})) |l| {
                c.drawText(l, .{ .x = r.x + (r.w - l.size().w) / 2, .y = r.y + (r.h - l.size().h) / 2 }, t.text_muted);
            }
        }
        // Days.
        const start = self.gridStart();
        for (0..42) |i| {
            const d = start.addDays(@intCast(i));
            const r = cellRect(i);
            const disc = r.inset(3);
            const outside = d.month != self.shown.month;
            const enabled = self.inRange(d);
            const is_selected = if (self.selected) |s| s.eql(d) else false;
            const is_today = now.eql(d);
            const is_hot = self.hot == .day and self.hot.day.eql(d) and enabled;
            const is_cursor = show_cursor and self.cursor.eql(d);
            if (is_selected) {
                c.fillEllipse(disc, if (is_hot) t.accent_hover else t.accent);
            } else if (is_hot) {
                c.fillEllipse(disc, t.subtle_hover);
            } else if (is_cursor) {
                c.fillEllipse(disc, t.subtle_selected);
            }
            if (is_today and !is_selected) c.strokeEllipse(disc.inset(0.5), t.accent, 1.5);
            if (is_cursor) c.strokeEllipse(disc.inset(-1.5), t.focus_ring, t.focus_ring_width);
            var nb: [2]u8 = undefined;
            const label = std.fmt.bufPrint(&nb, "{d}", .{d.day}) catch continue;
            const color = if (is_selected) t.on_accent else if (!enabled) t.text_disabled else if (outside) t.text_muted else if (is_today) t.accent else t.text;
            if (self.day_text[d.day - 1].get(ctx.ui, label, t.body, .{})) |l| {
                c.drawText(l, .{ .x = r.x + (r.w - l.size().w) / 2, .y = r.y + (r.h - l.size().h) / 2 }, color);
            }
        }
    }

    fn paintMonths(self: *Calendar, ctx: *core.PaintContext, now: Date, show_cursor: bool) void {
        const t = ctx.theme;
        const c = ctx.canvas;
        const radius: f32 = 6;
        for (0..12) |i| {
            const m: u8 = @intCast(i + 1);
            const r = tileRect(i);
            const pill: gfx.Rect = .{ .x = r.x + 4, .y = r.y + (r.h - 46) / 2, .w = r.w - 8, .h = 46 };
            const enabled = self.monthInRange(self.shown.year, m);
            const is_selected = if (self.selected) |s| s.year == self.shown.year and s.month == m else false;
            const is_now = now.year == self.shown.year and now.month == m;
            const is_hot = self.hot == .month and self.hot.month == m and enabled;
            const is_cursor = show_cursor and self.cursor.year == self.shown.year and self.cursor.month == m;
            if (is_selected) {
                c.fillRoundRect(pill, radius, if (is_hot) t.accent_hover else t.accent);
            } else if (is_hot) {
                c.fillRoundRect(pill, radius, t.subtle_hover);
            } else if (is_cursor) {
                c.fillRoundRect(pill, radius, t.subtle_selected);
            }
            if (is_now and !is_selected) c.strokeRoundRect(pill.inset(0.5), radius, t.accent, 1.5);
            if (is_cursor) c.strokeRoundRect(pill.inset(-1.5), radius + 1.5, t.focus_ring, t.focus_ring_width);
            const color = if (is_selected) t.on_accent else if (!enabled) t.text_disabled else if (is_now) t.accent else t.text;
            if (self.month_text[i].get(ctx.ui, datetime.month_short[i], t.body, .{})) |l| {
                c.drawText(l, .{ .x = r.x + (r.w - l.size().w) / 2, .y = r.y + (r.h - l.size().h) / 2 }, color);
            }
        }
    }

    fn paintYears(self: *Calendar, ctx: *core.PaintContext, now: Date, show_cursor: bool) void {
        const t = ctx.theme;
        const c = ctx.canvas;
        const dec = decadeStart(self.shown.year);
        const radius: f32 = 6;
        for (0..12) |i| {
            const y: i32 = dec - 1 + @as(i32, @intCast(i));
            const r = tileRect(i);
            const pill: gfx.Rect = .{ .x = r.x + 4, .y = r.y + (r.h - 46) / 2, .w = r.w - 8, .h = 46 };
            const outside = y < dec or y > dec + 9;
            const enabled = self.yearInRange(y);
            const is_selected = if (self.selected) |s| s.year == y else false;
            const is_now = now.year == y;
            const is_hot = self.hot == .year and self.hot.year == y and enabled;
            const is_cursor = show_cursor and self.cursor.year == y;
            if (is_selected) {
                c.fillRoundRect(pill, radius, if (is_hot) t.accent_hover else t.accent);
            } else if (is_hot) {
                c.fillRoundRect(pill, radius, t.subtle_hover);
            } else if (is_cursor) {
                c.fillRoundRect(pill, radius, t.subtle_selected);
            }
            if (is_now and !is_selected) c.strokeRoundRect(pill.inset(0.5), radius, t.accent, 1.5);
            if (is_cursor) c.strokeRoundRect(pill.inset(-1.5), radius + 1.5, t.focus_ring, t.focus_ring_width);
            var yb: [16]u8 = undefined;
            const label = std.fmt.bufPrint(&yb, "{d}", .{y}) catch continue;
            const color = if (is_selected) t.on_accent else if (!enabled) t.text_disabled else if (outside) t.text_muted else if (is_now) t.accent else t.text;
            if (gfx.TextLayout.init(ctx.ui.textSystem(), label, t.body, .{})) |l| {
                var layout = l;
                defer layout.deinit();
                c.drawText(&layout, .{ .x = r.x + (r.w - layout.size().w) / 2, .y = r.y + (r.h - layout.size().h) / 2 }, color);
            } else |_| {}
        }
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(Calendar);
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_move => |m| {
                const h = self.hitTest(m.pos);
                if (!std.meta.eql(h, self.hot)) {
                    self.hot = h;
                    w.invalidate();
                }
            },
            .pointer_leave => {
                self.hot = .none;
                w.invalidate();
            },
            .pointer_down => |b| if (b.button == .left) {
                self.clearSearch();
                if (!self.in_popup) ctx.focus(w);
                switch (self.hitTest(b.pos)) {
                    .header_month => self.setMode(.months),
                    .header_year => self.setMode(.years),
                    .prev => self.stepPage(-1),
                    .next => self.stepPage(1),
                    .today_btn => self.pick(today(self.base.ui)),
                    .day => |d| self.pick(d),
                    .month => |m| if (self.monthInRange(self.shown.year, m)) {
                        const day = @min(self.cursor.day, Date.daysInMonth(self.shown.year, m));
                        self.moveCursor(.{ .year = self.shown.year, .month = m, .day = day });
                        self.setMode(.days);
                    },
                    .year => |y| if (self.yearInRange(y)) {
                        const day = @min(self.cursor.day, Date.daysInMonth(y, self.cursor.month));
                        self.moveCursor(.{ .year = y, .month = self.cursor.month, .day = day });
                        self.setMode(.months);
                    },
                    .none => {},
                }
                ctx.handle();
            },
            .wheel => |wh| {
                if (wh.delta.y != 0) self.stepPage(if (wh.delta.y > 0) -1 else 1);
                ctx.handle();
            },
            .key_down => |k| if (self.key(k)) {
                if (!self.in_popup) ctx.ui.focus_visible = true;
                ctx.handle();
            },
            .text => |cp| if (self.typed(cp)) {
                if (!self.in_popup) ctx.ui.focus_visible = true;
                ctx.handle();
            },
            .timer => |id| if (id == self.search_timer) {
                self.clearSearch();
                w.invalidate();
            },
            .focus_in => w.invalidate(),
            .focus_out => {
                self.clearSearch();
                w.invalidate();
            },
            else => {},
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(Calendar);
        const S = struct {
            var buf: [16]u8 = undefined;
        };
        return .{ .role = .calendar, .name = "Calendar", .value = if (self.selected) |s| s.iso(&S.buf) else null, .read_only = true };
    }
};

pub const DatePicker = struct {
    base: Widget,
    box: *TextBox,
    button: *CalButton,
    calendar: *Calendar,
    popup: core.Popup = undefined,
    value: ?Date,
    min: ?Date,
    max: ?Date,
    locale: ?Locale,
    on_change: core.Callback(*DatePicker),
    /// A day was picked in the calendar (after on_change, if it changed).
    on_pick: core.Callback(*DatePicker) = .none,
    /// The field lost keyboard focus (after reading what was typed).
    on_blur: core.Callback(*DatePicker) = .none,
    /// The field shows text from before the locale was known (set at the next arrange).
    text_stale: bool = true,
    /// The placeholder (the format hint) waits on the locale too.
    hint_stale: bool = true,
    custom_placeholder: bool,
    /// Suppress the WM_CHAR(' ') that follows picking a date or drilling down with Space.
    swallow_space: bool = false,
    /// Wheel movement not yet turned into a step (touchpads send fractions of a notch).
    wheel_acc: f32 = 0,
    buf: [40]u8 = undefined,
    /// Cached sample date width for `sample_style` and `sample_buf[0..sample_len]`.
    sample_w: ?f32 = null,
    sample_style: gfx.TextStyle = .{},
    sample_buf: [40]u8 = undefined,
    sample_len: usize = 0,

    const button_w: f32 = 32;

    const DatePart = enum { year, month, day };
    const DateSegment = struct { part: DatePart, start: usize, end: usize };

    pub const Options = struct {
        /// The initial date (null: empty, showing the placeholder).
        value: ?Date = null,
        /// The earliest date that can be picked or typed (null: no limit).
        min: ?Date = null,
        /// The latest date that can be picked or typed (null: no limit).
        max: ?Date = null,
        /// How dates are written and read (null: the user's regional settings).
        locale: ?Locale = null,
        /// Shown while empty (null: the date format, such as "dd/mm/yyyy").
        placeholder: ?[]const u8 = null,
        /// The date changed (picked, stepped, or typed and confirmed).
        on_change: core.Callback(*DatePicker) = .none,
        /// Disabled controls are greyed out, ignore input and are skipped by Tab.
        enabled: bool = true,
        layout: core.Layout = .{ .align_x = .start, .align_y = .start },
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .event = event,
        .describe = describe,
        .act = act,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*DatePicker {
        const self = try gpa.create(DatePicker);
        errdefer gpa.destroy(self);
        const box = try TextBox.create(gpa, .{ .placeholder = opts.placeholder orelse "" });
        errdefer box.base.destroy();
        const button = try gpa.create(CalButton);
        errdefer gpa.destroy(button);
        const cal = try Calendar.create(gpa, .{ .selected = opts.value, .date = opts.value, .min = opts.min, .max = opts.max });
        errdefer cal.base.destroy();
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .box = box,
            .button = button,
            .calendar = cal,
            .value = opts.value,
            .min = opts.min,
            .max = opts.max,
            .locale = opts.locale,
            .on_change = opts.on_change,
            .custom_placeholder = opts.placeholder != null,
        };
        button.* = .{ .base = .init(&CalButton.vtable, gpa, .{}), .picker = self };
        cal.in_popup = true;
        cal.base.flags.focusable = false;
        cal.on_pick = .of(DatePicker, self, onPick);
        box.trailing = button_w;
        box.on_submit = .of(DatePicker, self, onSubmit);
        box.on_blur = .of(DatePicker, self, onBlur);
        try self.base.addChild(&box.base);
        try self.base.addChild(&button.base);
        self.popup = .init(&self.base, &cal.base);
        self.popup.on_dismissed = .of(DatePicker, self, onDismissed);
        self.base.flags.enabled = opts.enabled;
        return self;
    }

    pub fn widget(self: *DatePicker) *Widget {
        return &self.base;
    }

    pub fn date(self: *const DatePicker) ?Date {
        return self.value;
    }

    /// The text currently in the field.
    pub fn text(self: *const DatePicker) []const u8 {
        return self.box.text();
    }

    /// Sets the date (null: empty) without calling on_change.
    pub fn setDate(self: *DatePicker, d: ?Date) void {
        self.value = if (d) |v| clampCalendarDate(v, self.min, self.max) else null;
        self.showValue();
    }

    pub fn setRange(self: *DatePicker, min: ?Date, max: ?Date) void {
        self.min = min;
        self.max = max;
        self.calendar.min = min;
        self.calendar.max = max;
        if (self.value) |v| self.setDate(v);
    }

    pub fn isOpen(self: *const DatePicker) bool {
        return self.popup.isOpen();
    }

    /// Changes how dates are written and read (null: the user's regional settings).
    pub fn setLocale(self: *DatePicker, l: ?Locale) void {
        self.locale = l;
        self.hint_stale = true;
        self.showValue();
    }

    fn loc(self: *const DatePicker) Locale {
        return localeOf(self.base.ui, self.locale);
    }

    /// Writes the value into the field in the user's format.
    fn showValue(self: *DatePicker) void {
        const s = if (self.value) |v| datetime.formatDate(v, self.loc(), &self.buf) else "";
        self.box.setText(s) catch {};
        self.text_stale = self.base.ui == null;
        self.base.invalidate();
        self.base.a11yChanged(.value);
    }

    /// Sets the value and, if it changed, tells on_change.
    fn change(self: *DatePicker, d: ?Date) void {
        const old = self.value;
        self.setDate(d);
        const same = if (old) |o| (if (self.value) |v| o.eql(v) else false) else self.value == null;
        if (!same) self.on_change.call(self);
    }

    /// Reads what was typed: a date (in range) becomes the value; empty clears it; anything
    /// else puts the old value back.
    pub fn commitText(self: *DatePicker) void {
        const t = std.mem.trim(u8, self.box.text(), &std.ascii.whitespace);
        if (t.len == 0) return self.change(null);
        const ref = self.value orelse today(self.base.ui);
        if (datetime.parseDate(t, self.loc(), ref)) |d| {
            if (self.calendar.inRange(d)) return self.change(d);
        }
        self.showValue();
    }

    /// Finds the 3 numeric segments (year, month, day) in a formatted or numeric date string.
    fn dateSegments(s: []const u8, l: Locale) ?[3]DateSegment {
        var starts: [3]usize = undefined;
        var ends: [3]usize = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (std.ascii.isDigit(c)) {
                if (n == 3) return null;
                starts[n] = i;
                while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
                ends[n] = i;
                n += 1;
            } else if (std.ascii.isAlphabetic(c)) {
                return null;
            } else {
                i += 1;
            }
        }
        if (n != 3) return null;
        const order: [3]DatePart = if (ends[0] - starts[0] >= 3)
            .{ .year, .month, .day }
        else switch (l.date_order) {
            .ymd => .{ .year, .month, .day },
            .dmy => .{ .day, .month, .year },
            .mdy => .{ .month, .day, .year },
        };
        return .{
            .{ .part = order[0], .start = starts[0], .end = ends[0] },
            .{ .part = order[1], .start = starts[1], .end = ends[1] },
            .{ .part = order[2], .start = starts[2], .end = ends[2] },
        };
    }

    fn activePart(self: *const DatePicker) DatePart {
        const s = self.box.text();
        const segs = dateSegments(s, self.loc()) orelse return .day;
        const s0 = self.box.edit.selStart();
        const s1 = self.box.edit.selEnd();
        if (s0 == 0 and s1 == s.len) return .day;
        const pos = if (s0 != s1) s1 else self.box.edit.caret;
        if (pos <= segs[0].end) return segs[0].part;
        if (pos <= segs[1].end) return segs[1].part;
        return segs[2].part;
    }

    fn selectPart(self: *DatePicker, part: DatePart) void {
        const segs = dateSegments(self.box.text(), self.loc()) orelse {
            self.box.selectAll();
            return;
        };
        for (segs) |seg| {
            if (seg.part == part) {
                self.box.select(seg.start, seg.end);
                return;
            }
        }
        self.box.selectAll();
    }

    /// Jumps selection to the next date segment when typing a delimiter in a segmented date.
    fn jumpNextSegment(self: *DatePicker) bool {
        const s = self.box.text();
        const segs = dateSegments(s, self.loc()) orelse return false;
        const s0 = self.box.edit.selStart();
        const s1 = self.box.edit.selEnd();
        const cur_idx: usize = if (s0 == 0 and s1 == s.len)
            0
        else blk: {
            const pos = if (s0 != s1) s1 else self.box.edit.caret;
            if (pos <= segs[0].end) break :blk 0;
            if (pos <= segs[1].end) break :blk 1;
            break :blk 2;
        };
        const next_idx = @min(2, cur_idx + 1);
        self.box.select(segs[next_idx].start, segs[next_idx].end);
        return true;
    }

    /// True when the caret/selection is inside the month or year segment of an existing 3-part date.
    fn editingMonthOrYear(self: *const DatePicker) bool {
        const s = self.box.text();
        const segs = dateSegments(s, self.loc()) orelse return false;
        const s0 = self.box.edit.selStart();
        const s1 = self.box.edit.selEnd();
        if (s0 == 0 and s1 == s.len) return false;
        const pos = if (s0 != s1) s1 else self.box.edit.caret;
        const part = if (pos <= segs[0].end) segs[0].part else if (pos <= segs[1].end) segs[1].part else segs[2].part;
        return part == .month or part == .year;
    }

    fn canPaste(self: *DatePicker) bool {
        const ui = self.base.ui orelse return true;
        const clip = (ui.platform.clipboardText(self.base.gpa) catch return true) orelse return true;
        defer self.base.gpa.free(clip);
        var sim: [64]u8 = undefined;
        const cur = self.box.text();
        const cand = simulateInsert(&sim, cur, self.box.edit.selStart(), self.box.edit.selEnd(), firstLine(clip)) orelse return false;
        return datetime.isValidDateInput(cand, self.loc(), .{ .check_day_for_month = true });
    }

    /// Steps whichever segment the caret is in by `delta` (+1 = Up/increase, -1 = Down/decrease).
    fn stepDate(self: *DatePicker, delta: i64) void {
        const part = self.activePart();
        self.commitText();
        if (self.value == null) {
            self.change(today(self.base.ui));
            self.selectPart(.day);
            return;
        }
        const from = self.value.?;
        const next = switch (part) {
            .year => from.addYears(delta),
            .month => from.addMonths(delta),
            .day => from.addDays(delta),
        };
        self.change(clampCalendarDate(next, self.min, self.max));
        self.selectPart(part);
    }

    pub fn open(self: *DatePicker) void {
        if (self.popup.isOpen() or !self.base.isEnabled()) return;
        const t = std.mem.trim(u8, self.box.text(), &std.ascii.whitespace);
        const now = today(self.base.ui);
        const start = (if (t.len > 0) datetime.parseDate(t, self.loc(), self.value orelse now) else null) orelse self.value orelse now;
        self.calendar.setView(start, self.value);
        _ = self.popup.show(self.base.localBounds(), .{ .w = Calendar.width, .h = Calendar.height }) catch return;
        self.button.base.invalidate();
        self.base.a11yChanged(.expand);
    }

    pub fn close(self: *DatePicker) void {
        if (!self.popup.isOpen()) return;
        self.calendar.clearSearch();
        self.popup.hide();
        self.button.base.invalidate();
        self.base.a11yChanged(.expand);
    }

    pub fn toggle(self: *DatePicker) void {
        if (self.popup.isOpen()) self.close() else self.open();
    }

    fn onPick(self: *DatePicker, cal: *Calendar) void {
        self.close();
        self.change(cal.selected);
        self.box.selectAll();
        self.on_pick.call(self);
    }

    fn onSubmit(self: *DatePicker, _: *TextBox) void {
        self.commitText();
        self.box.selectAll();
    }

    fn onBlur(self: *DatePicker, _: *TextBox) void {
        self.close();
        self.commitText();
        self.on_blur.call(self);
    }

    fn onDismissed(self: *DatePicker, _: *core.Popup) void {
        self.calendar.clearSearch();
        self.button.base.invalidate();
    }

    /// Returns whether the key was used.
    fn keyDown(self: *DatePicker, k: platform.KeyEvent) bool {
        const open_ = self.popup.isOpen();
        if ((k.key == .down or k.key == .up) and k.mods.only(.{ .alt = true }) or k.key == .f4 and k.mods.only(.none)) {
            if (open_) {
                if (self.calendar.view == .days) self.calendar.pick(self.calendar.cursor) else self.close();
            } else {
                self.open();
            }
            return true;
        }
        if (open_) {
            switch (k.key) {
                .escape => {
                    if (self.calendar.view != .days) {
                        _ = self.calendar.key(k);
                    } else {
                        self.close();
                    }
                    return true;
                },
                .tab => {
                    self.close();
                    return false; // focus still moves; leaving the field reads it
                },
                else => {
                    const used = self.calendar.key(k);
                    if (used and k.key == .space) self.swallow_space = true;
                    return used;
                },
            }
        }
        if ((k.key == .up or k.key == .down) and k.mods.only(.none)) {
            self.stepDate(if (k.key == .up) 1 else -1);
            return true;
        }
        if ((k.key == .v and k.mods.only(.{ .ctrl = true })) or (k.key == .insert and k.mods.only(.{ .shift = true }))) {
            return !self.canPaste();
        }
        return false;
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(DatePicker);
        self.popup.deinit();
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(DatePicker);
        for (w.children.items) |c| _ = c.measure(ui, available);
        var sample: [40]u8 = undefined;
        const s = datetime.formatDate(.{ .year = 2088, .month = 12, .day = 28 }, self.loc(), &sample);
        const wide = if (self.sample_w != null and self.sample_style.eql(ui.theme.body) and std.mem.eql(u8, self.sample_buf[0..self.sample_len], s))
            self.sample_w.?
        else blk: {
            var w_: f32 = 90;
            if (gfx.TextLayout.init(ui.textSystem(), s, ui.theme.body, .{})) |l| {
                var layout = l;
                defer layout.deinit();
                w_ = layout.size().w;
                @memcpy(self.sample_buf[0..s.len], s);
                self.sample_len = s.len;
                self.sample_style = ui.theme.body;
                self.sample_w = w_;
            } else |_| {}
            break :blk w_;
        };
        return .{ .w = @max(150, wide + 2 * ui.theme.control_padding_x + button_w + 8), .h = ui.theme.control_height };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(DatePicker);
        if (self.text_stale) {
            self.text_stale = false;
            if (self.value != null) self.showValue();
        }
        if (self.hint_stale) {
            self.hint_stale = false;
            if (!self.custom_placeholder) {
                var hint: [24]u8 = undefined;
                self.box.setPlaceholder(formatHint(self.loc(), &hint)) catch {};
            }
        }
        self.box.base.arrange(ui, r);
        self.button.base.arrange(ui, .{ .x = r.right() - button_w + 2, .y = r.y + 3, .w = button_w - 5, .h = @max(0, r.h - 6) });
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(DatePicker);
        // Keys typed into the field pass by here first.
        if (ctx.phase == .tunnel) {
            switch (e) {
                .key_down => |k| {
                    self.swallow_space = false;
                    if (self.keyDown(k)) ctx.handle();
                },
                .text => |cp| {
                    if (self.swallow_space and cp == ' ') {
                        self.swallow_space = false;
                        ctx.handle();
                    } else if (self.popup.isOpen()) {
                        _ = self.calendar.typed(cp);
                        ctx.handle();
                    } else if (!self.box.read_only) {
                        const l = self.loc();
                        if (isDateDelimiter(cp, l) and self.jumpNextSegment()) {
                            ctx.handle();
                        } else {
                            var ubuf: [4]u8 = undefined;
                            const n = std.unicode.utf8Encode(cp, &ubuf) catch {
                                ctx.handle();
                                return;
                            };
                            var sim: [64]u8 = undefined;
                            const cur = self.box.text();
                            const cand = simulateInsert(&sim, cur, self.box.edit.selStart(), self.box.edit.selEnd(), ubuf[0..n]) orelse {
                                ctx.handle();
                                return;
                            };
                            if (!datetime.isValidDateInput(cand, l, .{ .check_day_for_month = !self.editingMonthOrYear() })) {
                                ctx.handle();
                            }
                        }
                    }
                },
                else => {},
            }
            return;
        }
        switch (e) {
            .wheel => |wh| if (!self.popup.isOpen() and self.box.base.flags.focused) {
                self.wheel_acc += wh.delta.y;
                const notches = @trunc(self.wheel_acc);
                if (notches != 0) {
                    self.wheel_acc -= notches;
                    self.stepDate(@intFromFloat(notches));
                }
                ctx.handle();
            },
            else => {},
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(DatePicker);
        return .{
            .role = .combo_box,
            .name = "Date",
            .value = self.box.text(),
            .expand = if (self.isOpen()) .expanded else .collapsed,
        };
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        const self = w.as(DatePicker);
        switch (a) {
            .expand => self.open(),
            .collapse => self.close(),
            .set_value => |s| {
                self.box.setText(s) catch return false;
                self.commitText();
            },
            else => return false,
        }
        return true;
    }
};

/// "yyyy-mm-dd", "dd/mm/yyyy", "m/d/yyyy": what to type.
fn formatHint(l: Locale, buf: []u8) []const u8 {
    const d = if (l.pad_date) "dd" else "d";
    const m = if (l.pad_date) "mm" else "m";
    const s = l.date_separator;
    return (switch (l.date_order) {
        .ymd => std.fmt.bufPrint(buf, "yyyy{c}{s}{c}{s}", .{ s, m, s, d }),
        .dmy => std.fmt.bufPrint(buf, "{s}{c}{s}{c}yyyy", .{ d, s, m, s }),
        .mdy => std.fmt.bufPrint(buf, "{s}{c}{s}{c}yyyy", .{ m, s, d, s }),
    }) catch "";
}

/// The drop button: a small calendar glyph.
const CalButton = struct {
    base: Widget,
    picker: *DatePicker,

    const vtable: core.VTable = .{ .destroy = destroy, .measure = measure, .paint = paint, .event = event };

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(CalButton));
    }

    fn measure(_: *Widget, _: *Ui, _: gfx.Size) gfx.Size {
        return .{ .w = DatePicker.button_w, .h = 24 };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const t = ctx.theme;
        const c = ctx.canvas;
        const r = w.localBounds();
        const enabled = w.isEnabled();
        if (enabled and (w.flags.hovered or w.as(CalButton).picker.isOpen())) {
            c.fillRoundRect(r, t.radius, if (w.flags.pressed) t.subtle_pressed else t.subtle_hover);
        }
        const color = if (enabled) t.text_muted else t.text_disabled;
        const m = r.center();
        const page: gfx.Rect = .{ .x = m.x - 7, .y = m.y - 6, .w = 14, .h = 13 };
        c.strokeRoundRect(page, 2, color, 1.2);
        c.drawLine(.{ .x = page.x, .y = page.y + 4 }, .{ .x = page.right(), .y = page.y + 4 }, color, .{ .width = 1.2 });
        c.drawLine(.{ .x = m.x - 3.5, .y = page.y - 2 }, .{ .x = m.x - 3.5, .y = page.y + 1.5 }, color, .{ .width = 1.2, .cap = .round });
        c.drawLine(.{ .x = m.x + 3.5, .y = page.y - 2 }, .{ .x = m.x + 3.5, .y = page.y + 1.5 }, color, .{ .width = 1.2, .cap = .round });
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(CalButton);
        if (ctx.target != w or !ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_enter, .pointer_leave => w.invalidate(),
            .pointer_down => |b| if (b.button == .left) {
                w.flags.pressed = true;
                ctx.focus(&self.picker.box.base);
                self.picker.toggle();
                ctx.capture(w);
                ctx.handle();
            },
            .pointer_up => |b| if (b.button == .left) {
                w.flags.pressed = false;
                w.invalidate();
                ctx.handle();
            },
            .capture_lost => w.flags.pressed = false,
            else => {},
        }
    }
};
