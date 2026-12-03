//! Calendar dates and times of day, with the regional settings that format them. Plain
//! values, no time zones: a `Date` is a day on the proleptic Gregorian calendar, a `Time` a
//! wall-clock time. The platform supplies the user's `Locale` and the local `now()`.

const std = @import("std");

pub const Weekday = enum(u3) {
    monday,
    tuesday,
    wednesday,
    thursday,
    friday,
    saturday,
    sunday,
};

pub const month_names = [12][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
pub const weekday_short = [7][]const u8{ "Mo", "Tu", "We", "Th", "Fr", "Sa", "Su" };

pub const Date = struct {
    year: i32,
    /// 1–12.
    month: u8,
    /// 1–31.
    day: u8,

    /// A valid date, or null (Feb 30, month 13, ...).
    pub fn init(year: i32, month: u8, day: u8) ?Date {
        if (month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month)) return null;
        return .{ .year = year, .month = month, .day = day };
    }

    pub fn isLeap(year: i32) bool {
        return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    }

    pub fn daysInMonth(year: i32, month: u8) u8 {
        return switch (month) {
            2 => if (isLeap(year)) 29 else 28,
            4, 6, 9, 11 => 30,
            else => 31,
        };
    }

    /// Days since 1970-01-01 (negative before).
    pub fn toDays(d: Date) i64 {
        // H. Hinnant's days_from_civil.
        const y: i64 = @as(i64, d.year) - @intFromBool(d.month <= 2);
        const era = @divFloor(y, 400);
        const yoe = y - era * 400;
        const m: i64 = d.month;
        const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + d.day - 1;
        const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
        return era * 146097 + doe - 719468;
    }

    pub fn fromDays(days: i64) Date {
        const z = days + 719468;
        const era = @divFloor(z, 146097);
        const doe = z - era * 146097;
        const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
        const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
        const mp = @divFloor(5 * doy + 2, 153);
        const d = doy - @divFloor(153 * mp + 2, 5) + 1;
        const m = if (mp < 10) mp + 3 else mp - 9;
        const y = yoe + era * 400 + @intFromBool(m <= 2);
        return .{ .year = @intCast(y), .month = @intCast(m), .day = @intCast(d) };
    }

    pub fn weekday(d: Date) Weekday {
        // 1970-01-01 was a Thursday.
        return @enumFromInt(@as(u3, @intCast(@mod(d.toDays() + 3, 7))));
    }

    pub fn addDays(d: Date, n: i64) Date {
        return fromDays(d.toDays() + n);
    }

    /// Same day `n` months on, or the month's last day when it's shorter (Jan 31 + 1 → Feb 28).
    pub fn addMonths(d: Date, n: i64) Date {
        const total = @as(i64, d.year) * 12 + (d.month - 1) + n;
        const y: i32 = @intCast(@divFloor(total, 12));
        const m: u8 = @intCast(@mod(total, 12) + 1);
        return .{ .year = y, .month = m, .day = @min(d.day, daysInMonth(y, m)) };
    }

    pub fn order(a: Date, b: Date) std.math.Order {
        return std.math.order(a.toDays(), b.toDays());
    }

    pub fn eql(a: Date, b: Date) bool {
        return a.year == b.year and a.month == b.month and a.day == b.day;
    }

    /// `d` within [min, max] (either bound optional).
    pub fn clamp(d: Date, min: ?Date, max: ?Date) Date {
        if (min) |lo| if (d.order(lo) == .lt) return lo;
        if (max) |hi| if (d.order(hi) == .gt) return hi;
        return d;
    }

    pub fn firstOfMonth(d: Date) Date {
        return .{ .year = d.year, .month = d.month, .day = 1 };
    }

    /// ISO 8601: "2026-09-05".
    pub fn iso(d: Date, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(@max(0, d.year))), d.month, d.day }) catch "";
    }
};

pub const Time = struct {
    /// 0–23.
    hour: u8,
    /// 0–59.
    minute: u8,

    pub fn init(hour: u8, minute: u8) ?Time {
        if (hour > 23 or minute > 59) return null;
        return .{ .hour = hour, .minute = minute };
    }

    /// Minutes since midnight.
    pub fn minutes(t: Time) u16 {
        return @as(u16, t.hour) * 60 + t.minute;
    }

    /// From minutes since midnight (wraps past 24 hours).
    pub fn fromMinutes(m: i64) Time {
        const v: u16 = @intCast(@mod(m, 24 * 60));
        return .{ .hour = @intCast(v / 60), .minute = @intCast(v % 60) };
    }

    pub fn order(a: Time, b: Time) std.math.Order {
        return std.math.order(a.minutes(), b.minutes());
    }

    pub fn eql(a: Time, b: Time) bool {
        return a.hour == b.hour and a.minute == b.minute;
    }
};

