//! Direct2D 1.1 bindings (d2d1.h, d2d1_1.h): only what lattice uses.
//! Slot numbers follow the C vtables in the Windows SDK headers.

const std = @import("std");
const base = @import("base.zig");
const GUID = base.GUID;
const HRESULT = base.HRESULT;
const Pad = base.Pad;
const Self = base.Self;
const IUnknownVtbl = base.IUnknownVtbl;

pub const Error = error{ Direct2DFailed, RecreateTarget };

pub const D2DERR_RECREATE_TARGET = base.hresult(0x8899000C);

pub fn check(hr: HRESULT) Error!void {
    if (hr == D2DERR_RECREATE_TARGET) return error.RecreateTarget;
    if (!base.succeeded(hr)) return error.Direct2DFailed;
}

// ---------------------------------------------------------------- types
pub const ColorF = extern struct { r: f32, g: f32, b: f32, a: f32 = 1 };
pub const Point2F = extern struct { x: f32, y: f32 };
pub const SizeU = extern struct { width: u32, height: u32 };
pub const RectF = extern struct { left: f32, top: f32, right: f32, bottom: f32 };
pub const RoundedRect = extern struct { rect: RectF, rx: f32, ry: f32 };
pub const Ellipse = extern struct { center: Point2F, rx: f32, ry: f32 };
pub const Matrix3x2F = extern struct {
    m11: f32 = 1,
    m12: f32 = 0,
    m21: f32 = 0,
    m22: f32 = 1,
    dx: f32 = 0,
    dy: f32 = 0,
    pub const identity: Matrix3x2F = .{};
};
pub const BezierSegment = extern struct { p1: Point2F, p2: Point2F, p3: Point2F };
pub const QuadraticBezierSegment = extern struct { p1: Point2F, p2: Point2F };
pub const BrushProperties = extern struct { opacity: f32 = 1, transform: Matrix3x2F = .{} };
pub const PixelFormat = extern struct { format: u32 = DXGI_FORMAT_B8G8R8A8_UNORM, alpha_mode: u32 = ALPHA_MODE_PREMULTIPLIED };
pub const BitmapProperties1 = extern struct {
    pixel_format: PixelFormat = .{},
    dpi_x: f32 = 96,
    dpi_y: f32 = 96,
    options: u32 = 0,
    color_context: ?*anyopaque = null,
};
pub const StrokeStyleProperties1 = extern struct {
    start_cap: u32 = CAP_STYLE_FLAT,
    end_cap: u32 = CAP_STYLE_FLAT,
    dash_cap: u32 = CAP_STYLE_FLAT,
    line_join: u32 = LINE_JOIN_MITER_OR_BEVEL,
    miter_limit: f32 = 10,
    dash_style: u32 = DASH_STYLE_SOLID,
    dash_offset: f32 = 0,
    transform_type: u32 = STROKE_TRANSFORM_TYPE_NORMAL,
};

pub const DXGI_FORMAT_B8G8R8A8_UNORM = 87;
pub const INTERPOLATION_MODE_NEAREST_NEIGHBOR = 0;
pub const INTERPOLATION_MODE_HIGH_QUALITY_CUBIC = 5;
pub const ALPHA_MODE_PREMULTIPLIED = 1;
pub const ALPHA_MODE_IGNORE = 3;
pub const BITMAP_OPTIONS_TARGET = 0x1;
pub const BITMAP_OPTIONS_CANNOT_DRAW = 0x2;
pub const FACTORY_TYPE_SINGLE_THREADED = 0;
pub const FILL_MODE_ALTERNATE = 0;
pub const FILL_MODE_WINDING = 1;
pub const FIGURE_BEGIN_FILLED = 0;
pub const FIGURE_BEGIN_HOLLOW = 1;
pub const FIGURE_END_OPEN = 0;
pub const FIGURE_END_CLOSED = 1;
pub const CAP_STYLE_FLAT = 0;
pub const CAP_STYLE_SQUARE = 1;
pub const CAP_STYLE_ROUND = 2;
pub const LINE_JOIN_MITER = 0;
pub const LINE_JOIN_BEVEL = 1;
pub const LINE_JOIN_ROUND = 2;
pub const LINE_JOIN_MITER_OR_BEVEL = 3;
pub const DASH_STYLE_SOLID = 0;
pub const STROKE_TRANSFORM_TYPE_NORMAL = 0;
pub const ANTIALIAS_MODE_PER_PRIMITIVE = 0;
pub const ANTIALIAS_MODE_ALIASED = 1;
pub const TEXT_ANTIALIAS_MODE_DEFAULT = 0;
pub const TEXT_ANTIALIAS_MODE_GRAYSCALE = 2;
pub const DRAW_TEXT_OPTIONS_NO_SNAP = 0x1;
pub const DRAW_TEXT_OPTIONS_CLIP = 0x2;
pub const DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT = 0x4;
pub const MEASURING_MODE_NATURAL = 0;

