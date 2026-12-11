//! Milestones 5 and 6: the DataGrid over a million generated rows. Nothing is stored but
//! your edits: every other cell is computed from its row number when it scrolls into view.
//!
//! Columns: click a header to sort (Shift+click adds a column), drag an edge to resize
//! (double-click to fit), drag a header to move it. Cells: click, Shift+click, Ctrl+click
//! or drag to select; Ctrl+C / Ctrl+V copy and paste tab-separated text (spreadsheets
//! understand it). F2, Enter, a double click or typing edits; Enter or Tab commits, Escape
//! cancels. City picks from a list, Joined from a calendar (Alt+Down), Starts from a list of
//! times; Active is a check box (Space toggles). Group by a column
//! and freeze the first columns from the toolbar.
//!
//! Sorting and grouping read the whole column, so build with -Doptimize=ReleaseFast for
//! snappy work on 5 million rows.

const std = @import("std");
const lt = @import("lattice");

const first_names = [_][]const u8{ "Ada", "Ben", "Chloe", "Dmitri", "Elif", "Farah", "Gus", "Hana", "Ivo", "Jun", "Kofi", "Lena", "Mateo", "Nia", "Oskar", "Priya", "Quinn", "Rosa", "Sven", "Tariq", "Uma", "Vera", "Wen", "Ximena", "Yusuf", "Zoe" };
const last_names = [_][]const u8{ "Abara", "Berg", "Castillo", "Dube", "Eriksen", "Fontaine", "Gupta", "Haddad", "Ito", "Jansen", "Kowalski", "Lindqvist", "Moreau", "Nakamura", "Okafor", "Petrov", "Quispe", "Rossi", "Silva", "Tanaka", "Uysal", "Varga", "Weber", "Xu", "Yilmaz", "Zulu" };
const cities = [_][]const u8{ "Amsterdam", "Bogotá", "Cape Town", "Dublin", "Edmonton", "Florence", "Gdańsk", "Hanoi", "Istanbul", "Johannesburg", "Kyoto", "Lagos", "Montréal", "Nairobi", "Oslo", "Porto", "Quito", "Reykjavík", "São Paulo", "Tbilisi", "Utrecht", "Valparaíso", "Wellington", "Xi'an", "Yokohama", "Zürich" };

const Field = enum(usize) { id, name, city, joined, starts, orders, balance, active };

