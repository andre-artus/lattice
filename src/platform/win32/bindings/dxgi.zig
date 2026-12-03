//! Direct3D 11 device creation and the DXGI interfaces behind a flip-model swap chain.

const std = @import("std");
const base = @import("base.zig");
const user32 = @import("user32.zig");
const GUID = base.GUID;
const HRESULT = base.HRESULT;
const BOOL = base.BOOL;
const Pad = base.Pad;
const Self = base.Self;
const IUnknownVtbl = base.IUnknownVtbl;

pub const Error = error{ DxgiFailed, DeviceLost };

pub const DXGI_ERROR_DEVICE_REMOVED = base.hresult(0x887A0005);
pub const DXGI_ERROR_DEVICE_RESET = base.hresult(0x887A0007);

pub fn check(hr: HRESULT) Error!void {
    if (hr == DXGI_ERROR_DEVICE_REMOVED or hr == DXGI_ERROR_DEVICE_RESET) return error.DeviceLost;
    if (!base.succeeded(hr)) return error.DxgiFailed;
}

pub const FORMAT_B8G8R8A8_UNORM = 87;
pub const USAGE_RENDER_TARGET_OUTPUT = 0x20;
pub const SCALING_STRETCH = 0;
pub const SCALING_NONE = 1;
pub const SWAP_EFFECT_FLIP_SEQUENTIAL = 3;
pub const SWAP_EFFECT_FLIP_DISCARD = 4;
pub const ALPHA_MODE_UNSPECIFIED = 0;
pub const ALPHA_MODE_IGNORE = 3;
pub const MWA_NO_ALT_ENTER = 0x2;

pub const SampleDesc = extern struct { count: u32 = 1, quality: u32 = 0 };
pub const SwapChainDesc1 = extern struct {
    width: u32,
    height: u32,
    format: u32 = FORMAT_B8G8R8A8_UNORM,
    stereo: BOOL = base.FALSE,
    sample: SampleDesc = .{},
    buffer_usage: u32 = USAGE_RENDER_TARGET_OUTPUT,
    buffer_count: u32 = 2,
    scaling: u32 = SCALING_NONE,
    swap_effect: u32 = SWAP_EFFECT_FLIP_DISCARD,
    alpha_mode: u32 = ALPHA_MODE_IGNORE,
    flags: u32 = 0,
};
pub const PresentParameters = extern struct {
    dirty_rects_count: u32 = 0,
    dirty_rects: ?[*]const user32.RECT = null,
    scroll_rect: ?*const user32.RECT = null,
    scroll_offset: ?*const user32.POINT = null,
};

