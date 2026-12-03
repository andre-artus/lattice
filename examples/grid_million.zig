//! Milestone 5: the DataGrid over a million generated rows. Nothing is stored: every cell is
//! computed from its row number when it scrolls into view.
//!
//! Click a header to sort (again for descending, a third time to clear), Shift+click to
//! add a column to the sort. Drag a header edge to resize it (double-click to fit), drag a
//! header to move the column. Arrows, Page Up/Down, Home/End and Ctrl+Home/End move the
//! current cell. Sorting reads the
//! whole column, so build with -Doptimize=ReleaseFast for snappy sorts of 5 million rows.

const std = @import("std");
const lt = @import("lattice");

const first_names = [_][]const u8{ "Ada", "Ben", "Chloe", "Dmitri", "Elif", "Farah", "Gus", "Hana", "Ivo", "Jun", "Kofi", "Lena", "Mateo", "Nia", "Oskar", "Priya", "Quinn", "Rosa", "Sven", "Tariq", "Uma", "Vera", "Wen", "Ximena", "Yusuf", "Zoe" };
const last_names = [_][]const u8{ "Abara", "Berg", "Castillo", "Dube", "Eriksen", "Fontaine", "Gupta", "Haddad", "Ito", "Jansen", "Kowalski", "Lindqvist", "Moreau", "Nakamura", "Okafor", "Petrov", "Quispe", "Rossi", "Silva", "Tanaka", "Uysal", "Varga", "Weber", "Xu", "Yilmaz", "Zulu" };
const cities = [_][]const u8{ "Amsterdam", "Bogotá", "Cape Town", "Dublin", "Edmonton", "Florence", "Gdańsk", "Hanoi", "Istanbul", "Johannesburg", "Kyoto", "Lagos", "Montréal", "Nairobi", "Oslo", "Porto", "Quito", "Reykjavík", "São Paulo", "Tbilisi", "Utrecht", "Valparaíso", "Wellington", "Xi'an", "Yokohama", "Zürich" };

const Field = enum(usize) { id, name, city, joined, orders, balance, active };

/// A million rows, computed on demand.
const People = struct {
    count: usize = 1_000_000,

    fn mix(row: usize, salt: u64) u64 {
        var z: u64 = @as(u64, row) *% 0x9E3779B97F4A7C15 +% salt;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    pub fn rowCount(self: *People) usize {
        return self.count;
    }

    pub fn cell(_: *People, row: usize, field: usize, scratch: []u8) lt.CellValue {
        const h = mix(row, field);
        return switch (@as(Field, @enumFromInt(field))) {
            .id => .{ .int = @intCast(row + 1) },
            .name => .{ .text = std.fmt.bufPrint(scratch, "{s} {s}", .{
                first_names[h % first_names.len],
                last_names[(h >> 16) % last_names.len],
            }) catch "" },
            .city => .{ .text = cities[h % cities.len] },
            .joined => .{ .text = std.fmt.bufPrint(scratch, "{d}-{d:0>2}-{d:0>2}", .{
                2000 + h % 27,
                1 + (h >> 8) % 12,
                1 + (h >> 16) % 28,
            }) catch "" },
            .orders => .{ .int = @intCast(h % 500) },
            .balance => .{ .float = @as(f64, @floatFromInt(@as(i64, @intCast(h % 2_000_000)) - 500_000)) / 100 },
            .active => .{ .boolean = h % 3 != 0 },
        };
    }
};

const App = struct {
    ui: *lt.Ui = undefined,
    grid: *lt.DataGrid = undefined,
    status: *lt.Label = undefined,
    people: People = .{},
    status_buf: [256]u8 = undefined,

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.status_buf, fmt, args) catch return;
        self.status.setText(s) catch {};
    }

    fn describe(self: *App) void {
        const g = self.grid;
        var sort_buf: [96]u8 = undefined;
        var sort_text: []const u8 = "unsorted";
        if (g.sortKeys().len > 0) {
            var w: std.Io.Writer = .fixed(&sort_buf);
            for (g.sortKeys(), 0..) |k, i| {
                const col = g.columnOfField(k.field) orelse continue;
                w.print("{s}{s} {s}", .{ if (i > 0) ", " else "sorted by ", g.columns.items[col].title, if (k.direction == .ascending) "↑" else "↓" }) catch break;
            }
            sort_text = w.buffered();
        }
        if (g.currentCell()) |c| {
            var cell_buf: [512]u8 = undefined;
            self.setStatus("{d} rows, {s} · row {d}, {s}: {s}", .{
                g.rowCount(),
                sort_text,
                c.row + 1,
                g.columns.items[c.col].title,
                g.cellText(c.row, c.col, &cell_buf),
            });
        } else {
            self.setStatus("{d} rows, {s}", .{ g.rowCount(), sort_text });
        }
    }

    fn onSort(self: *App, _: *lt.DataGrid) void {
        self.describe();
    }
    fn onCurrent(self: *App, _: *lt.DataGrid) void {
        self.describe();
    }
    fn onColumns(self: *App, _: *lt.DataGrid) void {
        self.describe();
    }
    fn onActivate(self: *App, g: *lt.DataGrid) void {
        const c = g.currentCell() orelse return;
        var buf: [512]u8 = undefined;
        self.setStatus("Opened row {d}: {s}", .{ c.row + 1, g.cellText(c.row, 1, &buf) });
    }
    fn onRows(self: *App, cb: *lt.ComboBox) void {
        self.people.count = switch (cb.selectedIndex() orelse 2) {
            0 => 1_000,
            1 => 100_000,
            2 => 1_000_000,
            else => 5_000_000,
        };
        self.grid.dataChanged();
        self.describe();
    }
    fn onTheme(self: *App, cb: *lt.ComboBox) void {
        self.ui.setThemeMode(switch (cb.selectedIndex() orelse 0) {
            0 => .system,
            1 => .light,
            else => .dark,
        });
    }
    fn onClearSort(self: *App, _: *lt.Button) void {
        self.grid.clearSort();
        self.describe();
    }
    fn onFit(self: *App, _: *lt.Button) void {
        for (0..self.grid.columnCount()) |i| self.grid.autofit(i);
        self.describe();
    }
};