/// A million rows, computed on demand, with edits kept in a map on top.
const People = struct {
    gpa: std.mem.Allocator,
    count: usize = 1_000_000,
    edits: std.AutoHashMapUnmanaged(u64, Stored) = .empty,

    const Stored = union(enum) { none, text: []u8, int: i64, float: f64, boolean: bool, date: lt.Date, time: lt.Time };

    fn deinit(self: *People) void {
        var it = self.edits.valueIterator();
        while (it.next()) |v| if (v.* == .text) self.gpa.free(v.text);
        self.edits.deinit(self.gpa);
    }

    fn key(row: usize, field: usize) u64 {
        return @as(u64, row) << 8 | field;
    }

    fn mix(row: usize, salt: u64) u64 {
        var z: u64 = @as(u64, row) *% 0x9E3779B97F4A7C15 +% salt;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    pub fn rowCount(self: *People) usize {
        return self.count;
    }

    pub fn cell(self: *People, row: usize, field: usize, scratch: []u8) lt.CellValue {
        if (self.edits.count() > 0) if (self.edits.get(key(row, field))) |v| return switch (v) {
            .none => .none,
            .text => |s| .{ .text = s },
            .int => |i| .{ .int = i },
            .float => |f| .{ .float = f },
            .boolean => |b| .{ .boolean = b },
            .date => |x| .{ .date = x },
            .time => |x| .{ .time = x },
        };
        const h = mix(row, field);
        return switch (@as(Field, @fromBackingInt(@intCast(field)))) {
            .id => .{ .int = @intCast(row + 1) },
            .name => .{ .text = std.fmt.bufPrint(scratch, "{s} {s}", .{
                first_names[h % first_names.len],
                last_names[(h >> 16) % last_names.len],
            }) catch "" },
            .city => .{ .text = cities[h % cities.len] },
            // A day between 2000-01-01 and the end of 2026.
            .joined => .{ .date = lt.Date.fromDays(10957 + @as(i64, @intCast(h % 9862))) },
            // Shifts start on the quarter hour between 06:00 and 21:45.
            .starts => .{ .time = lt.Time.fromMinutes(6 * 60 + 15 * @as(i64, @intCast(h % 64))) },
            .orders => .{ .int = @intCast(h % 500) },
            .balance => .{ .float = @as(f64, @floatFromInt(@as(i64, @intCast(h % 2_000_000)) - 500_000)) / 100 },
            .active => .{ .boolean = h % 3 != 0 },
        };
    }

    pub fn setCell(self: *People, row: usize, field: usize, value: lt.CellValue) bool {
        const stored: Stored = switch (@as(Field, @fromBackingInt(@intCast(field)))) {
            .id => return false,
            .joined => switch (value) {
                .date => |x| .{ .date = x },
                .none => .none,
                else => return false,
            },
            .starts => if (value == .time) .{ .time = value.time } else return false,
            .name => switch (value) {
                .text => |s| .{ .text = self.gpa.dupe(u8, s) catch return false },
                .none => .none,
                else => return false,
            },
            .city => blk: {
                const s = if (value == .text) value.text else return false;
                for (cities) |c| if (std.mem.eql(u8, c, s)) break :blk .{ .text = self.gpa.dupe(u8, s) catch return false };
                return false;
            },
            .orders => switch (value) {
                .int => |i| if (i < 0) return false else .{ .int = i },
                .none => .none,
                else => return false,
            },
            .balance => switch (value) {
                .float => |f| .{ .float = f },
                .none => .none,
                else => return false,
            },
            .active => if (value == .boolean) .{ .boolean = value.boolean } else return false,
        };
        const gop = self.edits.getOrPut(self.gpa, key(row, field)) catch {
            if (stored == .text) self.gpa.free(stored.text);
            return false;
        };
        if (gop.found_existing and gop.value_ptr.* == .text) self.gpa.free(gop.value_ptr.text);
        gop.value_ptr.* = stored;
        return true;
    }
};

const App = struct {
    ui: *lt.Ui = undefined,
    grid: *lt.DataGrid = undefined,
    status: *lt.Label = undefined,
    people: People,
    status_buf: [320]u8 = undefined,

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
        var sel_buf: [64]u8 = undefined;
        const sel_text: []const u8 = if (g.selection.bounds()) |b| (if (g.selection.isSingleCell()) "" else std.fmt.bufPrint(&sel_buf, " · {d} × {d} selected", .{ b.rows(), b.cols() }) catch "") else "";
        const edits = self.people.edits.count();
        if (g.currentCell()) |c| {
            var cell_buf: [512]u8 = undefined;
            if (g.groupAt(c.row)) |grp| {
                self.setStatus("{d} rows, {s}{s} · group of {d} rows · {d} edits", .{ self.people.count, sort_text, sel_text, grp.count, edits });
            } else {
                self.setStatus("{d} rows, {s}{s} · {s}: {s} · {d} edits", .{
                    self.people.count,
                    sort_text,
                    sel_text,
                    g.columns.items[c.col].title,
                    g.cellText(c.row, c.col, &cell_buf),
                    edits,
                });
            }
        } else {
            self.setStatus("{d} rows, {s} · {d} edits", .{ self.people.count, sort_text, edits });
        }
    }

    fn onGridChange(self: *App, _: *lt.DataGrid) void {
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
    fn onGroup(self: *App, cb: *lt.ComboBox) void {
        self.grid.setGroupBy(switch (cb.selectedIndex() orelse 0) {
            0 => null,
            1 => @backingInt(Field.city),
            2 => @backingInt(Field.active),
            else => @backingInt(Field.orders),
        });
        self.describe();
    }
    fn onFreeze(self: *App, cb: *lt.CheckBox) void {
        self.grid.setFrozen(0, if (cb.state == .checked) 2 else 0);
    }
    fn onCenter(self: *App, cb: *lt.CheckBox) void {
        self.grid.setScrollMode(if (cb.state == .checked) .center else .edge);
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
    const changed: lt.Callback(*lt.DataGrid) = .of(App, app, App.onGridChange);
    app.grid = try lt.DataGrid.create(gpa, .{
        .source = .of(People, &app.people),
        .columns = &.{
            .{ .title = "#", .field = @backingInt(Field.id), .width = 90, .format = .{ .grouping = true }, .editor = .none },
            .{ .title = "Name", .field = @backingInt(Field.name), .width = 180 },
            .{ .title = "City", .field = @backingInt(Field.city), .width = 140, .editor = .choice, .choices = &cities },
            .{ .title = "Joined", .field = @backingInt(Field.joined), .width = 140, .editor = .date },
            .{ .title = "Starts", .field = @backingInt(Field.starts), .width = 90, .time_step = 15 },
            .{ .title = "Orders", .field = @backingInt(Field.orders), .width = 90 },
            .{ .title = "Balance", .field = @backingInt(Field.balance), .width = 130, .format = .{ .decimals = 2, .grouping = true } },
            .{ .title = "Active", .field = @backingInt(Field.active), .width = 80 },
        },
        .on_sort = changed,
        .on_current_change = changed,
        .on_selection_change = changed,
        .on_columns_changed = changed,
        .on_cells_changed = changed,
        .on_activate = .of(App, app, App.onActivate),
        .layout = .{ .row = 2 },
    });

    const rows = try lt.ComboBox.create(gpa, .{
        .items = &.{ "1 000 rows", "100 000 rows", "1 000 000 rows", "5 000 000 rows" },
        .selected = 2,
        .on_change = .of(App, app, App.onRows),
        .layout = .{ .width = 170 },
    });
    const group = try lt.ComboBox.create(gpa, .{
        .items = &.{ "No grouping", "Group by City", "Group by Active", "Group by Orders" },
        .selected = 0,
        .on_change = .of(App, app, App.onGroup),
        .layout = .{ .width = 170 },
    });
    const theme = try lt.ComboBox.create(gpa, .{
        .items = &.{ "System theme", "Light", "Dark" },
        .selected = 0,
        .on_change = .of(App, app, App.onTheme),
        .layout = .{ .width = 150 },
    });
    const freeze = try lt.CheckBox.create(gpa, .{ .text = "F&reeze # and Name", .on_change = .of(App, app, App.onFreeze), .layout = .{ .align_y = .center } });
    const center = try lt.CheckBox.create(gpa, .{ .text = "C&enter row", .on_change = .of(App, app, App.onCenter), .layout = .{ .align_y = .center } });
    const clear = try lt.Button.create(gpa, .{ .text = "&Clear sort", .on_click = .of(App, app, App.onClearSort) });
    const fit = try lt.Button.create(gpa, .{ .text = "&Fit columns", .on_click = .of(App, app, App.onFit) });
    const bar = try lt.Stack.create(gpa, .{
        .axis = .horizontal,
        .spacing = 8,
        .layout = .{ .row = 1 },
        .children = &.{ rows.widget(), group.widget(), theme.widget(), clear.widget(), fit.widget(), freeze.widget(), center.widget() },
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

pub fn main(init: std.process.Init) !void {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var platform: lt.Platform = undefined;
    try platform.init(gpa, init.io, .{});
    defer platform.deinit();

    var app: App = .{ .people = .{ .gpa = gpa } };
    defer app.people.deinit();
    app.ui = try lt.Ui.create(gpa, &platform, .{ .window = .{
        .title = "lattice · grid",
        .width = 1100,
        .height = 700,
        .min_width = 600,
        .min_height = 360,
    } });
    defer app.ui.destroy();

    app.ui.setRoot(try build(gpa, &app));
    app.grid.setCurrent(.{ .row = 0, .col = 1 });
    app.describe();
    app.ui.setFocus(app.grid.widget());
    app.ui.show();
    platform.run();
}
