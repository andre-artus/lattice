//! Folder change notifications (Platform.watchDirectory): a thread waits on
//! FindFirstChangeNotificationW and, once changes stop for `debounce_ms`, posts the app's
//! task to the UI thread.

const std = @import("std");
const event = @import("../event.zig");
const base = @import("bindings/base.zig");

const HANDLE = base.HANDLE;
const INFINITE: u32 = 0xFFFF_FFFF;
const WAIT_OBJECT_0: u32 = 0;
const WAIT_TIMEOUT: u32 = 258;
const INVALID_HANDLE_VALUE: usize = std.math.maxInt(usize);
const FILE_NOTIFY_CHANGE_FILE_NAME: u32 = 0x1;
const FILE_NOTIFY_CHANGE_DIR_NAME: u32 = 0x2;
const FILE_NOTIFY_CHANGE_SIZE: u32 = 0x8;
const FILE_NOTIFY_CHANGE_LAST_WRITE: u32 = 0x10;

extern "kernel32" fn FindFirstChangeNotificationW(path: [*:0]const u16, subtree: base.BOOL, filter: u32) callconv(.winapi) usize;
extern "kernel32" fn FindNextChangeNotification(h: HANDLE) callconv(.winapi) base.BOOL;
extern "kernel32" fn FindCloseChangeNotification(h: HANDLE) callconv(.winapi) base.BOOL;
extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual: base.BOOL, initial: base.BOOL, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEvent(h: HANDLE) callconv(.winapi) base.BOOL;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) base.BOOL;
extern "kernel32" fn WaitForMultipleObjects(n: u32, handles: [*]const HANDLE, all: base.BOOL, ms: u32) callconv(.winapi) u32;

pub const Options = event.DirWatchOptions;

/// Watches one folder. Create with `Platform.watchDirectory`; `destroy` on the UI thread.
pub fn DirWatch(comptime Platform: type) type {
    return struct {
        platform: *Platform,
        on_change: event.Task,
        debounce_ms: u32,
        change: HANDLE,
        stop: HANDLE,
        // Run the watcher loop on the platform's shared std.Io pool instead of a raw std.Thread.
        future: std.Io.Future(void),
        /// Posted `fire` tasks that haven't run yet (UI thread only after the task ends;
        /// atomic before).
        pending: std.atomic.Value(u32) = .init(0),
        stopped: bool = false,

        const Self = @This();

        pub fn create(p: *Platform, path: []const u8, opts: Options, on_change: event.Task) !*Self {
            const wpath = try base.wide(p.gpa, path, null);
            defer p.gpa.free(wpath);
            const filter = FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME | FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_LAST_WRITE;
            const h = FindFirstChangeNotificationW(wpath, @intFromBool(opts.subtree), filter);
            if (h == INVALID_HANDLE_VALUE or h == 0) return error.CannotWatch;
            const change: HANDLE = @ptrFromInt(h);
            errdefer _ = FindCloseChangeNotification(change);
            const stop = CreateEventW(null, base.TRUE, base.FALSE, null) orelse return error.CannotWatch;
            errdefer _ = CloseHandle(stop);
            const self = try p.gpa.create(Self);
            errdefer p.gpa.destroy(self);
            self.* = .{ .platform = p, .on_change = on_change, .debounce_ms = opts.debounce_ms, .change = change, .stop = stop, .future = undefined };
            self.future = try p.io.concurrent(run, .{self});
            return self;
        }

        /// Stops watching. No `on_change` runs after this, even one already queued.
        pub fn destroy(self: *Self) void {
            // Signal `stop` before cancelling the Io future: WaitForMultipleObjects is not interrupted by Threaded.cancel.
            _ = SetEvent(self.stop);
            self.future.cancel(self.platform.io);
            _ = FindCloseChangeNotification(self.change);
            _ = CloseHandle(self.stop);
            self.stopped = true;
            // A queued fire still points here: the last one frees it.
            if (self.pending.load(.acquire) == 0) self.platform.gpa.destroy(self);
        }

        fn run(self: *Self) void {
            const handles = [2]HANDLE{ self.stop, self.change };
            while (true) {
                if (WaitForMultipleObjects(2, &handles, base.FALSE, INFINITE) != WAIT_OBJECT_0 + 1) return;
                // Wait for the burst (a save is often delete + rename + write) to settle.
                while (true) {
                    if (FindNextChangeNotification(self.change) == 0) return;
                    const r = WaitForMultipleObjects(2, &handles, base.FALSE, self.debounce_ms);
                    if (r == WAIT_TIMEOUT) break;
                    if (r != WAIT_OBJECT_0 + 1) return;
                }
                _ = self.pending.fetchAdd(1, .acq_rel);
                self.platform.postToUi(.of(Self, self, fire)) catch {
                    _ = self.pending.fetchSub(1, .acq_rel);
                };
            }
        }

        fn fire(self: *Self) void {
            const left = self.pending.fetchSub(1, .acq_rel) - 1;
            if (self.stopped) {
                if (left == 0) self.platform.gpa.destroy(self);
                return;
            }
            self.on_change.run();
        }
    };
}

test "a change in the folder runs the task on the UI thread, once per burst" {
    const Platform = @import("root.zig").Platform;
    const u = @import("bindings/user32.zig");
    const io = std.testing.io;
    var p: Platform = undefined;
    try p.init(std.testing.allocator, io, .{ .software = true });
    defer p.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    const Count = struct {
        n: usize = 0,
        fn bump(c: *@This()) void {
            c.n += 1;
        }
    };
    var count: Count = .{};
    const w = try p.watchDirectory(root, .{ .debounce_ms = 50 }, .of(Count, &count, Count.bump));
    try tmp.dir.writeFile(io, .{ .sub_path = "a.svg", .data = "<svg/>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.svg", .data = "<svg/>" });
    var msg: u.MSG = undefined;
    var spins: usize = 0;
    while (count.n == 0 and spins < 400) : (spins += 1) {
        while (u.PeekMessageW(&msg, null, 0, 0, u.PM_REMOVE) != 0) _ = u.DispatchMessageW(&msg);
        _ = WaitForMultipleObjects(1, &[1]HANDLE{w.stop}, base.FALSE, 10);
    }
    try std.testing.expectEqual(@as(usize, 1), count.n);
    w.destroy();
    // Nothing runs after destroy.
    try tmp.dir.writeFile(io, .{ .sub_path = "c.svg", .data = "<svg/>" });
    p.runPostedTasks();
    try std.testing.expectEqual(@as(usize, 1), count.n);
}