// ---------------------------------------------------------------- factory and device
pub extern "d2d1" fn D2D1CreateFactory(factory_type: u32, riid: *const GUID, options: ?*const anyopaque, out: *?*anyopaque) callconv(.winapi) HRESULT;

pub const Factory1 = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [7]Pad, // 3 ReloadSystemMetrics .. 9 CreateTransformedGeometry
        CreatePathGeometry: *const fn (Self, *?*PathGeometry) callconv(.winapi) HRESULT, // 10
        _p11: [6]Pad, // 11 CreateStrokeStyle .. 16 CreateDCRenderTarget
        CreateDevice: *const fn (Self, *anyopaque, *?*Device) callconv(.winapi) HRESULT, // 17
        CreateStrokeStyle: *const fn (Self, *const StrokeStyleProperties1, ?[*]const f32, u32, *?*StrokeStyle) callconv(.winapi) HRESULT, // 18
    },
    pub const iid = GUID.parse("bb12d362-daee-4b9a-aa1d-14ba401cfa1f");

    pub fn create() Error!*Factory1 {
        var out: ?*anyopaque = null;
        try check(D2D1CreateFactory(FACTORY_TYPE_SINGLE_THREADED, &iid, null, &out));
        return @ptrCast(@alignCast(out.?));
    }
    pub fn createPathGeometry(self: *Factory1) Error!*PathGeometry {
        var out: ?*PathGeometry = null;
        try check(self.vtbl.CreatePathGeometry(self, &out));
        return out.?;
    }
    pub fn createStrokeStyle(self: *Factory1, props: StrokeStyleProperties1) Error!*StrokeStyle {
        var out: ?*StrokeStyle = null;
        try check(self.vtbl.CreateStrokeStyle(self, &props, null, 0, &out));
        return out.?;
    }
    /// `dxgi_device` is an IDXGIDevice.
    pub fn createDevice(self: *Factory1, dxgi_device: *anyopaque) Error!*Device {
        var out: ?*Device = null;
        try check(self.vtbl.CreateDevice(self, dxgi_device, &out));
        return out.?;
    }
};

pub const Device = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: Pad, // 3 GetFactory
        CreateDeviceContext: *const fn (Self, u32, *?*DeviceContext) callconv(.winapi) HRESULT, // 4
    },
    pub fn createDeviceContext(self: *Device) Error!*DeviceContext {
        var out: ?*DeviceContext = null;
        try check(self.vtbl.CreateDeviceContext(self, 0, &out));
        return out.?;
    }
};

// ---------------------------------------------------------------- geometry
pub const Geometry = extern struct { vtbl: *const IUnknownVtbl };

pub const PathGeometry = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [14]Pad, // 3 GetFactory .. 16 Widen (ID2D1Resource, ID2D1Geometry)
        Open: *const fn (Self, *?*GeometrySink) callconv(.winapi) HRESULT, // 17
    },
    pub fn open(self: *PathGeometry) Error!*GeometrySink {
        var out: ?*GeometrySink = null;
        try check(self.vtbl.Open(self, &out));
        return out.?;
    }
    pub fn geometry(self: *PathGeometry) *Geometry {
        return @ptrCast(self);
    }
};

