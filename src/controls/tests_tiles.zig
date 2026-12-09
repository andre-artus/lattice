//! Headless tests for TileView: column layout, the visible and prefetch ranges, painting
//! images and placeholders, selection and keyboard movement.
//!
//! Headless text: 0.5 em per code point, 1.25 em lines; the scroll bar is 12 DIPs wide.

const std = @import("std");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const gfx = @import("../gfx/root.zig");
const controls = @import("root.zig");
const Ui = core.Ui;

const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expect = std.testing.expect;

const Fixture = struct {
    platform: platform.Platform = undefined,
    ui: *Ui = undefined,

    fn init(self: *Fixture, w: f32, h: f32) !void {
        if (platform.backend != .headless) return error.SkipZigTest;
        try self.platform.init(gpa, std.testing.io, .{});
        errdefer self.platform.deinit();
        self.ui = try Ui.create(gpa, &self.platform, .{ .window = .{ .width = w, .height = h }, .theme_mode = .light });
    }
    fn deinit(self: *Fixture) void {
        self.ui.destroy();
        self.platform.deinit();
    }
    fn window(self: *Fixture) *platform.Window {
        return self.ui.window.?;
    }
    fn click(self: *Fixture, x: f32, y: f32, mods: platform.Mods) void {
        self.window().inject(.{ .pointer_move = .{ .pos = .{ .x = x, .y = y }, .mods = mods, .buttons = .{} } });
        self.window().inject(.{ .pointer_down = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = mods } });
        self.window().inject(.{ .pointer_up = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = mods } });
    }
    fn clickTile(self: *Fixture, tv: *controls.TileView, i: usize, mods: platform.Mods) void {
        self.ui.layoutIfNeeded();
        const r = tv.tileRect(i);
        const o = tv.base.absoluteOrigin();
        self.click(o.x + r.x + r.w / 2, o.y + r.y + r.h / 2, mods);
    }
    fn press(self: *Fixture, key: platform.Key, mods: platform.Mods) void {
        self.window().inject(.{ .key_down = .{ .key = key, .mods = mods } });
        self.window().inject(.{ .key_up = .{ .key = key, .mods = mods } });
    }
};

/// A source of `n` tiles: even ones have an image, tile 3 failed, the rest are loading.
const Gallery = struct {
    n: usize,
    image: *gfx.Image,
    vis: controls.TileRange = .{},
    pre: controls.TileRange = .{},
    reports: usize = 0,
    selects: usize = 0,
    activations: usize = 0,

    fn count(g: *Gallery) usize {
        return g.n;
    }
    fn tile(g: *Gallery, i: usize) controls.Tile {
        return .{
            .caption = "pic",
            .image = if (i % 2 == 0) g.image else null,
            .failed = i == 3,
            .aspect = if (i == 1) 2 else null,
        };
    }
    fn visible(g: *Gallery, vis: controls.TileRange, pre: controls.TileRange) void {
        g.vis = vis;
        g.pre = pre;
        g.reports += 1;
    }
    fn onSelect(g: *Gallery, _: *controls.TileView) void {
        g.selects += 1;
    }
    fn onActivate(g: *Gallery, _: *controls.TileView) void {
        g.activations += 1;
    }
    fn source(g: *Gallery) controls.TileSource {
        return .of(Gallery, g, count, tile, visible);
    }
};

fn makeGallery(n: usize) !Gallery {
    return .{ .n = n, .image = try gfx.Image.filled(gpa, 4, 4, .{ 0, 0, 255, 255 }) };
}

