//! Shared UI helpers for the SQLite ledger examples: the DataGrid `DataSource` adapter,
//! column configuration, "Edit Budgets..." modal dialog, and CLI database path helper.

const std = @import("std");
const lt = @import("lattice");
const db = @import("db.zig");

pub const Field = enum(usize) { date, time, payee, category, account, amount, cleared };

/// Adapts `db.Store` to `lt.DataGrid` with immediate SQLite persistence on inline edits.
pub const GridSource = struct {
    store: *db.Store,
    on_mutated: lt.Callback(i64) = .none,
    on_error: lt.Callback([]const u8) = .none,

    pub fn rowCount(self: *GridSource) usize {
        return self.store.rows.items.len;
    }

    pub fn cell(self: *GridSource, row: usize, field: usize, _: []u8) lt.CellValue {
        if (row >= self.store.rows.items.len) return .none;
        const r = &self.store.rows.items[row];
        return switch (@as(Field, @fromBackingInt(@intCast(field)))) {
            .date => .{ .date = r.date },
            .time => .{ .time = r.time },
            .payee => .{ .text = r.payee },
            .category => .{ .text = r.category_name },
            .account => .{ .text = r.account_name },
            .amount => .{ .float = @as(f64, @floatFromInt(r.amount_cents)) / 100.0 },
            .cleared => .{ .boolean = r.cleared },
        };
    }

    pub fn setCell(self: *GridSource, row: usize, field: usize, value: lt.CellValue) bool {
        if (row >= self.store.rows.items.len) return false;
        const r = &self.store.rows.items[row];
        var in: db.TransactionInput = .{
            .date = r.date,
            .time = r.time,
            .account_id = r.account_id,
            .category_id = r.category_id,
            .payee = r.payee,
            .amount_cents = r.amount_cents,
            .cleared = r.cleared,
            // Rows do not carry notes; read them so the UPDATE keeps them.
            .notes = self.store.notesFor(r.id) catch {
                self.on_error.call(self.store.lastError());
                return false;
            },
        };
        switch (@as(Field, @fromBackingInt(@intCast(field)))) {
            .date => in.date = if (value == .date) value.date else return false,
            .time => in.time = if (value == .time) value.time else return false,
            .payee => {
                if (value != .text) return false;
                const trimmed = std.mem.trim(u8, value.text, &std.ascii.whitespace);
                if (trimmed.len == 0) return false;
                in.payee = trimmed;
            },
            .category => {
                if (value != .text) return false;
                in.category_id = self.store.findCategoryByName(value.text) orelse return false;
            },
            .account => {
                if (value != .text) return false;
                in.account_id = self.store.findAccountByName(value.text) orelse return false;
            },
            .amount => {
                const f: f64 = switch (value) {
                    .float => |x| x,
                    .int => |i| @floatFromInt(i),
                    else => return false,
                };
                in.amount_cents = @intFromFloat(@round(f * 100.0));
            },
            .cleared => in.cleared = if (value == .boolean) value.boolean else return false,
        }
        const tx_id = r.id;
        self.store.updateTransaction(tx_id, in) catch {
            self.on_error.call(self.store.lastError());
            return false;
        };
        self.on_mutated.call(tx_id);
        return true;
    }
};

pub fn makeColumns(store: *const db.Store) [7]lt.Column {
    return .{
        .{ .title = "Date", .field = @backingInt(Field.date), .width = 112, .editor = .date },
        .{ .title = "Time", .field = @backingInt(Field.time), .width = 76, .time_step = 5 },
        .{ .title = "Payee", .field = @backingInt(Field.payee), .width = 210 },
        .{ .title = "Category", .field = @backingInt(Field.category), .width = 128, .editor = .choice, .choices = store.category_names.items },
        .{ .title = "Account", .field = @backingInt(Field.account), .width = 116, .editor = .choice, .choices = store.account_names.items },
        .{ .title = "Amount", .field = @backingInt(Field.amount), .width = 110, .format = .{ .decimals = 2, .grouping = true } },
        .{ .title = "Cleared", .field = @backingInt(Field.cleared), .width = 72 },
    };
}

/// Refreshes the choice slices on the Category and Account grid columns after `store.reload`.
pub fn syncGridChoices(grid: *lt.DataGrid, store: *const db.Store) void {
    if (grid.columnOfField(@backingInt(Field.category))) |ci| {
        grid.column(ci).choices = store.category_names.items;
    }
    if (grid.columnOfField(@backingInt(Field.account))) |ci| {
        grid.column(ci).choices = store.account_names.items;
    }
}

