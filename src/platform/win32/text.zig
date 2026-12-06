//! Text on Windows: DirectWrite formats (cached per style) and layouts. The public API
//! speaks UTF-8 byte offsets; DirectWrite speaks UTF-16 units, so each layout keeps a map.

const std = @import("std");
const types = @import("../../gfx/types.zig");
const base = @import("bindings/base.zig");
const dw = @import("bindings/dwrite.zig");

const Point = types.Point;
const Size = types.Size;
const Rect = types.Rect;
const TextStyle = types.TextStyle;
const TextOptions = types.TextOptions;
const TextHit = types.TextHit;

pub const default_family = "Segoe UI";

/// Owns the DirectWrite factory and a cache of text formats.
pub const TextSystem = struct {
    gpa: std.mem.Allocator,
    factory: *dw.Factory,
    formats: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        family: ?[]u8,
        size: f32,
        weight: types.FontWeight,
        italic: bool,
        format: *dw.TextFormat,

        fn matches(e: Entry, s: TextStyle) bool {
            return (TextStyle{ .family = e.family, .size = e.size, .weight = e.weight, .italic = e.italic }).eql(s);
        }
    };

    pub fn init(gpa: std.mem.Allocator) !TextSystem {
        return .{ .gpa = gpa, .factory = try dw.Factory.create() };
    }

    pub fn deinit(self: *TextSystem) void {
        for (self.formats.items) |e| {
            base.release(e.format);
            if (e.family) |f| self.gpa.free(f);
        }
        self.formats.deinit(self.gpa);
        base.release(self.factory);
    }

    /// The (cached) format for `style`.
    pub fn format(self: *TextSystem, style: TextStyle) !*dw.TextFormat {
        for (self.formats.items) |e| if (e.matches(style)) return e.format;

        const family = try base.wide(self.gpa, style.family orelse default_family, null);
        defer self.gpa.free(family);
        const fmt = try self.factory.createTextFormat(
            family,
            @backingInt(style.weight),
            if (style.italic) dw.FONT_STYLE_ITALIC else dw.FONT_STYLE_NORMAL,
            style.size,
        );
        errdefer base.release(fmt);
        const owned = if (style.family) |f| try self.gpa.dupe(u8, f) else null;
        errdefer if (owned) |o| self.gpa.free(o);
        try self.formats.append(self.gpa, .{ .family = owned, .size = style.size, .weight = style.weight, .italic = style.italic, .format = fmt });
        return fmt;
    }
};

