//! The Direct2D canvas: what a window's paint handler draws with. Coordinates are DIPs;
//! the device context's DPI maps them to pixels.

const std = @import("std");
const types = @import("../../gfx/types.zig");
const Path = @import("../../gfx/path.zig").Path;
const base = @import("bindings/base.zig");
const d2d = @import("bindings/d2d.zig");
const TextLayout = @import("text.zig").TextLayout;
const image = @import("../../gfx/image.zig");
const Image = image.Image;

const Point = types.Point;
const Rect = types.Rect;
const Color = types.Color;
const Stroke = types.Stroke;

/// Stroke styles for each cap and join, made on first use (device-independent).
pub const StrokeCache = struct {
    styles: [3][3]?*d2d.StrokeStyle = @splat(@splat(null)),

    pub fn get(self: *StrokeCache, factory: *d2d.Factory1, s: Stroke) ?*d2d.StrokeStyle {
        if (s.cap == .flat and s.join == .miter) return null; // Direct2D's default
        const slot = &self.styles[@backingInt(s.cap)][@backingInt(s.join)];
        if (slot.* == null) {
            const cap: u32 = switch (s.cap) {
                .flat => d2d.CAP_STYLE_FLAT,
                .square => d2d.CAP_STYLE_SQUARE,
                .round => d2d.CAP_STYLE_ROUND,
            };
            slot.* = factory.createStrokeStyle(.{
                .start_cap = cap,
                .end_cap = cap,
                .dash_cap = cap,
                .line_join = switch (s.join) {
                    .miter => d2d.LINE_JOIN_MITER_OR_BEVEL,
                    .bevel => d2d.LINE_JOIN_BEVEL,
                    .round => d2d.LINE_JOIN_ROUND,
                },
            }) catch null;
        }
        return slot.*;
    }

    pub fn deinit(self: *StrokeCache) void {
        for (&self.styles) |*row| for (row) |*s| base.releaseOpt(s);
    }
};

