//! Platform-free geometry, colour and text-style types. All lengths are device-independent
//! pixels (DIPs, 1/96 inch); backends scale them to physical pixels.

const std = @import("std");

pub const Point = struct {
    x: f32 = 0,
    y: f32 = 0,

    pub fn add(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    pub fn sub(a: Point, b: Point) Point {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    pub fn scale(p: Point, s: f32) Point {
        return .{ .x = p.x * s, .y = p.y * s };
    }
};

pub const Size = struct {
    w: f32 = 0,
    h: f32 = 0,

    pub const infinite: Size = .{ .w = std.math.inf(f32), .h = std.math.inf(f32) };
};

/// Distances from each edge (margins, padding, borders).
pub const Insets = struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,

    pub fn all(v: f32) Insets {
        return .{ .left = v, .top = v, .right = v, .bottom = v };
    }
    pub fn symmetric(horizontal: f32, vertical: f32) Insets {
        return .{ .left = horizontal, .top = vertical, .right = horizontal, .bottom = vertical };
    }
    pub fn width(i: Insets) f32 {
        return i.left + i.right;
    }
    pub fn height(i: Insets) f32 {
        return i.top + i.bottom;
    }
};

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn fromPoints(a: Point, b: Point) Rect {
        const x0 = @min(a.x, b.x);
        const y0 = @min(a.y, b.y);
        return .{ .x = x0, .y = y0, .w = @max(a.x, b.x) - x0, .h = @max(a.y, b.y) - y0 };
    }
    pub fn fromSize(s: Size) Rect {
        return .{ .w = s.w, .h = s.h };
    }
    pub fn right(r: Rect) f32 {
        return r.x + r.w;
    }
    pub fn bottom(r: Rect) f32 {
        return r.y + r.h;
    }
    pub fn origin(r: Rect) Point {
        return .{ .x = r.x, .y = r.y };
    }
    pub fn size(r: Rect) Size {
        return .{ .w = r.w, .h = r.h };
    }
    pub fn center(r: Rect) Point {
        return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
    }
    pub fn isEmpty(r: Rect) bool {
        return !(r.w > 0 and r.h > 0);
    }
    /// Half-open: the right and bottom edges are outside.
    pub fn contains(r: Rect, p: Point) bool {
        return p.x >= r.x and p.y >= r.y and p.x < r.right() and p.y < r.bottom();
    }
    pub fn offset(r: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = r.x + dx, .y = r.y + dy, .w = r.w, .h = r.h };
    }
    /// Shrinks by `d` on every side (grows when negative); never below zero size.
    pub fn inset(r: Rect, d: f32) Rect {
        return r.insetBy(Insets.all(d));
    }
    pub fn insetBy(r: Rect, i: Insets) Rect {
        return .{
            .x = r.x + i.left,
            .y = r.y + i.top,
            .w = @max(0, r.w - i.left - i.right),
            .h = @max(0, r.h - i.top - i.bottom),
        };
    }
    /// The overlap, or an empty rect at `a`'s origin.
    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.right(), b.right());
        const y1 = @min(a.bottom(), b.bottom());
        if (x1 <= x0 or y1 <= y0) return .{ .x = a.x, .y = a.y };
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
    /// The smallest rect holding both; an empty rect counts as nothing.
    pub fn unite(a: Rect, b: Rect) Rect {
        if (a.isEmpty()) return b;
        if (b.isEmpty()) return a;
        const x0 = @min(a.x, b.x);
        const y0 = @min(a.y, b.y);
        return .{ .x = x0, .y = y0, .w = @max(a.right(), b.right()) - x0, .h = @max(a.bottom(), b.bottom()) - y0 };
    }
};

/// Straight (not premultiplied) RGBA, each channel 0..1.
pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,

    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };
    pub const white: Color = .{ .r = 1, .g = 1, .b = 1 };

    /// From 0xRRGGBB.
    pub fn hex(comptime v: u24) Color {
        return rgb8(@truncate(v >> 16), @truncate(v >> 8), @truncate(v));
    }
    /// From 0xRRGGBBAA.
    pub fn hexa(comptime v: u32) Color {
        var c = rgb8(@truncate(v >> 24), @truncate(v >> 16), @truncate(v >> 8));
        c.a = @as(f32, @floatFromInt(@as(u8, @truncate(v)))) / 255;
        return c;
    }
    pub fn rgb8(r: u8, g: u8, b: u8) Color {
        return .{
            .r = @as(f32, @floatFromInt(r)) / 255,
            .g = @as(f32, @floatFromInt(g)) / 255,
            .b = @as(f32, @floatFromInt(b)) / 255,
        };
    }
    pub fn withAlpha(c: Color, a: f32) Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
    }
    /// Linear blend: t = 0 gives `a`, t = 1 gives `b`.
    pub fn lerp(a: Color, b: Color, t: f32) Color {
        return .{
            .r = a.r + (b.r - a.r) * t,
            .g = a.g + (b.g - a.g) * t,
            .b = a.b + (b.b - a.b) * t,
            .a = a.a + (b.a - a.a) * t,
        };
    }
};

