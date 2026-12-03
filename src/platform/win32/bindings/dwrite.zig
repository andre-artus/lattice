//! DirectWrite bindings (dwrite.h): text formats and layouts.

const std = @import("std");
const base = @import("base.zig");
const GUID = base.GUID;
const HRESULT = base.HRESULT;
const BOOL = base.BOOL;
const WSTR = base.WSTR;
const Pad = base.Pad;
const Self = base.Self;
const IUnknownVtbl = base.IUnknownVtbl;

pub const Error = error{DirectWriteFailed};

pub fn check(hr: HRESULT) Error!void {
    if (!base.succeeded(hr)) return error.DirectWriteFailed;
}

pub const FACTORY_TYPE_SHARED = 0;
pub const FONT_STRETCH_NORMAL = 5;
pub const FONT_STYLE_NORMAL = 0;
pub const FONT_STYLE_ITALIC = 2;
pub const TEXT_ALIGNMENT_LEADING = 0;
pub const TEXT_ALIGNMENT_TRAILING = 1;
pub const TEXT_ALIGNMENT_CENTER = 2;
pub const PARAGRAPH_ALIGNMENT_NEAR = 0;
pub const PARAGRAPH_ALIGNMENT_FAR = 1;
pub const PARAGRAPH_ALIGNMENT_CENTER = 2;
pub const WORD_WRAPPING_WRAP = 0;
pub const WORD_WRAPPING_NO_WRAP = 1;
pub const TRIMMING_GRANULARITY_NONE = 0;
pub const TRIMMING_GRANULARITY_CHARACTER = 1;

pub const TextRange = extern struct { start: u32, length: u32 };
pub const Trimming = extern struct { granularity: u32, delimiter: u32 = 0, delimiter_count: u32 = 0 };
pub const LineMetrics = extern struct {
    length: u32,
    trailing_whitespace_length: u32,
    newline_length: u32,
    height: f32,
    baseline: f32,
    is_trimmed: BOOL,
};
pub const TextMetrics = extern struct {
    left: f32,
    top: f32,
    width: f32,
    width_including_trailing_whitespace: f32,
    height: f32,
    layout_width: f32,
    layout_height: f32,
    max_bidi_reordering_depth: u32,
    line_count: u32,
};
pub const HitTestMetrics = extern struct {
    text_position: u32,
    length: u32,
    left: f32,
    top: f32,
    width: f32,
    height: f32,
    bidi_level: u32,
    is_text: BOOL,
    is_trimmed: BOOL,
};

pub extern "dwrite" fn DWriteCreateFactory(factory_type: u32, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;

/// IDWriteInlineObject: only passed along (the ellipsis trimming sign).
pub const InlineObject = extern struct { vtbl: *const IUnknownVtbl };

pub const Factory = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [12]Pad, // 3 GetSystemFontCollection .. 14 UnregisterFontFileLoader
        CreateTextFormat: *const fn (Self, WSTR, ?*anyopaque, u32, u32, u32, f32, WSTR, *?*TextFormat) callconv(.winapi) HRESULT, // 15
        _p16: [2]Pad, // 16 CreateTypography, 17 GetGdiInterop
        CreateTextLayout: *const fn (Self, [*]const u16, u32, *TextFormat, f32, f32, *?*TextLayout) callconv(.winapi) HRESULT, // 18
        _p19: Pad, // 19 CreateGdiCompatibleTextLayout
        CreateEllipsisTrimmingSign: *const fn (Self, *TextFormat, *?*InlineObject) callconv(.winapi) HRESULT, // 20
    },
    pub const iid = GUID.parse("b859ee5a-d838-4b5b-a2e8-1adc7d93db48");

    pub fn create() Error!*Factory {
        var out: ?*anyopaque = null;
        try check(DWriteCreateFactory(FACTORY_TYPE_SHARED, &iid, &out));
        return @ptrCast(@alignCast(out.?));
    }
    pub fn createTextFormat(self: *Factory, family: WSTR, weight: u32, style: u32, size: f32) Error!*TextFormat {
        var out: ?*TextFormat = null;
        try check(self.vtbl.CreateTextFormat(self, family, null, weight, style, FONT_STRETCH_NORMAL, size, base.L("en-us"), &out));
        return out.?;
    }
    pub fn createTextLayout(self: *Factory, text: []const u16, format: *TextFormat, max_w: f32, max_h: f32) Error!*TextLayout {
        var out: ?*TextLayout = null;
        try check(self.vtbl.CreateTextLayout(self, text.ptr, @intCast(text.len), format, max_w, max_h, &out));
        return out.?;
    }
    /// `format` may be a text layout (IDWriteTextLayout derives from IDWriteTextFormat).
    pub fn createEllipsisTrimmingSign(self: *Factory, format: *TextFormat) Error!*InlineObject {
        var out: ?*InlineObject = null;
        try check(self.vtbl.CreateEllipsisTrimmingSign(self, format, &out));
        return out.?;
    }
};