pub const GeometrySink = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        SetFillMode: *const fn (Self, u32) callconv(.winapi) void, // 3
        SetSegmentFlags: *const fn (Self, u32) callconv(.winapi) void, // 4
        BeginFigure: *const fn (Self, Point2F, u32) callconv(.winapi) void, // 5
        AddLines: *const fn (Self, [*]const Point2F, u32) callconv(.winapi) void, // 6
        AddBeziers: *const fn (Self, [*]const BezierSegment, u32) callconv(.winapi) void, // 7
        EndFigure: *const fn (Self, u32) callconv(.winapi) void, // 8
        Close: *const fn (Self) callconv(.winapi) HRESULT, // 9
        AddLine: *const fn (Self, Point2F) callconv(.winapi) void, // 10
        AddBezier: *const fn (Self, *const BezierSegment) callconv(.winapi) void, // 11
        AddQuadraticBezier: *const fn (Self, *const QuadraticBezierSegment) callconv(.winapi) void, // 12
    },
    pub fn setFillMode(self: *GeometrySink, mode: u32) void {
        self.vtbl.SetFillMode(self, mode);
    }
    pub fn beginFigure(self: *GeometrySink, p: Point2F, filled: bool) void {
        self.vtbl.BeginFigure(self, p, if (filled) FIGURE_BEGIN_FILLED else FIGURE_BEGIN_HOLLOW);
    }
    pub fn endFigure(self: *GeometrySink, closed: bool) void {
        self.vtbl.EndFigure(self, if (closed) FIGURE_END_CLOSED else FIGURE_END_OPEN);
    }
    pub fn addLine(self: *GeometrySink, p: Point2F) void {
        self.vtbl.AddLine(self, p);
    }
    pub fn addBezier(self: *GeometrySink, b: BezierSegment) void {
        self.vtbl.AddBezier(self, &b);
    }
    pub fn addQuadraticBezier(self: *GeometrySink, q: QuadraticBezierSegment) void {
        self.vtbl.AddQuadraticBezier(self, &q);
    }
    pub fn close(self: *GeometrySink) Error!void {
        try check(self.vtbl.Close(self));
    }
};

pub const StrokeStyle = extern struct { vtbl: *const IUnknownVtbl };

// ---------------------------------------------------------------- brushes and bitmaps
pub const Brush = extern struct { vtbl: *const IUnknownVtbl };

pub const SolidColorBrush = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [5]Pad, // 3 GetFactory, 4 SetOpacity, 5 SetTransform, 6 GetOpacity, 7 GetTransform
        SetColor: *const fn (Self, *const ColorF) callconv(.winapi) void, // 8
    },
    pub fn brush(self: *SolidColorBrush) *Brush {
        return @ptrCast(self);
    }
    pub fn setColor(self: *SolidColorBrush, c: ColorF) void {
        self.vtbl.SetColor(self, &c);
    }
};

pub const Image = extern struct { vtbl: *const IUnknownVtbl };

pub const Bitmap1 = extern struct {
    vtbl: *const IUnknownVtbl,
    pub fn image(self: *Bitmap1) *Image {
        return @ptrCast(self);
    }
};

