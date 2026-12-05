//! user32 and dwmapi: windows, messages, input, cursors, DPI.

const base = @import("base.zig");
const BOOL = base.BOOL;
const HRESULT = base.HRESULT;
const WSTR = base.WSTR;

pub const HWND = *opaque {};
pub const HINSTANCE = base.HMODULE;
pub const HCURSOR = *opaque {};
pub const HICON = *opaque {};
pub const HBRUSH = *opaque {};
pub const HMENU = *opaque {};
pub const WPARAM = usize;
pub const LPARAM = isize;
pub const LRESULT = isize;

pub const WNDPROC = *const fn (HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;

pub const POINT = extern struct { x: i32, y: i32 };
pub const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
pub const MSG = extern struct {
    hwnd: ?HWND,
    message: u32,
    wParam: WPARAM,
    lParam: LPARAM,
    time: u32,
    pt: POINT,
    lPrivate: u32,
};
pub const WNDCLASSEXW = extern struct {
    cbSize: u32 = @sizeOf(WNDCLASSEXW),
    style: u32 = 0,
    lpfnWndProc: WNDPROC,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: ?HINSTANCE = null,
    hIcon: ?HICON = null,
    hCursor: ?HCURSOR = null,
    hbrBackground: ?HBRUSH = null,
    lpszMenuName: ?WSTR = null,
    lpszClassName: WSTR,
    hIconSm: ?HICON = null,
};
pub const CREATESTRUCTW = extern struct {
    lpCreateParams: ?*anyopaque,
    hInstance: ?HINSTANCE,
    hMenu: ?HMENU,
    hwndParent: ?HWND,
    cy: i32,
    cx: i32,
    y: i32,
    x: i32,
    style: i32,
    lpszName: ?WSTR,
    lpszClass: ?WSTR,
    dwExStyle: u32,
};
pub const MINMAXINFO = extern struct {
    ptReserved: POINT,
    ptMaxSize: POINT,
    ptMaxPosition: POINT,
    ptMinTrackSize: POINT,
    ptMaxTrackSize: POINT,
};
pub const TRACKMOUSEEVENT = extern struct {
    cbSize: u32 = @sizeOf(TRACKMOUSEEVENT),
    dwFlags: u32,
    hwndTrack: HWND,
    dwHoverTime: u32 = 0,
};

// ---------------------------------------------------------------- messages
pub const WM_CREATE = 0x0001;
pub const WM_DESTROY = 0x0002;
pub const WM_MOVE = 0x0003;
pub const WM_SIZE = 0x0005;
pub const WM_SETFOCUS = 0x0007;
pub const WM_KILLFOCUS = 0x0008;
pub const WM_PAINT = 0x000F;
pub const WM_CLOSE = 0x0010;
pub const WM_ERASEBKGND = 0x0014;
pub const WM_SETTINGCHANGE = 0x001A;
pub const WM_SETCURSOR = 0x0020;
pub const WM_MOUSEACTIVATE = 0x0021;
pub const WM_GETMINMAXINFO = 0x0024;
pub const WM_NCCREATE = 0x0081;
pub const WM_NCHITTEST = 0x0084;
pub const WM_NCDESTROY = 0x0082;
pub const WM_KEYDOWN = 0x0100;
pub const WM_KEYUP = 0x0101;
pub const WM_CHAR = 0x0102;
pub const WM_SYSKEYDOWN = 0x0104;
pub const WM_SYSKEYUP = 0x0105;
pub const WM_SYSCHAR = 0x0106;
pub const WM_SYSCOMMAND = 0x0112;
pub const SC_KEYMENU = 0xF100;
pub const WM_IME_STARTCOMPOSITION = 0x010D;
pub const WM_IME_ENDCOMPOSITION = 0x010E;
pub const WM_IME_COMPOSITION = 0x010F;
pub const WM_TIMER = 0x0113;
pub const WM_MOUSEMOVE = 0x0200;
pub const WM_LBUTTONDOWN = 0x0201;
pub const WM_LBUTTONUP = 0x0202;
pub const WM_LBUTTONDBLCLK = 0x0203;
pub const WM_RBUTTONDOWN = 0x0204;
pub const WM_RBUTTONUP = 0x0205;
pub const WM_RBUTTONDBLCLK = 0x0206;
pub const WM_MBUTTONDOWN = 0x0207;
pub const WM_MBUTTONUP = 0x0208;
pub const WM_MBUTTONDBLCLK = 0x0209;
pub const WM_MOUSEWHEEL = 0x020A;
pub const WM_XBUTTONDOWN = 0x020B;
pub const WM_XBUTTONUP = 0x020C;
pub const WM_XBUTTONDBLCLK = 0x020D;
pub const WM_MOUSEHWHEEL = 0x020E;
pub const WM_CAPTURECHANGED = 0x0215;
pub const WM_MOUSELEAVE = 0x02A3;
pub const WM_IME_SETCONTEXT = 0x0281;
pub const WM_IME_CHAR = 0x0286;
pub const WM_DPICHANGED = 0x02E0;
pub const WM_SIZING = 0x0214;
pub const WM_ENTERSIZEMOVE = 0x0231;
pub const WM_EXITSIZEMOVE = 0x0232;

pub const SIZE_MINIMIZED = 1;
pub const WHEEL_DELTA = 120;
pub const XBUTTON1 = 1;
pub const HTCLIENT = 1;
pub const HTTRANSPARENT: isize = -1;
pub const TME_LEAVE = 0x2;
pub const MA_NOACTIVATE = 3;

// ---------------------------------------------------------------- styles and flags
pub const CS_VREDRAW = 0x1;
pub const CS_HREDRAW = 0x2;
pub const CS_DBLCLKS = 0x8;
pub const WS_OVERLAPPEDWINDOW = 0x00CF0000;
pub const WS_THICKFRAME = 0x00040000;
pub const WS_MAXIMIZEBOX = 0x00010000;
pub const CS_DROPSHADOW = 0x00020000;
pub const WS_POPUP: u32 = 0x80000000;
pub const WS_CAPTION = 0x00C00000;
pub const WS_SYSMENU = 0x00080000;
pub const WS_EX_DLGMODALFRAME = 0x00000001;
pub const WS_EX_NOREDIRECTIONBITMAP = 0x00200000;
pub const WS_EX_TOOLWINDOW = 0x00000080;
pub const WS_EX_NOACTIVATE = 0x08000000;
pub const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x80000000));
pub const GWLP_USERDATA = -21;
pub const WM_APP = 0x8000;
/// The parent that makes a message-only window.
pub const HWND_MESSAGE: HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -3))));
pub const SW_HIDE = 0;
pub const SW_SHOWNOACTIVATE = 4;
pub const SW_SHOW = 5;
pub const SW_SHOWMAXIMIZED = 3;
pub const SW_SHOWNORMAL = 1;
pub const WPF_ASYNCWINDOWPLACEMENT = 4;
pub const WINDOWPLACEMENT = extern struct {
    length: u32 = @sizeOf(WINDOWPLACEMENT),
    flags: u32 = 0,
    showCmd: u32 = 0,
    ptMinPosition: POINT = .{ .x = 0, .y = 0 },
    ptMaxPosition: POINT = .{ .x = 0, .y = 0 },
    rcNormalPosition: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
};
pub const SW_SHOWDEFAULT = 10;
pub const SWP_NOSIZE = 0x1;
pub const SWP_NOMOVE = 0x2;
pub const SWP_NOZORDER = 0x4;
pub const SWP_NOACTIVATE = 0x10;
pub const SWP_SHOWWINDOW = 0x40;
pub const MONITOR_DEFAULTTONEAREST = 2;
pub const CF_UNICODETEXT = 13;
pub const MB_OK = 0x0;
pub const MB_OKCANCEL = 0x1;
pub const MB_YESNOCANCEL = 0x3;
pub const MB_YESNO = 0x4;
pub const MB_RETRYCANCEL = 0x5;
pub const MB_ICONERROR = 0x10;
pub const MB_ICONQUESTION = 0x20;
pub const MB_ICONWARNING = 0x30;
pub const MB_ICONINFORMATION = 0x40;
pub const IDOK = 1;
pub const IDCANCEL = 2;
pub const IDRETRY = 4;
pub const IDYES = 6;
pub const IDNO = 7;

