//! TileView with 10,000 tiles whose pictures are made on a worker thread, only for the
//! tiles on screen and the prefetch rows around them; pictures that scroll far away are
//! released. It shows the pattern the SVG thumbnail loader will follow: the view reports
//! ranges, a worker renders, postToUi hands results back, tileChanged redraws.
//!
//! A slider changes the tile size. Enter or a double click reports the tile.

const std = @import("std");
const lt = @import("lattice");

extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

const tile_count = 10_000;
const image_px = 128;

/// A spin lock: held only for a few instructions at a time.
const Lock = struct {
    m: std.atomic.Mutex = .unlocked,
    fn lock(l: *Lock) void {
        while (!l.m.tryLock()) std.atomic.spinLoopHint();
    }
    fn unlock(l: *Lock) void {
        l.m.unlock();
    }
};

const Done = struct { index: usize, pixels: []u8 };

const App = struct {
    gpa: std.mem.Allocator,
    ui: *lt.Ui = undefined,
    view: *lt.TileView = undefined,
    status: *lt.Label = undefined,
    /// UI thread only.
    images: []?*lt.Image,
    requested: std.DynamicBitSetUnmanaged,
    loaded: usize = 0,
    captions: [32]u8 = undefined,
    status_buf: [128]u8 = undefined,

    // Shared with the worker, under `lock`.
    lock: Lock = .{},
    /// Tiles to render, most urgent last.
    queue: std.ArrayList(usize) = .empty,
    done: std.ArrayList(Done) = .empty,
    /// A drain task is posted and hasn't run yet.
    drain_posted: bool = false,
    stop: std.atomic.Value(bool) = .init(false),

    // ------------------------------------------------------------ source (UI thread)

    fn count(_: *App) usize {
        return tile_count;
    }

    fn tile(self: *App, i: usize) lt.Tile {
        const caption = std.fmt.bufPrint(&self.captions, "Tile {d}", .{i + 1}) catch "";
        return .{ .caption = caption, .image = self.images[i] };
    }

    /// Queue what is missing in `pre` (visible tiles last, so they're taken first) and
    /// release pictures well outside it.
    fn visible(self: *App, vis: lt.TileRange, pre: lt.TileRange) void {
        const keep_first = pre.first -| pre.len();
        const keep_end = @min(tile_count, pre.end + pre.len());
        for (self.images, 0..) |*slot, i| {
            if (i >= keep_first and i < keep_end) continue;
            if (slot.*) |img| {
                img.release();
                slot.* = null;
                self.loaded -= 1;
            }
            self.requested.unset(i);
        }
        self.lock.lock();
        defer self.lock.unlock();
        self.queue.clearRetainingCapacity(); // stale requests are dropped
        var i = pre.end;
        while (i > pre.first) {
            i -= 1;
            if (!vis.contains(i)) self.want(i);
        }
        i = vis.end;
        while (i > vis.first) {
            i -= 1;
            self.want(i);
        }
        self.updateStatus();
    }

    fn want(self: *App, i: usize) void {
        if (self.images[i] != null) return;
        self.requested.set(i);
        self.queue.append(self.gpa, i) catch {};
    }

    // ------------------------------------------------------------ worker

    fn worker(self: *App) void {
        while (!self.stop.load(.acquire)) {
            self.lock.lock();
            const next = self.queue.pop();
            self.lock.unlock();
            const i = next orelse {
                Sleep(2);
                continue;
            };
            const px = render(self.gpa, i) catch continue;
            Sleep(3); // pretend this is a costly SVG
            self.lock.lock();
            self.done.append(self.gpa, .{ .index = i, .pixels = px }) catch {
                self.lock.unlock();
                self.gpa.free(px);
                continue;
            };
            const post = !self.drain_posted;
            self.drain_posted = true;
            self.lock.unlock();
            if (post) self.ui.platform.postToUi(.of(App, self, drain)) catch {};
        }
    }

    /// A rounded square in a colour picked from the index, with rings: premultiplied BGRA.
    fn render(gpa: std.mem.Allocator, i: usize) ![]u8 {
        const px = try gpa.alloc(u8, image_px * image_px * 4);
        const hue = @as(f32, @floatFromInt((i * 37) % 360));
        const base = hsv(hue, 0.55, 0.9);
        const c: f32 = image_px / 2;
        for (0..image_px) |y| for (0..image_px) |x| {
            const dx = @as(f32, @floatFromInt(x)) + 0.5 - c;
            const dy = @as(f32, @floatFromInt(y)) + 0.5 - c;
            const d = @sqrt(dx * dx + dy * dy);
            const ring = @mod(d + @as(f32, @floatFromInt(i % 16)), 16) < 8;
            const k: f32 = if (ring) 1 else 0.75;
            // Soft-edged circle: alpha falls off over the last pixel.
            const a = std.math.clamp(c - 2 - d, 0, 1);
            const o = (y * image_px + x) * 4;
            px[o + 0] = @intFromFloat(base[2] * k * a * 255);
            px[o + 1] = @intFromFloat(base[1] * k * a * 255);
            px[o + 2] = @intFromFloat(base[0] * k * a * 255);
            px[o + 3] = @intFromFloat(a * 255);
        };
        return px;
    }

    // ------------------------------------------------------------ results (UI thread)

    fn drain(self: *App) void {
        self.lock.lock();
        var batch = self.done;
        self.done = .empty;
        self.drain_posted = false;
        self.lock.unlock();
        defer batch.deinit(self.gpa);
        for (batch.items) |d| {
            // Released or replaced while rendering: not wanted any more.
            if (!self.requested.isSet(d.index) or self.images[d.index] != null) {
                self.gpa.free(d.pixels);
                continue;
            }
            self.images[d.index] = lt.Image.adopt(self.gpa, image_px, image_px, d.pixels) catch continue;
            self.loaded += 1;
            self.view.tileChanged(d.index);
        }
        self.updateStatus();
    }

    fn updateStatus(self: *App) void {
        const sel = self.view.selectedCount();
        const s = std.fmt.bufPrint(&self.status_buf, "{d} tiles · {d} pictures in memory · {d} selected", .{ tile_count, self.loaded, sel }) catch return;
        self.status.setText(s) catch {};
    }

    fn onSelect(self: *App, _: *lt.TileView) void {
        self.updateStatus();
    }

    fn onActivate(self: *App, tv: *lt.TileView) void {
        const i = tv.current orelse return;
        const s = std.fmt.bufPrint(&self.status_buf, "Opened tile {d}", .{i + 1}) catch return;
        self.status.setText(s) catch {};
    }

    fn onSize(self: *App, s: *lt.Slider) void {
        self.view.setTileSize(@floatCast(s.value), null);
    }
};

