//! Benchmarks for the DataGrid's hot paths: `zig build bench` (ReleaseFast, headless).
//!
//! - View rebuilds (sort by int, by text, two keys, group) at 1M and 5M rows.
//! - Painting a full 1920×1080 grid, cold (empty text cache) and warm, scrolled and not.
//!
//! Painting uses the headless backend, so it times the grid's own work (bands, cache,
//! formatting, command recording), not Direct2D.

const std = @import("std");
const lattice = @import("lattice");
const dg = lattice.controls.datagrid;

pub const Data = struct {
    n: usize,
    pub fn rowCount(self: *Data) usize {
        return self.n;
    }
    pub fn cell(_: *Data, row: usize, field: usize, buf: []u8) dg.CellValue {
        // A cheap hash, so values look random but stay deterministic.
        const h = (row *% 2654435761) >> 7;
        return switch (field) {
            0 => .{ .int = @intCast(row) },
            1 => .{ .text = std.fmt.bufPrint(buf, "Name {d}", .{h % 100_000}) catch "?" },
            2 => .{ .int = @intCast(h % 1000) },
            3 => .{ .float = @as(f64, @floatFromInt(h % 1_000_000)) / 100 },
            4 => .{ .boolean = h % 3 == 0 },
            else => .{ .text = cities[h % cities.len] },
        };
    }
    const cities = [_][]const u8{ "Oslo", "Lima", "Kyoto", "Accra", "Perth", "Quito", "Riga", "Turin" };
};

var io: std.Io = undefined;

fn now() i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn report(label: []const u8, ns: i96) void {
    const ms = @as(f64, @floatFromInt(ns)) / 1e6;
    std.debug.print("  {s:<44} {d:>9.1} ms\n", .{ label, ms });
}

fn timeView(gpa: std.mem.Allocator, data: *Data, label: []const u8, keys: []const dg.SortKey, group: ?usize) !void {
    var view: dg.View = .{};
    defer view.deinit(gpa);
    try view.keys.appendSlice(gpa, keys);
    view.setGroupField(gpa, group);
    const t0 = now();
    try view.rebuild(gpa, .of(Data, data));
    report(label, now() - t0);
}

pub fn main(init: std.process.Init) !void {
    io = init.io;
    const gpa = std.heap.smp_allocator;

    for ([_]usize{ 1_000_000, 5_000_000 }) |n| {
        var data: Data = .{ .n = n };
        std.debug.print("View rebuild, {d} rows\n", .{n});
        try timeView(gpa, &data, "sort by int", &.{.{ .field = 2, .direction = .ascending }}, null);
        try timeView(gpa, &data, "sort by float, descending", &.{.{ .field = 3, .direction = .descending }}, null);
        try timeView(gpa, &data, "sort by text", &.{.{ .field = 1, .direction = .ascending }}, null);
        try timeView(gpa, &data, "sort by bool, then int", &.{ .{ .field = 4, .direction = .ascending }, .{ .field = 2, .direction = .ascending } }, null);
        try timeView(gpa, &data, "group by city (8 groups)", &.{}, 5);
        try timeView(gpa, &data, "group by int (1000 groups), sort by text", &.{.{ .field = 1, .direction = .ascending }}, 2);
    }

    // ------------------------------------------------------------ paint
    var p: lattice.platform.Platform = undefined;
    try p.init(gpa, init.io, .{});
    defer p.deinit();
    const ui = try lattice.Ui.create(gpa, &p, .{ .window = .{ .width = 1920, .height = 1080 }, .theme_mode = .light });
    defer ui.destroy();
    var data: Data = .{ .n = 1_000_000 };
    const columns = [_]dg.Column{
        .{ .title = "#", .field = 0, .width = 90 },
        .{ .title = "Name", .field = 1, .width = 200 },
        .{ .title = "Orders", .field = 2, .width = 120 },
        .{ .title = "Balance", .field = 3, .width = 140 },
        .{ .title = "Active", .field = 4, .width = 90 },
        .{ .title = "City", .field = 5, .width = 160 },
        .{ .title = "Name again", .field = 1, .width = 200 },
        .{ .title = "Orders again", .field = 2, .width = 120 },
        .{ .title = "Balance again", .field = 3, .width = 140 },
        .{ .title = "City again", .field = 5, .width = 160 },
    };
    const grid = try dg.DataGrid.create(gpa, .{ .source = .of(Data, &data), .columns = &columns });
    ui.setRoot(grid.widget());
    ui.layoutIfNeeded();
    const w = ui.window.?;

    std.debug.print("Paint, 1920x1080, {d} rows (headless canvas)\n", .{data.n});
    var t0 = now();
    try w.paint();
    report("first frame (cold text cache)", now() - t0);

    const frames = 200;
    t0 = now();
    for (0..frames) |_| try w.paint();
    report("one frame, warm (average of 200)", @divTrunc(now() - t0, frames));

    t0 = now();
    for (0..frames) |i| {
        grid.setOffsetY(@as(f64, @floatFromInt(i)) * 13);
        ui.layoutIfNeeded();
        try w.paint();
    }
    report("one frame, scrolling 13 DIPs a frame (average)", @divTrunc(now() - t0, frames));

    t0 = now();
    for (0..frames) |i| {
        grid.setOffsetY(@as(f64, @floatFromInt(i * 7919 % 1000)) * 31_000);
        ui.layoutIfNeeded();
        try w.paint();
    }
    report("one frame, jumping anywhere (average)", @divTrunc(now() - t0, frames));

    t0 = now();
    try grid.sortBy(1, .ascending);
    report("DataGrid.sortBy text, 1M rows (current kept)", now() - t0);
}