pub const IDC_ARROW = 32512;
pub const IDC_IBEAM = 32513;
pub const IDC_WAIT = 32514;
pub const IDC_CROSS = 32515;
pub const IDC_SIZENWSE = 32642;
pub const IDC_SIZENESW = 32643;
pub const IDC_SIZEWE = 32644;
pub const IDC_SIZENS = 32645;
pub const IDC_SIZEALL = 32646;
pub const IDC_NO = 32648;
pub const IDC_HAND = 32649;

pub const DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2: isize = -4;

// ---------------------------------------------------------------- virtual keys
pub const VK_BACK = 0x08;
pub const VK_TAB = 0x09;
pub const VK_RETURN = 0x0D;
pub const VK_SHIFT = 0x10;
pub const VK_CONTROL = 0x11;
pub const VK_MENU = 0x12;
pub const VK_PAUSE = 0x13;
pub const VK_CAPITAL = 0x14;
pub const VK_ESCAPE = 0x1B;
pub const VK_SPACE = 0x20;
pub const VK_PRIOR = 0x21;
pub const VK_NEXT = 0x22;
pub const VK_END = 0x23;
pub const VK_HOME = 0x24;
pub const VK_LEFT = 0x25;
pub const VK_UP = 0x26;
pub const VK_RIGHT = 0x27;
pub const VK_DOWN = 0x28;
pub const VK_SNAPSHOT = 0x2C;
pub const VK_INSERT = 0x2D;
pub const VK_DELETE = 0x2E;
pub const VK_LWIN = 0x5B;
pub const VK_RWIN = 0x5C;
pub const VK_APPS = 0x5D;
pub const VK_NUMPAD0 = 0x60;
pub const VK_MULTIPLY = 0x6A;
pub const VK_ADD = 0x6B;
pub const VK_OEM_PLUS = 0xBB;
pub const VK_OEM_MINUS = 0xBD;
pub const VK_SUBTRACT = 0x6D;
pub const VK_DECIMAL = 0x6E;
pub const VK_DIVIDE = 0x6F;
pub const VK_F1 = 0x70;