/// A laid-out paragraph of text, ready to draw and hit-test.
pub const TextLayout = struct {
    gpa: std.mem.Allocator,
    layout: *dw.TextLayout,
    /// For every UTF-16 unit plus one past the end: its UTF-8 byte offset.
    map: []u32,

    /// DirectWrite needs a finite box; this stands in for "unbounded".
    const unbounded: f32 = 1e7;

    pub fn init(ts: *TextSystem, text: []const u8, style: TextStyle, opts: TextOptions) !TextLayout {
        var map: std.ArrayList(u32) = .empty;
        defer map.deinit(ts.gpa);
        const text16 = try base.wide(ts.gpa, text, &map);
        defer ts.gpa.free(text16);

        const fmt = try ts.format(style);
        const max_w = if (std.math.isFinite(opts.max_width)) @max(0, opts.max_width) else unbounded;
        const max_h = if (std.math.isFinite(opts.max_height)) @max(0, opts.max_height) else unbounded;
        const layout = try ts.factory.createTextLayout(text16, fmt, max_w, max_h);
        errdefer base.release(layout);

        const f = layout.format();
        f.setWordWrapping(if (opts.wrap) dw.WORD_WRAPPING_WRAP else dw.WORD_WRAPPING_NO_WRAP);
        f.setTextAlignment(switch (opts.align_x) {
            .leading => dw.TEXT_ALIGNMENT_LEADING,
            .center => dw.TEXT_ALIGNMENT_CENTER,
            .trailing => dw.TEXT_ALIGNMENT_TRAILING,
        });
        f.setParagraphAlignment(switch (opts.align_y) {
            .top => dw.PARAGRAPH_ALIGNMENT_NEAR,
            .center => dw.PARAGRAPH_ALIGNMENT_CENTER,
            .bottom => dw.PARAGRAPH_ALIGNMENT_FAR,
        });
        if (opts.ellipsis) {
            const sign = try ts.factory.createEllipsisTrimmingSign(f);
            defer base.release(sign);
            f.setTrimming(.{ .granularity = dw.TRIMMING_GRANULARITY_CHARACTER }, sign);
        }

        return .{ .gpa = ts.gpa, .layout = layout, .map = try map.toOwnedSlice(ts.gpa) };
    }

    pub fn deinit(self: *TextLayout) void {
        base.release(self.layout);
        self.gpa.free(self.map);
        self.* = undefined;
    }

    /// The size of the text itself (including trailing spaces), not of the layout box.
    pub fn size(self: *const TextLayout) Size {
        const m = self.layout.metrics();
        return .{ .w = m.width_including_trailing_whitespace, .h = m.height };
    }

    /// Where the text sits inside the layout box (alignment moves it).
    pub fn bounds(self: *const TextLayout) Rect {
        const m = self.layout.metrics();
        return .{ .x = m.left, .y = m.top, .w = m.width_including_trailing_whitespace, .h = m.height };
    }

    /// Distance from the box top to the first line's baseline.
    pub fn baseline(self: *const TextLayout) f32 {
        return self.layout.firstLine().baseline;
    }

    pub fn lineCount(self: *const TextLayout) usize {
        return self.layout.metrics().line_count;
    }

    /// Changes the box width (re-wraps the text).
    pub fn setMaxWidth(self: *TextLayout, w: f32) void {
        self.layout.setMaxWidth(if (std.math.isFinite(w)) @max(0, w) else unbounded);
    }

    pub fn hitTest(self: *const TextLayout, p: Point) TextHit {
        const r = self.layout.hitTestPoint(p.x, p.y);
        return .{ .index = self.byteOffset(r.m.text_position), .trailing = r.trailing, .inside = r.inside };
    }

    /// The caret at byte offset `index`, as a zero-width rect one line tall.
    pub fn caretRect(self: *const TextLayout, index: usize) Rect {
        const r = self.layout.hitTestTextPosition(self.unitOffset(index), false);
        return .{ .x = r.x, .y = r.y, .w = 0, .h = r.m.height };
    }

    /// The boxes covering bytes `start..end` (one per line or bidi run). Writes up to
    /// `out.len` and returns how many it wrote.
    pub fn selectionRects(self: *const TextLayout, start: usize, end: usize, out: []Rect) usize {
        const s = self.unitOffset(@min(start, end));
        const e = self.unitOffset(@max(start, end));
        if (e <= s or out.len == 0) return 0;
        var buf: [64]dw.HitTestMetrics = undefined;
        const n = self.layout.hitTestTextRange(s, e - s, &buf);
        if (n == 0) return 0;
        if (n <= buf.len) {
            const k = @min(n, out.len);
            for (buf[0..k], out[0..k]) |m, *o| o.* = .{ .x = m.left, .y = m.top, .w = m.width, .h = m.height };
            return k;
        }
        // E_NOT_SUFFICIENT_BUFFER left `buf` unfilled: retry with an exact-sized buffer.
        const heap = self.gpa.alloc(dw.HitTestMetrics, n) catch return 0;
        defer self.gpa.free(heap);
        const got = self.layout.hitTestTextRange(s, e - s, heap);
        if (got == 0 or got > heap.len) return 0;
        const k = @min(got, out.len);
        for (heap[0..k], out[0..k]) |m, *o| o.* = .{ .x = m.left, .y = m.top, .w = m.width, .h = m.height };
        return k;
    }

    fn byteOffset(self: *const TextLayout, unit: u32) usize {
        return toByteOffset(self.map, unit);
    }
    fn unitOffset(self: *const TextLayout, index: usize) u32 {
        return toUnitOffset(self.map, index);
    }
};

