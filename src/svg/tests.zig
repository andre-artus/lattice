//! lattice_svg tests: thumbnails rendered by real workers from real files (on WARP), and
//! SvgView's fit and zoom arithmetic.

const std = @import("std");
const lt = @import("lattice");
const qsvg = @import("qwire_svg");
const ThumbnailLoader = @import("thumbnails.zig").ThumbnailLoader;
const SvgView = @import("view.zig").SvgView;

const gpa = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

const plain = "<svg xmlns='http://www.w3.org/2000/svg' width='200' height='100'><rect width='200' height='100' fill='#0067c0'/></svg>";
/// A large blur: worth a draft pass first.
const costly =
    \\<svg xmlns='http://www.w3.org/2000/svg' width='100' height='100'>
    \\<filter id='b'><feGaussianBlur stdDeviation='20'/></filter>
    \\<circle cx='50' cy='50' r='40' fill='orange' filter='url(#b)'/></svg>
;

/// Malformed XML: qwire draws the rect and reports where it stopped.
const truncated = "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'><rect width='10' height='10'/>\n<rect";

const Files = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,

    fn init() !Files {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "plain.svg", .data = plain });
        try tmp.dir.writeFile(io, .{ .sub_path = "costly.svg", .data = costly });
        try tmp.dir.writeFile(io, .{ .sub_path = "broken.svg", .data = "this is not svg" });
        try tmp.dir.writeFile(io, .{ .sub_path = "truncated.svg", .data = truncated });
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }
    fn deinit(self: *Files) void {
        gpa.free(self.root);
        self.tmp.cleanup();
    }
    fn path(self: *const Files, buf: []u8, name: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}\\{s}", .{ self.root, name }) catch unreachable;
    }
};

const Ready = struct {
    calls: usize = 0,
    users: [16]usize = undefined,
    fn on(self: *Ready, user: usize) void {
        if (self.calls < self.users.len) self.users[self.calls] = user;
        self.calls += 1;
    }
};

/// Runs posted UI tasks until `done` says so (or about five seconds pass).
fn pumpUntil(platform: *lt.Platform, ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool) !void {
    var waited: usize = 0;
    while (!done(ctx)) : (waited += 1) {
        if (waited > 1000) return error.Timeout;
        platform.runPostedTasks();
        Sleep(5);
    }
}

test "thumbnails render on workers, fitted into their box, with a draft first when costly" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    var files = try Files.init();
    defer files.deinit();
    var platform: lt.Platform = undefined;
    try platform.init(gpa, io, .{ .software = true });
    defer platform.deinit();
    var ready: Ready = .{};
    const loader = try ThumbnailLoader.create(gpa, &platform, io, .{ .workers = 2, .on_ready = .of(Ready, &ready, Ready.on) });
    defer loader.destroy();

    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    var b3: [512]u8 = undefined;
    var b4: [512]u8 = undefined;
    const p_plain = files.path(&b1, "plain.svg");
    const p_costly = files.path(&b2, "costly.svg");
    const p_broken = files.path(&b3, "broken.svg");
    const p_missing = files.path(&b4, "missing.svg");

    try expect(loader.request(p_plain, 64, 64, .visible, 1).image == null);
    _ = loader.request(p_costly, 64, 64, .visible, 2);
    _ = loader.request(p_broken, 64, 64, .prefetch, 3);
    _ = loader.request(p_missing, 64, 64, .prefetch, 4);

    const S = struct {
        l: *ThumbnailLoader,
        p: [4][]const u8,
        fn done(s: @This()) bool {
            for (s.p) |p| {
                const st = s.l.get(p, 64, 64).state;
                if (st != .final and st != .failed) return false;
            }
            return true;
        }
    };
    try pumpUntil(&platform, S{ .l = loader, .p = .{ p_plain, p_costly, p_broken, p_missing } }, S.done);

    // 200 × 100 fitted into 64 × 64.
    const t = loader.get(p_plain, 64, 64);
    try expectEqual(@as(u32, 64), t.image.?.width);
    try expectEqual(@as(u32, 32), t.image.?.height);
    try expectEqual(@as(?f32, 2), t.aspect);
    // Opaque blue in the middle (premultiplied BGRA).
    const mid = (16 * 64 + 32) * 4;
    try expectEqual([4]u8{ 0xc0, 0x67, 0x00, 0xff }, t.image.?.pixels[mid..][0..4].*);

    try expectEqual(@as(u32, 64), loader.get(p_costly, 64, 64).image.?.width);
    try expectEqual(lt.Image, @TypeOf(loader.get(p_costly, 64, 64).image.?.*));
    try expectEqualStrings("not an SVG file", loader.get(p_broken, 64, 64).failure);
    try expectEqualStrings("file not found", loader.get(p_missing, 64, 64).failure);
    try expectEqual(@as(usize, 64 * 32 * 4 + 64 * 64 * 4), loader.cachedBytes());

    // The costly drawing came back twice (draft, final), plus aspect notes for both.
    var costly_calls: usize = 0;
    for (ready.users[0..@min(ready.calls, ready.users.len)]) |u| {
        if (u == 2) costly_calls += 1;
    }
    try expect(costly_calls >= 3);
    // A size not asked for isn't there.
    try expect(loader.get(p_plain, 32, 32).image == null);
}