pub const Canvas = struct {
    dc: *d2d.DeviceContext,
    brush: *d2d.SolidColorBrush,
    factory: *d2d.Factory1,
    strokes: *StrokeCache,
    /// DIPs to physical pixels (1.0 at 96 dpi).
    scale: f32,
    transforms: [max_depth]d2d.Matrix3x2F = undefined,
    transform_depth: usize = 0,
    clip_depth: usize = 0,
    /// Set when a path failed to build (out of memory, Direct2D error).
    failed: bool = false,
    /// Which GPU device the context belongs to (Platform.device_losses): an image's GPU
    /// copy made on an earlier one is stale.
    device_generation: u32 = 0,

    const max_depth = 64;

    // ------------------------------------------------------------ state
    pub fn clear(self: *Canvas, c: Color) void {
        self.dc.clear(colorF(c));
    }

    /// Saves the current transform (restore() brings it back).
    pub fn save(self: *Canvas) void {
        std.debug.assert(self.transform_depth < max_depth);
        self.transforms[self.transform_depth] = self.dc.getTransform();
        self.transform_depth += 1;
    }
    pub fn restore(self: *Canvas) void {
        std.debug.assert(self.transform_depth > 0);
        self.transform_depth -= 1;
        self.dc.setTransform(self.transforms[self.transform_depth]);
    }
    /// Moves the origin by (dx, dy) in the current coordinate space.
    pub fn translate(self: *Canvas, dx: f32, dy: f32) void {
        var m = self.dc.getTransform();
        m.dx += dx * m.m11 + dy * m.m21;
        m.dy += dx * m.m12 + dy * m.m22;
        self.dc.setTransform(m);
    }

    /// Clips drawing to `r` (in the current coordinate space) until popClip.
    pub fn pushClip(self: *Canvas, r: Rect) void {
        self.dc.pushAxisAlignedClip(rectF(r));
        self.clip_depth += 1;
    }
    pub fn popClip(self: *Canvas) void {
        std.debug.assert(self.clip_depth > 0);
        self.dc.popAxisAlignedClip();
        self.clip_depth -= 1;
    }

    /// Rounds a coordinate to the nearest physical pixel edge (for crisp lines).
    pub fn snap(self: *const Canvas, v: f32) f32 {
        return @round(v * self.scale) / self.scale;
    }
    /// The size of one physical pixel in DIPs.
    pub fn pixel(self: *const Canvas) f32 {
        return 1 / self.scale;
    }

    // ------------------------------------------------------------ shapes
    pub fn fillRect(self: *Canvas, r: Rect, c: Color) void {
        self.dc.fillRectangle(rectF(r), self.paint(c));
    }
    /// Strokes inside `r`: the line's outer edge is on the rect's edge.
    pub fn strokeRect(self: *Canvas, r: Rect, c: Color, width: f32) void {
        self.dc.drawRectangle(rectF(r.inset(width / 2)), self.paint(c), width);
    }
    pub fn fillRoundRect(self: *Canvas, r: Rect, radius: f32, c: Color) void {
        self.dc.fillRoundedRectangle(.{ .rect = rectF(r), .rx = radius, .ry = radius }, self.paint(c));
    }
    /// Strokes inside `r`, like strokeRect.
    pub fn strokeRoundRect(self: *Canvas, r: Rect, radius: f32, c: Color, width: f32) void {
        const rr = @max(0, radius - width / 2);
        self.dc.drawRoundedRectangle(.{ .rect = rectF(r.inset(width / 2)), .rx = rr, .ry = rr }, self.paint(c), width);
    }
    /// The ellipse inscribed in `r`.
    pub fn fillEllipse(self: *Canvas, r: Rect, c: Color) void {
        self.dc.fillEllipse(ellipse(r), self.paint(c));
    }
    pub fn strokeEllipse(self: *Canvas, r: Rect, c: Color, width: f32) void {
        self.dc.drawEllipse(ellipse(r.inset(width / 2)), self.paint(c), width);
    }
    pub fn drawLine(self: *Canvas, a: Point, b: Point, c: Color, stroke: Stroke) void {
        self.dc.drawLine(point2F(a), point2F(b), self.paint(c), stroke.width, self.strokes.get(self.factory, stroke));
    }

    pub fn fillPath(self: *Canvas, path: *Path, c: Color) void {
        const geo = self.build(path) orelse return;
        defer base.release(geo);
        self.dc.fillGeometry(geo.geometry(), self.paint(c));
    }
    pub fn strokePath(self: *Canvas, path: *Path, c: Color, stroke: Stroke) void {
        const geo = self.build(path) orelse return;
        defer base.release(geo);
        self.dc.drawGeometry(geo.geometry(), self.paint(c), stroke.width, self.strokes.get(self.factory, stroke));
    }

    // ------------------------------------------------------------ text
    /// Draws `layout` with its box's top-left corner at `origin`.
    pub fn drawText(self: *Canvas, layout: *const TextLayout, origin: Point, c: Color) void {
        self.dc.drawTextLayout(point2F(origin), layout.layout, self.paint(c));
    }

    // ------------------------------------------------------------ images
    /// Draws `img` into `dst` (DIPs) with `opts.fit`. The first draw uploads the pixels to
    /// the GPU; the copy stays with the image until it is released, the device is lost or
    /// `dropNative` is called.
    /// The Direct2D device context and the current transform, for drawing with Direct2D
    /// directly (see gfx.NativeCanvas).
    pub fn native(self: *Canvas) ?types.NativeCanvas {
        const m = self.dc.getTransform();
        return .{ .api = .d2d, .context = self.dc, .transform = .{ m.m11, m.m12, m.m21, m.m22, m.dx, m.dy }, .scale = self.scale };
    }

    pub fn drawImage(self: *Canvas, img: *Image, dst: Rect, opts: image.DrawImageOptions) void {
        if (img.native != null and img.native_generation != self.device_generation) img.dropNative();
        if (img.native == null) {
            const bmp = self.dc.createBitmapFrom(.{ .width = img.width, .height = img.height }, img.pixels, img.width * 4) catch {
                self.failed = true;
                return;
            };
            img.native = bmp;
            img.native_generation = self.device_generation;
            img.native_release = releaseBitmap;
        }
        const bmp: *d2d.Bitmap1 = @ptrCast(@alignCast(img.native.?));
        const p = image.placement(img.width, img.height, dst, opts.fit);
        if (p.dst.w <= 0 or p.dst.h <= 0) return;
        const mode: u32 = if (opts.smooth) d2d.INTERPOLATION_MODE_HIGH_QUALITY_CUBIC else d2d.INTERPOLATION_MODE_NEAREST_NEIGHBOR;
        self.dc.drawBitmap(bmp, rectF(p.dst), std.math.clamp(opts.opacity, 0, 1), mode, rectF(p.src));
    }

    fn releaseBitmap(p: *anyopaque) void {
        const bmp: *d2d.Bitmap1 = @ptrCast(@alignCast(p));
        base.release(bmp);
    }

    // ------------------------------------------------------------ internals
    /// Pops anything the paint handler left pushed.
    pub fn reset(self: *Canvas) void {
        while (self.clip_depth > 0) self.popClip();
        if (self.transform_depth > 0) {
            self.transform_depth = 1;
            self.restore();
        }
    }

    fn paint(self: *Canvas, c: Color) *d2d.Brush {
        self.brush.setColor(colorF(c));
        return self.brush.brush();
    }

    fn build(self: *Canvas, path: *Path) ?*d2d.PathGeometry {
        const cmds = path.finish() catch {
            self.failed = true;
            return null;
        };
        const geo = self.factory.createPathGeometry() catch {
            self.failed = true;
            return null;
        };
        const sink = geo.open() catch {
            base.release(geo);
            self.failed = true;
            return null;
        };
        defer base.release(sink);
        sink.setFillMode(d2d.FILL_MODE_WINDING);
        var in_figure = false;
        for (cmds) |cmd| switch (cmd) {
            .move => |p| {
                sink.beginFigure(point2F(p), true);
                in_figure = true;
            },
            .line => |p| sink.addLine(point2F(p)),
            .quad => |q| sink.addQuadraticBezier(.{ .p1 = point2F(q.c), .p2 = point2F(q.p) }),
            .cubic => |b| sink.addBezier(.{ .p1 = point2F(b.c1), .p2 = point2F(b.c2), .p3 = point2F(b.p) }),
            .end => |e| if (in_figure) {
                sink.endFigure(e.closed);
                in_figure = false;
            },
        };
        sink.close() catch {
            base.release(geo);
            self.failed = true;
            return null;
        };
        return geo;
    }
};

fn colorF(c: Color) d2d.ColorF {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
}
fn point2F(p: Point) d2d.Point2F {
    return .{ .x = p.x, .y = p.y };
}
fn rectF(r: Rect) d2d.RectF {
    return .{ .left = r.x, .top = r.y, .right = r.x + r.w, .bottom = r.y + r.h };
}
fn ellipse(r: Rect) d2d.Ellipse {
    return .{ .center = point2F(r.center()), .rx = r.w / 2, .ry = r.h / 2 };
}