// IDXGIObject: 3 SetPrivateData, 4 SetPrivateDataInterface, 5 GetPrivateData, 6 GetParent.
const ObjectVtbl = extern struct {
    unk: IUnknownVtbl,
    _p3: [3]Pad, // 3 .. 5
    GetParent: *const fn (Self, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, // 6
};

pub const Device = extern struct {
    vtbl: *const extern struct {
        obj: ObjectVtbl, // 0..6
        GetAdapter: *const fn (Self, *?*Adapter) callconv(.winapi) HRESULT, // 7
    },
    pub const iid = GUID.parse("54ec77fa-1377-44e6-8c32-88fd5f44c84c");

    pub fn adapter(self: *Device) Error!*Adapter {
        var out: ?*Adapter = null;
        try check(self.vtbl.GetAdapter(self, &out));
        return out.?;
    }
};

pub const Adapter = extern struct {
    vtbl: *const ObjectVtbl,
    pub const iid = GUID.parse("2411e7e1-12ac-4ccf-bd14-9798e8534dc0");

    /// The factory that made this adapter (AddRef'd).
    pub fn factory(self: *Adapter) Error!*Factory2 {
        var out: ?*anyopaque = null;
        try check(self.vtbl.GetParent(self, &Factory2.iid, &out));
        return @ptrCast(@alignCast(out.?));
    }
};

pub const Factory2 = extern struct {
    vtbl: *const extern struct {
        obj: ObjectVtbl, // 0..6
        _p7: Pad, // 7 EnumAdapters
        MakeWindowAssociation: *const fn (Self, user32.HWND, u32) callconv(.winapi) HRESULT, // 8
        _p9: [6]Pad, // 9 GetWindowAssociation .. 14 IsWindowedStereoEnabled
        CreateSwapChainForHwnd: *const fn (Self, *anyopaque, user32.HWND, *const SwapChainDesc1, ?*const anyopaque, ?*anyopaque, *?*SwapChain1) callconv(.winapi) HRESULT, // 15
    },
    pub const iid = GUID.parse("50c83a1c-e072-4c48-87b0-3630fa36a6d0");

    /// `device` is the ID3D11Device (as IUnknown).
    pub fn createSwapChainForHwnd(self: *Factory2, device: *anyopaque, hwnd: user32.HWND, desc: SwapChainDesc1) Error!*SwapChain1 {
        var out: ?*SwapChain1 = null;
        try check(self.vtbl.CreateSwapChainForHwnd(self, device, hwnd, &desc, null, null, &out));
        _ = self.vtbl.MakeWindowAssociation(self, hwnd, MWA_NO_ALT_ENTER);
        return out.?;
    }
};

pub const Surface = extern struct {
    vtbl: *const IUnknownVtbl,
    pub const iid = GUID.parse("cafcb56c-6ac3-4889-bf47-9e23bbd260ec");
};

pub const SwapChain1 = extern struct {
    vtbl: *const extern struct {
        obj: ObjectVtbl, // 0..6
        _p7: Pad, // 7 GetDevice
        Present: *const fn (Self, u32, u32) callconv(.winapi) HRESULT, // 8
        GetBuffer: *const fn (Self, u32, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, // 9
        _p10: [3]Pad, // 10 SetFullscreenState, 11 GetFullscreenState, 12 GetDesc
        ResizeBuffers: *const fn (Self, u32, u32, u32, u32, u32) callconv(.winapi) HRESULT, // 13
        _p14: [8]Pad, // 14 ResizeTarget .. 21 GetCoreWindow
        Present1: *const fn (Self, u32, u32, *const PresentParameters) callconv(.winapi) HRESULT, // 22
    },

    /// The back buffer as an IDXGISurface (AddRef'd).
    pub fn backBuffer(self: *SwapChain1) Error!*Surface {
        var out: ?*anyopaque = null;
        try check(self.vtbl.GetBuffer(self, 0, &Surface.iid, &out));
        return @ptrCast(@alignCast(out.?));
    }
    /// Every reference to the old buffers must be released first.
    pub fn resize(self: *SwapChain1, width: u32, height: u32) Error!void {
        try check(self.vtbl.ResizeBuffers(self, 0, width, height, 0, 0));
    }
    pub fn present(self: *SwapChain1, sync_interval: u32) Error!void {
        const hr = self.vtbl.Present(self, sync_interval, 0);
        // DXGI_STATUS_OCCLUDED (0x087A0001) is a success code: the window is hidden.
        try check(hr);
    }
};

// ---------------------------------------------------------------- Direct3D 11
pub extern "d3d11" fn D3D11CreateDevice(
    adapter: ?*anyopaque,
    driver_type: u32,
    software: ?base.HMODULE,
    flags: u32,
    feature_levels: ?[*]const u32,
    num_levels: u32,
    sdk_version: u32,
    device: *?*anyopaque,
    feature_level: ?*u32,
    context: ?*?*anyopaque,
) callconv(.winapi) HRESULT;
pub const D3D_DRIVER_TYPE_HARDWARE = 1;
pub const D3D_DRIVER_TYPE_WARP = 5;
pub const D3D11_CREATE_DEVICE_BGRA_SUPPORT = 0x20;
pub const D3D11_SDK_VERSION = 7;

/// A D3D11 device that Direct2D can draw with: hardware, else WARP (software).
/// Returns the device as IUnknown (ID3D11Device).
pub fn createD3DDevice(software: bool) Error!*anyopaque {
    var dev: ?*anyopaque = null;
    if (!software) {
        if (base.succeeded(D3D11CreateDevice(null, D3D_DRIVER_TYPE_HARDWARE, null, D3D11_CREATE_DEVICE_BGRA_SUPPORT, null, 0, D3D11_SDK_VERSION, &dev, null, null)))
            return dev.?;
    }
    try check(D3D11CreateDevice(null, D3D_DRIVER_TYPE_WARP, null, D3D11_CREATE_DEVICE_BGRA_SUPPORT, null, 0, D3D11_SDK_VERSION, &dev, null, null));
    return dev.?;
}

test "struct layouts match the SDK" {
    try std.testing.expectEqual(48, @sizeOf(SwapChainDesc1));
    try std.testing.expectEqual(32, @sizeOf(PresentParameters));
}