// ---------------------------------------------------------------- device context
pub const DeviceContext = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [5]Pad, // 3 GetFactory .. 7 CreateBitmapBrush
        CreateSolidColorBrush: *const fn (Self, *const ColorF, ?*const BrushProperties, *?*SolidColorBrush) callconv(.winapi) HRESULT, // 8
        _p9: [6]Pad, // 9 CreateGradientStopCollection .. 14 CreateMesh
        DrawLine: *const fn (Self, Point2F, Point2F, *Brush, f32, ?*StrokeStyle) callconv(.winapi) void, // 15
        DrawRectangle: *const fn (Self, *const RectF, *Brush, f32, ?*StrokeStyle) callconv(.winapi) void, // 16
        FillRectangle: *const fn (Self, *const RectF, *Brush) callconv(.winapi) void, // 17
        DrawRoundedRectangle: *const fn (Self, *const RoundedRect, *Brush, f32, ?*StrokeStyle) callconv(.winapi) void, // 18
        FillRoundedRectangle: *const fn (Self, *const RoundedRect, *Brush) callconv(.winapi) void, // 19
        DrawEllipse: *const fn (Self, *const Ellipse, *Brush, f32, ?*StrokeStyle) callconv(.winapi) void, // 20
        FillEllipse: *const fn (Self, *const Ellipse, *Brush) callconv(.winapi) void, // 21
        DrawGeometry: *const fn (Self, *Geometry, *Brush, f32, ?*StrokeStyle) callconv(.winapi) void, // 22
        FillGeometry: *const fn (Self, *Geometry, *Brush, ?*Brush) callconv(.winapi) void, // 23
        _p24: [4]Pad, // 24 FillMesh, 25 FillOpacityMask, 26 DrawBitmap, 27 DrawText
        DrawTextLayout: *const fn (Self, Point2F, *anyopaque, *Brush, u32) callconv(.winapi) void, // 28
        _p29: Pad, // 29 DrawGlyphRun
        SetTransform: *const fn (Self, *const Matrix3x2F) callconv(.winapi) void, // 30
        GetTransform: *const fn (Self, *Matrix3x2F) callconv(.winapi) void, // 31
        SetAntialiasMode: *const fn (Self, u32) callconv(.winapi) void, // 32
        _p33: Pad, // 33 GetAntialiasMode
        SetTextAntialiasMode: *const fn (Self, u32) callconv(.winapi) void, // 34
        _p35: [10]Pad, // 35 GetTextAntialiasMode .. 44 RestoreDrawingState
        PushAxisAlignedClip: *const fn (Self, *const RectF, u32) callconv(.winapi) void, // 45
        PopAxisAlignedClip: *const fn (Self) callconv(.winapi) void, // 46
        Clear: *const fn (Self, ?*const ColorF) callconv(.winapi) void, // 47
        BeginDraw: *const fn (Self) callconv(.winapi) void, // 48
        EndDraw: *const fn (Self, ?*u64, ?*u64) callconv(.winapi) HRESULT, // 49
        _p50: Pad, // 50 GetPixelFormat
        SetDpi: *const fn (Self, f32, f32) callconv(.winapi) void, // 51
        _p52: [5]Pad, // 52 GetDpi .. 56 IsSupported
        CreateBitmap: *const fn (Self, SizeU, ?*const anyopaque, u32, *const BitmapProperties1, *?*Bitmap1) callconv(.winapi) HRESULT, // 57
        _p58: [4]Pad, // 58 CreateBitmapFromWicBitmap .. 61 CreateColorContextFromWicColorContext
        CreateBitmapFromDxgiSurface: *const fn (Self, *anyopaque, ?*const BitmapProperties1, *?*Bitmap1) callconv(.winapi) HRESULT, // 62
        _p63: [11]Pad, // 63 CreateEffect .. 73 GetDevice
        SetTarget: *const fn (Self, ?*Image) callconv(.winapi) void, // 74
        _p75: [10]Pad, // 75 GetTarget .. 84 DrawGdiMetafile
        DrawBitmap: *const fn (Self, *Bitmap1, ?*const RectF, f32, u32, ?*const RectF, ?*const anyopaque) callconv(.winapi) void, // 85 (ID2D1DeviceContext's)
    },

    pub fn createSolidBrush(self: *DeviceContext, c: ColorF) Error!*SolidColorBrush {
        var out: ?*SolidColorBrush = null;
        try check(self.vtbl.CreateSolidColorBrush(self, &c, null, &out));
        return out.?;
    }
    /// A target bitmap over a swap chain buffer (`surface` is an IDXGISurface).
    pub fn createTargetFromSurface(self: *DeviceContext, surface: *anyopaque, dpi: f32) Error!*Bitmap1 {
        var out: ?*Bitmap1 = null;
        const props: BitmapProperties1 = .{
            .pixel_format = .{ .alpha_mode = ALPHA_MODE_IGNORE },
            .dpi_x = dpi,
            .dpi_y = dpi,
            .options = BITMAP_OPTIONS_TARGET | BITMAP_OPTIONS_CANNOT_DRAW,
        };
        try check(self.vtbl.CreateBitmapFromDxgiSurface(self, surface, &props, &out));
        return out.?;
    }
    /// A drawable bitmap holding a copy of premultiplied BGRA `pixels` (`pitch` bytes a row).
    pub fn createBitmapFrom(self: *DeviceContext, size: SizeU, pixels: []const u8, pitch: u32) Error!*Bitmap1 {
        var out: ?*Bitmap1 = null;
        try check(self.vtbl.CreateBitmap(self, size, pixels.ptr, pitch, &.{}, &out));
        return out.?;
    }
    /// An offscreen bitmap to draw into (tests).
    pub fn createTargetBitmap(self: *DeviceContext, size: SizeU) Error!*Bitmap1 {
        var out: ?*Bitmap1 = null;
        try check(self.vtbl.CreateBitmap(self, size, null, 0, &.{ .options = BITMAP_OPTIONS_TARGET }, &out));
        return out.?;
    }
    /// Draws the `src` part of `b` (pixels; null: all) into `dest` (DIPs).
    pub fn drawBitmap(self: *DeviceContext, b: *Bitmap1, dest: RectF, opacity: f32, mode: u32, src: ?RectF) void {
        if (src) |s| self.vtbl.DrawBitmap(self, b, &dest, opacity, mode, &s, null) else self.vtbl.DrawBitmap(self, b, &dest, opacity, mode, null, null);
    }
    pub fn setTarget(self: *DeviceContext, img: ?*Image) void {
        self.vtbl.SetTarget(self, img);
    }
    pub fn setDpi(self: *DeviceContext, dpi: f32) void {
        self.vtbl.SetDpi(self, dpi, dpi);
    }
    pub fn beginDraw(self: *DeviceContext) void {
        self.vtbl.BeginDraw(self);
    }
    pub fn endDraw(self: *DeviceContext) Error!void {
        try check(self.vtbl.EndDraw(self, null, null));
    }
    pub fn clear(self: *DeviceContext, c: ColorF) void {
        self.vtbl.Clear(self, &c);
    }
    pub fn setTransform(self: *DeviceContext, m: Matrix3x2F) void {
        self.vtbl.SetTransform(self, &m);
    }
    pub fn getTransform(self: *DeviceContext) Matrix3x2F {
        var m: Matrix3x2F = .{};
        self.vtbl.GetTransform(self, &m);
        return m;
    }
    pub fn setAntialiasMode(self: *DeviceContext, mode: u32) void {
        self.vtbl.SetAntialiasMode(self, mode);
    }
    pub fn setTextAntialiasMode(self: *DeviceContext, mode: u32) void {
        self.vtbl.SetTextAntialiasMode(self, mode);
    }
    pub fn pushAxisAlignedClip(self: *DeviceContext, r: RectF) void {
        self.vtbl.PushAxisAlignedClip(self, &r, ANTIALIAS_MODE_ALIASED);
    }
    pub fn popAxisAlignedClip(self: *DeviceContext) void {
        self.vtbl.PopAxisAlignedClip(self);
    }
    pub fn drawLine(self: *DeviceContext, a: Point2F, b: Point2F, brush: *Brush, width: f32, style: ?*StrokeStyle) void {
        self.vtbl.DrawLine(self, a, b, brush, width, style);
    }
    pub fn drawRectangle(self: *DeviceContext, r: RectF, brush: *Brush, width: f32) void {
        self.vtbl.DrawRectangle(self, &r, brush, width, null);
    }
    pub fn fillRectangle(self: *DeviceContext, r: RectF, brush: *Brush) void {
        self.vtbl.FillRectangle(self, &r, brush);
    }
    pub fn drawRoundedRectangle(self: *DeviceContext, r: RoundedRect, brush: *Brush, width: f32) void {
        self.vtbl.DrawRoundedRectangle(self, &r, brush, width, null);
    }
    pub fn fillRoundedRectangle(self: *DeviceContext, r: RoundedRect, brush: *Brush) void {
        self.vtbl.FillRoundedRectangle(self, &r, brush);
    }
    pub fn drawEllipse(self: *DeviceContext, e: Ellipse, brush: *Brush, width: f32) void {
        self.vtbl.DrawEllipse(self, &e, brush, width, null);
    }
    pub fn fillEllipse(self: *DeviceContext, e: Ellipse, brush: *Brush) void {
        self.vtbl.FillEllipse(self, &e, brush);
    }
    pub fn drawGeometry(self: *DeviceContext, g: *Geometry, brush: *Brush, width: f32, style: ?*StrokeStyle) void {
        self.vtbl.DrawGeometry(self, g, brush, width, style);
    }
    pub fn fillGeometry(self: *DeviceContext, g: *Geometry, brush: *Brush) void {
        self.vtbl.FillGeometry(self, g, brush, null);
    }
    /// `layout` is an IDWriteTextLayout.
    pub fn drawTextLayout(self: *DeviceContext, origin: Point2F, layout: *anyopaque, brush: *Brush) void {
        self.vtbl.DrawTextLayout(self, origin, layout, brush, DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);
    }
};

test "struct layouts match the SDK" {
    try std.testing.expectEqual(32, @sizeOf(BitmapProperties1));
    try std.testing.expectEqual(32, @sizeOf(StrokeStyleProperties1));
    try std.testing.expectEqual(24, @sizeOf(RoundedRect));
    try std.testing.expectEqual(16, @sizeOf(Ellipse));
}

test "device context vtable slots are where the SDK puts them" {
    const V = @typeInfo(@FieldType(DeviceContext, "vtbl")).pointer.child;
    const slot = @sizeOf(usize);
    try std.testing.expectEqual(8 * slot, @offsetOf(V, "CreateSolidColorBrush"));
    try std.testing.expectEqual(57 * slot, @offsetOf(V, "CreateBitmap"));
    try std.testing.expectEqual(62 * slot, @offsetOf(V, "CreateBitmapFromDxgiSurface"));
    try std.testing.expectEqual(74 * slot, @offsetOf(V, "SetTarget"));
    try std.testing.expectEqual(85 * slot, @offsetOf(V, "DrawBitmap"));
}
