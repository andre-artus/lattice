//! Milestone 3: text input and lists. Single- and multi-line text boxes (selection,
//! clipboard, undo, IME), drop-down and editable combo boxes with popup lists, a virtualized
//! list of 100 000 rows, and a scroll view.

const std = @import("std");
const lt = @import("lattice");

const App = struct {
    ui: *lt.Ui = undefined,
    status: *lt.Label = undefined,
    status_buf: [160]u8 = undefined,
    row_buf: [32]u8 = undefined,

    const row_count = 100_000;

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.status_buf, fmt, args) catch return;
        self.status.setText(s) catch {};
    }

    fn rowCount(_: *App) usize {
        return row_count;
    }
    fn rowText(self: *App, i: usize) []const u8 {
        return std.fmt.bufPrint(&self.row_buf, "Row {d} of {d}", .{ i + 1, row_count }) catch "";
    }

    fn onName(self: *App, tb: *lt.TextBox) void {
        self.setStatus("Name: \"{s}\"", .{tb.text()});
    }
    fn onSubmit(self: *App, tb: *lt.TextBox) void {
        self.setStatus("Submitted \"{s}\"", .{tb.text()});
    }
    fn onNotes(self: *App, tb: *lt.TextBox) void {
        self.setStatus("Notes: {d} bytes", .{tb.text().len});
    }
    fn onColour(self: *App, cb: *lt.ComboBox) void {
        self.setStatus("Colour: {s}", .{cb.text()});
    }
    fn onFruit(self: *App, cb: *lt.ComboBox) void {
        if (cb.selectedIndex()) |i| {
            self.setStatus("Fruit: {s} (item {d})", .{ cb.text(), i });
        } else self.setStatus("Fruit: \"{s}\" (not in the list)", .{cb.text()});
    }
    fn onTheme(self: *App, cb: *lt.ComboBox) void {
        self.ui.setThemeMode(switch (cb.selectedIndex() orelse 0) {
            0 => .system,
            1 => .light,
            else => .dark,
        });
    }
    fn onRow(self: *App, list: *lt.ListBox) void {
        if (list.selectedCount() > 1) {
            self.setStatus("{d} rows selected", .{list.selectedCount()});
        } else if (list.current) |i| {
            self.setStatus("Selected row {d}", .{i + 1});
        }
    }
    fn onRowActivate(self: *App, list: *lt.ListBox) void {
        self.setStatus("Opened row {d}", .{(list.current orelse 0) + 1});
    }
};

fn field(gpa: std.mem.Allocator, label: []const u8, control: *lt.Widget) !*lt.Widget {
    const l = try lt.Label.create(gpa, .{ .text = label, .target = control });
    return (try lt.Stack.create(gpa, .{ .spacing = 4, .children = &.{ l.widget(), control } })).widget();
}

