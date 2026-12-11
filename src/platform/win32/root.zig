//! The Windows backend: Win32 windows, Direct2D 1.1 on DXGI flip-model swap chains, and
//! DirectWrite text. Windows 10 or later.

const std = @import("std");
const event = @import("../event.zig");
const datetime = @import("../../datetime.zig");
const base = @import("bindings/base.zig");
const u = @import("bindings/user32.zig");
const d2d = @import("bindings/d2d.zig");
const dxgi = @import("bindings/dxgi.zig");
const text = @import("text.zig");
const canvas = @import("canvas.zig");
const window = @import("window.zig");
const shell = @import("bindings/shell.zig");
const watch = @import("watch.zig");

pub const Canvas = canvas.Canvas;
pub const TextSystem = text.TextSystem;
pub const TextLayout = text.TextLayout;
pub const Window = window.Window;
pub const Event = event.Event(Canvas);
pub const Handler = event.Handler(Window, Canvas);
pub const DirWatch = watch.DirWatch(Platform);

/// Per-process state: the window class, Direct2D/DirectWrite factories, the GPU device
/// shared by every window, and the list of open windows.
pub const Platform = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    hinstance: u.HINSTANCE,
    d2d_factory: *d2d.Factory1,
    text: TextSystem,
    strokes: canvas.StrokeCache = .{},
    devices: ?Devices = null,
    windows: std.ArrayList(*Window) = .empty,
    cursors: [@typeInfo(event.Cursor).@"enum".field_names.len]?u.HCURSOR = @splat(null),
    com: bool = false,
    /// Use WARP (software rendering) instead of the GPU.
    software: bool = false,
    /// GPU resets so far; after `max_device_losses` the platform stays on WARP.
    device_losses: u32 = 0,
    /// Tasks posted from any thread (postToUi), run on the UI thread from `task_hwnd`'s
    /// message. `tasks_signalled`: a message is on its way, so posting needn't send another.
    // std.Io.Mutex replaces raw Win32 SRWLOCK.
    tasks_lock: std.Io.Mutex = .init,
    tasks: std.ArrayList(event.Task) = .empty,
    tasks_signalled: bool = false,
    /// A message-only window that receives the "tasks posted" message, so tasks run even
    /// with no window open and inside modal loops (menus, dialogs, window dragging).
    task_hwnd: ?u.HWND = null,
    /// Storage for the AM/PM texts `locale()` returns.
    am_buf: [32]u8 = undefined,
    pm_buf: [32]u8 = undefined,

    pub const class_name = base.L("lattice.window");
    /// Popups (menus, drop-downs, tooltips); they draw their own shade.
    pub const popup_class_name = base.L("lattice.popup");
    pub const task_class_name = base.L("lattice.tasks");
    const WM_TASKS = u.WM_APP + 1;

    /// The GPU resources; lost together when the driver resets, made again on next paint.
    pub const Devices = struct {
        d3d: *anyopaque,
        dxgi_device: *dxgi.Device,
        dxgi_factory: *dxgi.Factory2,
        d2d_device: *d2d.Device,
        dc: *d2d.DeviceContext,
        brush: *d2d.SolidColorBrush,

        fn release(self: *Devices) void {
            base.release(self.brush);
            base.release(self.dc);
            base.release(self.d2d_device);
            base.release(self.dxgi_factory);
            base.release(self.dxgi_device);
            base.release(self.d3d);
        }
    };

    pub const InitOptions = struct {
        software: bool = false,
    };

    /// Sets up the platform in place (windows keep a pointer to it, so it must not move).
    pub fn init(self: *Platform, gpa: std.mem.Allocator, io: std.Io, opts: InitOptions) !void {
        // Fails harmlessly when the manifest already set per-monitor awareness.
        _ = u.SetProcessDpiAwarenessContext(u.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        const com = base.succeeded(base.CoInitializeEx(null, base.COINIT_APARTMENTTHREADED | base.COINIT_DISABLE_OLE1DDE));
        errdefer if (com) base.CoUninitialize();

        const hinstance = base.GetModuleHandleW(null) orelse return error.NoModuleHandle;
        const wc: u.WNDCLASSEXW = .{
            .style = u.CS_DBLCLKS,
            .lpfnWndProc = window.wndProc,
            .hInstance = hinstance,
            .lpszClassName = class_name,
        };
        if (u.RegisterClassExW(&wc) == 0) return error.RegisterClassFailed;
        errdefer _ = u.UnregisterClassW(class_name, hinstance);
        var pc = wc;
        pc.lpszClassName = popup_class_name;
        if (u.RegisterClassExW(&pc) == 0) return error.RegisterClassFailed;
        errdefer _ = u.UnregisterClassW(popup_class_name, hinstance);

        var tc = wc;
        tc.style = 0;
        tc.lpfnWndProc = taskWndProc;
        tc.lpszClassName = task_class_name;
        if (u.RegisterClassExW(&tc) == 0) return error.RegisterClassFailed;
        errdefer _ = u.UnregisterClassW(task_class_name, hinstance);

        const factory = try d2d.Factory1.create();
        errdefer base.release(factory);
        var text_system = try TextSystem.init(gpa);
        errdefer text_system.deinit();
        self.* = .{
            .gpa = gpa,
            .io = io,
            .hinstance = hinstance,
            .d2d_factory = factory,
            .text = text_system,
            .com = com,
            .software = opts.software,
        };
        const th = u.CreateWindowExW(0, task_class_name, task_class_name, 0, 0, 0, 0, 0, u.HWND_MESSAGE, null, hinstance, null) orelse return error.CreateWindowFailed;
        _ = u.SetWindowLongPtrW(th, u.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
        self.task_hwnd = th;
    }

    /// Hands `task` to the UI thread; it runs from the event loop soon after, in posting
    /// order. Safe to call from any thread (the platform's allocator must be thread-safe,
    /// as std's DebugAllocator and smp_allocator are). Tasks still queued when the platform
    /// is deinitialised are dropped without running.
    pub fn postToUi(self: *Platform, task: event.Task) !void {
        self.tasks_lock.lockUncancelable(self.io);
        defer self.tasks_lock.unlock(self.io);
        try self.tasks.append(self.gpa, task);
        if (self.tasks_signalled) return;
        if (u.PostMessageW(self.task_hwnd.?, WM_TASKS, 0, 0) == 0) {
            _ = self.tasks.pop();
            return error.PostFailed;
        }
        self.tasks_signalled = true;
    }

    /// Calls `on_change` on the UI thread whenever files or folders in `path` are added,
    /// removed, renamed or written (bursts are folded into one call). It says only that
    /// something changed: look again at what you show. `destroy` the watch when done.
    pub fn watchDirectory(self: *Platform, path: []const u8, opts: event.DirWatchOptions, on_change: event.Task) !*DirWatch {
        return DirWatch.create(self, path, opts, on_change);
    }

    /// Runs the posted tasks (the task window's message does this).
    pub fn runPostedTasks(self: *Platform) void {
        self.tasks_lock.lockUncancelable(self.io);
        var batch = self.tasks;
        self.tasks = .empty;
        self.tasks_signalled = false;
        self.tasks_lock.unlock(self.io);
        defer batch.deinit(self.gpa);
        for (batch.items) |t| t.run();
    }

    fn taskWndProc(hwnd: u.HWND, msg: u32, wp: u.WPARAM, lp: u.LPARAM) callconv(.winapi) u.LRESULT {
        if (msg == WM_TASKS) {
            const ptr: usize = @bitCast(u.GetWindowLongPtrW(hwnd, u.GWLP_USERDATA));
            if (ptr != 0) @as(*Platform, @ptrFromInt(ptr)).runPostedTasks();
            return 0;
        }
        return u.DefWindowProcW(hwnd, msg, wp, lp);
    }

    /// Destroys any windows still open and releases everything.
    pub fn deinit(self: *Platform) void {
        while (self.windows.getLastOrNull()) |w| {
            if (w.hwnd == null) _ = self.windows.pop() else w.destroy();
        }
        self.windows.deinit(self.gpa);
        if (self.devices) |*d| d.release();
        self.strokes.deinit();
        self.text.deinit();
        base.release(self.d2d_factory);
        _ = u.UnregisterClassW(class_name, self.hinstance);
        _ = u.UnregisterClassW(popup_class_name, self.hinstance);
        if (self.task_hwnd) |h| {
            _ = u.SetWindowLongPtrW(h, u.GWLP_USERDATA, 0);
            _ = u.DestroyWindow(h);
        }
        _ = u.UnregisterClassW(task_class_name, self.hinstance);
        self.tasks.deinit(self.gpa);
        if (self.com) base.CoUninitialize();
        self.* = undefined;
    }

    /// Runs the event loop until quit() is called or the last window closes.
    pub fn run(self: *Platform) void {
        if (self.windows.items.len == 0) return;
        var msg: u.MSG = undefined;
        while (u.GetMessageW(&msg, null, 0, 0) > 0) {
            _ = u.TranslateMessage(&msg);
            _ = u.DispatchMessageW(&msg);
        }
    }

    /// Makes run() return after the current event.
    pub fn quit(self: *Platform) void {
        _ = self;
        u.PostQuitMessage(0);
    }

    /// The OS prefers dark mode for apps.
    pub fn isDarkMode(self: *const Platform) bool {
        _ = self;
        var v: u32 = 1;
        var size: u32 = @sizeOf(u32);
        const rc = base.RegGetValueW(
            base.HKEY_CURRENT_USER,
            base.L("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
            base.L("AppsUseLightTheme"),
            base.RRF_RT_REG_DWORD,
            null,
            &v,
            &size,
        );
        return rc == 0 and v == 0;
    }

    /// The clipboard's text (caller frees; line breaks normalised to "\n"), or null when
    /// it holds no text.
    pub fn clipboardText(self: *Platform, gpa: std.mem.Allocator) !?[]u8 {
        if (u.IsClipboardFormatAvailable(u.CF_UNICODETEXT) == 0) return null;
        if (u.OpenClipboard(self.clipboardOwner()) == 0) return error.ClipboardBusy;
        defer _ = u.CloseClipboard();
        const h = u.GetClipboardData(u.CF_UNICODETEXT) orelse return null;
        const p: [*:0]const u16 = @ptrCast(@alignCast(base.GlobalLock(h) orelse return null));
        defer _ = base.GlobalUnlock(h);
        const raw = try base.narrow(gpa, std.mem.span(p));
        defer gpa.free(raw);
        // CRLF and lone CR become LF.
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.ensureTotalCapacity(gpa, raw.len);
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '\r') {
                out.appendAssumeCapacity('\n');
                if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
            } else out.appendAssumeCapacity(raw[i]);
        }
        return try out.toOwnedSlice(gpa);
    }

    /// Puts `s` on the clipboard as text (line breaks become CRLF; see `toCrlf`).
    pub fn setClipboardText(self: *Platform, s: []const u8) !void {
        const crlf = try toCrlf(self.gpa, s);
        defer self.gpa.free(crlf);
        const w = try base.wide(self.gpa, crlf, null);
        defer self.gpa.free(w);
        if (u.OpenClipboard(self.clipboardOwner()) == 0) return error.ClipboardBusy;
        defer _ = u.CloseClipboard();
        _ = u.EmptyClipboard();
        const bytes = (w.len + 1) * 2;
        const mem = base.GlobalAlloc(base.GMEM_MOVEABLE, bytes) orelse return error.OutOfMemory;
        const dst: [*]u16 = @ptrCast(@alignCast(base.GlobalLock(mem) orelse {
            _ = base.GlobalFree(mem);
            return error.OutOfMemory;
        }));
        @memcpy(dst[0 .. w.len + 1], w[0 .. w.len + 1]);
        _ = base.GlobalUnlock(mem);
        if (u.SetClipboardData(u.CF_UNICODETEXT, mem) == null) {
            _ = base.GlobalFree(mem);
            return error.ClipboardFailed;
        }
    }

    /// How the user writes dates and times (Region settings). AM/PM texts point into
    /// buffers in the Platform, valid until the next call.
    pub fn locale(self: *Platform) datetime.Locale {
        var loc: datetime.Locale = .iso;
        var buf: [80]u8 = undefined;
        if (localeString(base.LOCALE_SSHORTDATE, &buf)) |s| loc.fromDatePattern(s);
        if (localeString(base.LOCALE_STIMEFORMAT, &buf)) |s| loc.fromTimePattern(s);
        if (localeString(base.LOCALE_IFIRSTDAYOFWEEK, &buf)) |s| {
            if (s.len > 0 and s[0] >= '0' and s[0] <= '6') loc.first_weekday = @fromBackingInt(@intCast(s[0] - '0'));
        }
        if (localeString(base.LOCALE_S1159, &self.am_buf)) |s| if (s.len > 0) {
            loc.am = s;
        };
        if (localeString(base.LOCALE_S2359, &self.pm_buf)) |s| if (s.len > 0) {
            loc.pm = s;
        };
        return loc;
    }

    /// The local date and time.
    pub fn now(self: *const Platform) datetime.DateTime {
        _ = self;
        var st: base.SYSTEMTIME = .{};
        base.GetLocalTime(&st);
        return .{
            .date = .{ .year = st.wYear, .month = @intCast(st.wMonth), .day = @intCast(st.wDay) },
            .time = .{ .hour = @intCast(st.wHour), .minute = @intCast(st.wMinute) },
        };
    }

    /// Caret blink half-period in ms (the user's setting); null: don't blink.
    pub fn caretBlinkMs(self: *const Platform) ?u32 {
        _ = self;
        const t = u.GetCaretBlinkTime();
        return if (t == 0 or t == 0xFFFFFFFF) null else t;
    }

    /// Shows a native message box and waits for the answer.
    pub fn messageBox(self: *Platform, owner: ?*Window, opts: event.MessageOptions) event.MessageResult {
        const body = base.wide(self.gpa, opts.text, null) catch return .cancel;
        defer self.gpa.free(body);
        const title = base.wide(self.gpa, opts.title, null) catch return .cancel;
        defer self.gpa.free(title);
        const buttons: u32 = switch (opts.buttons) {
            .ok => u.MB_OK,
            .ok_cancel => u.MB_OKCANCEL,
            .yes_no => u.MB_YESNO,
            .yes_no_cancel => u.MB_YESNOCANCEL,
            .retry_cancel => u.MB_RETRYCANCEL,
        };
        const icon: u32 = switch (opts.icon) {
            .none => 0,
            .info => u.MB_ICONINFORMATION,
            .warning => u.MB_ICONWARNING,
            .err => u.MB_ICONERROR,
            .question => u.MB_ICONQUESTION,
        };
        const hwnd = if (owner) |o| o.hwnd else null;
        return switch (u.MessageBoxW(hwnd, body, title, buttons | icon)) {
            u.IDOK => .ok,
            u.IDYES => .yes,
            u.IDNO => .no,
            u.IDRETRY => .retry,
            else => .cancel,
        };
    }

    /// Shows the native open dialog; returns the picked paths (caller frees each and the
    /// slice), or null when cancelled.
    pub fn openFiles(self: *Platform, gpa: std.mem.Allocator, owner: ?*Window, opts: event.FileDialogOptions) !?[][]u8 {
        const dlg = try shell.FileDialog.create(true);
        defer base.release(dlg);
        var flags: u32 = shell.FOS_FORCEFILESYSTEM | shell.FOS_PATHMUSTEXIST;
        if (opts.multiple) flags |= shell.FOS_ALLOWMULTISELECT;
        if (opts.folders) flags |= shell.FOS_PICKFOLDERS else flags |= shell.FOS_FILEMUSTEXIST;
        dlg.addOptions(flags);
        var strings: std.ArrayList([:0]u16) = .empty;
        defer {
            for (strings.items) |w| self.gpa.free(w);
            strings.deinit(self.gpa);
        }
        if (!opts.folders) try self.applyFileOptions(dlg, opts, &strings);
        if (opts.title.len > 0) dlg.setTitle(try self.keep(&strings, opts.title));
        const hr = dlg.show(if (owner) |o| o.hwnd else null);
        if (hr == shell.E_CANCELLED) return null;
        if (!base.succeeded(hr)) return error.FileDialogFailed;

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |p| gpa.free(p);
            out.deinit(gpa);
        }
        const items = try dlg.results();
        defer base.release(items);
        const n = items.count();
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const item = items.item(i) catch continue;
            defer base.release(item);
            const p = item.path() catch continue;
            defer shell.CoTaskMemFree(p);
            const utf8 = try base.narrow(gpa, std.mem.span(p));
            out.append(gpa, utf8) catch |e| {
                gpa.free(utf8);
                return e;
            };
        }
        return try out.toOwnedSlice(gpa);
    }

    /// Shows the native save dialog (it asks before overwriting); returns the chosen path
    /// (caller frees), or null when cancelled.
    pub fn saveFile(self: *Platform, gpa: std.mem.Allocator, owner: ?*Window, opts: event.FileDialogOptions) !?[]u8 {
        const dlg = try shell.FileDialog.create(false);
        defer base.release(dlg);
        dlg.addOptions(shell.FOS_FORCEFILESYSTEM | shell.FOS_OVERWRITEPROMPT | shell.FOS_PATHMUSTEXIST);
        var strings: std.ArrayList([:0]u16) = .empty;
        defer {
            for (strings.items) |w| self.gpa.free(w);
            strings.deinit(self.gpa);
        }
        try self.applyFileOptions(dlg, opts, &strings);
        if (opts.title.len > 0) dlg.setTitle(try self.keep(&strings, opts.title));
        const hr = dlg.show(if (owner) |o| o.hwnd else null);
        if (hr == shell.E_CANCELLED) return null;
        if (!base.succeeded(hr)) return error.FileDialogFailed;
        const item = try dlg.result();
        defer base.release(item);
        const p = try item.path();
        defer shell.CoTaskMemFree(p);
        return try base.narrow(gpa, std.mem.span(p));
    }

    /// UTF-16 copy of `s` that lives as long as `strings`.
    fn keep(self: *Platform, strings: *std.ArrayList([:0]u16), s: []const u8) ![*:0]const u16 {
        const w = try base.wide(self.gpa, s, null);
        strings.append(self.gpa, w) catch |e| {
            self.gpa.free(w);
            return e;
        };
        return w.ptr;
    }

    fn applyFileOptions(self: *Platform, dlg: *shell.FileDialog, opts: event.FileDialogOptions, strings: *std.ArrayList([:0]u16)) !void {
        if (opts.filters.len > 0) {
            const specs = try self.gpa.alloc(shell.FilterSpec, opts.filters.len);
            defer self.gpa.free(specs);
            for (opts.filters, specs) |f, *sp| sp.* = .{ .name = try self.keep(strings, f.name), .spec = try self.keep(strings, f.pattern) };
            dlg.setFileTypes(specs);
        }
        if (opts.file_name.len > 0) dlg.setFileName(try self.keep(strings, opts.file_name));
        if (opts.default_ext.len > 0) dlg.setDefaultExtension(try self.keep(strings, opts.default_ext));
    }

    fn clipboardOwner(self: *Platform) ?u.HWND {
        for (self.windows.items) |w| if (w.hwnd) |h| return h;
        return null;
    }

    // ------------------------------------------------------------ backend internals

    pub fn gpu(self: *Platform) !*Devices {
        if (self.devices) |*d| return d;
        const d3d = try dxgi.createD3DDevice(self.software);
        errdefer base.release(d3d);
        const dxgi_device = base.query(dxgi.Device, d3d) orelse return error.NoDxgiDevice;
        errdefer base.release(dxgi_device);
        const adapter = try dxgi_device.adapter();
        defer base.release(adapter);
        const dxgi_factory = try adapter.factory();
        errdefer base.release(dxgi_factory);
        const d2d_device = try self.d2d_factory.createDevice(dxgi_device);
        errdefer base.release(d2d_device);
        const dc = try d2d_device.createDeviceContext();
        errdefer base.release(dc);
        const brush = try dc.createSolidBrush(.{ .r = 0, .g = 0, .b = 0 });
        self.devices = .{
            .d3d = d3d,
            .dxgi_device = dxgi_device,
            .dxgi_factory = dxgi_factory,
            .d2d_device = d2d_device,
            .dc = dc,
            .brush = brush,
        };
        return &self.devices.?;
    }

    /// A driver that keeps resetting the device is not worth retrying.
    pub const max_device_losses = 3;

    /// The GPU device was lost (or a test says so): drop every device resource; the next
    /// paint recreates them. After `max_device_losses` resets, render in software.
    pub fn deviceLost(self: *Platform) void {
        self.device_losses += 1;
        if (self.device_losses >= max_device_losses) self.software = true;
        for (self.windows.items) |w| w.releaseSurfaces(true);
        if (self.devices) |*d| d.release();
        self.devices = null;
        for (self.windows.items) |w| w.invalidate();
    }

    pub fn cursorHandle(self: *Platform, c: event.Cursor) ?u.HCURSOR {
        const slot = &self.cursors[@backingInt(c)];
        if (slot.* == null) {
            const id: usize = switch (c) {
                .arrow => u.IDC_ARROW,
                .ibeam => u.IDC_IBEAM,
                .hand => u.IDC_HAND,
                .wait => u.IDC_WAIT,
                .crosshair => u.IDC_CROSS,
                .resize_ew => u.IDC_SIZEWE,
                .resize_ns => u.IDC_SIZENS,
                .resize_nwse => u.IDC_SIZENWSE,
                .resize_nesw => u.IDC_SIZENESW,
                .move => u.IDC_SIZEALL,
                .not_allowed => u.IDC_NO,
            };
            slot.* = u.LoadCursorW(null, id);
        }
        return slot.*;
    }

    pub fn addWindow(self: *Platform, w: *Window) !void {
        try self.windows.append(self.gpa, w);
    }

    pub fn removeWindow(self: *Platform, w: *Window) void {
        for (self.windows.items, 0..) |x, i| if (x == w) {
            _ = self.windows.orderedRemove(i);
            break;
        };
    }
};

