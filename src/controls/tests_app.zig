//! Headless tests for window-level hooks an app sets on its Ui: dropped files.

const std = @import("std");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const controls = @import("root.zig");
const Ui = core.Ui;

const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    platform: platform.Platform = undefined,
    ui: *Ui = undefined,

    fn init(self: *Fixture) !void {
        if (platform.backend != .headless) return error.SkipZigTest;
        try self.platform.init(gpa, .{});
        errdefer self.platform.deinit();
        self.ui = try Ui.create(gpa, &self.platform, .{ .window = .{ .width = 400, .height = 300, .accept_files = true }, .theme_mode = .light });
    }
    fn deinit(self: *Fixture) void {
        self.ui.destroy();
        self.platform.deinit();
    }
    fn window(self: *Fixture) *platform.Window {
        return self.ui.window.?;
    }
};

test "dropped files reach on_files_dropped with their position" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const Log = struct {
        count: usize = 0,
        first: [64]u8 = undefined,
        first_len: usize = 0,
        pos_y: f32 = 0,
        fn onDrop(self: *@This(), d: platform.FileDrop) void {
            self.count = d.paths.len;
            self.pos_y = d.pos.y;
            @memcpy(self.first[0..d.paths[0].len], d.paths[0]);
            self.first_len = d.paths[0].len;
        }
    };
    var log: Log = .{};
    const label = try controls.Label.create(gpa, .{ .text = "Drop here" });
    f.ui.setRoot(label.widget());
    f.ui.on_files_dropped = .of(Log, &log, Log.onDrop);
    f.window().inject(.{ .files_dropped = .{ .pos = .{ .x = 10, .y = 20 }, .paths = &.{ "C:/a/one.svg", "C:/a/two.svg" } } });
    try expectEqual(2, log.count);
    try expectEqualStrings("C:/a/one.svg",log.first[0..log.first_len]);
    try expectEqual(20, log.pos_y);
}