test "retargeted requests are dropped; the cache stays within its budget" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    var files = try Files.init();
    defer files.deinit();
    var platform: lt.Platform = undefined;
    try platform.init(gpa, io, .{ .software = true });
    defer platform.deinit();
    // Room for one 64 × 32 thumbnail (8 KB) only.
    const loader = try ThumbnailLoader.create(gpa, &platform, io, .{ .workers = 1, .budget_bytes = 10_000 });
    defer loader.destroy();
    var b1: [512]u8 = undefined;
    const p = files.path(&b1, "plain.svg");

    // Ten sizes asked for, then all made unwanted at once: most never render.
    for (0..10) |i| _ = loader.request(p, @intCast(40 + i), 20, .prefetch, i);
    loader.retarget();
    const Idle = struct {
        l: *ThumbnailLoader,
        fn done(s: @This()) bool {
            var it = s.l.entries.valueIterator();
            while (it.next()) |e| if (e.job != null) return false;
            return true;
        }
    };
    try pumpUntil(&platform, Idle{ .l = loader }, Idle.done);
    var kept: usize = 0;
    var it = loader.entries.valueIterator();
    while (it.next()) |e| {
        try expect(e.image != null); // dropped ones without an image are forgotten
        kept += 1;
    }
    try expect(kept < 10);

    // Two that are wanted now: the older one is evicted to stay within budget once
    // a newer epoch starts.
    _ = loader.request(p, 64, 64, .visible, 0);
    try pumpUntil(&platform, Idle{ .l = loader }, Idle.done);
    loader.retarget();
    _ = loader.request(p, 60, 60, .visible, 1);
    try pumpUntil(&platform, Idle{ .l = loader }, Idle.done);
    try expect(loader.cachedBytes() <= 10_000);
    try expect(loader.get(p, 60, 60).image != null);
    try expect(loader.get(p, 64, 64).image == null);
}