pub const DateTime = struct {
    date: Date,
    time: Time,
};

/// How the user writes dates and times (from the system's regional settings).
pub const Locale = struct {
    date_order: DateOrder = .ymd,
    date_separator: u8 = '-',
    /// Two-digit day and month ("05/09" rather than "5/9").
    pad_date: bool = true,
    hour24: bool = true,
    /// Two-digit hours in 24-hour time ("09:30" rather than "9:30").
    pad_hour: bool = true,
    am: []const u8 = "AM",
    pm: []const u8 = "PM",
    /// The column a calendar starts its weeks with.
    first_weekday: Weekday = .monday,

    pub const DateOrder = enum { ymd, dmy, mdy };

    /// ISO dates, 24-hour time, weeks from Monday.
    pub const iso: Locale = .{};
    pub const en_us: Locale = .{ .date_order = .mdy, .date_separator = '/', .pad_date = false, .hour24 = false, .pad_hour = false, .first_weekday = .sunday };

    /// Reads a Windows-style short-date pattern ("dd/MM/yyyy", "M/d/yyyy", "yyyy-MM-dd").
    pub fn fromDatePattern(self: *Locale, pattern: []const u8) void {
        var order_buf: [3]u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        var sep_found = false;
        while (i < pattern.len) {
            const c = std.ascii.toLower(pattern[i]);
            var j = i;
            while (j < pattern.len and std.ascii.toLower(pattern[j]) == c) j += 1;
            const run = j - i;
            switch (c) {
                'd', 'm', 'y' => {
                    if (n < 3 and std.mem.indexOfScalar(u8, order_buf[0..n], c) == null) {
                        order_buf[n] = c;
                        n += 1;
                    }
                    if (c == 'd' or c == 'm') self.pad_date = run >= 2;
                },
                '\'' => {},
                else => if (!sep_found and c != ' ') {
                    self.date_separator = pattern[i];
                    sep_found = true;
                },
            }
            i = j;
        }
        if (n == 3) {
            if (std.mem.eql(u8, &order_buf, "dmy")) self.date_order = .dmy;
            if (std.mem.eql(u8, &order_buf, "mdy")) self.date_order = .mdy;
            if (std.mem.eql(u8, &order_buf, "ymd")) self.date_order = .ymd;
        }
    }

    /// Reads a Windows-style time pattern ("HH:mm:ss", "h:mm:ss tt").
    pub fn fromTimePattern(self: *Locale, pattern: []const u8) void {
        self.hour24 = std.mem.indexOfScalar(u8, pattern, 'H') != null;
        self.pad_hour = std.mem.indexOf(u8, pattern, "HH") != null or std.mem.indexOf(u8, pattern, "hh") != null;
    }
};

pub fn formatDate(d: Date, loc: Locale, buf: []u8) []const u8 {
    const s = loc.date_separator;
    const y: u32 = @intCast(@max(0, d.year));
    return (if (loc.pad_date) switch (loc.date_order) {
        .ymd => std.fmt.bufPrint(buf, "{d:0>4}{c}{d:0>2}{c}{d:0>2}", .{ y, s, d.month, s, d.day }),
        .dmy => std.fmt.bufPrint(buf, "{d:0>2}{c}{d:0>2}{c}{d:0>4}", .{ d.day, s, d.month, s, y }),
        .mdy => std.fmt.bufPrint(buf, "{d:0>2}{c}{d:0>2}{c}{d:0>4}", .{ d.month, s, d.day, s, y }),
    } else switch (loc.date_order) {
        .ymd => std.fmt.bufPrint(buf, "{d}{c}{d}{c}{d}", .{ y, s, d.month, s, d.day }),
        .dmy => std.fmt.bufPrint(buf, "{d}{c}{d}{c}{d}", .{ d.day, s, d.month, s, y }),
        .mdy => std.fmt.bufPrint(buf, "{d}{c}{d}{c}{d}", .{ d.month, s, d.day, s, y }),
    }) catch "";
}

