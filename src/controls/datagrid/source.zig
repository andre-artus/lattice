//! Where a DataGrid's cells come from. The grid stores no data: it asks the source for the
//! row count and for the value of each visible cell, so a million rows cost nothing until
//! they are scrolled into view.

const std = @import("std");
const gfx = @import("../../gfx/root.zig");
const datetime = @import("../../datetime.zig");
pub const Date = datetime.Date;
pub const Time = datetime.Time;
pub const Locale = datetime.Locale;

/// One cell's value. Text is borrowed: valid until the next call into the source.
pub const CellValue = union(enum) {
    none,
    text: []const u8,
    int: i64,
    float: f64,
    boolean: bool,
    date: Date,
    time: Time,

    /// The usual alignment for the value: numbers, dates and times to the right, booleans
    /// centred.
    pub fn defaultAlign(v: CellValue) gfx.TextAlign {
        return switch (v) {
            .int, .float, .date, .time => .trailing,
            .boolean => .center,
            .none, .text => .leading,
        };
    }

    /// `rank` of text, the last kind.
    pub const text_rank = 5;

    /// Kinds sort in this order: empty cells, booleans, numbers, dates, times, text.
    pub fn rank(v: CellValue) u8 {
        return switch (v) {
            .none => 0,
            .boolean => 1,
            .int, .float => 2,
            .date => 3,
            .time => 4,
            .text => text_rank,
        };
    }

    /// Dates as days since 1970-01-01 and times as minutes since midnight; null for the
    /// other kinds.
    pub fn ordinal(v: CellValue) ?i64 {
        return switch (v) {
            .date => |d| d.toDays(),
            .time => |t| t.minutes(),
            else => null,
        };
    }

    pub fn asFloat(v: CellValue) f64 {
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            .boolean => |b| if (b) 1 else 0,
            .date, .time => @floatFromInt(v.ordinal().?),
            .none, .text => 0,
        };
    }

    /// Orders two values as a sort would: by kind, then numbers numerically, text without
    /// regard to case (then with it), false before true.
    pub fn order(a: CellValue, b: CellValue) std.math.Order {
        const ra = a.rank();
        const rb = b.rank();
        if (ra != rb) return std.math.order(ra, rb);
        return switch (a) {
            .none => .eq,
            .boolean, .int, .float => blk: {
                // Two integers compare exactly; anything else as doubles.
                if (a == .int and b == .int) break :blk std.math.order(a.int, b.int);
                break :blk orderFloat(a.asFloat(), b.asFloat());
            },
            .date, .time => std.math.order(a.ordinal().?, b.ordinal().?),
            .text => |s| orderText(s, b.text),
        };
    }
};

/// NaN sorts after every number.
pub fn orderFloat(a: f64, b: f64) std.math.Order {
    const an = std.math.isNan(a);
    const bn = std.math.isNan(b);
    if (an or bn) return std.math.order(@intFromBool(an), @intFromBool(bn));
    return std.math.order(a, b);
}

/// Case-insensitive (ASCII) first, then byte order, so "apple" < "Banana" < "banana".
pub fn orderText(a: []const u8, b: []const u8) std.math.Order {
    const o = std.ascii.orderIgnoreCase(a, b);
    if (o != .eq) return o;
    return std.mem.order(u8, a, b);
}

