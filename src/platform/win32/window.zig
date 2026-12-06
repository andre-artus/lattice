//! A top-level Win32 window drawn with Direct2D through a flip-model swap chain.

const std = @import("std");
const types = @import("../../gfx/types.zig");
const event = @import("../event.zig");
const base = @import("bindings/base.zig");
const u = @import("bindings/user32.zig");
const d2d = @import("bindings/d2d.zig");
const dxgi = @import("bindings/dxgi.zig");
const imm = @import("bindings/imm32.zig");
const keys = @import("keys.zig");
const root = @import("root.zig");
const Canvas = @import("canvas.zig").Canvas;
const uia = @import("uia.zig");
const uia_b = @import("bindings/uia.zig");
const shell = @import("bindings/shell.zig");
const a11y = @import("../a11y.zig");

const Point = types.Point;
const Size = types.Size;
const Rect = types.Rect;
const Platform = root.Platform;
const Handler = root.Handler;
const Event = root.Event;

pub const Window = struct {
    platform: *Platform,
    handler: Handler,
    hwnd: ?u.HWND = null,
    swap_chain: ?*dxgi.SwapChain1 = null,
    target: ?*d2d.Bitmap1 = null,
    dpi: u32 = 96,
    width_px: u32 = 0,
    height_px: u32 = 0,
    min_size: Size = .{},
    style: u32 = u.WS_OVERLAPPEDWINDOW,
    ex_style: u32 = u.WS_EX_NOREDIRECTIONBITMAP,
    kind: Kind = .normal,
    owner: ?*Window = null,
    cursor: event.Cursor = .arrow,
    buttons: event.Buttons = .{},
    /// Suppresses the synchronous WM_CAPTURECHANGED triggered by our own ReleaseCapture().
    releasing_capture: bool = false,
    tracking_leave: bool = false,
    high_surrogate: u16 = 0,
    dark: bool = false,
    painting: bool = false,
    ime_enabled: bool = true,
    composing: bool = false,
    /// The caret in client DIPs, for placing the IME's candidate window.
    ime_caret: Rect = .{},
    /// The user is dragging or resizing the window (between WM_ENTERSIZEMOVE and
    /// WM_EXITSIZEMOVE).
    moving: bool = false,
    /// The client size (DIPs) the window had before it was shrunk to fit a monitor; it
    /// grows back to it when a later DPI change leaves room. Cleared when the user resizes.
    unfitted: ?Size = null,
    /// Mouse input falls through to the window below (tooltips).
    click_through: bool = false,
    /// Shared with the UI Automation providers handed out for this window.
    a11y_host: ?*uia.Host = null,
    /// The icon resource set with `Options.icon`.
    icon: ?u16 = null,
    /// `show()` maximizes (a restored placement said so).
    show_maximized: bool = false,

    pub const Kind = enum {
        normal,
        /// Borderless, never activated, owned by `owner` (menus, drop-downs, tooltips).
        popup,
        /// A captioned window owned by `owner`, centred over it (modal dialogs).
        dialog,
    };

    pub const Options = struct {
        title: []const u8 = "lattice",
        /// Client size in DIPs.
        width: f32 = 800,
        height: f32 = 600,
        min_width: f32 = 0,
        min_height: f32 = 0,
        resizable: bool = true,
        kind: Kind = .normal,
        /// Required for popups and dialogs.
        owner: ?*Window = null,
        /// Mouse input falls through to the window below (tooltips).
        click_through: bool = false,
        /// The id of an icon resource in the exe (`1 ICON "app.ico"` in a .rc file), shown
        /// in the title bar, the taskbar and Alt+Tab. Null: the default window icon.
        icon: ?u16 = null,
        /// Accept files dropped from Explorer and other apps: they arrive as
        /// `files_dropped` events.
        accept_files: bool = false,
        /// Where a normal window starts (a placement saved from `placement()` at the last
        /// exit), instead of `width`/`height` at the system's default position. Kept on a
        /// monitor that is still there; `maximized` takes effect at `show()`.
        placement: ?event.WindowPlacement = null,
    };

    /// Creates a hidden window; call show() when ready. The handler may receive events
    /// (resized, paint) before this returns. The window frees itself after its `destroyed`
    /// event.
    pub fn create(p: *Platform, opts: Options, handler: Handler) !*Window {
        const popup = opts.kind == .popup;
        const dialog = opts.kind == .dialog;
        if ((popup or dialog) and (opts.owner == null or opts.owner.?.hwnd == null)) return error.NeedsOwner;
        const dialog_style: u32 = u.WS_POPUP | u.WS_CAPTION | u.WS_SYSMENU | (if (opts.resizable) @as(u32, u.WS_THICKFRAME) else 0);
        const self = try p.gpa.create(Window);
        self.* = .{
            .platform = p,
            .handler = handler,
            .min_size = .{ .w = opts.min_width, .h = opts.min_height },
            .style = if (popup) u.WS_POPUP else if (dialog) dialog_style else if (opts.resizable) u.WS_OVERLAPPEDWINDOW else u.WS_OVERLAPPEDWINDOW & ~@as(u32, u.WS_THICKFRAME | u.WS_MAXIMIZEBOX),
            .ex_style = if (popup)
                u.WS_EX_NOREDIRECTIONBITMAP | u.WS_EX_TOOLWINDOW | u.WS_EX_NOACTIVATE
            else if (dialog)
                u.WS_EX_NOREDIRECTIONBITMAP | u.WS_EX_DLGMODALFRAME
            else
                u.WS_EX_NOREDIRECTIONBITMAP,
            .click_through = opts.click_through,
            .kind = opts.kind,
            .owner = opts.owner,
            .dark = p.isDarkMode(),
            .icon = opts.icon,
        };
        p.addWindow(self) catch |e| {
            p.gpa.destroy(self);
            return e;
        };
        const title = base.wide(p.gpa, opts.title, null) catch |e| {
            p.removeWindow(self);
            p.gpa.destroy(self);
            return e;
        };
        defer p.gpa.free(title);

        // Once WM_NCCREATE runs, WM_NCDESTROY owns `self` (even if CreateWindowExW later fails).
        const class = if (popup) Platform.popup_class_name else Platform.class_name;
        const pos: i32 = if (popup) 0 else u.CW_USEDEFAULT;
        const parent = if (opts.owner) |o| o.hwnd else null;
        var owned_by_hwnd = false;
        var create_args: CreateArgs = .{ .win = self, .owned = &owned_by_hwnd };
        const hwnd = u.CreateWindowExW(self.ex_style, class, title, self.style, pos, pos, pos, pos, parent, null, p.hinstance, &create_args) orelse {
            if (!owned_by_hwnd) {
                p.removeWindow(self);
                p.gpa.destroy(self);
            }
            return error.CreateWindowFailed;
        };
        self.dpi = if (popup) opts.owner.?.dpi else u.GetDpiForWindow(hwnd);
        if (!popup) self.applyTitleBarTheme();
        self.applyIcon();
        if (opts.accept_files) shell.DragAcceptFiles(hwnd, base.TRUE);
        const outer = self.outerSize(opts.width, opts.height);
        if (dialog) {
            // Centred over the owner.
            var or_: u.RECT = undefined;
            _ = u.GetWindowRect(opts.owner.?.hwnd.?, &or_);
            const x = or_.left + @divTrunc(or_.right - or_.left - outer.x, 2);
            const y = or_.top + @divTrunc(or_.bottom - or_.top - outer.y, 2);
            _ = u.SetWindowPos(hwnd, null, x, @max(or_.top, y), outer.x, outer.y, u.SWP_NOZORDER | u.SWP_NOACTIVATE);
        } else {
            _ = u.SetWindowPos(hwnd, null, 0, 0, outer.x, outer.y, u.SWP_NOMOVE | u.SWP_NOZORDER | u.SWP_NOACTIVATE);
        }
        if (opts.placement) |pl| if (opts.kind == .normal) self.setPlacement(pl);
        if (!popup and opts.placement == null) {
            // A size asked for in DIPs can come out bigger than the screen at high scales.
            var r: u.RECT = undefined;
            _ = u.GetWindowRect(hwnd, &r);
            const f = fitRect(r, workAreaOf(r), true);
            if (!std.meta.eql(f, r)) {
                if (shrunk(r, f)) self.unfitted = .{ .w = opts.width, .h = opts.height };
                _ = u.SetWindowPos(hwnd, null, f.left, f.top, f.right - f.left, f.bottom - f.top, u.SWP_NOZORDER | u.SWP_NOACTIVATE);
            }
        }
        return self;
    }

    /// Closes the window without asking (no close_requested event).
    pub fn destroy(self: *Window) void {
        if (self.hwnd) |h| _ = u.DestroyWindow(h);
    }

    /// Asks the window to close, as if the user clicked its close button.
    pub fn close(self: *Window) void {
        if (self.hwnd) |h| _ = u.PostMessageW(h, u.WM_CLOSE, 0, 0);
    }

    pub fn show(self: *Window) void {
        const cmd: i32 = if (self.kind == .popup) u.SW_SHOWNOACTIVATE else if (self.show_maximized) u.SW_SHOWMAXIMIZED else u.SW_SHOW;
        self.show_maximized = false;
        if (self.hwnd) |h| _ = u.ShowWindow(h, cmd);
        if (self.kind == .dialog) self.activate();
    }

    /// Where the window is now, to save and restore at the next start (`setPlacement`,
    /// `Options.placement`): its restored frame in screen pixels and whether it is maximized.
    pub fn placement(self: *const Window) ?event.WindowPlacement {
        const h = self.hwnd orelse return null;
        var wp: u.WINDOWPLACEMENT = .{};
        if (u.GetWindowPlacement(h, &wp) == 0) return null;
        const r = wp.rcNormalPosition;
        return .{
            .x = r.left,
            .y = r.top,
            .width = r.right - r.left,
            .height = r.bottom - r.top,
            .maximized = wp.showCmd == u.SW_SHOWMAXIMIZED or (self.isVisible() and u.IsZoomed(h) != 0),
        };
    }

    /// Moves and sizes the window to a saved placement, kept on the monitor nearest it (and
    /// no bigger than its work area). A hidden window maximizes at `show()`; a visible one
    /// at once.
    pub fn setPlacement(self: *Window, pl: event.WindowPlacement) void {
        const h = self.hwnd orelse return;
        if (pl.width <= 0 or pl.height <= 0) return;
        const want: u.RECT = .{ .left = pl.x, .top = pl.y, .right = pl.x + pl.width, .bottom = pl.y + pl.height };
        const r = fitRect(want, workAreaOf(want), true);
        const visible = self.isVisible();
        var wp: u.WINDOWPLACEMENT = .{
            .showCmd = if (!visible) u.SW_HIDE else if (pl.maximized) u.SW_SHOWMAXIMIZED else u.SW_SHOWNORMAL,
            .rcNormalPosition = r,
        };
        _ = u.SetWindowPlacement(h, &wp);
        if (!visible) self.show_maximized = pl.maximized;
    }

    pub fn hide(self: *Window) void {
        if (self.hwnd) |h| _ = u.ShowWindow(h, u.SW_HIDE);
    }

    /// A disabled window gets no mouse or keyboard input (its modal dialog is open).
    pub fn setEnabled(self: *Window, on: bool) void {
        if (self.hwnd) |h| _ = u.EnableWindow(h, @intFromBool(on));
    }

    pub fn isEnabled(self: *const Window) bool {
        return if (self.hwnd) |h| u.IsWindowEnabled(h) != 0 else false;
    }

    /// Brings the window to the front with keyboard focus.
    pub fn activate(self: *Window) void {
        if (self.hwnd) |h| _ = u.SetForegroundWindow(h);
    }

    pub fn isVisible(self: *const Window) bool {
        return if (self.hwnd) |h| u.IsWindowVisible(h) != 0 else false;
    }

    /// Sends `timer` events with `id` every `ms` milliseconds until stopTimer (restarting
    /// an id resets its period).
    pub fn startTimer(self: *Window, id: usize, ms: u32) void {
        if (self.hwnd) |h| _ = u.SetTimer(h, id, @max(ms, 10), null);
    }

    pub fn stopTimer(self: *Window, id: usize) void {
        if (self.hwnd) |h| _ = u.KillTimer(h, id);
    }

    /// Shows this popup next to `anchor` (in its owner's client DIPs): below it if there's
    /// room on that monitor, else above, else on the roomier side, shortened. Returns the
    /// client size (DIPs) it got.
    pub fn showPopup(self: *Window, anchor: Rect, size: Size, side: event.Placement) Size {
        const hwnd = self.hwnd orelse return size;
        const owner = self.owner orelse return size;
        const owner_hwnd = owner.hwnd orelse return size;
        const os = owner.scale();
        var tl: u.POINT = .{ .x = @intFromFloat(@round(anchor.x * os)), .y = @intFromFloat(@round(anchor.y * os)) };
        _ = u.ClientToScreen(owner_hwnd, &tl);
        const a: u.RECT = .{
            .left = tl.x,
            .top = tl.y,
            .right = tl.x + @as(i32, @intFromFloat(@round(anchor.w * os))),
            .bottom = tl.y + @as(i32, @intFromFloat(@round(anchor.h * os))),
        };
        var work: u.RECT = .{ .left = -100000, .top = -100000, .right = 100000, .bottom = 100000 };
        var dpi = owner.dpi;
        if (u.MonitorFromRect(&a, u.MONITOR_DEFAULTTONEAREST)) |mon| {
            var mi: u.MONITORINFO = .{};
            if (u.GetMonitorInfoW(mon, &mi) != 0) work = mi.rcWork;
            var dx: u32 = 0;
            var dy: u32 = 0;
            if (base.succeeded(u.GetDpiForMonitor(mon, u.MDT_EFFECTIVE_DPI, &dx, &dy)) and dx > 0) dpi = dx;
        }
        if (dpi != self.dpi) {
            self.dpi = dpi;
            self.releaseSurfaces(false);
            self.send(.{ .scale_changed = self.scale() });
        }
        const s = self.scale();
        const w: i32 = @intFromFloat(@round(size.w * s));
        var h: i32 = @intFromFloat(@round(size.h * s));
        var x: i32 = undefined;
        var y: i32 = undefined;
        switch (side) {
            .below => {
                const below = work.bottom - a.bottom;
                const above = a.top - work.top;
                y = a.bottom;
                if (h <= below) {
                    y = a.bottom;
                } else if (h <= above) {
                    y = a.top - h;
                } else if (below >= above) {
                    h = below;
                } else {
                    h = above;
                    y = a.top - h;
                }
                x = @max(work.left, @min(a.left, work.right - w));
            },
            .right => {
                x = if (a.right + w <= work.right) a.right else @max(work.left, a.left - w);
                h = @min(h, work.bottom - work.top);
                y = @max(work.top, @min(a.top, work.bottom - h));
            },
        }
        _ = u.SetWindowPos(hwnd, null, x, y, w, h, u.SWP_NOACTIVATE | u.SWP_SHOWWINDOW);
        return self.clientSize();
    }

    // ------------------------------------------------------------ input method

    /// Turns the input method on (a text field has focus) or off.
    pub fn setImeEnabled(self: *Window, on: bool) void {
        if (on == self.ime_enabled) return;
        self.ime_enabled = on;
        if (self.hwnd) |h| _ = imm.ImmAssociateContextEx(h, null, if (on) imm.IACE_DEFAULT else 0);
    }

    /// Where the caret is (client DIPs), so candidate lists open next to it.
    pub fn setImeCaret(self: *Window, r: Rect) void {
        if (std.meta.eql(r, self.ime_caret)) return;
        self.ime_caret = r;
        if (self.composing) self.applyImePosition();
    }

    /// Commits any composition in progress (its text arrives as `text` events).
    pub fn finishIme(self: *Window) void {
        if (!self.composing) return;
        const hwnd = self.hwnd orelse return;
        const himc = imm.ImmGetContext(hwnd) orelse return;
        defer _ = imm.ImmReleaseContext(hwnd, himc);
        _ = imm.ImmNotifyIME(himc, imm.NI_COMPOSITIONSTR, imm.CPS_COMPLETE, 0);
    }

    fn applyImePosition(self: *Window) void {
        const hwnd = self.hwnd orelse return;
        const himc = imm.ImmGetContext(hwnd) orelse return;
        defer _ = imm.ImmReleaseContext(hwnd, himc);
        const s = self.scale();
        const r = self.ime_caret;
        const x: i32 = @intFromFloat(@round(r.x * s));
        const top: i32 = @intFromFloat(@round(r.y * s));
        const bottom: i32 = @intFromFloat(@round((r.y + r.h) * s));
        const cf: imm.COMPOSITIONFORM = .{ .dwStyle = imm.CFS_POINT, .ptCurrentPos = .{ .x = x, .y = top }, .rcArea = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 } };
        _ = imm.ImmSetCompositionWindow(himc, &cf);
        const cand: imm.CANDIDATEFORM = .{
            .dwIndex = 0,
            .dwStyle = imm.CFS_EXCLUDE,
            .ptCurrentPos = .{ .x = x, .y = bottom },
            .rcArea = .{ .left = x, .top = top, .right = x + 1, .bottom = bottom },
        };
        _ = imm.ImmSetCandidateWindow(himc, &cand);
    }

    fn imeString(gpa: std.mem.Allocator, himc: imm.HIMC, which: u32) ![]u16 {
        const bytes = imm.ImmGetCompositionStringW(himc, which, null, 0);
        if (bytes <= 0) return gpa.alloc(u16, 0);
        const buf = try gpa.alloc(u16, @as(usize, @intCast(bytes)) / 2);
        errdefer gpa.free(buf);
        _ = imm.ImmGetCompositionStringW(himc, which, buf.ptr, @intCast(buf.len * 2));
        return buf;
    }

    fn imeComposition(self: *Window, hwnd: u.HWND, lp: u.LPARAM) void {
        const himc = imm.ImmGetContext(hwnd) orelse return;
        defer _ = imm.ImmReleaseContext(hwnd, himc);
        const flags: u32 = @truncate(@as(usize, @bitCast(lp)));
        const gpa = self.platform.gpa;

        if (flags & imm.GCS_RESULTSTR != 0) {
            if (imeString(gpa, himc, imm.GCS_RESULTSTR)) |s16| {
                defer gpa.free(s16);
                var i: usize = 0;
                while (i < s16.len) : (i += 1) {
                    var cp: u21 = s16[i];
                    if (cp >= 0xD800 and cp <= 0xDBFF and i + 1 < s16.len) {
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (s16[i + 1] -% 0xDC00);
                        i += 1;
                    }
                    if (cp >= 0x20 and cp != 0x7F) self.send(.{ .text = cp });
                }
            } else |_| {}
        }

        if (flags & imm.GCS_COMPSTR != 0) blk: {
            const s16 = imeString(gpa, himc, imm.GCS_COMPSTR) catch break :blk;
            defer gpa.free(s16);
            var map: std.ArrayList(u32) = .empty;
            defer map.deinit(gpa);
            const text = base.narrowMap(gpa, s16, &map) catch break :blk;
            defer gpa.free(text);
            var cursor: usize = s16.len;
            if (flags & imm.GCS_CURSORPOS != 0) {
                const c = imm.ImmGetCompositionStringW(himc, imm.GCS_CURSORPOS, null, 0);
                if (c >= 0) cursor = @min(s16.len, @as(usize, @intCast(c)));
            }
            var t0: usize = 0;
            var t1: usize = 0;
            if (flags & imm.GCS_COMPATTR != 0) {
                const n = imm.ImmGetCompositionStringW(himc, imm.GCS_COMPATTR, null, 0);
                if (n > 0) if (gpa.alloc(u8, @intCast(n))) |attrs| {
                    defer gpa.free(attrs);
                    _ = imm.ImmGetCompositionStringW(himc, imm.GCS_COMPATTR, attrs.ptr, @intCast(n));
                    var first: ?usize = null;
                    for (attrs, 0..) |a, i| if (a == imm.ATTR_TARGET_CONVERTED or a == imm.ATTR_TARGET_NOTCONVERTED) {
                        if (first == null) first = i;
                        t1 = i + 1;
                    };
                    if (first) |f| t0 = f;
                    t0 = @min(t0, s16.len);
                    t1 = @min(t1, s16.len);
                } else |_| {};
            }
            self.send(.{ .ime_composition = .{
                .text = text,
                .caret = map.items[cursor],
                .target_start = map.items[t0],
                .target_end = map.items[t1],
            } });
        } else if (flags & imm.GCS_RESULTSTR != 0 or flags == 0) {
            self.send(.{ .ime_composition = .{ .text = "", .caret = 0 } });
        }
        self.applyImePosition();
    }

    /// Schedules a repaint.
    pub fn invalidate(self: *Window) void {
        if (self.painting) return;
        if (self.hwnd) |h| _ = u.InvalidateRect(h, null, base.FALSE);
    }

    pub fn setTitle(self: *Window, title: []const u8) !void {
        const w = try base.wide(self.platform.gpa, title, null);
        defer self.platform.gpa.free(w);
        if (self.hwnd) |h| _ = u.SetWindowTextW(h, w);
    }

    /// DIPs to physical pixels (1.0 at 96 dpi).
    pub fn scale(self: *const Window) f32 {
        return @as(f32, @floatFromInt(self.dpi)) / 96;
    }

    /// The client area in DIPs.
    pub fn clientSize(self: *const Window) Size {
        const s = self.scale();
        return .{ .w = @as(f32, @floatFromInt(self.width_px)) / s, .h = @as(f32, @floatFromInt(self.height_px)) / s };
    }

    /// The cursor shown over the client area.
    pub fn setCursor(self: *Window, c: event.Cursor) void {
        if (self.cursor == c) return;
        self.cursor = c;
        _ = u.SetCursor(self.platform.cursorHandle(c));
    }

    /// The window currently uses dark mode (follows the OS setting).
    /// Hands over the tree that UI Automation clients see (null: none).
    pub fn setAccessible(self: *Window, t: ?a11y.Tree) void {
        if (self.a11y_host == null) {
            if (t == null) return;
            self.a11y_host = uia.Host.create(self) catch return;
        }
        self.a11y_host.?.tree = t;
    }

    /// A UI Automation client (a screen reader, say) is listening for events.
    pub fn accessibleListening(self: *const Window) bool {
        const h = self.a11y_host orelse return false;
        return h.listening();
    }

    pub fn notifyAccessible(self: *Window, n: a11y.Notification) void {
        if (self.a11y_host) |h| h.notify(n);
    }

    pub fn isDark(self: *const Window) bool {
        return self.dark;
    }

    // ------------------------------------------------------------ rendering

    fn render(self: *Window) void {
        if (self.width_px == 0 or self.height_px == 0 or self.hwnd == null) return;
        const p = self.platform;
        const dev = p.gpu() catch return;
        self.ensureSurfaces(dev) catch |e| {
            if (e == error.DeviceLost) p.deviceLost();
            return;
        };

        const dc = dev.dc;
        dc.setTarget(self.target.?.image());
        dc.setDpi(@floatFromInt(self.dpi));
        dc.beginDraw();
        dc.setTransform(.identity);
        var c: Canvas = .{
            .dc = dc,
            .brush = dev.brush,
            .factory = p.d2d_factory,
            .strokes = &p.strokes,
            .scale = self.scale(),
            .device_generation = p.device_losses,
        };
        self.painting = true;
        self.handler.call(self, .{ .paint = &c });
        self.painting = false;
        c.reset();
        const drawn = dc.endDraw();
        dc.setTarget(null);
        drawn catch |e| {
            if (e == error.RecreateTarget) p.deviceLost();
            return;
        };
        self.swap_chain.?.present(1) catch |e| {
            if (e == error.DeviceLost) p.deviceLost();
        };
    }

    fn ensureSurfaces(self: *Window, dev: *Platform.Devices) !void {
        if (self.swap_chain == null) {
            self.swap_chain = try dev.dxgi_factory.createSwapChainForHwnd(dev.d3d, self.hwnd.?, .{
                .width = self.width_px,
                .height = self.height_px,
            });
        }
        if (self.target == null) {
            const surface = try self.swap_chain.?.backBuffer();
            defer base.release(surface);
            self.target = try dev.dc.createTargetFromSurface(surface, @floatFromInt(self.dpi));
        }
    }

    /// Drops the target bitmap (and with `all`, the swap chain).
    pub fn releaseSurfaces(self: *Window, all: bool) void {
        base.releaseOpt(&self.target);
        if (all) base.releaseOpt(&self.swap_chain);
    }

    fn resize(self: *Window, w: u32, h: u32) void {
        if (w == self.width_px and h == self.height_px) return;
        self.width_px = w;
        self.height_px = h;
        self.releaseSurfaces(false);
        if (self.swap_chain) |sc| sc.resize(w, h) catch self.platform.deviceLost();
    }

    // ------------------------------------------------------------ helpers

    fn outerSize(self: *const Window, w: f32, h: f32) u.POINT {
        const s = self.scale();
        var r: u.RECT = .{ .left = 0, .top = 0, .right = @intFromFloat(@round(w * s)), .bottom = @intFromFloat(@round(h * s)) };
        _ = u.AdjustWindowRectExForDpi(&r, self.style, base.FALSE, self.ex_style, self.dpi);
        return .{ .x = r.right - r.left, .y = r.bottom - r.top };
    }

    fn applyTitleBarTheme(self: *Window) void {
        const hwnd = self.hwnd orelse return;
        const on: base.BOOL = @intFromBool(self.dark);
        if (!base.succeeded(u.DwmSetWindowAttribute(hwnd, u.DWMWA_USE_IMMERSIVE_DARK_MODE, &on, @sizeOf(base.BOOL))))
            _ = u.DwmSetWindowAttribute(hwnd, u.DWMWA_USE_IMMERSIVE_DARK_MODE_OLD, &on, @sizeOf(base.BOOL));
    }

    /// Loads the `Options.icon` resource at this window's DPI for the title bar (small) and
    /// Alt+Tab (big). Shared icons: Windows frees them with the process.
    fn applyIcon(self: *Window) void {
        const id = self.icon orelse return;
        const hwnd = self.hwnd orelse return;
        const inst = self.platform.hinstance;
        inline for (.{ .{ u.ICON_BIG, u.SM_CXICON }, .{ u.ICON_SMALL, u.SM_CXSMICON } }) |which| {
            const px = u.GetSystemMetricsForDpi(which[1], self.dpi);
            if (u.LoadImageW(inst, id, u.IMAGE_ICON, px, px, u.LR_SHARED)) |h|
                _ = u.SendMessageW(hwnd, u.WM_SETICON, which[0], @bitCast(@intFromPtr(h)));
        }
    }

    /// Reads the dropped paths, sends `files_dropped`, and frees the drop.
    fn filesDropped(self: *Window, drop: shell.HDROP) void {
        defer shell.DragFinish(drop);
        const gpa = self.platform.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const n = shell.DragQueryFileW(drop, 0xFFFFFFFF, null, 0);
        var paths: std.ArrayList([]const u8) = .empty;
        for (0..n) |i| {
            const len = shell.DragQueryFileW(drop, @intCast(i), null, 0);
            if (len == 0) continue;
            const buf = a.alloc(u16, len + 1) catch return;
            const got = shell.DragQueryFileW(drop, @intCast(i), buf.ptr, len + 1);
            const path = base.narrow(a, buf[0..got]) catch return;
            paths.append(a, path) catch return;
        }
        var pt: shell.DropPoint = .{};
        _ = shell.DragQueryPoint(drop, &pt);
        if (paths.items.len > 0) self.send(.{ .files_dropped = .{ .pos = self.dipPoint(pt.x, pt.y), .paths = paths.items } });
    }

    fn dipPoint(self: *const Window, x: i32, y: i32) Point {
        const s = self.scale();
        return .{ .x = @as(f32, @floatFromInt(x)) / s, .y = @as(f32, @floatFromInt(y)) / s };
    }

    fn send(self: *Window, e: Event) void {
        self.handler.call(self, e);
    }

    // ------------------------------------------------------------ messages

    fn handle(self: *Window, hwnd: u.HWND, msg: u32, wp: u.WPARAM, lp: u.LPARAM) ?u.LRESULT {
        switch (msg) {
            u.WM_SIZE => {
                if (wp == u.SIZE_MINIMIZED) return 0;
                self.resize(u.loword(lp), u.hiword(lp));
                self.send(.{ .resized = self.clientSize() });
                // Drawing now (not on WM_PAINT) keeps live resizing smooth.
                self.render();
                return 0;
            },
            u.WM_PAINT => {
                _ = u.ValidateRect(hwnd, null);
                self.render();
                return 0;
            },
            u.WM_ERASEBKGND => return 1,
            u.WM_CLOSE => {
                var cancel = false;
                self.send(.{ .close_requested = &cancel });
                if (!cancel) _ = u.DestroyWindow(hwnd);
                return 0;
            },
            u.WM_DESTROY => {
                if (self.a11y_host) |h| {
                    self.a11y_host = null;
                    h.detach();
                }
                self.send(.destroyed);
                self.releaseSurfaces(true);
                self.platform.removeWindow(self);
                var normal: usize = 0;
                for (self.platform.windows.items) |w| {
                    if (w.kind == .normal) normal += 1;
                }
                if (normal == 0) u.PostQuitMessage(0);
                return 0;
            },
            u.WM_MOVE => {
                self.send(.moved);
                return 0;
            },
            uia_b.WM_GETOBJECT => if (self.a11y_host) |h| return h.getObject(hwnd, wp, lp) else return null,
            u.WM_MOUSEACTIVATE => if (self.kind == .popup) return u.MA_NOACTIVATE else return null,
            u.WM_NCHITTEST => if (self.click_through) return u.HTTRANSPARENT else return null,
            u.WM_DROPFILES => {
                self.filesDropped(@ptrFromInt(wp));
                return 0;
            },
            u.WM_TIMER => {
                self.send(.{ .timer = wp });
                return 0;
            },
            u.WM_DPICHANGED => {
                const old_client = self.clientSize();
                self.dpi = u.loword(wp);
                self.releaseSurfaces(false);
                if (self.kind == .popup) {
                    // Popups are placed by showPopup; keep their position.
                    self.send(.{ .scale_changed = self.scale() });
                    self.invalidate();
                    return 0;
                }
                // Windows suggests the old size at the new scale, which can be taller or wider
                // than the new monitor: fit it to the work area. While the user drags, only
                // shrink it, so it doesn't jump out from under the pointer.
                // A window shrunk earlier asks for its old size again.
                const suggested: *const u.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
                var want = suggested.*;
                const wanted = self.unfitted orelse old_client;
                if (self.unfitted != null) {
                    const o = self.outerSize(wanted.w, wanted.h);
                    want.right = want.left + o.x;
                    want.bottom = want.top + o.y;
                }
                const r = fitRect(want, workAreaOf(want), !self.moving);
                self.unfitted = if (shrunk(want, r)) wanted else null;
                _ = u.SetWindowPos(hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, u.SWP_NOZORDER | u.SWP_NOACTIVATE);
                self.applyIcon();
                self.send(.{ .scale_changed = self.scale() });
                self.invalidate();
                return 0;
            },
            u.WM_ENTERSIZEMOVE => {
                self.moving = true;
                return null;
            },
            u.WM_EXITSIZEMOVE => {
                self.moving = false;
                return null;
            },
            u.WM_SIZING => {
                // The user picks a size: forget the one from before fitting.
                self.unfitted = null;
                return null;
            },
            u.WM_GETMINMAXINFO => {
                if (self.min_size.w > 0 or self.min_size.h > 0) {
                    const mmi: *u.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lp)));
                    const outer = self.outerSize(self.min_size.w, self.min_size.h);
                    mmi.ptMinTrackSize = outer;
                }
                return 0;
            },
            u.WM_SETTINGCHANGE => {
                if (lp != 0) {
                    const s: [*:0]const u16 = @ptrFromInt(@as(usize, @bitCast(lp)));
                    if (std.mem.eql(u16, std.mem.span(s), base.L("ImmersiveColorSet"))) {
                        const dark = self.platform.isDarkMode();
                        if (dark != self.dark) {
                            self.dark = dark;
                            self.applyTitleBarTheme();
                            self.send(.{ .theme_changed = dark });
                            self.invalidate();
                        }
                    }
                }
                return null;
            },
            u.WM_SETCURSOR => {
                if (u.loword(lp) == u.HTCLIENT) {
                    _ = u.SetCursor(self.platform.cursorHandle(self.cursor));
                    return 1;
                }
                return null;
            },
            u.WM_SETFOCUS, u.WM_KILLFOCUS => {
                self.send(.{ .focus_changed = msg == u.WM_SETFOCUS });
                return 0;
            },

            // -------------------------------------------------------- mouse
            u.WM_MOUSEMOVE => {
                if (!self.tracking_leave) {
                    var tme: u.TRACKMOUSEEVENT = .{ .dwFlags = u.TME_LEAVE, .hwndTrack = hwnd };
                    self.tracking_leave = u.TrackMouseEvent(&tme) != 0;
                }
                self.send(.{ .pointer_move = .{ .pos = self.dipPoint(u.xParam(lp), u.yParam(lp)), .mods = keys.mods(), .buttons = self.buttons } });
                return 0;
            },
            u.WM_MOUSELEAVE => {
                self.tracking_leave = false;
                self.send(.pointer_leave);
                return 0;
            },
            u.WM_LBUTTONDOWN, u.WM_RBUTTONDOWN, u.WM_MBUTTONDOWN, u.WM_XBUTTONDOWN, u.WM_LBUTTONDBLCLK, u.WM_RBUTTONDBLCLK, u.WM_MBUTTONDBLCLK, u.WM_XBUTTONDBLCLK => {
                const b = mouseButton(msg, wp);
                if (!self.buttons.any()) _ = u.SetCapture(hwnd);
                self.buttons.set(b, true);
                const dbl = msg == u.WM_LBUTTONDBLCLK or msg == u.WM_RBUTTONDBLCLK or msg == u.WM_MBUTTONDBLCLK or msg == u.WM_XBUTTONDBLCLK;
                self.send(.{ .pointer_down = .{ .pos = self.dipPoint(u.xParam(lp), u.yParam(lp)), .button = b, .mods = keys.mods(), .clicks = if (dbl) 2 else 1 } });
                return if (msg == u.WM_XBUTTONDOWN or msg == u.WM_XBUTTONDBLCLK) 1 else 0;
            },
            u.WM_LBUTTONUP, u.WM_RBUTTONUP, u.WM_MBUTTONUP, u.WM_XBUTTONUP => {
                const b = mouseButton(msg, wp);
                self.buttons.set(b, false);
                // ReleaseCapture() synchronously sends WM_CAPTURECHANGED(lParam=0); don't emit a
                // spurious `.capture_lost` before `.pointer_up` (which would cancel Button clicks).
                if (!self.buttons.any()) {
                    self.releasing_capture = true;
                    defer self.releasing_capture = false;
                    _ = u.ReleaseCapture();
                }
                self.send(.{ .pointer_up = .{ .pos = self.dipPoint(u.xParam(lp), u.yParam(lp)), .button = b, .mods = keys.mods() } });
                return if (msg == u.WM_XBUTTONUP) 1 else 0;
            },
            u.WM_CAPTURECHANGED => {
                if (!self.releasing_capture and lp != @as(isize, @bitCast(@intFromPtr(hwnd)))) {
                    self.buttons = .{};
                    self.send(.capture_lost);
                }
                return 0;
            },
            u.WM_MOUSEWHEEL, u.WM_MOUSEHWHEEL => {
                const notches = @as(f32, @floatFromInt(@as(i16, @bitCast(u.hiword(wp))))) / u.WHEEL_DELTA;
                var pt: u.POINT = .{ .x = u.xParam(lp), .y = u.yParam(lp) }; // screen coordinates
                _ = u.ScreenToClient(hwnd, &pt);
                const delta: Point = if (msg == u.WM_MOUSEWHEEL) .{ .y = notches } else .{ .x = notches };
                self.send(.{ .wheel = .{ .pos = self.dipPoint(pt.x, pt.y), .delta = delta, .mods = keys.mods() } });
                return 0;
            },

            // -------------------------------------------------------- keyboard
            u.WM_KEYDOWN, u.WM_SYSKEYDOWN => {
                const repeat = (@as(usize, @bitCast(lp)) >> 30) & 1 != 0;
                self.send(.{ .key_down = .{ .key = keys.fromVk(wp), .mods = keys.mods(), .repeat = repeat } });
                // Let Windows see Alt+F4, Alt+Space and friends.
                return if (msg == u.WM_SYSKEYDOWN) null else 0;
            },
            u.WM_KEYUP, u.WM_SYSKEYUP => {
                self.send(.{ .key_up = .{ .key = keys.fromVk(wp), .mods = keys.mods() } });
                return if (msg == u.WM_SYSKEYUP) null else 0;
            },
            u.WM_CHAR => {
                const unit: u16 = @truncate(wp);
                var cp: u21 = unit;
                if (unit >= 0xD800 and unit <= 0xDBFF) {
                    self.high_surrogate = unit;
                    return 0;
                } else if (unit >= 0xDC00 and unit <= 0xDFFF) {
                    if (self.high_surrogate == 0) return 0;
                    cp = 0x10000 + ((@as(u21, self.high_surrogate) - 0xD800) << 10) + (unit - 0xDC00);
                }
                self.high_surrogate = 0;
                if (cp >= 0x20 and cp != 0x7F) self.send(.{ .text = cp });
                return 0;
            },
            // Alt+letter: no menu bar yet, so swallow it (DefWindowProc would beep).
            u.WM_SYSCHAR => return 0,
            // Alt or F10 alone would open the window menu; lattice's menu bar handles them
            // (Ui.menuKey). Alt+Space still opens the window menu.
            u.WM_SYSCOMMAND => if ((wp & 0xFFF0) == u.SC_KEYMENU and lp == 0) return 0 else return null,

            // -------------------------------------------------------- input method
            u.WM_IME_SETCONTEXT => {
                // We draw the composition inline: hide the IME's own composition window.
                const l: u.LPARAM = if (wp != 0) @bitCast(@as(usize, @bitCast(lp)) & ~@as(usize, imm.ISC_SHOWUICOMPOSITIONWINDOW)) else lp;
                return u.DefWindowProcW(hwnd, msg, wp, l);
            },
            u.WM_IME_STARTCOMPOSITION => {
                self.composing = true;
                self.applyImePosition();
                return 0;
            },
            u.WM_IME_COMPOSITION => {
                self.imeComposition(hwnd, lp);
                return 0;
            },
            u.WM_IME_ENDCOMPOSITION => {
                self.composing = false;
                self.send(.ime_end);
                return 0;
            },
            // Results were taken from WM_IME_COMPOSITION already.
            u.WM_IME_CHAR => return 0,
            else => return null,
        }
    }
};