/// UTF-16 unit index to UTF-8 byte offset.
fn toByteOffset(map: []const u32, unit: u32) usize {
    return map[@min(unit, map.len - 1)];
}

/// UTF-8 byte offset to UTF-16 unit index: the first unit at or after `index` (offsets
/// inside a code point round up to the next one).
fn toUnitOffset(map: []const u32, index: usize) u32 {
    var lo: usize = 0;
    var hi: usize = map.len - 1;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (map[mid] < index) lo = mid + 1 else hi = mid;
    }
    return @intCast(lo);
}

test "offset maps" {
    // "aé𝑥b": a=0, é=1..2, 𝑥=3..6 (two units), b=7, end=8
    const map = [_]u32{ 0, 1, 3, 3, 7, 8 };
    try std.testing.expectEqual(0, toUnitOffset(&map, 0));
    try std.testing.expectEqual(1, toUnitOffset(&map, 1));
    try std.testing.expectEqual(2, toUnitOffset(&map, 2)); // inside é: rounds up to 𝑥
    try std.testing.expectEqual(2, toUnitOffset(&map, 3));
    try std.testing.expectEqual(4, toUnitOffset(&map, 7));
    try std.testing.expectEqual(5, toUnitOffset(&map, 8));
    try std.testing.expectEqual(3, toByteOffset(&map, 3)); // low surrogate
    try std.testing.expectEqual(8, toByteOffset(&map, 99));
}

test "DirectWrite layout measures and hit-tests" {
    var ts = try TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    var layout = try TextLayout.init(&ts, "Hello é world", .{ .size = 20 }, .{});
    defer layout.deinit();

    const sz = layout.size();
    try std.testing.expect(sz.w > 50 and sz.w < 400);
    try std.testing.expect(sz.h > 20 and sz.h < 40);
    try std.testing.expectEqual(1, layout.lineCount());
    try std.testing.expect(layout.baseline() > 10);

    // The caret after "Hello " is left of the caret after "Hello é" (2 bytes).
    const c6 = layout.caretRect(6);
    const c8 = layout.caretRect(8);
    try std.testing.expect(c8.x > c6.x);
    // Hitting just right of that caret's position finds byte 6 or 8, never 7.
    const hit = layout.hitTest(.{ .x = c6.x + 1, .y = 10 });
    try std.testing.expect(hit.index == 6);
    try std.testing.expect(hit.inside);

    var rects: [4]Rect = undefined;
    try std.testing.expectEqual(1, layout.selectionRects(0, 5, &rects));
    try std.testing.expect(rects[0].w > 10);
}

test "wrapping and the format cache" {
    var ts = try TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    var a = try TextLayout.init(&ts, "one two three four five six seven", .{ .family = "Segoe UI" }, .{ .max_width = 60, .wrap = true });
    defer a.deinit();
    try std.testing.expect(a.lineCount() > 2);
    var b = try TextLayout.init(&ts, "x", .{ .family = "Segoe UI" }, .{});
    defer b.deinit();
    try std.testing.expectEqual(1, ts.formats.items.len);
}

test "selectionRects handles selections spanning more than 64 lines" {
    var ts = try TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    var text: [80 * 5]u8 = undefined;
    for (0..80) |i| @memcpy(text[i * 5 ..][0..5], "line\n");
    var layout = try TextLayout.init(&ts, &text, .{ .size = 14 }, .{});
    defer layout.deinit();
    var rects: [90]Rect = undefined;
    const n = layout.selectionRects(0, text.len, &rects);
    try std.testing.expect(n >= 80);
    for (rects[0..n]) |r| {
        try std.testing.expect(std.math.isFinite(r.x) and std.math.isFinite(r.y) and r.h > 0);
    }
}