test "tile view picks columns from the width and stretches tiles up to max_tile" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var g = try makeGallery(10);
    defer g.image.release();
    const tv = try controls.TileView.create(gpa, .{ .source = g.source() });
    f.ui.setRoot(tv.widget());
    f.ui.layoutIfNeeded();

    // 400 - 12 (scroll bar) - 2 × 8 = 372 wide: two columns of at least 120.
    var geo = tv.geometry();
    try expectEqual(@as(usize, 2), geo.cols);
    try expectEqual(@as(f32, 182), geo.tile_w); // (372 - 8) / 2
    try expectEqual(@as(f32, 182), geo.image_h); // aspect 1
    try expectEqual(@as(f32, 182 + 17.5 + 8), geo.tile_h); // plus a caption line
    try expectEqual(gfx.Rect{ .x = 198, .y = 8, .w = 182, .h = geo.tile_h }, tv.tileRect(1));

    // Wider: three columns, held to max_tile.
    f.window().resize(.{ .w = 520, .h = 300 });
    tv.setTileSize(120, 150);
    f.ui.layoutIfNeeded();
    geo = tv.geometry();
    try expectEqual(@as(usize, 3), geo.cols);
    try expectEqual(@as(f32, 150), geo.tile_w);

    // Reflowing keeps the top tile: scroll tile 6 to the top, then go to two columns.
    g.n = 100;
    tv.itemsChanged();
    f.ui.layoutIfNeeded();
    tv.setOffset(2 * (150 + 17.5 + 8 + 8)); // row 2 of 3 columns
    try expectEqual(@as(usize, 6), tv.visibleRange().first);
    f.window().resize(.{ .w = 400, .h = 300 });
    f.ui.layoutIfNeeded();
    try expectEqual(@as(usize, 2), tv.geometry().cols);
    try expectEqual(@as(usize, 6), tv.visibleRange().first);
    try expectEqual(@as(f32, 8), tv.tileRect(6).y); // exactly at the top, as before

    // Narrower than one tile: still one column, as wide as there is room.
    f.window().resize(.{ .w = 100, .h = 300 });
    f.ui.layoutIfNeeded();
    try expectEqual(@as(usize, 1), tv.geometry().cols);
    try expectEqual(@as(f32, 72), tv.geometry().tile_w);
}

test "tile view reports the visible and prefetch ranges as it scrolls" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var g = try makeGallery(100);
    defer g.image.release();
    const tv = try controls.TileView.create(gpa, .{ .source = g.source() });
    f.ui.setRoot(tv.widget());
    f.ui.layoutIfNeeded();

    // Rows are 215.5 apart: rows 0 and 1 show in 300, plus two prefetch rows below.
    try expectEqual(controls.TileRange{ .first = 0, .end = 4 }, g.vis);
    try expectEqual(controls.TileRange{ .first = 0, .end = 8 }, g.pre);
    const reports = g.reports;
    f.ui.layoutIfNeeded();
    try expectEqual(reports, g.reports); // unchanged: not told again

    tv.setOffset(1000); // rows 4 and 5
    try expectEqual(controls.TileRange{ .first = 8, .end = 12 }, g.vis);
    try expectEqual(controls.TileRange{ .first = 4, .end = 16 }, g.pre);
    try expectEqual(g.vis, tv.visibleRange());

    // Fewer tiles: the offset is clamped to the end (rows 1 and 2 show), the ranges too.
    g.n = 5;
    tv.itemsChanged();
    f.ui.layoutIfNeeded();
    try expectEqual(controls.TileRange{ .first = 2, .end = 5 }, g.vis);
    try expectEqual(controls.TileRange{ .first = 0, .end = 5 }, g.pre);
}

test "tile view draws images for loaded tiles and redraws only for visible changes" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var g = try makeGallery(100);
    defer g.image.release();
    const tv = try controls.TileView.create(gpa, .{ .source = g.source() });
    f.ui.setRoot(tv.widget());
    f.ui.layoutIfNeeded();
    try f.window().paint();

    // Tiles 0..3 are visible; 0 and 2 have images.
    var images: usize = 0;
    var captions: usize = 0;
    for (f.window().last_frame.items) |cmd| switch (cmd) {
        .image => |im| {
            images += 1;
            try expectEqual(@as(*const anyopaque, g.image), im.image);
        },
        .text => |t| if (std.mem.eql(u8, t.text, "pic")) {
            captions += 1;
        },
        else => {},
    };
    try expectEqual(@as(usize, 2), images);
    try expectEqual(@as(usize, 4), captions);

    try expect(!f.window().needs_paint);
    tv.tileChanged(50);
    try expect(!f.window().needs_paint);
    tv.tileChanged(1);
    try expect(f.window().needs_paint);
}