fn mouseButton(msg: u32, wp: u.WPARAM) event.MouseButton {
    return switch (msg) {
        u.WM_LBUTTONDOWN, u.WM_LBUTTONUP, u.WM_LBUTTONDBLCLK => .left,
        u.WM_RBUTTONDOWN, u.WM_RBUTTONUP, u.WM_RBUTTONDBLCLK => .right,
        u.WM_MBUTTONDOWN, u.WM_MBUTTONUP, u.WM_MBUTTONDBLCLK => .middle,
        else => if (u.hiword(wp) == u.XBUTTON1) .back else .forward,
    };
}

const CreateArgs = struct {
    win: *Window,
    owned: *bool,
};

pub fn wndProc(hwnd: u.HWND, msg: u32, wp: u.WPARAM, lp: u.LPARAM) callconv(.winapi) u.LRESULT {
    if (msg == u.WM_NCCREATE) {
        const cs: *const u.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lp)));
        const args: *const CreateArgs = @ptrCast(@alignCast(cs.lpCreateParams.?));
        const self = args.win;
        args.owned.* = true;
        self.hwnd = hwnd;
        _ = u.SetWindowLongPtrW(hwnd, u.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
        return u.DefWindowProcW(hwnd, msg, wp, lp);
    }
    const ptr: usize = @bitCast(u.GetWindowLongPtrW(hwnd, u.GWLP_USERDATA));
    if (ptr == 0) return u.DefWindowProcW(hwnd, msg, wp, lp);
    const self: *Window = @ptrFromInt(ptr);

    if (msg == u.WM_NCDESTROY) {
        _ = u.SetWindowLongPtrW(hwnd, u.GWLP_USERDATA, 0);
        const r = u.DefWindowProcW(hwnd, msg, wp, lp);
        self.hwnd = null;
        self.platform.removeWindow(self);
        self.platform.gpa.destroy(self);
        return r;
    }
    if (self.handle(hwnd, msg, wp, lp)) |r| return r;
    return u.DefWindowProcW(hwnd, msg, wp, lp);
}

