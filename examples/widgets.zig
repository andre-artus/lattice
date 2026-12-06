//! Milestone 2: the widget tree. Buttons, check boxes, labels, cards, Stack and Grid layout,
//! keyboard focus (Tab, Space, Enter), access keys (hold Alt) and light/dark themes.

const std = @import("std");
const lt = @import("lattice");

const App = struct {
    ui: *lt.Ui = undefined,
    status: *lt.Label = undefined,
    dark: *lt.CheckBox = undefined,
    saves: u32 = 0,
    status_buf: [128]u8 = undefined,

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.status_buf, fmt, args) catch return;
        self.status.setText(s) catch {};
    }

    fn onSave(self: *App, _: *lt.Button) void {
        self.saves += 1;
        self.setStatus("Saved {d} time{s}.", .{ self.saves, if (self.saves == 1) "" else "s" });
    }
    fn onCancel(self: *App, _: *lt.Button) void {
        self.setStatus("Cancelled.", .{});
    }
    fn onDark(self: *App, cb: *lt.CheckBox) void {
        self.ui.setThemeMode(if (cb.isChecked()) .dark else .light);
        self.setStatus("Theme: {s}.", .{if (cb.isChecked()) "dark" else "light"});
    }
    fn onCheck(self: *App, cb: *lt.CheckBox) void {
        self.setStatus("\"{s}\" is now {t}.", .{ cb.caption.text, cb.state });
    }
    fn onClose(self: *App, _: *lt.Button) void {
        if (self.ui.window) |w| w.close();
    }
};

fn build(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    const Label = lt.Label;
    const Button = lt.Button;
    const CheckBox = lt.CheckBox;

    app.status = try Label.create(gpa, .{ .text = "Ready. Tab moves focus; hold Alt to see access keys.", .variant = .muted, .layout = .{ .align_y = .center } });
    app.dark = try CheckBox.create(gpa, .{
        .text = "&Dark mode",
        .state = if (app.ui.theme.is_dark) .checked else .unchecked,
        .on_change = .of(App, app, App.onDark),
    });

    const buttons_card = try lt.Panel.create(gpa, .{
        .variant = .card,
        .layout = .{ .padding = .all(20), .col = 0 },
        .children = &.{(try lt.Stack.create(gpa, .{ .spacing = 12, .children = &.{
            (try Label.create(gpa, .{ .text = "Buttons", .variant = .subtitle })).widget(),
            (try lt.Stack.create(gpa, .{ .axis = .horizontal, .spacing = 8, .children = &.{
                (try Button.create(gpa, .{ .text = "&Save", .variant = .accent, .on_click = .of(App, app, App.onSave) })).widget(),
                (try Button.create(gpa, .{ .text = "&Cancel", .on_click = .of(App, app, App.onCancel) })).widget(),
                (try Button.create(gpa, .{ .text = "Disabled", .enabled = false })).widget(),
            } })).widget(),
            (try Label.create(gpa, .{
                .text = "Click, or Tab to a button and press Space or Enter. Alt+S saves and Alt+C cancels from anywhere in the window.",
                .wrap = true,
                .variant = .muted,
            })).widget(),
        } })).widget()},
    });

    const checks_card = try lt.Panel.create(gpa, .{
        .variant = .card,
        .layout = .{ .padding = .all(20), .col = 1 },
        .children = &.{(try lt.Stack.create(gpa, .{ .spacing = 4, .children = &.{
            (try Label.create(gpa, .{ .text = "Check boxes", .variant = .subtitle, .layout = .{ .margin = .{ .bottom = 8 } } })).widget(),
            app.dark.widget(),
            (try CheckBox.create(gpa, .{ .text = "&Remember me", .state = .checked, .on_change = .of(App, app, App.onCheck) })).widget(),
            (try CheckBox.create(gpa, .{ .text = "Three-&state", .three_state = true, .state = .indeterminate, .on_change = .of(App, app, App.onCheck) })).widget(),
            (try CheckBox.create(gpa, .{ .text = "Disabled, checked", .state = .checked, .enabled = false })).widget(),
            (try CheckBox.create(gpa, .{ .text = "Disabled", .enabled = false })).widget(),
        } })).widget()},
    });

    const header = try lt.Stack.create(gpa, .{ .spacing = 2, .layout = .{ .row = 0 }, .children = &.{
        (try Label.create(gpa, .{ .text = "lattice widgets", .variant = .title })).widget(),
        (try Label.create(gpa, .{ .text = "Milestone 2 · widget tree, Stack and Grid layout, focus, access keys, themes", .variant = .muted })).widget(),
    } });

    const cards = try lt.Grid.create(gpa, .{
        .columns = &.{ .fill, .fill },
        .rows = &.{.auto},
        .column_spacing = 16,
        .layout = .{ .row = 1, .align_y = .start },
        .children = &.{ buttons_card.widget(), checks_card.widget() },
    });

    const footer = try lt.Grid.create(gpa, .{
        .columns = &.{ .fill, .auto },
        .rows = &.{.auto},
        .layout = .{ .row = 2 },
        .children = &.{
            app.status.widget(),
            (try Button.create(gpa, .{ .text = "Close", .on_click = .of(App, app, App.onClose), .layout = .{ .col = 1 } })).widget(),
        },
    });

    const root = try lt.Grid.create(gpa, .{
        .rows = &.{ .auto, .fill, .auto },
        .row_spacing = 20,
        .layout = .{ .padding = .all(24) },
        .children = &.{ header.widget(), cards.widget(), footer.widget() },
    });
    return root.widget();
}

pub fn main(init: std.process.Init) !void {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var platform: lt.Platform = undefined;
    try platform.init(gpa, init.io, .{});
    defer platform.deinit();

    var app: App = .{};
    app.ui = try lt.Ui.create(gpa, &platform, .{ .window = .{
        .title = "lattice · widgets",
        .width = 760,
        .height = 520,
        .min_width = 560,
        .min_height = 420,
    } });
    defer app.ui.destroy();

    app.ui.setRoot(try build(gpa, &app));
    app.ui.show();
    platform.run();
}