pub fn formatTime(t: Time, loc: Locale, buf: []u8) []const u8 {
    if (loc.hour24) {
        return (if (loc.pad_hour)
            std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ t.hour, t.minute })
        else
            std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ t.hour, t.minute })) catch "";
    }
    const h12 = if (t.hour % 12 == 0) 12 else t.hour % 12;
    const suffix = if (t.hour < 12) loc.am else loc.pm;
    return (if (loc.pad_hour)
        std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2} {s}", .{ h12, t.minute, suffix })
    else
        std.fmt.bufPrint(buf, "{d}:{d:0>2} {s}", .{ h12, t.minute, suffix })) catch "";
}

/// "September 2026".
pub fn formatMonthYear(d: Date, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s} {d}", .{ month_names[d.month - 1], d.year }) catch "";
}

const Token = union(enum) {
    num: struct { value: u32, digits: usize },
    month: u8,
};

/// A date typed by a person, read leniently. Always accepted: ISO "2026-09-05". Otherwise the
/// numbers go in the locale's order with any separators ("5/9/26", "5.9.2026", "5 9"),
/// English month names in any position ("5 Sep 2026", "September 5"), two-digit years in
/// 1950–2049, and a missing year (or month and year) taken from `ref`.
pub fn parseDate(text: []const u8, loc: Locale, ref: Date) ?Date {
    var toks: [3]Token = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (std.ascii.isDigit(c)) {
            var j = i;
            var v: u32 = 0;
            while (j < text.len and std.ascii.isDigit(text[j])) : (j += 1) {
                if (j - i >= 8) return null;
                v = v * 10 + (text[j] - '0');
            }
            if (n == 3) return null;
            toks[n] = .{ .num = .{ .value = v, .digits = j - i } };
            n += 1;
            i = j;
        } else if (std.ascii.isAlphabetic(c)) {
            var j = i;
            while (j < text.len and std.ascii.isAlphabetic(text[j])) j += 1;
            const word = text[i..j];
            const m = monthFromName(word) orelse return null;
            if (n == 3) return null;
            toks[n] = .{ .month = m };
            n += 1;
            i = j;
        } else i += 1;
    }
    if (n == 0) return null;
    const year_first = toks[0] == .num and toks[0].num.digits >= 3;

    var year: ?u32 = null;
    var month: ?u8 = null;
    var day: ?u32 = null;
    var nums: [3]Token = undefined;
    var nn: usize = 0;
    for (toks[0..n]) |t| switch (t) {
        .month => |m| {
            if (month != null) return null;
            month = m;
        },
        .num => |v| {
            if (v.digits >= 3) {
                if (year != null) return null;
                year = v.value;
            } else {
                nums[nn] = t;
                nn += 1;
            }
        },
    };

    if (month != null) {
        // Month by name: the numbers are a day and maybe a year.
        for (nums[0..nn]) |t| {
            const v = t.num.value;
            if (day == null and v >= 1 and v <= 31) day = v else if (year == null) year = fullYear(v) else return null;
        }
    } else {
        // All numbers: place them by the locale's order, skipping the year if it's known.
        const order: []const u8 = switch (loc.date_order) {
            .ymd => if (year != null) "md" else "ymd",
            .dmy => if (year != null) "dm" else "dmy",
            .mdy => if (year != null) "md" else "mdy",
        };
        const slots: []const u8 = switch (nn) {
            0 => return null,
            // One number: the day of the reference month.
            1 => "d",
            // Two: day and month in locale order, year from the reference. After a leading
            // year (ISO "2026-09-05"), month then day whatever the locale.
            2 => if (year_first) "md" else if (loc.date_order == .dmy) "dm" else "md",
            3 => order,
            else => return null,
        };
        if (nn == 3 and year != null) return null;
        for (nums[0..nn], slots) |t, slot| {
            const v = t.num.value;
            switch (slot) {
                'y' => year = fullYear(v),
                'm' => month = std.math.cast(u8, v) orelse return null,
                else => day = v,
            }
        }
    }
    const y: i32 = if (year) |v| @intCast(v) else ref.year;
    const m: u8 = month orelse ref.month;
    const d: u8 = std.math.cast(u8, day orelse return null) orelse return null;
    return Date.init(y, m, d);
}

fn fullYear(v: u32) u32 {
    if (v >= 100) return v;
    return if (v < 50) 2000 + v else 1900 + v;
}

fn monthFromName(word: []const u8) ?u8 {
    if (word.len < 3) return null;
    for (month_names, 0..) |name, i| {
        if (word.len <= name.len and std.ascii.eqlIgnoreCase(name[0..word.len], word)) return @intCast(i + 1);
    }
    return null;
}