/// The work area (the screen minus the taskbar) of the monitor nearest `r`.
fn workAreaOf(r: u.RECT) u.RECT {
    if (u.MonitorFromRect(&r, u.MONITOR_DEFAULTTONEAREST)) |mon| {
        var mi: u.MONITORINFO = .{};
        if (u.GetMonitorInfoW(mon, &mi) != 0) return mi.rcWork;
    }
    return r;
}

fn shrunk(from: u.RECT, to: u.RECT) bool {
    return to.right - to.left < from.right - from.left or to.bottom - to.top < from.bottom - from.top;
}

/// `r` no bigger than `work`, and with `move`, shifted to lie inside it.
fn fitRect(r: u.RECT, work: u.RECT, move: bool) u.RECT {
    const w = @min(r.right - r.left, work.right - work.left);
    const h = @min(r.bottom - r.top, work.bottom - work.top);
    var left = r.left;
    var top = r.top;
    if (move) {
        left = std.math.clamp(left, work.left, work.right - w);
        top = std.math.clamp(top, work.top, work.bottom - h);
    }
    return .{ .left = left, .top = top, .right = left + w, .bottom = top + h };
}

test "fitRect keeps a saved placement on a monitor that is still there" {
    // Saved on a second monitor to the left that has since gone: moved onto the primary.
    const primary: u.RECT = .{ .left = 0, .top = 0, .right = 1920, .bottom = 1040 };
    try std.testing.expectEqual(u.RECT{ .left = 0, .top = 100, .right = 1200, .bottom = 900 }, fitRect(.{ .left = -1700, .top = 100, .right = -500, .bottom = 900 }, primary, true));
}

test "fitRect keeps a window on its monitor" {
    const work: u.RECT = .{ .left = -1920, .top = 0, .right = 0, .bottom = 1040 };
    const eq = std.testing.expectEqual;
    // Fits already: unchanged.
    const ok: u.RECT = .{ .left = -1800, .top = 100, .right = -800, .bottom = 900 };
    try eq(ok, fitRect(ok, work, true));
    // Too tall (the gallery after 100% -> 150%): shorter, moved up to fit.
    try eq(u.RECT{ .left = -1700, .top = 0, .right = -206, .bottom = 1040 }, fitRect(.{ .left = -1700, .top = 150, .right = -206, .bottom = 1289 }, work, true));
    // Hanging off the right and bottom: moved in, size kept.
    try eq(u.RECT{ .left = -1000, .top = 540, .right = 0, .bottom = 1040 }, fitRect(.{ .left = -500, .top = 900, .right = 500, .bottom = 1400 }, work, true));
    // While dragging: only shrinks.
    try eq(u.RECT{ .left = -1700, .top = 150, .right = -206, .bottom = 1190 }, fitRect(.{ .left = -1700, .top = 150, .right = -206, .bottom = 1289 }, work, false));
}