test "theme switches and new sizes build from the cached document; forgetFile reads again" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    var files = try Files.init();
    defer files.deinit();
    var platform: lt.Platform = undefined;
    try platform.init(gpa, io, .{ .software = true });
    defer platform.deinit();
    const loader = try ThumbnailLoader.create(gpa, &platform, io, .{ .workers = 2 });
    defer loader.destroy();
    var b1: [512]u8 = undefined;
    const p = files.path(&b1, "plain.svg");
    const Final = struct {
        l: *ThumbnailLoader,
        p: []const u8,
        w: u32,
        fn done(s: @This()) bool {
            return s.l.get(s.p, s.w, s.w).state == .final;
        }
    };

    _ = loader.request(p, 64, 64, .visible, 0);
    try pumpUntil(&platform, Final{ .l = loader, .p = p, .w = 64 }, Final.done);
    try expectEqual(@as(usize, 1), loader.parses.load(.monotonic));

    // Dark: a new key, built from the same parse.
    loader.setTheme(.{ .color_scheme = .dark });
    try expect(loader.request(p, 64, 64, .visible, 0).image == null);
    try pumpUntil(&platform, Final{ .l = loader, .p = p, .w = 64 }, Final.done);
    // Another size, still the same parse.
    _ = loader.request(p, 48, 48, .visible, 0);
    try pumpUntil(&platform, Final{ .l = loader, .p = p, .w = 48 }, Final.done);
    try expectEqual(@as(usize, 1), loader.parses.load(.monotonic));
    try expectEqual(@as(?f32, 2), loader.get(p, 48, 48).aspect);

    // The file changes: forgotten, read again, and the new content shows.
    try files.tmp.dir.writeFile(io, .{ .sub_path = "plain.svg", .data = "<svg xmlns='http://www.w3.org/2000/svg' width='100' height='100'><rect width='100' height='100' fill='red'/></svg>" });
    loader.forgetFile(p);
    try expect(loader.get(p, 48, 48).image == null);
    _ = loader.request(p, 48, 48, .visible, 0);
    try pumpUntil(&platform, Final{ .l = loader, .p = p, .w = 48 }, Final.done);
    try expectEqual(@as(usize, 2), loader.parses.load(.monotonic));
    try expectEqual(@as(u32, 48), loader.get(p, 48, 48).image.?.height); // square now
}

test "the document cache keeps to its limit" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    var files = try Files.init();
    defer files.deinit();
    var platform: lt.Platform = undefined;
    try platform.init(gpa, io, .{ .software = true });
    defer platform.deinit();
    const loader = try ThumbnailLoader.create(gpa, &platform, io, .{ .workers = 1, .documents = 1 });
    defer loader.destroy();
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    _ = loader.request(files.path(&b1, "plain.svg"), 32, 32, .visible, 0);
    _ = loader.request(files.path(&b2, "costly.svg"), 32, 32, .visible, 1);
    const Idle = struct {
        l: *ThumbnailLoader,
        fn done(s: @This()) bool {
            var it = s.l.entries.valueIterator();
            while (it.next()) |e| if (e.job != null) return false;
            return true;
        }
    };
    try pumpUntil(&platform, Idle{ .l = loader }, Idle.done);
    loader.lock.lockUncancelable(io);
    const n = loader.docs.items.len;
    loader.lock.unlock(io);
    try expectEqual(@as(usize, 1), n);
    // The kept one (costly.svg, used last) builds again without parsing...
    _ = loader.request(files.path(&b2, "costly.svg"), 40, 40, .visible, 1);
    try pumpUntil(&platform, Idle{ .l = loader }, Idle.done);
    try expectEqual(@as(usize, 2), loader.parses.load(.monotonic));
    // ...the evicted one parses again.
    _ = loader.request(files.path(&b1, "plain.svg"), 40, 40, .visible, 0);
    try pumpUntil(&platform, Idle{ .l = loader }, Idle.done);
    try expectEqual(@as(usize, 3), loader.parses.load(.monotonic));
}

test "destroying the loader with work in flight frees everything" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    var files = try Files.init();
    defer files.deinit();
    var platform: lt.Platform = undefined;
    try platform.init(gpa, io, .{ .software = true });
    defer platform.deinit();
    const loader = try ThumbnailLoader.create(gpa, &platform, io, .{ .workers = 3 });
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    for (0..20) |i| _ = loader.request(files.path(&b1, "plain.svg"), @intCast(30 + i), 30, .visible, i);
    for (0..5) |i| _ = loader.request(files.path(&b2, "costly.svg"), @intCast(30 + i), 30, .visible, i);
    Sleep(20); // some rendered, some posted, some still queued
    loader.destroy(); // the testing allocator reports any leak
}