/// A row count and a cell function. `field` is the column's `field` number, so columns can
/// be reordered or hidden without the source knowing. Call `DataGrid.dataChanged` whenever
/// the rows change.
pub const DataSource = struct {
    ctx: ?*anyopaque = null,
    vtable: *const VTable,

    pub const VTable = struct {
        row_count: *const fn (ctx: ?*anyopaque) usize,
        /// The value at (`row`, `field`). Text may point into `scratch` (at least
        /// `scratch_len` bytes) or into the source's own memory.
        cell: *const fn (ctx: ?*anyopaque, row: usize, field: usize, scratch: []u8) CellValue,
        /// Stores an edited or pasted value; return false to refuse it. Null: read-only.
        /// Text values are borrowed for the call only.
        set_cell: ?*const fn (ctx: ?*anyopaque, row: usize, field: usize, value: CellValue) bool = null,
    };

    pub const scratch_len = 256;

    /// A source over `ctx`, whose type has `fn rowCount(*T) usize` and
    /// `fn cell(*T, row: usize, field: usize, scratch: []u8) CellValue`, and optionally
    /// `fn setCell(*T, row: usize, field: usize, value: CellValue) bool` (editable cells).
    pub fn of(comptime T: type, ctx: *T) DataSource {
        const S = struct {
            fn countFn(p: ?*anyopaque) usize {
                return T.rowCount(@ptrCast(@alignCast(p.?)));
            }
            fn cellFn(p: ?*anyopaque, row: usize, field: usize, scratch: []u8) CellValue {
                return T.cell(@ptrCast(@alignCast(p.?)), row, field, scratch);
            }
            fn setFn(p: ?*anyopaque, row: usize, field: usize, value: CellValue) bool {
                return T.setCell(@ptrCast(@alignCast(p.?)), row, field, value);
            }
            const vt: VTable = .{
                .row_count = countFn,
                .cell = cellFn,
                .set_cell = if (@hasDecl(T, "setCell")) setFn else null,
            };
        };
        return .{ .ctx = ctx, .vtable = &S.vt };
    }

    /// A source with no rows.
    pub const empty: DataSource = .{ .vtable = &.{ .row_count = noRows, .cell = noCell } };

    fn noRows(_: ?*anyopaque) usize {
        return 0;
    }
    fn noCell(_: ?*anyopaque, _: usize, _: usize, _: []u8) CellValue {
        return .none;
    }

    pub fn rowCount(self: DataSource) usize {
        return self.vtable.row_count(self.ctx);
    }

    pub fn cell(self: DataSource, row: usize, field: usize, scratch: []u8) CellValue {
        return self.vtable.cell(self.ctx, row, field, scratch);
    }

    /// The source takes edits.
    pub fn canSet(self: DataSource) bool {
        return self.vtable.set_cell != null;
    }

    pub fn setCell(self: DataSource, row: usize, field: usize, value: CellValue) bool {
        const f = self.vtable.set_cell orelse return false;
        return f(self.ctx, row, field, value);
    }
};

/// Reads typed or pasted text as the same kind of value as `like` (the cell's current
/// value): numbers (thousands separators allowed), booleans (the format's texts, true/false,
/// yes/no, 1/0, ✓), dates and times (as `datetime.parseDate` and `parseTime` read them, in
/// the format's locale; a partial date takes the rest from `like`), or text. Empty text is
/// `.none` for numbers, dates and times. Null: not a valid value.
pub fn parseValue(text: []const u8, like: CellValue, f: Format, buf: []u8) ?CellValue {
    const t = std.mem.trim(u8, text, &std.ascii.whitespace);
    switch (like) {
        .date => |d| {
            if (t.len == 0) return .none;
            return .{ .date = datetime.parseDate(t, f.locale orelse .iso, d) orelse return null };
        },
        .time => {
            if (t.len == 0) return .none;
            return .{ .time = datetime.parseTime(t) orelse return null };
        },
        .int, .float => {
            if (t.len == 0) return .none;
            // Drop thousands separators.
            var n: usize = 0;
            for (t) |ch| {
                if (ch == ',') continue;
                if (n == buf.len) return null;
                buf[n] = ch;
                n += 1;
            }
            const digits = buf[0..n];
            if (like == .int) {
                if (std.fmt.parseInt(i64, digits, 10)) |i| return .{ .int = i } else |_| {}
                // "12.0" is still a whole number.
                const x = std.fmt.parseFloat(f64, digits) catch return null;
                if (x != @trunc(x) or @abs(x) > 9.0e18) return null;
                return .{ .int = @intFromFloat(x) };
            }
            return .{ .float = std.fmt.parseFloat(f64, digits) catch return null };
        },
        .boolean => {
            const yes = [_][]const u8{ "true", "yes", "1", "✓", "y", "x" };
            const no = [_][]const u8{ "false", "no", "0", "", "n" };
            if (f.true_text.len > 0 and std.ascii.eqlIgnoreCase(t, f.true_text)) return .{ .boolean = true };
            if (std.ascii.eqlIgnoreCase(t, f.false_text)) return .{ .boolean = false };
            for (yes) |y| if (std.ascii.eqlIgnoreCase(t, y)) return .{ .boolean = true };
            for (no) |y| if (std.ascii.eqlIgnoreCase(t, y)) return .{ .boolean = false };
            return null;
        },
        .none, .text => return .{ .text = text },
    }
}