fn build(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    app.status = try lt.Label.create(gpa, .{ .text = "Ready.", .variant = .muted, .ellipsis = true, .layout = .{ .row = 2 } });

    const name = try lt.TextBox.create(gpa, .{
        .placeholder = "Type here, then press Enter",
        .on_change = .of(App, app, App.onName),
        .on_submit = .of(App, app, App.onSubmit),
    });
    const notes = try lt.TextBox.create(gpa, .{
        .multiline = true,
        .rows = 5,
        .text = "Multi-line text wraps and scrolls.\nCtrl+Z undoes, Ctrl+Y redoes.\nDouble-click selects a word; Shift+arrows extend; Ctrl+arrows jump by words.\nTry an input method (Win+Space) for Japanese or Chinese: the composition is drawn inline.",
        .on_change = .of(App, app, App.onNotes),
    });
    const colour = try lt.ComboBox.create(gpa, .{
        .items = &.{ "Red", "Orange", "Yellow", "Green", "Blue", "Indigo", "Violet" },
        .placeholder = "Pick a colour",
        .on_change = .of(App, app, App.onColour),
    });
    const fruit = try lt.ComboBox.create(gpa, .{
        .items = &.{ "Apple", "Apricot", "Avocado", "Banana", "Blackberry", "Blueberry", "Cherry", "Coconut", "Date", "Fig", "Grape", "Guava", "Kiwi", "Lemon", "Lime", "Mango", "Melon", "Orange", "Papaya", "Peach", "Pear", "Pineapple", "Plum", "Raspberry", "Strawberry" },
        .editable = true,
        .placeholder = "Type or pick a fruit",
        .on_change = .of(App, app, App.onFruit),
        .layout = .{ .width = 240, .align_x = .start },
    });
    const theme = try lt.ComboBox.create(gpa, .{
        .items = &.{ "System", "Light", "Dark" },
        .selected = 0,
        .on_change = .of(App, app, App.onTheme),
    });
    const disabled = try lt.TextBox.create(gpa, .{ .text = "Disabled", .enabled = false });

    const form = try lt.Stack.create(gpa, .{ .spacing = 14, .layout = .{ .padding = .{ .left = 20, .top = 20, .right = 24, .bottom = 20 } }, .children = &.{
        (try lt.Label.create(gpa, .{ .text = "Text and choices", .variant = .subtitle })).widget(),
        try field(gpa, "&Name", name.widget()),
        try field(gpa, "N&otes", notes.widget()),
        try field(gpa, "&Colour", colour.widget()),
        try field(gpa, "&Fruit (editable)", fruit.widget()),
        try field(gpa, "&Theme", theme.widget()),
        try field(gpa, "Read-only field", disabled.widget()),
    } });
    const left = try lt.Panel.create(gpa, .{
        .variant = .card,
        .layout = .{ .col = 0 },
        .clip = true,
        .children = &.{(try lt.ScrollView.create(gpa, .{ .content = form.widget() })).widget()},
    });

    const list = try lt.ListBox.create(gpa, .{
        .source = .of(App, app, App.rowCount, App.rowText),
        .multiple = true,
        .on_select = .of(App, app, App.onRow),
        .on_activate = .of(App, app, App.onRowActivate),
        .layout = .{ .row = 2 },
    });
    const right = try lt.Panel.create(gpa, .{
        .variant = .card,
        .layout = .{ .col = 1, .padding = .all(20) },
        .children = &.{(try lt.Grid.create(gpa, .{
            .rows = &.{ .auto, .auto, .fill },
            .row_spacing = 6,
            .children = &.{
                (try lt.Label.create(gpa, .{ .text = "100 000 rows", .variant = .subtitle })).widget(),
                (try lt.Label.create(gpa, .{ .text = "Only visible rows are drawn. Ctrl/Shift+click, arrows, Page Up/Down, typing jumps.", .variant = .muted, .wrap = true, .layout = .{ .row = 1 } })).widget(),
                list.widget(),
            },
        })).widget()},
    });

    const cards = try lt.Grid.create(gpa, .{
        .columns = &.{ .{ .star = 3 }, .{ .star = 2 } },
        .rows = &.{.fill},
        .column_spacing = 16,
        .layout = .{ .row = 1 },
        .children = &.{ left.widget(), right.widget() },
    });

    const root = try lt.Grid.create(gpa, .{
        .rows = &.{ .auto, .fill, .auto },
        .row_spacing = 16,
        .layout = .{ .padding = .all(24) },
        .children = &.{
            (try lt.Label.create(gpa, .{ .text = "lattice inputs", .variant = .title })).widget(),
            cards.widget(),
            app.status.widget(),
        },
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
        .title = "lattice · inputs",
        .width = 900,
        .height = 640,
        .min_width = 600,
        .min_height = 420,
    } });
    defer app.ui.destroy();

    app.ui.setRoot(try build(gpa, &app));
    app.ui.show();
    platform.run();
}