test "svg view fits the picture and zooms around a point" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    const view = try SvgView.create(gpa, .{});
    defer view.base.destroy();
    try view.setBytes(plain);
    view.base.bounds = .{ .x = 0, .y = 0, .w = 400, .h = 400 };
    try expectEqual([2]f32{ 200, 100 }, view.pictureSize().?);

    // Contain: 200 × 100 scaled by 2 into 400 × 400, centred vertically.
    var m = view.transform();
    try expectEqual(@as(f32, 2), m.a);
    try expectEqual(@as(f32, 0), m.e);
    try expectEqual(@as(f32, 100), m.f);

    // Zooming keeps the point under the pointer still.
    const at: lt.Point = .{ .x = 100, .y = 150 };
    const before = invert(m, at);
    view.zoomBy(2, at);
    m = view.transform();
    try expectEqual(@as(f32, 4), m.a);
    const after = invert(m, at);
    try expect(@abs(before.x - after.x) < 1e-3 and @abs(before.y - after.y) < 1e-3);

    view.resetView();
    try expectEqual(@as(f32, 2), view.transform().a);

    // Bad markup: the view says why and shows nothing.
    try std.testing.expectError(error.InvalidSvg, view.setBytes("<html/>"));
    try expect(view.drawing == null and view.failure != null);
}

test "svg view: keys only as the app binds them, zoomIn and zoomOut" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    const view = try SvgView.create(gpa, .{ .keys = .{ .fit = lt.Shortcut.parse("Ctrl+0"), .zoom_in = lt.Shortcut.parse("Ctrl+Plus") } });
    defer view.base.destroy();
    try view.setBytes(plain);
    view.base.bounds = .{ .x = 0, .y = 0, .w = 400, .h = 400 };
    view.zoomIn();
    try expectEqual(SvgView.zoom_step, view.zoom);
    view.zoomOut();
    try expectEqual(@as(f32, 1), view.zoom);
    // Home means nothing to the view now; Ctrl+0 is the app's binding for fit.
    view.zoom = 3;
    try expect(!SvgView.bound(view.keys.fit, .{ .key = .home, .mods = .{} }));
    try expect(SvgView.bound(view.keys.fit, .{ .key = .digit_0, .mods = .{ .ctrl = true } }));
    try expect(SvgView.bound(view.keys.zoom_in, .{ .key = .numpad_add, .mods = .{ .ctrl = true } }));
    try expect(!SvgView.bound(view.keys.zoom_out, .{ .key = .minus, .mods = .{ .ctrl = true } }));
}

test "svg view: a host theme is copied, rebuilds, and can be dropped again" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    const view = try SvgView.create(gpa, .{});
    defer view.base.destroy();
    try view.setBytes("<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'><rect width='10' height='10' fill='var(--accent, red)'/></svg>");
    const first = view.drawing.?.commands.items.len;
    {
        var name = "--accent".*;
        var value = "#00ff00".*;
        const vars = [_]qsvg.Theme.Variable{.{ .name = &name, .value = &value }};
        try view.setTheme(.{ .color_scheme = .dark, .variables = &vars });
        @memset(&value, 'x'); // the view kept its own copy
    }
    try expectEqualStrings("#00ff00", view.host.?.theme.variables[0].value);
    try expect(view.built_gen == view.host_gen);
    try expect(view.drawing.?.commands.items.len == first);
    view.setBackground(lt.Color.hex(0x112233));
    try view.setTheme(null);
    try expect(view.host == null);
}

const Loads = struct {
    n: usize = 0,
    fn on(self: *Loads, _: *SvgView) void {
        self.n += 1;
    }
    fn atLeastOne(self: *Loads) bool {
        return self.n > 0;
    }
};

test "svg view: the placeholder can change after creation" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    const view = try SvgView.create(gpa, .{ .placeholder = "Open a file" });
    defer view.widget().destroy();
    try std.testing.expectEqualStrings("Open a file", view.placeholder);
    view.setPlaceholder("Select a file");
    try std.testing.expectEqualStrings("Select a file", view.placeholder);
}