/// A time typed by a person, read leniently: "14:30", "2:30 pm", "2.30p", "930", "1430",
/// "9" (9:00), "12am" (0:00), "12 PM" (12:00). Seconds are ignored.
pub fn parseTime(text: []const u8) ?Time {
    var digits: [4]u8 = undefined;
    var nd: usize = 0;
    var parts: [3]u32 = .{ 0, 0, 0 };
    var np: usize = 0;
    var in_num = false;
    var pm: ?bool = null;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (std.ascii.isDigit(c)) {
            if (!in_num) {
                if (np == 3) return null;
                np += 1;
                in_num = true;
            }
            parts[np - 1] = parts[np - 1] * 10 + (c - '0');
            if (parts[np - 1] > 9999) return null;
            if (np == 1 and nd < 4) {
                digits[nd] = c;
                nd += 1;
            }
        } else {
            in_num = false;
            const l = std.ascii.toLower(c);
            if (l == 'a' or l == 'p') {
                if (pm != null) return null;
                pm = l == 'p';
                // Skip the rest of "am"/"pm"/"a.m.".
                while (i + 1 < text.len and (std.ascii.toLower(text[i + 1]) == 'm' or text[i + 1] == '.')) i += 1;
            } else if (c != ':' and c != '.' and c != ' ' and c != 'h' and c != 'H') return null;
        }
    }
    if (np == 0) return null;
    var hour: u32 = parts[0];
    var minute: u32 = if (np >= 2) parts[1] else 0;
    // "930" / "1430": hours and minutes run together.
    if (np == 1 and nd >= 3) {
        hour = parts[0] / 100;
        minute = parts[0] % 100;
    }
    if (pm) |p| {
        if (hour < 1 or hour > 12) return null;
        hour = if (p) (if (hour == 12) 12 else hour + 12) else (if (hour == 12) 0 else hour);
    }
    return Time.init(std.math.cast(u8, hour) orelse return null, std.math.cast(u8, minute) orelse return null);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "days round trip, weekdays, leap years" {
    try testing.expectEqual(@as(i64, 0), (Date{ .year = 1970, .month = 1, .day = 1 }).toDays());
    try testing.expectEqual(Weekday.thursday, (Date{ .year = 1970, .month = 1, .day = 1 }).weekday());
    try testing.expectEqual(Weekday.saturday, (Date{ .year = 2026, .month = 9, .day = 5 }).weekday());
    try testing.expectEqual(Weekday.tuesday, (Date{ .year = 2000, .month = 2, .day = 29 }).weekday());
    var d: i64 = -800_000;
    while (d < 800_000) : (d += 997) try testing.expectEqual(d, Date.fromDays(d).toDays());
    try testing.expect(Date.init(2024, 2, 29) != null);
    try testing.expect(Date.init(2023, 2, 29) == null);
    try testing.expect(Date.init(1900, 2, 29) == null);
    try testing.expect(Date.init(2000, 2, 29) != null);
    try testing.expect(Date.init(2026, 13, 1) == null);
}

test "adding months clamps the day" {
    const jan31: Date = .{ .year = 2026, .month = 1, .day = 31 };
    try testing.expectEqual(Date{ .year = 2026, .month = 2, .day = 28 }, jan31.addMonths(1));
    try testing.expectEqual(Date{ .year = 2025, .month = 12, .day = 31 }, jan31.addMonths(-1));
    const leap: Date = .{ .year = 2028, .month = 2, .day = 29 };
    try testing.expectEqual(Date{ .year = 2029, .month = 2, .day = 28 }, leap.addMonths(12));
    try testing.expectEqual(Date{ .year = 2024, .month = 2, .day = 29 }, leap.addMonths(-48));
    try testing.expectEqual(Date{ .year = 2026, .month = 3, .day = 1 }, (Date{ .year = 2026, .month = 2, .day = 28 }).addDays(1));
}