/// Returns the first CLI argument if given, otherwise `"ledger.db"`.
pub fn initialDbPath(gpa: std.mem.Allocator, init: std.process.Init) ![]u8 {
    var it = try init.minimal.args.iterateAllocator(gpa);
    defer it.deinit();
    _ = it.next(); // executable name
    if (it.next()) |arg| {
        if (arg.len > 0) return gpa.dupe(u8, arg);
    }
    return gpa.dupe(u8, "ledger.db");
}

/// Opens the shared "Edit Monthly Budgets" modal dialog for all expense categories.
pub const BudgetDialog = struct {
    pub const State = struct {
        gpa: std.mem.Allocator,
        store: *db.Store,
        on_saved: lt.Callback(void),
        on_error: lt.Callback([]const u8),
        ids: std.ArrayList(i64) = .empty,
        boxes: std.ArrayList(*lt.NumberBox) = .empty,

        fn deinit(self: *State) void {
            self.ids.deinit(self.gpa);
            self.boxes.deinit(self.gpa);
            self.gpa.destroy(self);
        }

        fn onResult(self: *State, dlg: *lt.Dialog) void {
            defer self.deinit();
            if (dlg.result != lt.Dialog.ok) return;
            for (self.ids.items, self.boxes.items) |cat_id, nb| {
                const cents: i64 = @intFromFloat(@round(@max(0.0, nb.value) * 100.0));
                self.store.updateCategoryBudget(cat_id, cents) catch {
                    self.on_error.call(self.store.lastError());
                    return;
                };
            }
            self.on_saved.call({});
        }
    };

    pub fn show(
        gpa: std.mem.Allocator,
        ui: *lt.Ui,
        store: *db.Store,
        on_saved: lt.Callback(void),
        on_error: lt.Callback([]const u8),
    ) !void {
        const st = try gpa.create(State);
        st.* = .{ .gpa = gpa, .store = store, .on_saved = on_saved, .on_error = on_error };
        errdefer st.deinit();

        var rows_list: std.ArrayList(*lt.Widget) = .empty;
        defer rows_list.deinit(gpa);
        const intro = try lt.Label.create(gpa, .{
            .text = "Set monthly spending targets (0 = no budget limit).",
            .variant = .muted,
            .wrap = true,
        });
        try rows_list.append(gpa, intro.widget());

        for (store.categories.items) |cat| {
            if (cat.is_income) continue;
            const lbl = try lt.Label.create(gpa, .{ .text = cat.name, .layout = .{ .align_y = .center } });
            const nb = try lt.NumberBox.create(gpa, .{
                .value = @as(f64, @floatFromInt(cat.monthly_budget_cents)) / 100.0,
                .min = 0,
                .max = 1_000_000,
                .step = 25,
                .decimals = 2,
                .layout = .{ .col = 1, .width = 140, .align_x = .end },
            });
            try st.ids.append(gpa, cat.id);
            try st.boxes.append(gpa, nb);
            const row = try lt.Grid.create(gpa, .{
                .columns = &.{ .fill, .{ .fixed = 150 } },
                .column_spacing = 12,
                .children = &.{ lbl.widget(), nb.widget() },
            });
            try rows_list.append(gpa, row.widget());
        }

        const form = try lt.Stack.create(gpa, .{ .spacing = 8, .children = rows_list.items });
        const scroll = try lt.ScrollView.create(gpa, .{
            .content = form.widget(),
            .layout = .{ .max_height = 360 },
        });
        _ = try lt.Dialog.show(gpa, ui, .{
            .title = "Monthly Category Budgets",
            .content = scroll.widget(),
            .width = 400,
            .buttons = &.{
                .{ .text = "&Save Budgets", .result = lt.Dialog.ok, .default = true },
                .{ .text = "Cancel", .result = lt.Dialog.cancel, .cancel = true },
            },
            .on_result = .of(State, st, State.onResult),
        });
    }
};