fn hsv(h: f32, s: f32, v: f32) [3]f32 {
    const c = v * s;
    const x = c * (1 - @abs(@mod(h / 60, 2) - 1));
    const m = v - c;
    const rgb: [3]f32 = if (h < 60) .{ c, x, 0 } else if (h < 120) .{ x, c, 0 } else if (h < 180) .{ 0, c, x } else if (h < 240) .{ 0, x, c } else if (h < 300) .{ x, 0, c } else .{ c, 0, x };
    return .{ rgb[0] + m, rgb[1] + m, rgb[2] + m };
}

pub fn main(init: std.process.Init) !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var platform: lt.Platform = undefined;
    try platform.init(gpa, init.io, .{});
    defer platform.deinit();

    const images = try gpa.alloc(?*lt.Image, tile_count);
    defer gpa.free(images);
    @memset(images, null);
    var app: App = .{ .gpa = gpa, .images = images, .requested = try .initEmpty(gpa, tile_count) };
    defer app.requested.deinit(gpa);
    defer for (app.images) |im| if (im) |i| i.release();
    defer {
        for (app.done.items) |d| gpa.free(d.pixels);
        app.done.deinit(gpa);
        app.queue.deinit(gpa);
    }

    app.ui = try lt.Ui.create(gpa, &platform, .{ .window = .{ .title = "lattice · tiles", .width = 900, .height = 640 } });
    defer app.ui.destroy();

    app.status = try lt.Label.create(gpa, .{ .text = "", .layout = .{ .align_y = .center } });
    app.view = try lt.TileView.create(gpa, .{
        .source = .of(App, &app, App.count, App.tile, App.visible),
        .min_tile = 140,
        .multiple = true,
        .on_select = .of(App, &app, App.onSelect),
        .on_activate = .of(App, &app, App.onActivate),
        .layout = .{ .row = 1 },
    });
    const size = try lt.Slider.create(gpa, .{ .min = 80, .max = 320, .value = 140, .on_change = .of(App, &app, App.onSize), .layout = .{ .width = 200 } });
    const size_label = try lt.Label.create(gpa, .{ .text = "Tile &size", .target = size.widget(), .layout = .{ .align_y = .center } });
    const bar = try lt.Stack.create(gpa, .{ .axis = .horizontal, .spacing = 12, .layout = .{ .padding = .all(12) }, .children = &.{
        size_label.widget(), size.widget(), app.status.widget(),
    } });
    const root = try lt.Grid.create(gpa, .{ .rows = &.{ .auto, .fill }, .children = &.{ bar.widget(), app.view.widget() } });
    app.ui.setRoot(root.widget());
    app.updateStatus();

    var worker = try init.io.concurrent(App.worker, .{&app});
    app.ui.show();
    platform.run();
    app.stop.store(true, .release);
    worker.await(init.io);
}