test "svg view loads on a worker; a newer load wins; failures say why" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    var files = try Files.init();
    defer files.deinit();
    var platform: lt.Platform = undefined;
    try platform.init(gpa, io, .{ .software = true });
    defer platform.deinit();
    var loads: Loads = .{};
    const view = try SvgView.create(gpa, .{ .platform = &platform, .on_load = .of(Loads, &loads, Loads.on) });
    defer view.base.destroy();
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;

    // Two loads back to back: only the second is shown, and reported once.
    try view.load(io, files.path(&b1, "costly.svg"));
    try view.load(io, files.path(&b2, "plain.svg"));
    try expect(view.isLoading());
    try pumpUntil(&platform, &loads, Loads.atLeastOne);
    try pumpUntil(&platform, view, struct {
        fn f(v: *SvgView) bool {
            return v.loads.items.len == 0;
        }
    }.f);
    try expectEqual(@as(usize, 1), loads.n);
    try expect(!view.isLoading());
    try expectEqual([2]f32{ 200, 100 }, view.pictureSize().?);

    // A missing file: the picture goes, the reason shows.
    loads.n = 0;
    try view.load(io, files.path(&b1, "missing.svg"));
    try pumpUntil(&platform, &loads, Loads.atLeastOne);
    try expect(view.pictureSize() == null);
    try expect(std.mem.indexOf(u8, view.failure.?, "doesn't exist") != null);
    try expectEqual(error.FileNotFound, view.failure_error.?);

    // Malformed XML still draws, and the problem is kept for the app.
    loads.n = 0;
    try view.load(io, files.path(&b1, "truncated.svg"));
    try pumpUntil(&platform, &loads, Loads.atLeastOne);
    try expect(view.pictureSize() != null);
    const d = view.diagnostics();
    try expect(d.len() >= 1);
    try expect(.syntax == d.at(0).kind);

    // Not SVG at all: a failure in words, and whatever qwire reported.
    loads.n = 0;
    try view.load(io, files.path(&b1, "broken.svg"));
    try pumpUntil(&platform, &loads, Loads.atLeastOne);
    try expectEqual(error.InvalidSvg, view.failure_error.?);
    try expect(std.mem.indexOf(u8, view.failure.?, "not an SVG") != null);
}

test "svg view: diagnostics from setBytes and rebuilds, reported and cleared" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    var loads: Loads = .{};
    const view = try SvgView.create(gpa, .{ .on_diagnostics = .of(Loads, &loads, Loads.on) });
    defer view.base.destroy();
    try view.setBytes(truncated);
    try expect(view.diagnostics().len() >= 1);
    try expect(.syntax == view.diagnostics().at(0).kind);
    const parse_n = view.diagnostics().parse.len;
    // A rebuild for a new theme keeps the parse reports.
    try view.setTheme(.{ .color_scheme = .dark });
    try expectEqual(parse_n, view.diagnostics().parse.len);
    try expect(loads.n >= 1);
    loads.n = 0;
    view.clear();
    try expectEqual(@as(usize, 0), view.diagnostics().len());
    try expectEqual(@as(usize, 1), loads.n);
}

test "destroying an svg view with loads running frees them" {
    if (lt.platform.backend != .win32) return error.SkipZigTest;
    var files = try Files.init();
    defer files.deinit();
    var platform: lt.Platform = undefined;
    try platform.init(gpa, io, .{ .software = true });
    defer platform.deinit();
    const view = try SvgView.create(gpa, .{ .platform = &platform });
    var b1: [512]u8 = undefined;
    for (0..3) |_| try view.load(io, files.path(&b1, "costly.svg"));
    view.base.destroy(); // the testing allocator reports any leak
}

/// The drawing point that `m` puts at `p` (no rotation or skew).
fn invert(m: qsvg.Matrix, p: lt.Point) lt.Point {
    return .{ .x = (p.x - m.e) / m.a, .y = (p.y - m.f) / m.d };
}

const expectEqualStrings = std.testing.expectEqualStrings;