/// Watches for external SQLite commits (from another running app/connection) by combining
/// `Platform.watchDirectory` (instant folder notification) with a 500 ms fallback timer
/// (for Windows NTFS WAL appends that don't always trigger directory change notifications).
/// Only fires `on_external_change` when `Store.hasExternalChange()` (`PRAGMA data_version`)
/// reports a commit from another connection.
pub const DbWatcher = struct {
    base: lt.Widget,
    platform: *lt.Platform,
    store: *db.Store,
    on_external_change: lt.Callback(void),
    dir_watch: ?*lt.DirWatch = null,
    timer_id: usize = 0,

    const poll_ms: u32 = 500;

    const vtable: lt.core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .event = event,
    };

    pub fn create(
        gpa: std.mem.Allocator,
        platform: *lt.Platform,
        store: *db.Store,
        on_external_change: lt.Callback(void),
    ) !*DbWatcher {
        const self = try gpa.create(DbWatcher);
        self.* = .{
            .base = .init(&vtable, gpa, .{}),
            .platform = platform,
            .store = store,
            .on_external_change = on_external_change,
        };
        self.base.flags.hit_test = false;
        self.base.flags.visible = false;
        return self;
    }

    pub fn widget(self: *DbWatcher) *lt.Widget {
        return &self.base;
    }

    /// Starts (or restarts) watching the current `store.path` directory and the fallback timer.
    /// Call after the widget is in the UI tree and whenever the database file changes.
    pub fn watchCurrent(self: *DbWatcher) void {
        if (self.dir_watch) |w| {
            w.destroy();
            self.dir_watch = null;
        }
        if (self.store.path.len > 0 and !std.mem.eql(u8, self.store.path, ":memory:")) {
            const dir = std.fs.path.dirname(self.store.path) orelse ".";
            self.dir_watch = self.platform.watchDirectory(dir, .{ .debounce_ms = 120 }, .of(DbWatcher, self, onDirChanged)) catch null;
        }
        if (self.timer_id == 0) if (self.base.ui) |ui| {
            self.timer_id = ui.startTimer(&self.base, poll_ms);
        };
    }

    fn onDirChanged(self: *DbWatcher) void {
        self.check();
    }

    fn check(self: *DbWatcher) void {
        if (self.store.hasExternalChange()) {
            self.on_external_change.call({});
        }
    }

    fn destroy(w: *lt.Widget) void {
        const self = w.as(DbWatcher);
        if (self.dir_watch) |dw| {
            dw.destroy();
            self.dir_watch = null;
        }
        if (self.timer_id != 0) {
            if (w.ui) |ui| ui.stopTimer(self.timer_id);
            self.timer_id = 0;
        }
        w.gpa.destroy(self);
    }

    fn measure(_: *lt.Widget, _: *lt.Ui, _: lt.Size) lt.Size {
        return .{};
    }

    fn event(w: *lt.Widget, _: *lt.core.EventContext, e: lt.core.Event) void {
        const self = w.as(DbWatcher);
        switch (e) {
            .timer => |id| if (id == self.timer_id) self.check(),
            else => {},
        }
    }
};

/// Calls `on_fire` once, `delay_ms` after the last `trigger`: for reloading after typing
/// stops instead of on every keystroke. An invisible widget, because timers are delivered
/// to widgets; put it in the UI tree.
pub const Debounce = struct {
    base: lt.Widget,
    delay_ms: u32,
    on_fire: lt.Callback(void),
    timer_id: usize = 0,

    const vtable: lt.core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .event = event,
    };

    pub fn create(gpa: std.mem.Allocator, delay_ms: u32, on_fire: lt.Callback(void)) !*Debounce {
        const self = try gpa.create(Debounce);
        self.* = .{ .base = .init(&vtable, gpa, .{}), .delay_ms = delay_ms, .on_fire = on_fire };
        self.base.flags.hit_test = false;
        self.base.flags.visible = false;
        return self;
    }

    pub fn widget(self: *Debounce) *lt.Widget {
        return &self.base;
    }

    /// (Re)starts the delay.
    pub fn trigger(self: *Debounce) void {
        self.cancel();
        if (self.base.ui) |ui| self.timer_id = ui.startTimer(&self.base, self.delay_ms);
        // Not in a UI yet: nothing would ever fire the timer, so fire now.
        if (self.timer_id == 0) self.on_fire.call({});
    }

    /// Drops a pending call, e.g. when a reload happens for another reason anyway.
    pub fn cancel(self: *Debounce) void {
        if (self.timer_id == 0) return;
        if (self.base.ui) |ui| ui.stopTimer(self.timer_id);
        self.timer_id = 0;
    }

    pub fn pending(self: *const Debounce) bool {
        return self.timer_id != 0;
    }

    fn destroy(w: *lt.Widget) void {
        const self = w.as(Debounce);
        self.cancel();
        w.gpa.destroy(self);
    }

    fn measure(_: *lt.Widget, _: *lt.Ui, _: lt.Size) lt.Size {
        return .{};
    }

    fn event(w: *lt.Widget, _: *lt.core.EventContext, e: lt.core.Event) void {
        const self = w.as(Debounce);
        switch (e) {
            .timer => |id| if (id == self.timer_id) {
                self.cancel(); // timers repeat; this one fires once
                self.on_fire.call({});
            },
            else => {},
        }
    }
};
