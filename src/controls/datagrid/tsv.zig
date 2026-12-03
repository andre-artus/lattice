//! Tab-separated values as spreadsheets put them on the clipboard: rows end with a
//! newline, fields are separated by tabs, and a field holding a tab, newline or quote is
//! quoted (with quotes doubled).

const std = @import("std");

/// Appends `field` to `out`, quoting it if needed.
pub fn appendField(out: *std.ArrayList(u8), gpa: std.mem.Allocator, field: []const u8) !void {
    const needs_quotes = std.mem.indexOfAny(u8, field, "\t\r\n\"") != null;
    if (!needs_quotes) return out.appendSlice(gpa, field);
    try out.append(gpa, '"');
    for (field) |ch| {
        if (ch == '"') try out.append(gpa, '"');
        try out.append(gpa, ch);
    }
    try out.append(gpa, '"');
}

/// Rows of fields, all allocated in `arena`. A trailing newline does not make an empty
/// last row; CRLF and LF both end rows.
pub fn parse(arena: std.mem.Allocator, text: []const u8) ![]const []const []const u8 {
    var rows: std.ArrayList([]const []const u8) = .empty;
    var fields: std.ArrayList([]const u8) = .empty;
    var field: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var row_has_content = false;
    while (i <= text.len) {
        if (i == text.len) {
            if (row_has_content or field.items.len > 0 or fields.items.len > 0) {
                try fields.append(arena, try field.toOwnedSlice(arena));
                try rows.append(arena, try fields.toOwnedSlice(arena));
            }
            break;
        }
        const ch = text[i];
        if (ch == '"' and field.items.len == 0) {
            // A quoted field: up to the closing quote; "" is a quote.
            i += 1;
            while (i < text.len) : (i += 1) {
                if (text[i] == '"') {
                    if (i + 1 < text.len and text[i + 1] == '"') {
                        try field.append(arena, '"');
                        i += 1;
                    } else break;
                } else try field.append(arena, text[i]);
            }
            i += 1; // the closing quote
            row_has_content = true;
            continue;
        }
        switch (ch) {
            '\t' => {
                try fields.append(arena, try field.toOwnedSlice(arena));
                row_has_content = true;
            },
            '\r', '\n' => {
                try fields.append(arena, try field.toOwnedSlice(arena));
                try rows.append(arena, try fields.toOwnedSlice(arena));
                row_has_content = false;
                if (ch == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
                if (i + 1 == text.len) break; // a final newline ends the last row
            },
            else => {
                try field.append(arena, ch);
                row_has_content = true;
            },
        }
        i += 1;
    }
    return rows.items;
}

test "round trip" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const table = [_][]const []const u8{
        &.{ "a", "b c", "" },
        &.{ "tab\there", "line\nbreak", "say \"hi\"" },
    };
    for (table) |row| {
        for (row, 0..) |f, i| {
            if (i > 0) try out.append(gpa, '\t');
            try appendField(&out, gpa, f);
        }
        try out.appendSlice(gpa, "\r\n");
    }
    try std.testing.expectEqualStrings("a\tb c\t\r\n\"tab\there\"\t\"line\nbreak\"\t\"say \"\"hi\"\"\"\r\n", out.items);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const rows = try parse(arena.allocator(), out.items);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    for (table, rows) |want, got| {
        try std.testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    }
}

test "plain values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try parse(a, "42");
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expectEqualStrings("42", one[0][0]);
    const two = try parse(a, "1\t2\n3\t4\n");
    try std.testing.expectEqual(@as(usize, 2), two.len);
    try std.testing.expectEqualStrings("4", two[1][1]);
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, "")).len);
    // An empty line in the middle is a row with one empty field.
    const gap = try parse(a, "x\n\ny");
    try std.testing.expectEqual(@as(usize, 3), gap.len);
    try std.testing.expectEqualStrings("", gap[1][0]);
}
