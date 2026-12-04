//! Pixels to draw: premultiplied BGRA, rows of `width * 4` bytes (Direct2D's and qwire's
//! format, so neither side converts). Reference-counted, so a cache, a control and a paint
//! in progress can all hold one. Create, retain, release and draw images on the UI thread;
//! worker threads produce plain pixel buffers and hand them over (Platform.postToUi).
//!
//! The backend keeps a GPU copy (`native`) made on first draw; it is dropped with the
//! image, after a device loss (then made again on the next draw), or on request with
//! `dropNative` to give memory back.

const std = @import("std");
const types = @import("types.zig");
const Rect = types.Rect;

pub const Image = struct {
    gpa: std.mem.Allocator,
    /// In pixels.
    width: u32,
    height: u32,
    /// Premultiplied BGRA, `width * height * 4` bytes. Owned.
    pixels: []u8,
    refs: u32 = 1,
    /// The backend's GPU copy (win32: an ID2D1Bitmap1), the device generation it was made
    /// on, and how to free it. Managed by the backend.
    native: ?*anyopaque = null,
    native_generation: u32 = 0,
    native_release: ?*const fn (*anyopaque) void = null,

    pub const Error = error{ OutOfMemory, InvalidSize };

    /// An image holding a copy of `pixels` (premultiplied BGRA, `width * height * 4`
    /// bytes). Its reference count starts at 1.
    pub fn create(gpa: std.mem.Allocator, width: u32, height: u32, pixels: []const u8) Error!*Image {
        try check(width, height, pixels.len);
        const owned = try gpa.dupe(u8, pixels);
        errdefer gpa.free(owned);
        return adopt(gpa, width, height, owned);
    }

    /// An image taking ownership of `pixels`, which must have been allocated with `gpa`
    /// (freed with the image, or right away if this fails).
    pub fn adopt(gpa: std.mem.Allocator, width: u32, height: u32, pixels: []u8) Error!*Image {
        check(width, height, pixels.len) catch |e| {
            gpa.free(pixels);
            return e;
        };
        const self = gpa.create(Image) catch {
            gpa.free(pixels);
            return error.OutOfMemory;
        };
        self.* = .{ .gpa = gpa, .width = width, .height = height, .pixels = pixels };
        return self;
    }

    /// A solid-colour image (tests, placeholders). `bgra` is premultiplied.
    pub fn filled(gpa: std.mem.Allocator, width: u32, height: u32, bgra: [4]u8) Error!*Image {
        const n = std.math.mul(usize, @as(usize, width) * height, 4) catch return error.InvalidSize;
        const px = try gpa.alloc(u8, n);
        var i: usize = 0;
        while (i < n) : (i += 4) px[i..][0..4].* = bgra;
        return adopt(gpa, width, height, px);
    }

    fn check(width: u32, height: u32, len: usize) Error!void {
        if (width == 0 or height == 0) return error.InvalidSize;
        const want = std.math.mul(usize, @as(usize, width) * height, 4) catch return error.InvalidSize;
        if (len != want) return error.InvalidSize;
    }

    /// Takes another reference; returns the image for convenience.
    pub fn retain(self: *Image) *Image {
        self.refs += 1;
        return self;
    }

    /// Drops a reference; the last one frees the pixels and the GPU copy.
    pub fn release(self: *Image) void {
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        if (self.refs > 0) return;
        self.dropNative();
        self.gpa.free(self.pixels);
        self.gpa.destroy(self);
    }

    /// Frees the GPU copy (memory pressure, an image scrolled far away); the next draw
    /// makes it again.
    pub fn dropNative(self: *Image) void {
        if (self.native) |n| if (self.native_release) |f| f(n);
        self.native = null;
        self.native_release = null;
    }

    /// Bytes held: the pixels, plus as much again once drawn (the GPU copy).
    pub fn byteSize(self: *const Image) usize {
        return self.pixels.len * @as(usize, if (self.native != null) 2 else 1);
    }
};