test {
    _ = @import("bindings/base.zig");
    _ = @import("bindings/d2d.zig");
    _ = @import("bindings/dxgi.zig");
    _ = @import("bindings/dwrite.zig");
    _ = @import("keys.zig");
    _ = watch;
    _ = text;
}

test "GPU device can be lost and recreated" {
    var p: Platform = undefined;
    try p.init(std.testing.allocator, std.testing.io, .{ .software = true });
    defer p.deinit();
    const dev = try p.gpu();
    _ = dev;
    p.deviceLost();
    try std.testing.expect(p.devices == null);
    _ = try p.gpu();
}

test "repeated device losses switch to software rendering" {
    var p: Platform = undefined;
    try p.init(std.testing.allocator, std.testing.io, .{});
    defer p.deinit();
    for (0..Platform.max_device_losses) |_| {
        _ = p.gpu() catch {};
        p.deviceLost();
    }
    try std.testing.expect(p.software);
    _ = try p.gpu();
}

/// Text for the Windows clipboard: every line break as CR LF. Bare LFs get a CR; CR LF
/// pairs (TSV from the grid, text pasted in earlier) stay as they are, rather than turning
/// into CR CR LF, which other programs read as an extra empty line.
fn toCrlf(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (s, 0..) |c, i| {
        if (c == '\n' and (i == 0 or s[i - 1] != '\r')) try out.append(gpa, '\r');
        try out.append(gpa, c);
    }
    return out.toOwnedSlice(gpa);
}

