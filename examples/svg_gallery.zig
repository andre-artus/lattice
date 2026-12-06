//! A folder of SVG files as a gallery: thumbnails on the left, rendered on worker threads by
//! lattice_svg's ThumbnailLoader (costly ones arrive as a quick draft first), and the
//! selected file on the right as vectors in an SvgView (wheel to zoom, drag to pan, double
//! click to fit; Ctrl+Plus, Ctrl+Minus and Ctrl+0 from the keyboard).
//!
//!     zig build run-svg_gallery -- D:\pictures\icons
//!
//! Without a folder argument, use "Open folder".

const std = @import("std");
const lt = @import("lattice");
const lsvg = @import("lattice_svg");

const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ui: *lt.Ui = undefined,
    loader: *lsvg.ThumbnailLoader = undefined,
    tiles: *lt.TileView = undefined,
    view: *lsvg.SvgView = undefined,
    status: *lt.Label = undefined,
    /// Full paths (owned), sorted by name.
    paths: std.ArrayList([]u8) = .empty,
    dark: bool = false,
    status_buf: [512]u8 = undefined,

    fn deinitFiles(self: *App) void {
        for (self.paths.items) |p| self.gpa.free(p);
        self.paths.clearRetainingCapacity();
    }

    /// Lists the folder's .svg files.
    fn openFolder(self: *App, folder: []const u8) void {
        self.deinitFiles();
        var dir = std.Io.Dir.cwd().openDir(self.io, folder, .{ .iterate = true }) catch |e| {
            self.setStatus("Can't open {s}: {t}", .{ folder, e });
            self.tiles.itemsChanged();
            return;
        };
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.name, ".svg")) continue;
            const full = std.fs.path.join(self.gpa, &.{ folder, entry.name }) catch continue;
            self.paths.append(self.gpa, full) catch self.gpa.free(full);
        }
        std.mem.sort([]u8, self.paths.items, {}, struct {
            fn lt_(_: void, a: []u8, b: []u8) bool {
                return std.ascii.lessThanIgnoreCase(std.fs.path.basename(a), std.fs.path.basename(b));
            }
        }.lt_);
        self.tiles.setSelectedIndex(null);
        self.tiles.setOffset(0);
        self.tiles.itemsChanged();
        self.view.clear();
        self.setStatus("{d} SVG files in {s}", .{ self.paths.items.len, folder });
    }

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.status_buf, fmt, args) catch return;
        self.status.setText(s) catch {};
    }

    /// The thumbnail size in pixels for the current tile size and DPI, rounded up to a
    /// multiple of 32 so small resizes reuse what is cached.
    fn thumbSize(self: *App) [2]u32 {
        const g = self.tiles.geometry();
        const scale = if (self.ui.window) |w| w.scale() else 1;
        const px = @max(g.tile_w, g.image_h) * scale;
        const n: u32 = @intFromFloat(@max(32, @ceil(px / 32) * 32));
        return .{ n, n };
    }

    /// Follows the app's light/dark theme in the thumbnails.
    fn syncTheme(self: *App) void {
        const dark = self.ui.theme.is_dark;
        if (dark == self.dark) return;
        self.dark = dark;
        self.loader.setTheme(.{ .color_scheme = if (dark) .dark else .light });
    }

    // ------------------------------------------------------------ tile source

    fn count(self: *App) usize {
        return self.paths.items.len;
    }

    fn tile(self: *App, i: usize) lt.Tile {
        self.syncTheme();
        const path = self.paths.items[i];
        const s = self.thumbSize();
        // Cheap when cached; queues the right size after a resize or DPI change.
        const t = self.loader.request(path, s[0], s[1], .visible, i);
        return .{
            .caption = std.fs.path.basename(path),
            .image = t.image,
            .failed = t.state == .failed,
            .aspect = t.aspect,
        };
    }

    fn visible(self: *App, vis: lt.TileRange, pre: lt.TileRange) void {
        self.syncTheme();
        const s = self.thumbSize();
        self.loader.retarget();
        for (vis.first..vis.end) |i| _ = self.loader.request(self.paths.items[i], s[0], s[1], .visible, i);
        for (pre.first..pre.end) |i| {
            if (!vis.contains(i)) _ = self.loader.request(self.paths.items[i], s[0], s[1], .prefetch, i);
        }
    }

    fn onReady(self: *App, i: usize) void {
        self.tiles.tileChanged(i);
    }

    // ------------------------------------------------------------ events

    fn onSelect(self: *App, tv: *lt.TileView) void {
        const i = tv.selectedIndex() orelse return;
        const path = self.paths.items[i];
        self.view.load(self.io, path) catch |e| return self.setStatus("Can't open {s}: {t}", .{ std.fs.path.basename(path), e });
        self.setStatus("Loading {s}…", .{std.fs.path.basename(path)});
    }

    fn onLoad(self: *App, v: *lsvg.SvgView) void {
        const i = self.tiles.selectedIndex() orelse return;
        const name = std.fs.path.basename(self.paths.items[i]);
        const size = v.pictureSize() orelse return self.setStatus("{s}: can't show it", .{name});
        self.setStatus("{s} · {d:.0} × {d:.0}", .{ name, size[0], size[1] });
    }

    fn onOpen(self: *App, _: *lt.Button) void {
        const picked = self.ui.platform.openFiles(self.gpa, self.ui.window, .{ .title = "Open a folder of SVG files", .folders = true }) catch return orelse return;
        defer {
            for (picked) |p| self.gpa.free(p);
            self.gpa.free(picked);
        }
        if (picked.len > 0) self.openFolder(picked[0]);
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var platform: lt.Platform = undefined;
    try platform.init(gpa, init.io, .{});
    defer platform.deinit();

    var app: App = .{ .gpa = gpa, .io = init.io };
    defer {
        app.deinitFiles();
        app.paths.deinit(gpa);
    }
    app.loader = try lsvg.ThumbnailLoader.create(gpa, &platform, init.io, .{ .on_ready = .of(App, &app, App.onReady) });
    defer app.loader.destroy();

    app.ui = try lt.Ui.create(gpa, &platform, .{ .window = .{ .title = "lattice · SVG gallery", .width = 1100, .height = 720 } });
    defer app.ui.destroy();

    app.status = try lt.Label.create(gpa, .{ .text = "Open a folder of SVG files", .ellipsis = true, .layout = .{ .align_y = .center } });
    const open = try lt.Button.create(gpa, .{ .text = "&Open folder…", .variant = .accent, .on_click = .of(App, &app, App.onOpen) });
    const bar = try lt.Stack.create(gpa, .{ .axis = .horizontal, .spacing = 12, .layout = .{ .padding = .all(12) }, .children = &.{ open.widget(), app.status.widget() } });

    app.tiles = try lt.TileView.create(gpa, .{
        .source = .of(App, &app, App.count, App.tile, App.visible),
        .min_tile = 120,
        .on_select = .of(App, &app, App.onSelect),
    });
    app.view = try lsvg.SvgView.create(gpa, .{
        .placeholder = "Select a picture",
        .on_load = .of(App, &app, App.onLoad),
        .keys = .{ .fit = lt.Shortcut.parse("Ctrl+0"), .zoom_in = lt.Shortcut.parse("Ctrl+Plus"), .zoom_out = lt.Shortcut.parse("Ctrl+Minus") },
        .layout = .{ .padding = .all(16) },
    });
    const split = try lt.Splitter.create(gpa, .{ .first = app.tiles.widget(), .second = app.view.widget(), .ratio = 0.5, .layout = .{ .row = 1 } });
    const root = try lt.Grid.create(gpa, .{ .rows = &.{ .auto, .fill }, .children = &.{ bar.widget(), split.widget() } });
    app.ui.setRoot(root.widget());
    app.dark = app.ui.theme.is_dark;
    app.loader.setTheme(.{ .color_scheme = if (app.dark) .dark else .light });

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1) app.openFolder(args[1]);

    app.ui.show();
    platform.run();
}