fn build(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    app.status = try lt.Label.create(gpa, .{ .text = "", .variant = .muted, .ellipsis = true, .layout = .{ .row = 3 } });
    app.grid = try lt.DataGrid.create(gpa, .{
        .source = .of(People, &app.people),
        .columns = &.{
            .{ .title = "#", .field = @intFromEnum(Field.id), .width = 90, .format = .{ .grouping = true } },
            .{ .title = "Name", .field = @intFromEnum(Field.name), .width = 180 },
            .{ .title = "City", .field = @intFromEnum(Field.city), .width = 140 },
            .{ .title = "Joined", .field = @intFromEnum(Field.joined), .width = 110 },
            .{ .title = "Orders", .field = @intFromEnum(Field.orders), .width = 90 },
            .{ .title = "Balance", .field = @intFromEnum(Field.balance), .width = 130, .format = .{ .decimals = 2, .grouping = true } },
            .{ .title = "Active", .field = @intFromEnum(Field.active), .width = 80, .format = .{ .true_text = "✓", .false_text = "" } },
        },
        .on_sort = .of(App, app, App.onSort),
        .on_current_change = .of(App, app, App.onCurrent),
        .on_columns_changed = .of(App, app, App.onColumns),
        .on_activate = .of(App, app, App.onActivate),
        .layout = .{ .row = 2 },
    });

    const rows = try lt.ComboBox.create(gpa, .{
        .items = &.{ "1 000 rows", "100 000 rows", "1 000 000 rows", "5 000 000 rows" },
        .selected = 2,
        .on_change = .of(App, app, App.onRows),
        .layout = .{ .width = 180 },
    });
    const theme = try lt.ComboBox.create(gpa, .{
        .items = &.{ "System theme", "Light", "Dark" },
        .selected = 0,
        .on_change = .of(App, app, App.onTheme),
        .layout = .{ .width = 160 },
    });
    const clear = try lt.Button.create(gpa, .{ .text = "&Clear sort", .on_click = .of(App, app, App.onClearSort) });
    const fit = try lt.Button.create(gpa, .{ .text = "&Fit columns", .on_click = .of(App, app, App.onFit) });
    const bar = try lt.Stack.create(gpa, .{
        .axis = .horizontal,
        .spacing = 8,
        .layout = .{ .row = 1 },
        .children = &.{ rows.widget(), theme.widget(), clear.widget(), fit.widget() },
    });

    const root = try lt.Grid.create(gpa, .{
        .rows = &.{ .auto, .auto, .fill, .auto },
        .row_spacing = 12,
        .layout = .{ .padding = .all(20) },
        .children = &.{
            (try lt.Label.create(gpa, .{ .text = "A million rows", .variant = .subtitle })).widget(),
            bar.widget(),
            app.grid.widget(),
            app.status.widget(),
        },
    });
    return root.widget();
}

pub fn main() !void {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var platform: lt.Platform = undefined;
    try platform.init(gpa, .{});
    defer platform.deinit();

    var app: App = .{};
    app.ui = try lt.Ui.create(gpa, &platform, .{ .window = .{
        .title = "lattice · grid",
        .width = 980,
        .height = 680,
        .min_width = 560,
        .min_height = 360,
    } });
    defer app.ui.destroy();

    app.ui.setRoot(try build(gpa, &app));
    app.describe();
    app.ui.setFocus(app.grid.widget());
    app.ui.show();
    platform.run();
}