test "tile view selection: click, Ctrl and Shift, gaps, and double click" {
    var f: Fixture = .{};
    try f.init(400, 500); // two rows fully visible
    defer f.deinit();
    var g = try makeGallery(20);
    defer g.image.release();
    const tv = try controls.TileView.create(gpa, .{
        .source = g.source(),
        .multiple = true,
        .on_select = .of(Gallery, &g, Gallery.onSelect),
        .on_activate = .of(Gallery, &g, Gallery.onActivate),
    });
    f.ui.setRoot(tv.widget());

    f.clickTile(tv, 1, .{});
    try expectEqual(@as(?usize, 1), tv.selectedIndex());
    try expect(tv.base.flags.focused);
    f.clickTile(tv, 3, .{ .shift = true });
    try expectEqual(@as(usize, 3), tv.selectedCount()); // 1..3
    f.clickTile(tv, 2, .{ .ctrl = true });
    try expect(!tv.isSelected(2) and tv.isSelected(1) and tv.isSelected(3));
    try expectEqual(@as(usize, 3), g.selects);

    // The gap between columns is not a tile.
    f.click(8 + 182 + 4, 50, .{});
    try expectEqual(@as(usize, 2), tv.selectedCount());

    f.press(.a, .{ .ctrl = true });
    try expectEqual(@as(usize, 20), tv.selectedCount());

    f.window().inject(.{ .pointer_down = .{ .pos = .{ .x = 50, .y = 50 }, .button = .left, .mods = .{}, .clicks = 2 } });
    f.window().inject(.{ .pointer_up = .{ .pos = .{ .x = 50, .y = 50 }, .button = .left, .mods = .{} } });
    try expectEqual(@as(usize, 1), g.activations);
    try expectEqual(@as(?usize, 0), tv.selectedIndex());
    try expectEqual(@as(usize, 1), tv.selectedCount());
}

test "tile view keyboard moves in two directions and scrolls the current tile into view" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var g = try makeGallery(99);
    defer g.image.release();
    const tv = try controls.TileView.create(gpa, .{ .source = g.source(), .on_activate = .of(Gallery, &g, Gallery.onActivate) });
    f.ui.setRoot(tv.widget());
    f.clickTile(tv, 0, .{});

    f.press(.right, .{});
    try expectEqual(@as(?usize, 1), tv.current);
    f.press(.down, .{});
    try expectEqual(@as(?usize, 3), tv.current);
    f.press(.up, .{});
    try expectEqual(@as(?usize, 1), tv.current);
    f.press(.up, .{}); // top row: stays
    try expectEqual(@as(?usize, 1), tv.current);
    f.press(.page_down, .{}); // one row fits: a page is 2 tiles
    try expectEqual(@as(?usize, 3), tv.current);

    f.press(.end, .{});
    try expectEqual(@as(?usize, 98), tv.current);
    try expect(tv.offset > 0);
    f.ui.layoutIfNeeded();
    const r = tv.tileRect(98);
    try expect(r.y >= 0 and r.bottom() <= 300);
    try expect(g.vis.contains(98));

    // Down from the second-last row lands on the last tile of the short last row.
    f.press(.left, .{});
    f.press(.up, .{}); // 95
    f.press(.down, .{});
    try expectEqual(@as(?usize, 97), tv.current);
    f.press(.down, .{});
    try expectEqual(@as(?usize, 98), tv.current);

    f.press(.home, .{});
    try expectEqual(@as(?usize, 0), tv.current);
    try expectEqual(@as(f32, 0), tv.offset);
    f.press(.enter, .{});
    try expectEqual(@as(usize, 1), g.activations);
}