/// How a column turns values into text.
pub const Format = struct {
    /// Digits after the point for floats.
    decimals: u8 = 2,
    /// Thousands separators in numbers ("1,234,567").
    grouping: bool = false,
    true_text: []const u8 = "Yes",
    false_text: []const u8 = "No",
    /// How dates and times are written and read. The grid fills in the user's regional
    /// settings when this is null; elsewhere null means ISO.
    locale: ?Locale = null,
    /// Replaces the built-in formatting: return text in `buf` (or borrowed from elsewhere).
    custom: ?*const fn (value: CellValue, buf: []u8) []const u8 = null,
};

/// `v` as text, using `buf` for numbers.
pub fn formatValue(v: CellValue, f: Format, buf: []u8) []const u8 {
    if (f.custom) |c| return c(v, buf);
    return switch (v) {
        .none => "",
        .text => |s| s,
        .boolean => |b| if (b) f.true_text else f.false_text,
        .date => |d| datetime.formatDate(d, f.locale orelse .iso, buf),
        .time => |tm| datetime.formatTime(tm, f.locale orelse .iso, buf),
        .int => |i| blk: {
            const s = std.fmt.bufPrint(buf, "{d}", .{i}) catch break :blk "#";
            break :blk if (f.grouping) group(s, buf) else s;
        },
        .float => |x| blk: {
            if (std.math.isNan(x)) break :blk "NaN";
            if (std.math.isInf(x)) break :blk if (x > 0) "∞" else "-∞";
            const s = switch (@min(f.decimals, 9)) {
                inline 0...9 => |d| std.fmt.bufPrint(buf, std.fmt.comptimePrint("{{d:.{d}}}", .{d}), .{x}),
                else => unreachable,
            } catch break :blk "#";
            break :blk if (f.grouping) group(s, buf) else s;
        },
    };
}

/// Inserts thousands separators into the integer part of the number `s` (which lives at the
/// start of `buf`), in place.
fn group(s: []const u8, buf: []u8) []const u8 {
    const neg = s.len > 0 and s[0] == '-';
    const int_start: usize = @intFromBool(neg);
    const int_end = std.mem.indexOfScalar(u8, s, '.') orelse s.len;
    const digits = int_end - int_start;
    if (digits <= 3) return s;
    const commas = (digits - 1) / 3;
    const total = s.len + commas;
    if (total > buf.len) return s;
    // Walk backwards so nothing is overwritten before it is moved.
    var src = s.len;
    var dst = total;
    while (src > int_end) {
        src -= 1;
        dst -= 1;
        buf[dst] = s[src];
    }
    var n: usize = 0;
    while (src > int_start) {
        if (n > 0 and n % 3 == 0) {
            dst -= 1;
            buf[dst] = ',';
        }
        src -= 1;
        dst -= 1;
        buf[dst] = s[src];
        n += 1;
    }
    return buf[0..total];
}

test "format values" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("42", formatValue(.{ .int = 42 }, .{}, &buf));
    try std.testing.expectEqualStrings("-1,234,567", formatValue(.{ .int = -1234567 }, .{ .grouping = true }, &buf));
    try std.testing.expectEqualStrings("123", formatValue(.{ .int = 123 }, .{ .grouping = true }, &buf));
    try std.testing.expectEqualStrings("3.14", formatValue(.{ .float = 3.14159 }, .{}, &buf));
    try std.testing.expectEqualStrings("12,345.5", formatValue(.{ .float = 12345.5 }, .{ .decimals = 1, .grouping = true }, &buf));
    try std.testing.expectEqualStrings("3", formatValue(.{ .float = 3.2 }, .{ .decimals = 0 }, &buf));
    try std.testing.expectEqualStrings("Yes", formatValue(.{ .boolean = true }, .{}, &buf));
    try std.testing.expectEqualStrings("", formatValue(.none, .{}, &buf));
    try std.testing.expectEqualStrings("2026-09-05", formatValue(.{ .date = .{ .year = 2026, .month = 9, .day = 5 } }, .{}, &buf));
    try std.testing.expectEqualStrings("9/5/2026", formatValue(.{ .date = .{ .year = 2026, .month = 9, .day = 5 } }, .{ .locale = .en_us }, &buf));
    try std.testing.expectEqualStrings("14:05", formatValue(.{ .time = .{ .hour = 14, .minute = 5 } }, .{}, &buf));
    try std.testing.expectEqualStrings("2:05 PM", formatValue(.{ .time = .{ .hour = 14, .minute = 5 } }, .{ .locale = .en_us }, &buf));
}