// ---------------------------------------------------------------- functions
pub extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
pub extern "user32" fn UnregisterClassW(WSTR, ?HINSTANCE) callconv(.winapi) BOOL;
pub extern "user32" fn CreateWindowExW(ex: u32, class: WSTR, title: WSTR, style: u32, x: i32, y: i32, w: i32, h: i32, parent: ?HWND, menu: ?HMENU, inst: ?HINSTANCE, param: ?*anyopaque) callconv(.winapi) ?HWND;
pub extern "user32" fn DestroyWindow(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn DefWindowProcW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn SendMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn LoadImageW(inst: ?HINSTANCE, name: usize, kind: u32, cx: i32, cy: i32, flags: u32) callconv(.winapi) ?*anyopaque;
pub extern "user32" fn GetSystemMetricsForDpi(index: i32, dpi: u32) callconv(.winapi) i32;
pub const WM_SETICON = 0x0080;
pub const ICON_SMALL = 0;
pub const ICON_BIG = 1;
pub const IMAGE_ICON = 1;
pub const LR_SHARED = 0x8000;
pub const SM_CXICON = 11;
pub const SM_CXSMICON = 49;
pub const WM_DROPFILES = 0x0233;
pub extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) BOOL;
pub extern "user32" fn GetMessageW(*MSG, ?HWND, u32, u32) callconv(.winapi) BOOL;
pub extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) BOOL;
pub extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) LRESULT;
pub extern "user32" fn PeekMessageW(*MSG, ?HWND, u32, u32, u32) callconv(.winapi) BOOL;
pub const PM_REMOVE = 1;
pub extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;
pub extern "user32" fn PostMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) BOOL;
pub extern "user32" fn LoadCursorW(?HINSTANCE, usize) callconv(.winapi) ?HCURSOR;
pub extern "user32" fn SetCursor(?HCURSOR) callconv(.winapi) ?HCURSOR;
pub extern "user32" fn GetClientRect(HWND, *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn InvalidateRect(HWND, ?*const RECT, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn ValidateRect(HWND, ?*const RECT) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowTextW(HWND, WSTR) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowLongPtrW(HWND, i32, isize) callconv(.winapi) isize;
pub extern "user32" fn GetWindowLongPtrW(HWND, i32) callconv(.winapi) isize;
pub extern "user32" fn GetDpiForWindow(HWND) callconv(.winapi) u32;
pub extern "user32" fn AdjustWindowRectExForDpi(*RECT, style: u32, menu: BOOL, ex: u32, dpi: u32) callconv(.winapi) BOOL;
pub extern "user32" fn SetProcessDpiAwarenessContext(isize) callconv(.winapi) BOOL;
pub extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
pub extern "user32" fn SetCapture(HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn ReleaseCapture() callconv(.winapi) BOOL;
pub extern "user32" fn TrackMouseEvent(*TRACKMOUSEEVENT) callconv(.winapi) BOOL;
pub extern "user32" fn ScreenToClient(HWND, *POINT) callconv(.winapi) BOOL;
pub extern "user32" fn EnableWindow(HWND, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn IsWindowEnabled(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn SetForegroundWindow(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn GetWindowRect(HWND, *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn GetWindowPlacement(HWND, *WINDOWPLACEMENT) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowPlacement(HWND, *const WINDOWPLACEMENT) callconv(.winapi) BOOL;
pub extern "user32" fn IsZoomed(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn ClientToScreen(HWND, *POINT) callconv(.winapi) BOOL;
pub extern "user32" fn IsWindowVisible(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn SetTimer(?HWND, usize, u32, ?*const anyopaque) callconv(.winapi) usize;
pub extern "user32" fn KillTimer(?HWND, usize) callconv(.winapi) BOOL;
pub extern "user32" fn GetCaretBlinkTime() callconv(.winapi) u32;
pub extern "user32" fn OpenClipboard(?HWND) callconv(.winapi) BOOL;
pub extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
pub extern "user32" fn EmptyClipboard() callconv(.winapi) BOOL;
pub extern "user32" fn IsClipboardFormatAvailable(u32) callconv(.winapi) BOOL;
pub extern "user32" fn GetClipboardData(u32) callconv(.winapi) ?base.HANDLE;
pub extern "user32" fn SetClipboardData(u32, ?base.HANDLE) callconv(.winapi) ?base.HANDLE;

pub const HMONITOR = *opaque {};
pub const MONITORINFO = extern struct {
    cbSize: u32 = @sizeOf(MONITORINFO),
    rcMonitor: RECT = undefined,
    rcWork: RECT = undefined,
    dwFlags: u32 = 0,
};
pub extern "user32" fn MonitorFromRect(*const RECT, u32) callconv(.winapi) ?HMONITOR;
pub extern "user32" fn GetMonitorInfoW(HMONITOR, *MONITORINFO) callconv(.winapi) BOOL;
pub extern "shcore" fn GetDpiForMonitor(HMONITOR, kind: u32, x: *u32, y: *u32) callconv(.winapi) HRESULT;
pub const MDT_EFFECTIVE_DPI = 0;

pub extern "user32" fn MessageBoxW(?HWND, WSTR, WSTR, u32) callconv(.winapi) i32;

pub extern "dwmapi" fn DwmSetWindowAttribute(HWND, attr: u32, value: *const anyopaque, size: u32) callconv(.winapi) HRESULT;
/// Windows 10 20H1+; builds 17763..18363 used 19.
pub const DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
pub const DWMWA_USE_IMMERSIVE_DARK_MODE_OLD = 19;

// ---------------------------------------------------------------- lParam/wParam helpers
pub inline fn loword(x: anytype) u16 {
    return @truncate(@as(usize, @bitCast(x)));
}
pub inline fn hiword(x: anytype) u16 {
    return @truncate(@as(usize, @bitCast(x)) >> 16);
}
/// Signed x from a mouse message's lParam.
pub inline fn xParam(l: LPARAM) i32 {
    return @as(i16, @bitCast(loword(l)));
}
pub inline fn yParam(l: LPARAM) i32 {
    return @as(i16, @bitCast(hiword(l)));
}