test "tile view items are named by their captions for screen readers" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var g = try makeGallery(7);
    defer g.image.release();
    const tv = try controls.TileView.create(gpa, .{ .source = g.source() });
    f.ui.setRoot(tv.widget());
    f.ui.layoutIfNeeded();
    const items = tv.base.vtable.items.?;
    const info = items.describe(&tv.base, 3);
    try expectEqual(core.a11y.Role.list_item, info.role);
    try std.testing.expectEqualStrings("pic", info.name);
    try expectEqual(@as(?usize, 7), info.set_size);
    try expect(items.rect(&tv.base, 7) == null); // tile 6 is off screen
    try expect(items.act(&tv.base, f.ui, 5, .select));
    try expectEqual(@as(?usize, 4), tv.selectedIndex());
    try expect(items.rect(&tv.base, 5) != null); // scrolled into view
}

test "a relayout keeps the scroll position the user chose" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var g = try makeGallery(100);
    defer g.image.release();
    const tv = try controls.TileView.create(gpa, .{ .source = g.source(), .selected = 30 });
    const lb = try controls.ListBox.create(gpa, .{ .items = &.{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s", "t" }, .selected = 18, .visible_rows = 3 });
    const grid = try controls.Grid.create(gpa, .{ .columns = &.{ .fill, .fill }, .children = &.{ tv.widget(), lb.widget() } });
    lb.base.layout.col = 1;
    f.ui.setRoot(grid.widget());
    f.ui.layoutIfNeeded();
    // Selected before layout: scrolled into view once laid out.
    try expect(tv.offset > 0 and lb.offset > 0);
    tv.setOffset(0);
    lb.setOffset(0);
    tv.base.invalidateLayout();
    lb.base.invalidateLayout();
    f.ui.layoutIfNeeded();
    try expectEqual(@as(f32, 0), tv.offset);
    try expectEqual(@as(f32, 0), lb.offset);
}

test "tile view: scroll_mode .center centers rows on vertical navigation and row wraps" {
    var f: Fixture = .{};
    // 400 wide -> 2 cols, tile_h = 207.5, spacing = 8, stride = 215.5, item_h = 223.5.
    // 700 tall -> half = (700 - 223.5) / 2 = 238.25.
    try f.init(400, 700);
    defer f.deinit();
    var g = try makeGallery(40);
    defer g.image.release();
    const tv = try controls.TileView.create(gpa, .{ .source = g.source(), .scroll_mode = .center });
    f.ui.setRoot(tv.widget());
    f.clickTile(tv, 0, .{});
    try expectEqual(@as(f32, 0), tv.offset);

    // Row 1 centered is 215.5 - 238.25 < 0 -> stays at 0.
    f.press(.down, .{});
    try expectEqual(@as(?usize, 2), tv.current);
    try expectEqual(@as(f32, 0), tv.offset);

    // Row 2 centered is 431 - 238.25 = 192.75 (snapped to 193).
    f.press(.down, .{});
    try expectEqual(@as(?usize, 4), tv.current);
    const row2_off = tv.offset;
    try expectEqual(@as(f32, 193), row2_off);

    // Right on the same row stays put; Right wrapping to row 3 scrolls to center row 3.
    f.press(.right, .{});
    try expectEqual(@as(?usize, 5), tv.current);
    try expectEqual(row2_off, tv.offset);
    f.press(.right, .{});
    try expectEqual(@as(?usize, 6), tv.current);
    const row3_off = tv.offset;
    try expect(row3_off > row2_off);

    // Clicking a visible tile on the row below center (row 4, tile 8) keeps the viewport steady.
    f.clickTile(tv, 8, .{});
    try expectEqual(@as(?usize, 8), tv.current);
    try expectEqual(row3_off, tv.offset);

    // Left/Right on that off-center row keeps viewport steady, and Up walks back without scrolling down.
    f.press(.right, .{});
    try expectEqual(@as(?usize, 9), tv.current);
    try expectEqual(row3_off, tv.offset);
    f.press(.up, .{});
    try expectEqual(@as(?usize, 7), tv.current);
    try expectEqual(row3_off, tv.offset);
    f.press(.up, .{});
    try expectEqual(@as(?usize, 5), tv.current);
    try expectEqual(row2_off, tv.offset);
}