pub const LineCap = enum { flat, square, round };
pub const LineJoin = enum { miter, bevel, round };

pub const Stroke = struct {
    width: f32 = 1,
    cap: LineCap = .flat,
    join: LineJoin = .miter,
};

// ---------------------------------------------------------------- text

pub const FontWeight = enum(u16) {
    thin = 100,
    extra_light = 200,
    light = 300,
    normal = 400,
    medium = 500,
    semibold = 600,
    bold = 700,
    extra_bold = 800,
    black = 900,
    _,
};

pub const TextStyle = struct {
    /// Font family; null means the platform's UI font (Segoe UI on Windows).
    family: ?[]const u8 = null,
    size: f32 = 14,
    weight: FontWeight = .normal,
    italic: bool = false,

    pub fn eql(a: TextStyle, b: TextStyle) bool {
        if (a.size != b.size or a.weight != b.weight or a.italic != b.italic) return false;
        if (a.family == null or b.family == null) return a.family == null and b.family == null;
        return std.mem.eql(u8, a.family.?, b.family.?);
    }
};

pub const TextAlign = enum { leading, center, trailing };
pub const VerticalAlign = enum { top, center, bottom };

pub const TextOptions = struct {
    /// Width of the layout box; text wraps (when `wrap`) or aligns within it.
    max_width: f32 = std.math.inf(f32),
    /// Height of the layout box (used by vertical alignment and trimming).
    max_height: f32 = std.math.inf(f32),
    wrap: bool = false,
    align_x: TextAlign = .leading,
    align_y: VerticalAlign = .top,
    /// Replace text that overflows the box with an ellipsis.
    ellipsis: bool = false,
};

/// Where a point falls in laid-out text. `index` is a UTF-8 byte offset.
pub const TextHit = struct {
    /// The byte offset of the character under (or nearest to) the point.
    index: usize,
    /// The point is in the trailing half of that character: the caret goes after it.
    trailing: bool,
    /// The point is inside the text's bounds.
    inside: bool,

    /// The caret position the hit selects.
    pub fn caretIndex(h: TextHit, text: []const u8) usize {
        if (!h.trailing or h.index >= text.len) return h.index;
        const n = std.unicode.utf8ByteSequenceLength(text[h.index]) catch 1;
        return @min(text.len, h.index + n);
    }
};

test "rect intersect and unite" {
    const a: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const b: Rect = .{ .x = 5, .y = 5, .w = 10, .h = 10 };
    try std.testing.expectEqual(Rect{ .x = 5, .y = 5, .w = 5, .h = 5 }, a.intersect(b));
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 15, .h = 15 }, a.unite(b));
    try std.testing.expect(a.intersect(.{ .x = 20, .y = 20, .w = 1, .h = 1 }).isEmpty());
    try std.testing.expect(a.contains(.{ .x = 0, .y = 9.9 }));
    try std.testing.expect(!a.contains(.{ .x = 10, .y = 5 }));
}

test "color hex" {
    const c = Color.hexa(0xFF800040);
    try std.testing.expectEqual(1, c.r);
    try std.testing.expectApproxEqAbs(0.502, c.g, 0.001);
    try std.testing.expectApproxEqAbs(0.251, c.a, 0.001);
}

test "caret index after a multi-byte character" {
    const text = "aé";
    try std.testing.expectEqual(3, (TextHit{ .index = 1, .trailing = true, .inside = true }).caretIndex(text));
    try std.testing.expectEqual(1, (TextHit{ .index = 1, .trailing = false, .inside = true }).caretIndex(text));
}

/// The backend's own drawing context, for libraries that draw with the platform's API
/// directly (lattice_svg plays SVG drawings through Direct2D). From `Canvas.native`.
pub const NativeCanvas = struct {
    api: Api,
    /// `.d2d`: the window's ID2D1DeviceContext, between BeginDraw and EndDraw, with the
    /// canvas's clips pushed. Leave its transform, target and clips as you found them.
    context: *anyopaque,
    /// The canvas's current transform, from local DIPs to the context's coordinates:
    /// x' = a·x + c·y + e, y' = b·x + d·y + f (Direct2D's and qwire's convention).
    transform: [6]f32,
    /// DIPs to physical pixels (1.0 at 96 dpi).
    scale: f32,

    pub const Api = enum { d2d };
};