/// How an image fills the rectangle it is drawn into.
pub const Fit = enum {
    /// Scaled to the rectangle's width and height separately.
    stretch,
    /// Scaled uniformly to fit inside, centred; the rest stays empty (letterboxed).
    contain,
    /// Scaled uniformly to cover the rectangle, centred; the overflow is cropped.
    cover,
    /// Unscaled (one image pixel per device pixel is the caller's business: DIPs here),
    /// centred and cropped to the rectangle.
    center,
};

pub const DrawImageOptions = struct {
    fit: Fit = .stretch,
    /// 0..1.
    opacity: f32 = 1,
    /// Smooth (high-quality cubic) scaling; false uses nearest-neighbour (pixel art).
    smooth: bool = true,
};

/// Where an image of `w` × `h` pixels goes for `fit` in `dst`: the destination rectangle
/// (within `dst`) and the part of the image shown (in image pixels). Shared by the
/// backends so they crop and letterbox alike.
pub fn placement(w: u32, h: u32, dst: Rect, fit: Fit) struct { dst: Rect, src: Rect } {
    const iw: f32 = @floatFromInt(w);
    const ih: f32 = @floatFromInt(h);
    const full: Rect = .{ .x = 0, .y = 0, .w = iw, .h = ih };
    if (iw <= 0 or ih <= 0 or dst.w <= 0 or dst.h <= 0) return .{ .dst = .{ .x = dst.x, .y = dst.y }, .src = full };
    switch (fit) {
        .stretch => return .{ .dst = dst, .src = full },
        .contain => {
            const k = @min(dst.w / iw, dst.h / ih);
            const rw = iw * k;
            const rh = ih * k;
            return .{ .dst = .{ .x = dst.x + (dst.w - rw) / 2, .y = dst.y + (dst.h - rh) / 2, .w = rw, .h = rh }, .src = full };
        },
        .cover => {
            const k = @max(dst.w / iw, dst.h / ih);
            const sw = dst.w / k;
            const sh = dst.h / k;
            return .{ .dst = dst, .src = .{ .x = (iw - sw) / 2, .y = (ih - sh) / 2, .w = sw, .h = sh } };
        },
        .center => {
            const sw = @min(iw, dst.w);
            const sh = @min(ih, dst.h);
            return .{
                .dst = .{ .x = dst.x + (dst.w - sw) / 2, .y = dst.y + (dst.h - sh) / 2, .w = sw, .h = sh },
                .src = .{ .x = (iw - sw) / 2, .y = (ih - sh) / 2, .w = sw, .h = sh },
            };
        },
    }
}

test "images copy or adopt their pixels and free on the last release" {
    const gpa = std.testing.allocator;
    var px = [_]u8{ 1, 2, 3, 255, 1, 2, 3, 255, 1, 2, 3, 255, 1, 2, 3, 255 };
    const a = try Image.create(gpa, 2, 2, &px);
    px[0] = 9;
    try std.testing.expectEqual(@as(u8, 1), a.pixels[0]);
    _ = a.retain();
    a.release();
    try std.testing.expectEqual(@as(u32, 1), a.refs);
    a.release();
    try std.testing.expectError(error.InvalidSize, Image.create(gpa, 3, 2, &px));
    try std.testing.expectError(error.InvalidSize, Image.adopt(gpa, 0, 1, try gpa.alloc(u8, 0)));
    const f = try Image.filled(gpa, 3, 1, .{ 0, 0, 255, 255 });
    defer f.release();
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255 }, f.pixels);
}

test "placement letterboxes, crops and centres" {
    const dst: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 100 };
    const c = placement(100, 100, dst, .contain);
    try std.testing.expectEqual(Rect{ .x = 50, .y = 0, .w = 100, .h = 100 }, c.dst);
    const v = placement(100, 100, dst, .cover);
    try std.testing.expectEqual(dst, v.dst);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 25, .w = 100, .h = 50 }, v.src);
    const n = placement(300, 50, dst, .center);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 25, .w = 200, .h = 50 }, n.dst);
    try std.testing.expectEqual(Rect{ .x = 50, .y = 0, .w = 200, .h = 50 }, n.src);
    try std.testing.expectEqual(dst, placement(7, 3, dst, .stretch).dst);
}
