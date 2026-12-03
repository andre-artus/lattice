//! imm32: input method (IME) contexts, compositions and candidate windows.

const base = @import("base.zig");
const u = @import("user32.zig");
const BOOL = base.BOOL;

pub const HIMC = *opaque {};

pub const COMPOSITIONFORM = extern struct {
    dwStyle: u32,
    ptCurrentPos: u.POINT,
    rcArea: u.RECT,
};
pub const CANDIDATEFORM = extern struct {
    dwIndex: u32,
    dwStyle: u32,
    ptCurrentPos: u.POINT,
    rcArea: u.RECT,
};

pub const GCS_COMPSTR = 0x0008;
pub const GCS_COMPATTR = 0x0010;
pub const GCS_CURSORPOS = 0x0080;
pub const GCS_RESULTSTR = 0x0800;
pub const ATTR_TARGET_CONVERTED = 1;
pub const ATTR_TARGET_NOTCONVERTED = 3;
pub const ISC_SHOWUICOMPOSITIONWINDOW: u32 = 0x80000000;
pub const CFS_POINT = 0x0002;
pub const CFS_EXCLUDE = 0x0080;
pub const IACE_DEFAULT = 0x0010;
pub const NI_COMPOSITIONSTR = 0x0015;
pub const CPS_COMPLETE = 0x0001;
pub const CPS_CANCEL = 0x0004;

pub extern "imm32" fn ImmGetContext(u.HWND) callconv(.winapi) ?HIMC;
pub extern "imm32" fn ImmReleaseContext(u.HWND, HIMC) callconv(.winapi) BOOL;
/// Returns the size in bytes (or the cursor position for GCS_CURSORPOS); negative on error.
pub extern "imm32" fn ImmGetCompositionStringW(HIMC, index: u32, buf: ?*anyopaque, len: u32) callconv(.winapi) i32;
pub extern "imm32" fn ImmSetCompositionWindow(HIMC, *const COMPOSITIONFORM) callconv(.winapi) BOOL;
pub extern "imm32" fn ImmSetCandidateWindow(HIMC, *const CANDIDATEFORM) callconv(.winapi) BOOL;
pub extern "imm32" fn ImmAssociateContextEx(u.HWND, ?HIMC, flags: u32) callconv(.winapi) BOOL;
pub extern "imm32" fn ImmNotifyIME(HIMC, action: u32, index: u32, value: u32) callconv(.winapi) BOOL;
