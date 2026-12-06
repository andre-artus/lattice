//! The smallest complete lattice app: a label, two buttons and a text box. It is the
//! program walked through in docs/guide.md ("A first app").

const std = @import("std");
const lt = @import("lattice");

const App = struct {
    ui: *lt.Ui = undefined,
    count: i64 = 0,
    total: *lt.Label = undefined,
    name: *lt.TextBox = undefined,
    buf: [96]u8 = undefined,

    fn refresh(self: *App) void {
        const who = self.name.text();
        const s = std.fmt.bufPrint(&self.buf, "{s}: {d}", .{ if (who.len == 0) "Count" else who, self.count }) catch return;
        self.total.setText(s) catch {}; // setText copies, so a stack buffer is fine
    }
    fn onAdd(self: *App, _: *lt.Button) void {
        self.count += 1;
        self.refresh();
    }
    fn onReset(self: *App, _: *lt.Button) void {
        self.count = 0;
        self.refresh();
    }
    fn onName(self: *App, _: *lt.TextBox) void {
        self.refresh();
    }
};

fn build(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    app.total = try lt.Label.create(gpa, .{ .text = "Count: 0", .variant = .title });
    app.name = try lt.TextBox.create(gpa, .{ .placeholder = "Name", .on_change = .of(App, app, App.onName) });

    const name_label = try lt.Label.create(gpa, .{
        .text = "&Name:",
        .target = app.name.widget(), // Alt+N focuses the text box
        .layout = .{ .align_y = .center },
    });

    // Containers own their children: destroying the root frees the whole tree.
    const root = try lt.Stack.create(gpa, .{
        .spacing = 12,
        .layout = .{ .padding = .all(24) },
        .children = &.{
            app.total.widget(),
            (try lt.Stack.create(gpa, .{ .axis = .horizontal, .spacing = 8, .children = &.{
                name_label.widget(),
                app.name.widget(),
            } })).widget(),
            (try lt.Stack.create(gpa, .{ .axis = .horizontal, .spacing = 8, .children = &.{
                (try lt.Button.create(gpa, .{ .text = "&Add", .variant = .accent, .on_click = .of(App, app, App.onAdd) })).widget(),
                (try lt.Button.create(gpa, .{ .text = "&Reset", .on_click = .of(App, app, App.onReset) })).widget(),
            } })).widget(),
        },
    });
    return root.widget();
}

pub fn main(init: std.process.Init) !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var platform: lt.Platform = undefined;
    try platform.init(gpa, init.io, .{});
    defer platform.deinit();

    var app: App = .{};
    app.ui = try lt.Ui.create(gpa, &platform, .{ .window = .{ .title = "Counter", .width = 360, .height = 220 } });
    defer app.ui.destroy();

    app.ui.setRoot(try build(gpa, &app));
    app.ui.show();
    platform.run(); // returns when the last window closes
}