/// IDWriteTextFormat slots 3..27 (shared by IDWriteTextLayout).
const TextFormatVtbl = extern struct {
    unk: IUnknownVtbl,
    SetTextAlignment: *const fn (Self, u32) callconv(.winapi) HRESULT, // 3
    SetParagraphAlignment: *const fn (Self, u32) callconv(.winapi) HRESULT, // 4
    SetWordWrapping: *const fn (Self, u32) callconv(.winapi) HRESULT, // 5
    _p6: [3]Pad, // 6 SetReadingDirection, 7 SetFlowDirection, 8 SetIncrementalTabStop
    SetTrimming: *const fn (Self, *const Trimming, ?*InlineObject) callconv(.winapi) HRESULT, // 9
    _p10: [18]Pad, // 10 SetLineSpacing .. 27 GetLocaleName
};

pub const TextFormat = extern struct {
    vtbl: *const TextFormatVtbl,
    pub fn setTextAlignment(self: *TextFormat, a: u32) void {
        _ = self.vtbl.SetTextAlignment(self, a);
    }
    pub fn setParagraphAlignment(self: *TextFormat, a: u32) void {
        _ = self.vtbl.SetParagraphAlignment(self, a);
    }
    pub fn setWordWrapping(self: *TextFormat, w: u32) void {
        _ = self.vtbl.SetWordWrapping(self, w);
    }
    pub fn setTrimming(self: *TextFormat, t: Trimming, sign: ?*InlineObject) void {
        _ = self.vtbl.SetTrimming(self, &t, sign);
    }
};

pub const TextLayout = extern struct {
    vtbl: *const extern struct {
        fmt: TextFormatVtbl, // 0..27
        SetMaxWidth: *const fn (Self, f32) callconv(.winapi) HRESULT, // 28
        SetMaxHeight: *const fn (Self, f32) callconv(.winapi) HRESULT, // 29
        _p30: [29]Pad, // 30 SetFontCollection .. 58 Draw
        GetLineMetrics: *const fn (Self, ?[*]LineMetrics, u32, *u32) callconv(.winapi) HRESULT, // 59
        GetMetrics: *const fn (Self, *TextMetrics) callconv(.winapi) HRESULT, // 60
        _p61: [3]Pad, // 61 GetOverhangMetrics, 62 GetClusterMetrics, 63 DetermineMinWidth
        HitTestPoint: *const fn (Self, f32, f32, *BOOL, *BOOL, *HitTestMetrics) callconv(.winapi) HRESULT, // 64
        HitTestTextPosition: *const fn (Self, u32, BOOL, *f32, *f32, *HitTestMetrics) callconv(.winapi) HRESULT, // 65
        HitTestTextRange: *const fn (Self, u32, u32, f32, f32, ?[*]HitTestMetrics, u32, *u32) callconv(.winapi) HRESULT, // 66
    },

    pub fn format(self: *TextLayout) *TextFormat {
        return @ptrCast(self);
    }
    pub fn setMaxWidth(self: *TextLayout, v: f32) void {
        _ = self.vtbl.SetMaxWidth(self, v);
    }
    pub fn setMaxHeight(self: *TextLayout, v: f32) void {
        _ = self.vtbl.SetMaxHeight(self, v);
    }
    pub fn metrics(self: *TextLayout) TextMetrics {
        var m: TextMetrics = std.mem.zeroes(TextMetrics);
        _ = self.vtbl.GetMetrics(self, &m);
        return m;
    }
    /// The first line's metrics (every layout has at least one line).
    pub fn firstLine(self: *TextLayout) LineMetrics {
        var lines: [1]LineMetrics = undefined;
        var count: u32 = 0;
        // E_NOT_SUFFICIENT_BUFFER is expected with more lines; the first is still filled.
        _ = self.vtbl.GetLineMetrics(self, &lines, 1, &count);
        if (count == 0) return std.mem.zeroes(LineMetrics);
        return lines[0];
    }
    pub fn hitTestPoint(self: *TextLayout, x: f32, y: f32) struct { trailing: bool, inside: bool, m: HitTestMetrics } {
        var trailing: BOOL = 0;
        var inside: BOOL = 0;
        var m: HitTestMetrics = std.mem.zeroes(HitTestMetrics);
        _ = self.vtbl.HitTestPoint(self, x, y, &trailing, &inside, &m);
        return .{ .trailing = trailing != 0, .inside = inside != 0, .m = m };
    }
    pub fn hitTestTextPosition(self: *TextLayout, pos: u32, trailing: bool) struct { x: f32, y: f32, m: HitTestMetrics } {
        var x: f32 = 0;
        var y: f32 = 0;
        var m: HitTestMetrics = std.mem.zeroes(HitTestMetrics);
        _ = self.vtbl.HitTestTextPosition(self, pos, @intFromBool(trailing), &x, &y, &m);
        return .{ .x = x, .y = y, .m = m };
    }
    /// Fills `out` with the range's boxes; returns how many there are (which may exceed
    /// `out.len`, in which case `out` is left unfilled).
    pub fn hitTestTextRange(self: *TextLayout, start: u32, len: u32, out: []HitTestMetrics) u32 {
        var count: u32 = 0;
        const hr = self.vtbl.HitTestTextRange(self, start, len, 0, 0, out.ptr, @intCast(out.len), &count);
        if (!base.succeeded(hr) and count <= out.len) return 0;
        return count;
    }
};

test "struct layouts match the SDK" {
    try std.testing.expectEqual(36, @sizeOf(HitTestMetrics));
    try std.testing.expectEqual(36, @sizeOf(TextMetrics));
    try std.testing.expectEqual(24, @sizeOf(LineMetrics));
}