test "parse values" {
    var buf: [64]u8 = undefined;
    const f: Format = .{};
    try std.testing.expectEqual(@as(i64, 1234567), parseValue(" 1,234,567 ", .{ .int = 0 }, f, &buf).?.int);
    try std.testing.expectEqual(@as(i64, 12), parseValue("12.0", .{ .int = 0 }, f, &buf).?.int);
    try std.testing.expect(parseValue("12.5", .{ .int = 0 }, f, &buf) == null);
    try std.testing.expect(parseValue("abc", .{ .float = 0 }, f, &buf) == null);
    try std.testing.expectEqual(@as(f64, -3.25), parseValue("-3.25", .{ .float = 0 }, f, &buf).?.float);
    try std.testing.expect(parseValue("", .{ .float = 1 }, f, &buf).? == .none);
    try std.testing.expect(parseValue("Yes", .{ .boolean = false }, f, &buf).?.boolean);
    try std.testing.expect(!parseValue("no", .{ .boolean = true }, f, &buf).?.boolean);
    try std.testing.expect(parseValue("maybe", .{ .boolean = true }, f, &buf) == null);
    try std.testing.expectEqualStrings("hi", parseValue("hi", .{ .text = "" }, f, &buf).?.text);
    const d = parseValue("2027-01-31", .{ .date = .{ .year = 2026, .month = 9, .day = 5 } }, f, &buf).?.date;
    try std.testing.expect(d.eql(.{ .year = 2027, .month = 1, .day = 31 }));
    const us = parseValue("3/4", .{ .date = .{ .year = 2026, .month = 9, .day = 5 } }, .{ .locale = .en_us }, &buf).?.date;
    try std.testing.expect(us.eql(.{ .year = 2026, .month = 3, .day = 4 }));
    try std.testing.expect(parseValue("31 Febtember", .{ .date = .{ .year = 2026, .month = 9, .day = 5 } }, f, &buf) == null);
    try std.testing.expect(parseValue("", .{ .date = .{ .year = 2026, .month = 9, .day = 5 } }, f, &buf).? == .none);
    try std.testing.expect(parseValue("930", .{ .time = .{ .hour = 0, .minute = 0 } }, f, &buf).?.time.eql(.{ .hour = 9, .minute = 30 }));
    try std.testing.expect(parseValue("25:00", .{ .time = .{ .hour = 0, .minute = 0 } }, f, &buf) == null);
}

test "order values" {
    const o = CellValue.order;
    try std.testing.expectEqual(std.math.Order.lt, o(.{ .int = 2 }, .{ .float = 2.5 }));
    try std.testing.expectEqual(std.math.Order.lt, o(.{ .text = "apple" }, .{ .text = "Banana" }));
    try std.testing.expectEqual(std.math.Order.lt, o(.{ .text = "Banana" }, .{ .text = "banana" }));
    try std.testing.expectEqual(std.math.Order.lt, o(.none, .{ .int = -5 }));
    try std.testing.expectEqual(std.math.Order.gt, o(.{ .text = "1" }, .{ .int = 9 }));
    try std.testing.expectEqual(std.math.Order.lt, o(.{ .date = .{ .year = 2025, .month = 12, .day = 31 } }, .{ .date = .{ .year = 2026, .month = 1, .day = 1 } }));
    try std.testing.expectEqual(std.math.Order.lt, o(.{ .int = 99999 }, .{ .date = .{ .year = 1970, .month = 1, .day = 1 } }));
    try std.testing.expectEqual(std.math.Order.lt, o(.{ .date = .{ .year = 2999, .month = 1, .day = 1 } }, .{ .time = .{ .hour = 0, .minute = 0 } }));
    try std.testing.expectEqual(std.math.Order.gt, o(.{ .time = .{ .hour = 9, .minute = 1 } }, .{ .time = .{ .hour = 9, .minute = 0 } }));
}