test "clipboard text gets CR LF line breaks, never CR CR LF" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "a\nb\n", "a\r\nb\r\n" },
        .{ "a\tb\r\nc\td\r\n", "a\tb\r\nc\td\r\n" }, // the grid's TSV
        .{ "\nmixed\r\nends\n", "\r\nmixed\r\nends\r\n" },
        .{ "lone\rcr", "lone\rcr" },
        .{ "", "" },
    };
    for (cases) |c| {
        const got = try toCrlf(gpa, c[0]);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

/// A locale string as UTF-8 in `buf`, or null.
fn localeString(lctype: u32, buf: []u8) ?[]const u8 {
    var wide: [80]u16 = undefined;
    const n = base.GetLocaleInfoEx(null, lctype, &wide, wide.len);
    if (n <= 1) return null;
    const len = std.unicode.utf16LeToUtf8(buf, wide[0..@intCast(n - 1)]) catch return null;
    return buf[0..len];
}

test "locale and local time come back sane" {
    var p: Platform = undefined;
    p.am_buf = undefined;
    p.pm_buf = undefined;
    const loc = p.locale();
    try std.testing.expect(loc.am.len > 0 and loc.pm.len > 0);
    const n = p.now();
    try std.testing.expect(n.date.year >= 2024 and datetime.Date.init(n.date.year, n.date.month, n.date.day) != null);
}

test "postToUi runs tasks from other threads on the UI thread, in order" {
    const io = std.testing.io;
    var p: Platform = undefined;
    try p.init(std.testing.allocator, io, .{ .software = true });
    defer p.deinit();
    const Count = struct {
        n: usize = 0,
        ui: std.Thread.Id,
        wrong_thread: bool = false,
        fn bump(c: *@This()) void {
            if (std.Thread.getCurrentId() != c.ui) c.wrong_thread = true;
            c.n += 1;
        }
        fn worker(pl: *Platform, c: *@This()) void {
            for (0..50) |_| pl.postToUi(event.Task.of(@This(), c, bump)) catch {};
        }
    };
    var count: Count = .{ .ui = std.Thread.getCurrentId() };
    var group: std.Io.Group = .init;
    for (0..4) |_| try group.concurrent(io, Count.worker, .{ &p, &count });
    group.await(io) catch {};
    // Pump this thread's messages: the task window's message runs the queue.
    var msg: u.MSG = undefined;
    var spins: usize = 0;
    while (count.n < 200 and spins < 1000) : (spins += 1) {
        while (u.PeekMessageW(&msg, null, 0, 0, u.PM_REMOVE) != 0) _ = u.DispatchMessageW(&msg);
    }
    try std.testing.expectEqual(@as(usize, 200), count.n);
    try std.testing.expect(!count.wrong_thread);
}

test "drawImage uploads once, and again after a device loss" {
    const Image = @import("../../gfx/image.zig").Image;
    var p: Platform = undefined;
    try p.init(std.testing.allocator, std.testing.io, .{ .software = true });
    defer p.deinit();
    const img = try Image.filled(std.testing.allocator, 8, 4, .{ 0, 0, 255, 255 });
    defer img.release();
    for (0..2) |round| {
        const dev = try p.gpu();
        const target = try dev.dc.createTargetBitmap(.{ .width = 32, .height = 32 });
        defer base.release(target);
        dev.dc.setTarget(target.image());
        dev.dc.beginDraw();
        var c: canvas.Canvas = .{ .dc = dev.dc, .brush = dev.brush, .factory = p.d2d_factory, .strokes = &p.strokes, .scale = 1, .device_generation = p.device_losses };
        c.translate(3, 4);
        const n = c.native().?;
        try std.testing.expectEqual(@as(*anyopaque, dev.dc), n.context);
        try std.testing.expectEqual([6]f32{ 1, 0, 0, 1, 3, 4 }, n.transform);
        c.translate(-3, -4);
        c.drawImage(img, .{ .x = 0, .y = 0, .w = 32, .h = 16 }, .{ .fit = .contain });
        const first = img.native;
        c.drawImage(img, .{ .x = 0, .y = 16, .w = 32, .h = 16 }, .{ .fit = .cover, .opacity = 0.5 });
        try std.testing.expectEqual(first, img.native); // drawn again from the same GPU copy
        try dev.dc.endDraw();
        dev.dc.setTarget(null);
        try std.testing.expect(!c.failed);
        try std.testing.expect(img.native != null);
        try std.testing.expectEqual(p.device_losses, img.native_generation);
        if (round == 0) p.deviceLost(); // the next round's canvas sees a new generation
    }
}

test "WM_LBUTTONUP ReleaseCapture does not emit spurious capture_lost before pointer_up" {
    var p: Platform = undefined;
    try p.init(std.testing.allocator, std.testing.io, .{ .software = true });
    defer p.deinit();
    const Log = struct {
        downs: usize = 0,
        ups: usize = 0,
        capture_losses: usize = 0,
        fn on(self: *@This(), _: *Window, e: Event) void {
            switch (e) {
                .pointer_down => self.downs += 1,
                .pointer_up => self.ups += 1,
                .capture_lost => self.capture_losses += 1,
                else => {},
            }
        }
    };
    var log: Log = .{};
    const w = try Window.create(&p, .{ .width = 200, .height = 100 }, .of(Log, &log, Log.on));
    defer w.destroy();
    const hwnd = w.hwnd.?;
    // Normal mouse click: SetCapture on down, ReleaseCapture on up must NOT emit capture_lost.
    _ = window.wndProc(hwnd, u.WM_LBUTTONDOWN, 0, 0);
    _ = window.wndProc(hwnd, u.WM_LBUTTONUP, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), log.downs);
    try std.testing.expectEqual(@as(usize, 1), log.ups);
    try std.testing.expectEqual(@as(usize, 0), log.capture_losses);
    // External WM_CAPTURECHANGED while a button is held MUST emit capture_lost.
    _ = window.wndProc(hwnd, u.WM_LBUTTONDOWN, 0, 0);
    _ = window.wndProc(hwnd, u.WM_CAPTURECHANGED, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), log.capture_losses);
}