test "locale from Windows patterns, formatting" {
    var buf: [32]u8 = undefined;
    const d: Date = .{ .year = 2026, .month = 9, .day = 5 };
    var loc: Locale = .{};
    loc.fromDatePattern("dd/MM/yyyy");
    try testing.expectEqualStrings("05/09/2026", formatDate(d, loc, &buf));
    loc = .{};
    loc.fromDatePattern("M/d/yyyy");
    try testing.expectEqualStrings("9/5/2026", formatDate(d, loc, &buf));
    loc = .{};
    loc.fromDatePattern("yyyy-MM-dd");
    try testing.expectEqualStrings("2026-09-05", formatDate(d, loc, &buf));
    loc = .{};
    loc.fromDatePattern("dd.MM.yyyy");
    try testing.expectEqualStrings("05.09.2026", formatDate(d, loc, &buf));

    loc = .{};
    loc.fromTimePattern("h:mm:ss tt");
    try testing.expectEqualStrings("12:05 AM", formatTime(.{ .hour = 0, .minute = 5 }, loc, &buf));
    try testing.expectEqualStrings("2:30 PM", formatTime(.{ .hour = 14, .minute = 30 }, loc, &buf));
    loc.fromTimePattern("HH:mm:ss");
    try testing.expectEqualStrings("09:05", formatTime(.{ .hour = 9, .minute = 5 }, loc, &buf));
    try testing.expectEqualStrings("September 2026", formatMonthYear(d, &buf));
}

test "parse dates leniently" {
    const ref: Date = .{ .year = 2026, .month = 9, .day = 5 };
    const dmy: Locale = .{ .date_order = .dmy, .date_separator = '/' };
    const mdy = Locale.en_us;
    const iso = Locale.iso;
    const D = struct {
        fn d(y: i32, m: u8, dd: u8) ?Date {
            return Date{ .year = y, .month = m, .day = dd };
        }
    };
    try testing.expectEqual(D.d(2026, 9, 5), parseDate("2026-09-05", dmy, ref)); // ISO wins anywhere
    try testing.expectEqual(D.d(2026, 9, 5), parseDate("2026-09-05", mdy, ref));
    try testing.expectEqual(D.d(2026, 2, 1), parseDate("1/2/2026", dmy, ref));
    try testing.expectEqual(D.d(2026, 1, 2), parseDate("1/2/2026", mdy, ref));
    try testing.expectEqual(D.d(2026, 1, 2), parseDate("2026/1/2", iso, ref));
    try testing.expectEqual(D.d(2026, 3, 4), parseDate("4.3.26", dmy, ref));
    try testing.expectEqual(D.d(1999, 3, 4), parseDate("4 3 99", dmy, ref));
    try testing.expectEqual(D.d(2026, 3, 4), parseDate("4/3", dmy, ref)); // year from ref
    try testing.expectEqual(D.d(2026, 9, 17), parseDate("17", dmy, ref)); // day of ref month
    try testing.expectEqual(D.d(2026, 9, 5), parseDate("5 Sep 2026", mdy, ref));
    try testing.expectEqual(D.d(2026, 9, 5), parseDate("September 5, 2026", dmy, ref));
    try testing.expectEqual(D.d(2026, 12, 25), parseDate("dec 25", iso, ref));
    try testing.expectEqual(@as(?Date, null), parseDate("31/2/2026", dmy, ref));
    try testing.expectEqual(@as(?Date, null), parseDate("", dmy, ref));
    try testing.expectEqual(@as(?Date, null), parseDate("hello", dmy, ref));
    try testing.expectEqual(@as(?Date, null), parseDate("1/2/3/4", dmy, ref));
    try testing.expectEqual(@as(?Date, null), parseDate("13/13/2026", dmy, ref));
}

test "parse times leniently" {
    const T = struct {
        fn tm(h: u8, m: u8) ?Time {
            return Time{ .hour = h, .minute = m };
        }
    };
    try testing.expectEqual(T.tm(14, 30), parseTime("14:30"));
    try testing.expectEqual(T.tm(14, 30), parseTime("2:30 pm"));
    try testing.expectEqual(T.tm(14, 30), parseTime("2.30p"));
    try testing.expectEqual(T.tm(14, 30), parseTime("1430"));
    try testing.expectEqual(T.tm(9, 30), parseTime("930"));
    try testing.expectEqual(T.tm(9, 0), parseTime("9"));
    try testing.expectEqual(T.tm(0, 0), parseTime("12am"));
    try testing.expectEqual(T.tm(12, 0), parseTime("12 PM"));
    try testing.expectEqual(T.tm(12, 15), parseTime("12:15 p.m."));
    try testing.expectEqual(T.tm(8, 5), parseTime("08:05:59"));
    try testing.expectEqual(T.tm(7, 0), parseTime("7h"));
    try testing.expectEqual(@as(?Time, null), parseTime("24:00"));
    try testing.expectEqual(@as(?Time, null), parseTime("13pm"));
    try testing.expectEqual(@as(?Time, null), parseTime("9:75"));
    try testing.expectEqual(@as(?Time, null), parseTime("noon"));
    try testing.expectEqual(@as(?Time, null), parseTime(""));
}
