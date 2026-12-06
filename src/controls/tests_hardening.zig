//! Headless tests for milestone 7 (hardening): pixel-snapped scrolling at fractional
//! scales, a scale change while scrolled, switching light/dark at run time, device loss,
//! awkward sizes, and a randomized stress run over the DataGrid.

const std = @import("std");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const gfx = @import("../gfx/root.zig");
const controls = @import("root.zig");
const dg = controls.datagrid;
const Ui = core.Ui;
const Theme = core.Theme;

const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expect = std.testing.expect;

/// A source whose row count can change: row i is ("R i", i * 7 % 101, i % 2 == 0, i % 5).
const Rows = struct {
    n: usize = 1000,
    sets: usize = 0,
    pub fn rowCount(self: *Rows) usize {
        return self.n;
    }
    pub fn cell(_: *Rows, row: usize, field: usize, buf: []u8) dg.CellValue {
        return switch (field) {
            0 => .{ .text = std.fmt.bufPrint(buf, "R {d}", .{row}) catch "?" },
            1 => .{ .int = @intCast(row * 7 % 101) },
            2 => .{ .boolean = row % 2 == 0 },
            else => .{ .int = @intCast(row % 5) },
        };
    }
    pub fn setCell(self: *Rows, _: usize, _: usize, _: dg.CellValue) bool {
        self.sets += 1;
        return true;
    }
};

const columns = [_]dg.Column{
    .{ .title = "Name", .field = 0, .width = 150 },
    .{ .title = "Value", .field = 1, .width = 100 },
    .{ .title = "Even", .field = 2, .width = 80 },
    .{ .title = "Bucket", .field = 3, .width = 120 },
};

const Fixture = struct {
    platform: platform.Platform = undefined,
    ui: *Ui = undefined,
    rows: Rows = .{},
    grid: *dg.DataGrid = undefined,

    fn init(self: *Fixture, w: f32, h: f32) !void {
        if (platform.backend != .headless) return error.SkipZigTest;
        try self.platform.init(gpa, std.testing.io, .{});
        errdefer self.platform.deinit();
        self.ui = try Ui.create(gpa, &self.platform, .{ .window = .{ .width = w, .height = h }, .theme_mode = .system });
        errdefer self.ui.destroy();
        self.grid = try dg.DataGrid.create(gpa, .{ .source = .of(Rows, &self.rows), .columns = &columns });
        self.ui.setRoot(self.grid.widget());
        self.ui.layoutIfNeeded();
    }
    fn deinit(self: *Fixture) void {
        self.ui.destroy();
        self.platform.deinit();
    }
    fn window(self: *Fixture) *platform.Window {
        return self.ui.window.?;
    }
    fn setScale(self: *Fixture, s: f32) void {
        self.window().dpi_scale = s;
        self.window().inject(.{ .scale_changed = s });
        self.ui.layoutIfNeeded();
    }
    fn firstClear(self: *Fixture) !gfx.Color {
        try self.window().paint();
        return self.window().last_frame.items[0].clear;
    }
};

fn onPixel(v: f64, scale: f64) bool {
    const px = v * scale;
    return @abs(px - @round(px)) < 1e-6;
}

test "scroll offsets land on whole device pixels at 175%" {
    var f: Fixture = .{};
    try f.init(600, 400);
    defer f.deinit();
    f.setScale(1.75);
    const g = f.grid;

    for ([_]f64{ 10.3, 77.77, 1234.5678, 33.0001 }) |y| {
        g.setOffsetY(y);
        try expect(onPixel(g.offset_y, 1.75));
        try expect(@abs(g.offset_y - y) <= 0.5 / 1.75 + 1e-9);
    }
    g.setOffsetX(13.37);
    try expect(onPixel(g.offset_x, 1.75));

    // Wheel scrolling goes through the same setter.
    f.window().inject(.{ .wheel = .{ .pos = .{ .x = 200, .y = 200 }, .delta = .{ .x = 0, .y = -0.37 }, .mods = .{} } });
    try expect(onPixel(g.offset_y, 1.75));

    // A list box too.
    const lb = try controls.ListBox.create(gpa, .{});
    defer lb.base.destroy();
    lb.base.ui = f.ui;
    lb.setOffset(5.55);
    try expect(onPixel(lb.offset, 1.75));
}

test "a scale change re-snaps the offsets at the next layout" {
    var f: Fixture = .{};
    try f.init(600, 400);
    defer f.deinit();
    const g = f.grid;
    f.setScale(1.25);
    g.setOffsetY(100.3);
    try expect(onPixel(g.offset_y, 1.25));
    f.setScale(1.5);
    try expect(onPixel(g.offset_y, 1.5));
    f.setScale(1.0);
    try expect(onPixel(g.offset_y, 1.0));
}

test "light and dark switch at run time" {
    var f: Fixture = .{};
    try f.init(600, 400);
    defer f.deinit();
    try expectEqual(Theme.light.window_bg, try f.firstClear());

    // The OS setting changes (WM_SETTINGCHANGE "ImmersiveColorSet").
    f.platform.dark = true;
    f.window().inject(.{ .theme_changed = true });
    try expect(f.ui.needs_layout);
    f.ui.layoutIfNeeded();
    try expectEqual(Theme.dark.window_bg, try f.firstClear());

    // An explicit mode wins over the system, and .system follows it again.
    f.ui.setThemeMode(.light);
    try expectEqual(Theme.light.window_bg, try f.firstClear());
    f.ui.setThemeMode(.system);
    try expectEqual(Theme.dark.window_bg, try f.firstClear());

    // Cached cell text layouts don't keep the old colours: painted text uses the new theme.
    f.platform.dark = false;
    f.window().inject(.{ .theme_changed = false });
    f.ui.layoutIfNeeded();
    try f.window().paint();
    var saw_dark_text = false;
    for (f.window().last_frame.items) |cmd| {
        if (cmd == .text and std.meta.eql(cmd.text.color, Theme.dark.text)) saw_dark_text = true;
    }
    try expect(!saw_dark_text);
}

