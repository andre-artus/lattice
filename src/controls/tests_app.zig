//! Headless tests for window-level hooks an app sets on its Ui: dropped files and input no
//! widget used.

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
        try self.platform.init(gpa, std.testing.io, .{});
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
    try expectEqualStrings("C:/a/one.svg", log.first[0..log.first_len]);
    try expectEqual(20, log.pos_y);
}

test "on_theme_changed runs when light and dark switch, not when nothing changes" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const Count = struct {
        n: usize = 0,
        dark: bool = false,
        fn on(self: *@This(), ui: *Ui) void {
            self.n += 1;
            self.dark = ui.theme.is_dark;
        }
    };
    var c: Count = .{};
    f.ui.on_theme_changed = .of(Count, &c, Count.on);
    f.ui.setThemeMode(.light);
    try expectEqual(0, c.n);
    f.ui.setThemeMode(.dark);
    try expectEqual(1, c.n);
    try expectEqual(true, c.dark);
    f.ui.setThemeMode(.light);
    try expectEqual(2, c.n);
}

test "keys and buttons no widget used reach on_unhandled_input" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const Log = struct {
        keys: u32 = 0,
        buttons: u32 = 0,
        last_key: platform.Key = .unknown,
        within_ok: bool = false,
        view: ?*core.Widget = null,
        fn onInput(self: *@This(), in: Ui.UnhandledInput) void {
            switch (in.input) {
                .key_down => |k| {
                    self.keys += 1;
                    self.last_key = k.key;
                    self.within_ok = in.within(self.view.?);
                },
                .pointer_down => |b| if (b.button == .back) {
                    self.buttons += 1;
                },
            }
        }
    };
    var log: Log = .{};
    const button = try controls.Button.create(gpa, .{ .text = "OK" });
    const label = try controls.Label.create(gpa, .{ .text = "Picture" });
    const stack = try controls.Stack.create(gpa, .{ .children = &.{ button.widget(), label.widget() } });
    f.ui.setRoot(stack.widget());
    f.ui.layoutIfNeeded();
    log.view = stack.widget();
    f.ui.on_unhandled_input = .of(Log, &log, Log.onInput);
    f.ui.setFocus(button.widget());

    // The button presses on Space: used, not reported.
    f.window().inject(.{ .key_down = .{ .key = .space, .mods = .{} } });
    f.window().inject(.{ .key_up = .{ .key = .space, .mods = .{} } });
    try expectEqual(0, log.keys);
    // Right arrow means nothing to a button: reported, with the focus inside the stack.
    f.window().inject(.{ .key_down = .{ .key = .right, .mods = .{} } });
    try expectEqual(1, log.keys);
    try expectEqual(platform.Key.right, log.last_key);
    try std.testing.expect(log.within_ok);
    // Tab moves focus: used.
    f.window().inject(.{ .key_down = .{ .key = .tab, .mods = .{} } });
    try expectEqual(1, log.keys);

    // The mouse's back button over the label.
    const b = label.widget().absoluteBounds();
    f.window().inject(.{ .pointer_down = .{ .pos = .{ .x = b.x + 2, .y = b.y + 2 }, .button = .back, .mods = .{} } });
    f.window().inject(.{ .pointer_up = .{ .pos = .{ .x = b.x + 2, .y = b.y + 2 }, .button = .back, .mods = .{} } });
    try expectEqual(1, log.buttons);
}