test "device loss repaints every window" {
    var f: Fixture = .{};
    try f.init(600, 400);
    defer f.deinit();
    try f.window().paint();
    f.window().needs_paint = false;
    f.platform.deviceLost();
    try expectEqual(@as(u32, 1), f.platform.device_losses);
    try expect(f.window().needs_paint);
}

test "awkward sizes: tiny window, no rows, frozen counts past the end" {
    var f: Fixture = .{};
    try f.init(600, 400);
    defer f.deinit();
    const g = f.grid;

    f.window().resize(.{ .w = 1, .h = 1 });
    f.ui.layoutIfNeeded();
    try f.window().paint();
    f.window().inject(.{ .key_down = .{ .key = .page_down, .mods = .{} } });
    f.window().resize(.{ .w = 600, .h = 400 });
    f.ui.layoutIfNeeded();

    g.setFrozen(5000, 99);
    f.ui.layoutIfNeeded();
    try f.window().paint();
    g.setOffsetY(1e9);
    g.setOffsetX(1e9);
    try f.window().paint();

    f.rows.n = 0;
    g.dataChanged();
    f.ui.layoutIfNeeded();
    try f.window().paint();
    try expectEqual(@as(usize, 0), g.rowCount());
    f.window().inject(.{ .key_down = .{ .key = .down, .mods = .{} } });
    f.window().inject(.{ .key_down = .{ .key = .c, .mods = .{ .ctrl = true } } });
    try expect(g.currentCell() == null or g.rowCount() > 0);

    g.setGroupBy(3);
    f.rows.n = 3;
    g.dataChanged();
    f.ui.layoutIfNeeded();
    try f.window().paint();
    g.setFrozen(0, 0);
    g.setGroupBy(null);
}

test "randomized stress: input, data and view changes never break the grid" {
    var f: Fixture = .{};
    try f.init(640, 420);
    defer f.deinit();
    const g = f.grid;
    const w = f.window();
    var prng: std.Random.DefaultPrng = .init(0x1a77cf);
    const r = prng.random();

    const keys = [_]platform.Key{ .up, .down, .left, .right, .page_up, .page_down, .home, .end, .enter, .tab, .escape, .f2, .space, .delete, .a, .c, .v };
    var step: usize = 0;
    while (step < 3000) : (step += 1) {
        const pos: gfx.Point = .{ .x = r.float(f32) * 660 - 10, .y = r.float(f32) * 440 - 10 };
        const mods: platform.Mods = .{ .shift = r.uintLessThan(u8, 5) == 0, .ctrl = r.uintLessThan(u8, 6) == 0 };
        switch (r.uintLessThan(u8, 16)) {
            0...3 => {
                w.inject(.{ .pointer_move = .{ .pos = pos, .mods = mods, .buttons = .{} } });
                w.inject(.{ .pointer_down = .{ .pos = pos, .button = .left, .mods = mods, .clicks = 1 + r.uintLessThan(u8, 2) } });
                const to: gfx.Point = .{ .x = pos.x + r.float(f32) * 80 - 40, .y = pos.y + r.float(f32) * 80 - 40 };
                w.inject(.{ .pointer_move = .{ .pos = to, .mods = mods, .buttons = .{ .left = true } } });
                w.inject(.{ .pointer_up = .{ .pos = to, .button = .left, .mods = mods } });
            },
            4...6 => {
                const k = keys[r.uintLessThan(usize, keys.len)];
                w.inject(.{ .key_down = .{ .key = k, .mods = mods } });
                w.inject(.{ .key_up = .{ .key = k, .mods = mods } });
            },
            7 => w.inject(.{ .text = 'a' + r.uintLessThan(u8, 26) }),
            8 => w.inject(.{ .wheel = .{ .pos = pos, .delta = .{ .x = 0, .y = r.float(f32) * 20 - 10 }, .mods = mods } }),
            9 => g.setGroupBy(if (r.boolean()) null else r.uintLessThan(usize, 4)),
            10 => g.setFrozen(r.uintLessThan(usize, 6), r.uintLessThan(usize, 5)),
            11 => {
                f.rows.n = switch (r.uintLessThan(u8, 4)) {
                    0 => 0,
                    1 => 1 + r.uintLessThan(usize, 5),
                    else => r.uintLessThan(usize, 5000),
                };
                g.dataChanged();
            },
            12 => g.sortClick(r.uintLessThan(usize, g.columnCount()), r.boolean()),
            13 => w.resize(.{ .w = 1 + r.float(f32) * 800, .h = 1 + r.float(f32) * 600 }),
            14 => f.setScale(([_]f32{ 1, 1.25, 1.5, 1.75, 2 })[r.uintLessThan(usize, 5)]),
            else => {
                f.platform.dark = r.boolean();
                w.inject(.{ .theme_changed = f.platform.dark });
            },
        }
        f.ui.layoutIfNeeded();
        if (step % 7 == 0) try w.paint();

        // Invariants.
        const rows = g.rowCount();
        if (g.currentCell()) |c| {
            try expect(c.row < rows);
            try expect(c.col < g.columnCount());
        }
        if (g.selection.bounds()) |b| {
            try expect(b.bottom < rows);
            try expect(b.right < g.columnCount());
        }
        try expect(g.offset_y >= 0 and g.offset_x >= 0);
        try expect(onPixel(g.offset_y, w.dpi_scale) or g.offset_y == @max(0, g.scrollExtentY() - g.scrollViewH()));
    }
}
