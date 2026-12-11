//! SQLite Personal Expense & Budget Ledger — Layout 1: DataGrid + Side Inspector.
//!
//! Stores accounts, categories (with monthly budgets), and transactions in a relational
//! SQLite database (`ledger.db` by default, or pass a path on the command line).
//!
//! - Inline edits in the DataGrid (date, time, payee, category, account, amount, cleared)
//!   persist immediately to SQLite.
//! - The right-hand Inspector edits all fields including multiline notes with explicit
//!   Save / Revert (and "+ New") controls so multi-field edits are atomic.
//! - Filter bar queries SQLite directly by search text, account, category, date range, and
//!   uncleared status, and updates SQL aggregate totals and category budget progress live.

const std = @import("std");
const lt = @import("lattice");
const ledger = @import("ledger");

const App = struct {
    gpa: std.mem.Allocator,
    platform: *lt.Platform,
    ui: *lt.Ui = undefined,
    store: ledger.Store,
    source: ledger.GridSource = undefined,

    // Filter controls
    search_box: *lt.TextBox = undefined,
    filter_account: *lt.ComboBox = undefined,
    filter_category: *lt.ComboBox = undefined,
    filter_from: *lt.DatePicker = undefined,
    filter_to: *lt.DatePicker = undefined,
    filter_uncleared: *lt.CheckBox = undefined,
    group_combo: *lt.ComboBox = undefined,

    // Main grid & context menu
    grid: *lt.DataGrid = undefined,
    context: *lt.ContextMenu = undefined,
    watcher: *ledger.DbWatcher = undefined,
    /// Reloads shortly after typing in the search box stops, not on every keystroke.
    search_delay: *ledger.Debounce = undefined,
    /// Runs filter and search reloads in the background (edits reload synchronously).
    loader: *ledger.RowLoader = undefined,

    // Side Inspector controls
    insp_heading: *lt.Label = undefined,
    insp_state: *lt.Label = undefined,
    insp_payee: *lt.TextBox = undefined,
    insp_date: *lt.DatePicker = undefined,
    insp_time: *lt.TimePicker = undefined,
    insp_account: *lt.ComboBox = undefined,
    insp_category: *lt.ComboBox = undefined,
    insp_amount: *lt.NumberBox = undefined,
    insp_cleared: *lt.CheckBox = undefined,
    insp_notes: *lt.TextBox = undefined,
    insp_save: *lt.Button = undefined,
    insp_revert: *lt.Button = undefined,
    insp_delete: *lt.Button = undefined,
    budget_label: *lt.Label = undefined,
    budget_bar: *lt.ProgressBar = undefined,

    // Status bar labels
    status_left: *lt.Label = undefined,
    status_totals: *lt.Label = undefined,
    status_db: *lt.Label = undefined,

    // Editing state
    /// null while creating a brand-new transaction in the Inspector.
    editing_id: ?i64 = null,
    creating_new: bool = false,
    dirty: bool = false,
    loading_inspector: bool = false,
    rebuilding_combos: bool = false,

    left_buf: [256]u8 = undefined,
    totals_buf: [256]u8 = undefined,
    budget_buf: [160]u8 = undefined,

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.left_buf, fmt, args) catch return;
        self.status_left.setText(s) catch {};
    }

    fn showError(self: *App, msg: []const u8) void {
        self.setStatus("SQLite error: {s}", .{msg});
        _ = lt.Dialog.message(self.ui, .{
            .title = "Database Error",
            .text = msg,
            .buttons = .ok,
            .icon = .err,
        });
    }

    fn onSourceError(self: *App, msg: []const u8) void {
        self.showError(msg);
    }

    fn currentFilter(self: *const App) ledger.Filter {
        const acc_idx = self.filter_account.selectedIndex() orelse 0;
        const cat_idx = self.filter_category.selectedIndex() orelse 0;
        return .{
            .query = self.search_box.text(),
            .account_id = if (acc_idx > 0 and acc_idx - 1 < self.store.accounts.items.len) self.store.accounts.items[acc_idx - 1].id else null,
            .category_id = if (cat_idx > 0 and cat_idx - 1 < self.store.categories.items.len) self.store.categories.items[cat_idx - 1].id else null,
            .date_from = self.filter_from.date(),
            .date_to = self.filter_to.date(),
            .uncleared_only = self.filter_uncleared.isChecked(),
        };
    }

    fn selectedTx(self: *const App) ?*const ledger.Transaction {
        const c = self.grid.currentCell() orelse return null;
        const sr = self.grid.view.sourceRow(c.row) orelse return null;
        if (sr >= self.store.rows.items.len) return null;
        return &self.store.rows.items[sr];
    }

    fn refreshCombos(self: *App) void {
        self.rebuilding_combos = true;
        defer self.rebuilding_combos = false;

        // Preserve selected filter account/category ids across reload.
        const prev_fa = self.currentFilter().account_id;
        const prev_fc = self.currentFilter().category_id;

        var acc_filter: std.ArrayList([]const u8) = .empty;
        defer acc_filter.deinit(self.gpa);
        acc_filter.append(self.gpa, "All Accounts") catch return;
        for (self.store.account_names.items) |n| acc_filter.append(self.gpa, n) catch return;
        self.filter_account.setItems(acc_filter.items) catch {};
        self.filter_account.setSelected(if (prev_fa) |id| (if (self.store.accountIndex(id)) |i| i + 1 else 0) else 0);

        var cat_filter: std.ArrayList([]const u8) = .empty;
        defer cat_filter.deinit(self.gpa);
        cat_filter.append(self.gpa, "All Categories") catch return;
        for (self.store.category_names.items) |n| cat_filter.append(self.gpa, n) catch return;
        self.filter_category.setItems(cat_filter.items) catch {};
        self.filter_category.setSelected(if (prev_fc) |id| (if (self.store.categoryIndex(id)) |i| i + 1 else 0) else 0);

        self.insp_account.setItems(self.store.account_names.items) catch {};
        self.insp_category.setItems(self.store.category_names.items) catch {};
        ledger.syncGridChoices(self.grid, &self.store);
    }

    fn updateTotals(self: *App) void {
        var ibuf: [32]u8 = undefined;
        var ebuf: [32]u8 = undefined;
        var nbuf: [32]u8 = undefined;
        const s = self.store.summary;
        const txt = std.fmt.bufPrint(&self.totals_buf, "Income {s}  ·  Expenses {s}  ·  Net {s}", .{
            ledger.formatMoney(&ibuf, s.income_cents),
            ledger.formatMoney(&ebuf, s.expense_cents),
            ledger.formatMoney(&nbuf, s.net_cents),
        }) catch return;
        self.status_totals.setText(txt) catch {};
        self.status_db.setText(self.store.path) catch {};
    }

    fn updateBudgetDisplay(self: *App) void {
        const ci = self.insp_category.selectedIndex() orelse {
            self.budget_label.setText("No category selected") catch {};
            self.budget_bar.setValue(0);
            return;
        };
        if (ci >= self.store.categories.items.len) return;
        const cat = &self.store.categories.items[ci];
        var sbuf: [32]u8 = undefined;
        var bbuf: [32]u8 = undefined;
        if (cat.is_income) {
            const msg = std.fmt.bufPrint(&self.budget_buf, "{s} (income): {s} this period", .{
                cat.name,
                ledger.formatMoney(&sbuf, cat.total_cents),
            }) catch return;
            self.budget_label.setText(msg) catch {};
            self.budget_bar.setValue(1.0);
        } else if (cat.monthly_budget_cents > 0) {
            const ratio: f32 = @min(1.0, @as(f32, @floatFromInt(cat.total_cents)) / @as(f32, @floatFromInt(cat.monthly_budget_cents)));
            const pct: u32 = @intFromFloat(@round((@as(f64, @floatFromInt(cat.total_cents)) / @as(f64, @floatFromInt(cat.monthly_budget_cents))) * 100.0));
            const msg = std.fmt.bufPrint(&self.budget_buf, "{s} budget: {s} / {s} ({d}%)", .{
                cat.name,
                ledger.formatMoney(&sbuf, cat.total_cents),
                ledger.formatMoney(&bbuf, cat.monthly_budget_cents),
                pct,
            }) catch return;
            self.budget_label.setText(msg) catch {};
            self.budget_bar.setValue(ratio);
        } else {
            const msg = std.fmt.bufPrint(&self.budget_buf, "{s}: {s} spent (no budget limit)", .{
                cat.name,
                ledger.formatMoney(&sbuf, cat.total_cents),
            }) catch return;
            self.budget_label.setText(msg) catch {};
            self.budget_bar.setValue(0);
        }
    }

    fn updateInspectorButtons(self: *App) void {
        const has_item = self.editing_id != null or self.creating_new;
        self.insp_save.base.setEnabled(has_item and (self.dirty or self.creating_new));
        self.insp_revert.base.setEnabled(has_item and self.dirty);
        self.insp_delete.base.setEnabled(self.editing_id != null);
        if (self.creating_new) {
            self.insp_heading.setText("New Transaction") catch {};
            self.insp_state.setText("Fill in details and press Save (Ctrl+S)") catch {};
        } else if (self.editing_id != null) {
            self.insp_heading.setText("Transaction Details") catch {};
            self.insp_state.setText(if (self.dirty) "Unsaved changes — press Save or Revert" else "Saved in SQLite") catch {};
        } else {
            self.insp_heading.setText("Transaction Details") catch {};
            self.insp_state.setText("Select a row or click + New") catch {};
        }
    }

    fn loadInspectorFromRow(self: *App, tx: ?*const ledger.Transaction) void {
        self.loading_inspector = true;
        defer self.loading_inspector = false;
        self.creating_new = false;
        self.dirty = false;

        if (tx) |r| {
            self.editing_id = r.id;
            self.insp_payee.setText(r.payee) catch {};
            self.insp_date.setDate(r.date);
            self.insp_time.setTime(r.time);
            self.insp_account.setSelected(self.store.accountIndex(r.account_id));
            self.insp_category.setSelected(self.store.categoryIndex(r.category_id));
            self.insp_amount.setValue(@as(f64, @floatFromInt(r.amount_cents)) / 100.0);
            self.insp_cleared.setChecked(r.cleared);
            self.insp_notes.setText(self.store.notesFor(r.id) catch "") catch {};
        } else {
            self.editing_id = null;
            self.insp_payee.setText("") catch {};
            self.insp_date.setDate(null);
            self.insp_time.setTime(null);
            self.insp_account.setSelected(null);
            self.insp_category.setSelected(null);
            self.insp_amount.setValue(0);
            self.insp_cleared.setChecked(false);
            self.insp_notes.setText("") catch {};
        }
        self.updateBudgetDisplay();
        self.updateInspectorButtons();
    }

    /// Reloads now, on the UI thread: after edits, opening a file, or an external change.
    fn reloadAndSync(self: *App, keep_id: ?i64) void {
        // This reload already uses the current filter and search text.
        self.search_delay.cancel();
        self.loader.cancel();
        self.store.reload(self.currentFilter()) catch {
            self.showError(self.store.lastError());
            return;
        };
        self.afterReload(keep_id);
    }

    /// Reloads for a filter or search change, in the background where the database
    /// allows it; the grid keeps its rows until the new ones arrive.
    fn requestReload(self: *App) void {
        if (!ledger.RowLoader.canLoad(self.store.path)) return self.reloadAndSync(if (self.selectedTx()) |t| t.id else null);
        self.search_delay.cancel();
        self.loader.request(self.store.path, self.currentFilter()) catch
            return self.reloadAndSync(if (self.selectedTx()) |t| t.id else null);
        self.setStatus("Searching...", .{});
    }

    /// The background rows are ready (UI thread).
    fn onRowsReady(self: *App) void {
        const keep = if (self.selectedTx()) |t| t.id else null;
        const took = self.loader.take(&self.store) catch return self.showError(self.loader.lastError());
        if (took) self.afterReload(keep);
    }

    /// Brings the grid, inspector, combos and totals up to date with freshly loaded rows.
    fn afterReload(self: *App, keep_id: ?i64) void {
        ledger.syncGridChoices(self.grid, &self.store);
        self.grid.dataChanged();

        if (self.store.rows.items.len > 0) {
            const target_src = if (keep_id) |id| (self.store.rowIndexById(id) orelse 0) else 0;
            const view_row = self.findViewRow(target_src) orelse 0;
            const col = if (self.grid.currentCell()) |c| c.col else 2;
            self.grid.setCurrent(.{ .row = view_row, .col = col });
            self.loadInspectorFromRow(&self.store.rows.items[target_src]);
        } else {
            self.grid.setCurrent(null);
            self.loadInspectorFromRow(null);
        }

        self.updateTotals();
        self.setStatus("{d} transactions ({d} uncleared)", .{ self.store.summary.count, self.store.summary.uncleared_count });
    }

    fn findViewRow(self: *const App, src_row: usize) ?usize {
        const n = self.grid.rowCount();
        for (0..n) |vr| {
            if (self.grid.view.sourceRow(vr)) |sr| if (sr == src_row) return vr;
        }
        return null;
    }

    // ------------------------------------------------------------ callbacks

    fn onGridMutated(self: *App, tx_id: i64) void {
        self.reloadAndSync(tx_id);
        self.setStatus("Updated transaction #{d} in SQLite", .{tx_id});
    }

    fn onExternalChange(self: *App, _: void) void {
        if (self.grid.isEditing()) return; // defer until inline edit finishes
        const keep_id = self.editing_id orelse (if (self.selectedTx()) |t| t.id else null);
        if (self.dirty or self.creating_new) {
            // Preserve the user's unsaved Inspector edits while refreshing grid & totals.
            self.store.reload(self.currentFilter()) catch return self.showError(self.store.lastError());
            ledger.syncGridChoices(self.grid, &self.store);
            self.grid.dataChanged();
            self.updateBudgetDisplay();
            self.updateTotals();
        } else {
            self.reloadAndSync(keep_id);
        }
        self.setStatus("Refreshed from external database change ({d} transactions)", .{self.store.summary.count});
    }

    fn onGridCurrentChange(self: *App, _: *lt.DataGrid) void {
        self.loadInspectorFromRow(self.selectedTx());
    }

    fn onFilterChanged(self: *App) void {
        if (self.rebuilding_combos) return;
        self.requestReload();
    }

    fn onSearchChange(self: *App, _: *lt.TextBox) void {
        if (self.rebuilding_combos) return;
        self.search_delay.trigger();
    }
    fn onSearchSettled(self: *App, _: void) void {
        self.onFilterChanged();
    }
    fn onFilterCombo(self: *App, _: *lt.ComboBox) void {
        self.onFilterChanged();
    }
    fn onFilterDate(self: *App, _: *lt.DatePicker) void {
        self.onFilterChanged();
    }
    fn onFilterCheck(self: *App, _: *lt.CheckBox) void {
        self.onFilterChanged();
    }

    fn onClearFilters(self: *App, _: *lt.Button) void {
        self.rebuilding_combos = true;
        self.search_box.setText("") catch {};
        self.filter_account.setSelected(0);
        self.filter_category.setSelected(0);
        self.filter_from.setDate(null);
        self.filter_to.setDate(null);
        self.filter_uncleared.setChecked(false);
        self.rebuilding_combos = false;
        self.requestReload();
    }

    fn onGroupCombo(self: *App, cb: *lt.ComboBox) void {
        self.setGroupByIndex(cb.selectedIndex() orelse 0);
    }

    fn setGroupByIndex(self: *App, idx: usize) void {
        self.grid.setGroupBy(switch (idx) {
            1 => @backingInt(ledger.Field.category),
            2 => @backingInt(ledger.Field.account),
            3 => @backingInt(ledger.Field.cleared),
            else => null,
        });
        if (self.group_combo.selectedIndex() != idx) self.group_combo.setSelected(idx);
    }

    fn markDirty(self: *App) void {
        if (self.loading_inspector) return;
        if (self.editing_id == null and !self.creating_new) {
            self.beginNewTransaction();
        }
        self.dirty = true;
        self.updateBudgetDisplay();
        self.updateInspectorButtons();
    }

    fn onInspText(self: *App, _: *lt.TextBox) void {
        self.markDirty();
    }
    fn onInspDate(self: *App, _: *lt.DatePicker) void {
        self.markDirty();
    }
    fn onInspTime(self: *App, _: *lt.TimePicker) void {
        self.markDirty();
    }
    fn onInspCombo(self: *App, _: *lt.ComboBox) void {
        self.markDirty();
    }
    fn onInspNumber(self: *App, _: *lt.NumberBox) void {
        self.markDirty();
    }
    fn onInspCheck(self: *App, _: *lt.CheckBox) void {
        self.markDirty();
    }

    fn beginNewTransaction(self: *App) void {
        self.loading_inspector = true;
        defer self.loading_inspector = false;
        self.editing_id = null;
        self.creating_new = true;
        self.dirty = true;
        const now = self.platform.now();
        self.insp_payee.setText("") catch {};
        self.insp_date.setDate(now.date);
        self.insp_time.setTime(now.time);
        if (self.store.accounts.items.len > 0) self.insp_account.setSelected(0);
        // Default to first expense category (e.g. Dining/Groceries).
        var default_cat: usize = 0;
        for (self.store.categories.items, 0..) |c, i| if (!c.is_income) {
            default_cat = i;
            break;
        };
        if (self.store.categories.items.len > 0) self.insp_category.setSelected(default_cat);
        self.insp_amount.setValue(-25.0);
        self.insp_cleared.setChecked(false);
        self.insp_notes.setText("") catch {};
        self.updateBudgetDisplay();
        self.updateInspectorButtons();
        self.ui.setFocus(self.insp_payee.widget());
    }

    fn saveInspector(self: *App) void {
        if (!self.creating_new and self.editing_id == null) return;
        self.insp_date.commitText();
        self.insp_time.commitText();
        const ai = self.insp_account.selectedIndex() orelse return self.showError("Choose an account");
        const ci = self.insp_category.selectedIndex() orelse return self.showError("Choose a category");
        if (ai >= self.store.accounts.items.len or ci >= self.store.categories.items.len) return;
        const d = self.insp_date.date() orelse self.platform.now().date;
        const t = self.insp_time.time() orelse self.platform.now().time;
        const in: ledger.TransactionInput = .{
            .date = d,
            .time = t,
            .account_id = self.store.accounts.items[ai].id,
            .category_id = self.store.categories.items[ci].id,
            .payee = self.insp_payee.text(),
            .amount_cents = @intFromFloat(@round(self.insp_amount.value * 100.0)),
            .cleared = self.insp_cleared.isChecked(),
            .notes = self.insp_notes.text(),
        };
        if (self.creating_new) {
            const new_id = self.store.insertTransaction(in) catch return self.showError(self.store.lastError());
            self.reloadAndSync(new_id);
            self.setStatus("Inserted transaction #{d}", .{new_id});
        } else if (self.editing_id) |id| {
            self.store.updateTransaction(id, in) catch return self.showError(self.store.lastError());
            self.reloadAndSync(id);
            self.setStatus("Saved transaction #{d}", .{id});
        }
    }

    fn deleteSelected(self: *App) void {
        const id = self.editing_id orelse return;
        const ans = lt.Dialog.message(self.ui, .{
            .title = "Delete Transaction",
            .text = "Delete the selected transaction from SQLite?",
            .buttons = .yes_no,
            .icon = .warning,
        });
        if (ans != .yes) return;
        self.store.deleteTransaction(id) catch return self.showError(self.store.lastError());
        self.reloadAndSync(null);
        self.setStatus("Deleted transaction #{d}", .{id});
    }

    fn duplicateSelected(self: *App) void {
        const id = self.editing_id orelse return;
        const new_id = self.store.duplicateTransaction(id) catch return self.showError(self.store.lastError());
        self.reloadAndSync(new_id);
        self.setStatus("Duplicated transaction #{d} -> #{d}", .{ id, new_id });
    }

    fn openBudgetsDialog(self: *App) void {
        ledger.BudgetDialog.show(
            self.gpa,
            self.ui,
            &self.store,
            .of(App, self, onBudgetsSaved),
            .of(App, self, onSourceError),
        ) catch {};
    }

    fn onBudgetsSaved(self: *App, _: void) void {
        self.reloadAndSync(self.editing_id);
        self.setStatus("Monthly budgets saved to SQLite", .{});
    }

    // ------------------------------------------------------------ menu & button handlers

    fn onNewTxBtn(self: *App, _: *lt.Button) void {
        self.beginNewTransaction();
    }
    fn onNewTxMenu(self: *App, _: *lt.MenuItem) void {
        self.beginNewTransaction();
    }
    fn onSaveBtn(self: *App, _: *lt.Button) void {
        self.saveInspector();
    }
    fn onSaveMenu(self: *App, _: *lt.MenuItem) void {
        self.saveInspector();
    }
    fn onRevertBtn(self: *App, _: *lt.Button) void {
        self.loadInspectorFromRow(self.selectedTx());
    }
    fn onDeleteBtn(self: *App, _: *lt.Button) void {
        self.deleteSelected();
    }
    fn onDeleteMenu(self: *App, _: *lt.MenuItem) void {
        self.deleteSelected();
    }
    fn onDuplicateBtn(self: *App, _: *lt.Button) void {
        self.duplicateSelected();
    }
    fn onDuplicateMenu(self: *App, _: *lt.MenuItem) void {
        self.duplicateSelected();
    }
    fn onBudgetsBtn(self: *App, _: *lt.Button) void {
        self.openBudgetsDialog();
    }
    fn onBudgetsMenu(self: *App, _: *lt.MenuItem) void {
        self.openBudgetsDialog();
    }
    fn onGroupMenu(self: *App, item: *lt.MenuItem) void {
        self.setGroupByIndex(item.tag);
    }
    fn onThemeMenu(self: *App, item: *lt.MenuItem) void {
        self.ui.setThemeMode(switch (item.tag) {
            0 => .system,
            1 => .light,
            else => .dark,
        });
    }
    fn onExit(self: *App, _: *lt.MenuItem) void {
        if (self.ui.window) |w| w.close();
    }

    fn onOpenDb(self: *App, _: *lt.MenuItem) void {
        const files = self.platform.openFiles(self.gpa, self.ui.window, .{
            .title = "Open SQLite Ledger Database",
            .filters = &.{ .{ .name = "SQLite databases", .pattern = "*.db;*.sqlite;*.sqlite3" }, .{ .name = "All files", .pattern = "*.*" } },
        }) catch return;
        const list = files orelse return;
        defer {
            for (list) |p| self.gpa.free(p);
            self.gpa.free(list);
        }
        if (list.len == 0) return;
        self.store.open(list[0], true) catch return self.showError(self.store.lastError());
        self.refreshCombos();
        self.reloadAndSync(null);
        self.watcher.watchCurrent();
        self.setStatus("Opened {s}", .{list[0]});
    }

    fn onNewDb(self: *App, _: *lt.MenuItem) void {
        const path = self.platform.saveFile(self.gpa, self.ui.window, .{
            .title = "Create New SQLite Ledger Database",
            .file_name = "budget.db",
            .default_ext = "db",
            .filters = &.{.{ .name = "SQLite databases", .pattern = "*.db" }},
        }) catch return;
        const p = path orelse return;
        defer self.gpa.free(p);
        self.store.createNew(p, true) catch return self.showError(self.store.lastError());
        self.refreshCombos();
        self.reloadAndSync(null);
        self.watcher.watchCurrent();
        self.setStatus("Created {s} with sample data", .{p});
    }

    fn onResetSeed(self: *App, _: *lt.MenuItem) void {
        const ans = lt.Dialog.message(self.ui, .{
            .title = "Reset Sample Data",
            .text = "Replace all transactions and budgets in the current database with fresh sample data?",
            .buttons = .yes_no,
            .icon = .warning,
        });
        if (ans != .yes) return;
        self.store.resetSampleData() catch return self.showError(self.store.lastError());
        self.refreshCombos();
        self.reloadAndSync(null);
        self.setStatus("Reset sample data in {s}", .{self.store.path});
    }
};

fn fieldRow(gpa: std.mem.Allocator, caption: []const u8, control: *lt.Widget) !*lt.Widget {
    const lbl = try lt.Label.create(gpa, .{ .text = caption, .variant = .caption, .target = control });
    return (try lt.Stack.create(gpa, .{ .spacing = 3, .children = &.{ lbl.widget(), control } })).widget();
}

fn buildMenus(gpa: std.mem.Allocator, app: *App) !*lt.MenuBar {
    const bar = try lt.MenuBar.create(gpa, .{});
    errdefer bar.base.destroy();

    const file = try bar.addMenu("&File");
    _ = try file.add(.{ .text = "&New Database...", .shortcut = "Ctrl+Shift+N", .icon = lt.icons.new, .on_click = .of(App, app, App.onNewDb) });
    _ = try file.add(.{ .text = "&Open Database...", .shortcut = "Ctrl+O", .icon = lt.icons.open, .on_click = .of(App, app, App.onOpenDb) });
    _ = try file.add(.{ .text = "&Reset Sample Data", .icon = lt.icons.refresh, .on_click = .of(App, app, App.onResetSeed) });
    try file.addSeparator();
    _ = try file.add(.{ .text = "E&xit", .shortcut = "Alt+F4", .on_click = .of(App, app, App.onExit) });

    const tx = try bar.addMenu("&Transaction");
    _ = try tx.add(.{ .text = "&New Transaction", .shortcut = "Ctrl+N", .icon = lt.icons.add, .on_click = .of(App, app, App.onNewTxMenu) });
    _ = try tx.add(.{ .text = "&Save Changes", .shortcut = "Ctrl+S", .icon = lt.icons.save, .on_click = .of(App, app, App.onSaveMenu) });
    _ = try tx.add(.{ .text = "D&uplicate", .shortcut = "Ctrl+D", .icon = lt.icons.copy, .on_click = .of(App, app, App.onDuplicateMenu) });
    try tx.addSeparator();
    _ = try tx.add(.{ .text = "&Delete", .icon = lt.icons.delete, .on_click = .of(App, app, App.onDeleteMenu) });

    const view = try bar.addMenu("&View");
    const grp = try view.addSubmenu("&Group by");
    _ = try grp.add(.{ .text = "&None", .tag = 0, .on_click = .of(App, app, App.onGroupMenu) });
    _ = try grp.add(.{ .text = "&Category", .tag = 1, .on_click = .of(App, app, App.onGroupMenu) });
    _ = try grp.add(.{ .text = "&Account", .tag = 2, .on_click = .of(App, app, App.onGroupMenu) });
    _ = try grp.add(.{ .text = "C&leared", .tag = 3, .on_click = .of(App, app, App.onGroupMenu) });
    _ = try view.add(.{ .text = "Edit &Budgets...", .icon = lt.icons.settings, .on_click = .of(App, app, App.onBudgetsMenu) });
    try view.addSeparator();
    const theme = try view.addSubmenu("&Theme");
    _ = try theme.add(.{ .text = "&System", .tag = 0, .on_click = .of(App, app, App.onThemeMenu) });
    _ = try theme.add(.{ .text = "&Light", .tag = 1, .on_click = .of(App, app, App.onThemeMenu) });
    _ = try theme.add(.{ .text = "&Dark", .tag = 2, .on_click = .of(App, app, App.onThemeMenu) });
    return bar;
}

fn buildInspector(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    app.insp_heading = try lt.Label.create(gpa, .{ .text = "Transaction Details", .variant = .subtitle });
    app.insp_state = try lt.Label.create(gpa, .{ .text = "", .variant = .muted, .wrap = true });

    app.insp_payee = try lt.TextBox.create(gpa, .{ .placeholder = "Merchant or payee", .on_change = .of(App, app, App.onInspText) });
    app.insp_date = try lt.DatePicker.create(gpa, .{ .on_change = .of(App, app, App.onInspDate), .layout = .{} });
    app.insp_time = try lt.TimePicker.create(gpa, .{ .on_change = .of(App, app, App.onInspTime), .layout = .{} });
    app.insp_account = try lt.ComboBox.create(gpa, .{ .on_change = .of(App, app, App.onInspCombo), .layout = .{} });
    app.insp_category = try lt.ComboBox.create(gpa, .{ .on_change = .of(App, app, App.onInspCombo), .layout = .{} });
    app.insp_amount = try lt.NumberBox.create(gpa, .{
        .min = -1_000_000,
        .max = 1_000_000,
        .step = 5,
        .decimals = 2,
        .on_change = .of(App, app, App.onInspNumber),
    });
    app.insp_cleared = try lt.CheckBox.create(gpa, .{ .text = "C&leared / reconciled", .on_change = .of(App, app, App.onInspCheck) });
    app.insp_notes = try lt.TextBox.create(gpa, .{
        .multiline = true,
        .rows = 4,
        .placeholder = "Optional notes...",
        .on_change = .of(App, app, App.onInspText),
    });

    app.budget_label = try lt.Label.create(gpa, .{ .text = "", .variant = .muted, .wrap = true });
    app.budget_bar = try lt.ProgressBar.create(gpa, .{ .value = 0 });
    const budget_card = try lt.Panel.create(gpa, .{
        .variant = .card,
        .layout = .{ .padding = .all(10) },
        .children = &.{(try lt.Stack.create(gpa, .{ .spacing = 6, .children = &.{
            app.budget_label.widget(),
            app.budget_bar.widget(),
        } })).widget()},
    });

    app.insp_save = try lt.Button.create(gpa, .{ .text = "&Save", .variant = .accent, .on_click = .of(App, app, App.onSaveBtn), .layout = .{ .min_width = 86 } });
    app.insp_revert = try lt.Button.create(gpa, .{ .text = "Re&vert", .on_click = .of(App, app, App.onRevertBtn), .layout = .{ .min_width = 80 } });
    app.insp_delete = try lt.Button.create(gpa, .{ .text = "&Delete", .on_click = .of(App, app, App.onDeleteBtn), .layout = .{ .min_width = 80 } });
    const actions = try lt.Stack.create(gpa, .{
        .axis = .horizontal,
        .spacing = 8,
        .children = &.{ app.insp_save.widget(), app.insp_revert.widget(), app.insp_delete.widget() },
    });

    const date_time_row = try lt.Grid.create(gpa, .{
        .columns = &.{ .{ .star = 3 }, .{ .star = 2 } },
        .column_spacing = 8,
        .children = &.{
            try fieldRow(gpa, "D&ate", app.insp_date.widget()),
            blk: {
                const w = try fieldRow(gpa, "Ti&me", app.insp_time.widget());
                w.layout.col = 1;
                break :blk w;
            },
        },
    });
    const acc_cat_row = try lt.Grid.create(gpa, .{
        .columns = &.{ .{ .star = 1 }, .{ .star = 1 } },
        .column_spacing = 8,
        .children = &.{
            try fieldRow(gpa, "Acc&ount", app.insp_account.widget()),
            blk: {
                const w = try fieldRow(gpa, "Cate&gory", app.insp_category.widget());
                w.layout.col = 1;
                break :blk w;
            },
        },
    });

    const form = try lt.Stack.create(gpa, .{
        .spacing = 10,
        .layout = .{ .padding = .all(14) },
        .children = &.{
            app.insp_heading.widget(),
            app.insp_state.widget(),
            try fieldRow(gpa, "&Payee", app.insp_payee.widget()),
            date_time_row.widget(),
            acc_cat_row.widget(),
            try fieldRow(gpa, "A&mount (negative = expense, positive = income)", app.insp_amount.widget()),
            app.insp_cleared.widget(),
            try fieldRow(gpa, "N&otes", app.insp_notes.widget()),
            budget_card.widget(),
            actions.widget(),
        },
    });
    const scroll = try lt.ScrollView.create(gpa, .{ .content = form.widget() });
    return (try lt.Panel.create(gpa, .{ .variant = .card, .clip = true, .children = &.{scroll.widget()} })).widget();
}

fn build(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    const menus = try buildMenus(gpa, app);

    app.group_combo = try lt.ComboBox.create(gpa, .{
        .items = &.{ "No grouping", "Group by Category", "Group by Account", "Group by Cleared" },
        .selected = 0,
        .on_change = .of(App, app, App.onGroupCombo),
        .layout = .{ .width = 165, .align_y = .center },
    });
    const toolbar = try lt.ToolBar.create(gpa, .{
        .layout = .{ .row = 1 },
        .children = &.{
            try lt.ToolBar.button(gpa, "+ New", .of(App, app, App.onNewTxBtn)),
            try lt.ToolBar.iconButton(gpa, lt.icons.copy, "Duplicate transaction (Ctrl+D)", .of(App, app, App.onDuplicateBtn)),
            try lt.ToolBar.iconButton(gpa, lt.icons.delete, "Delete transaction", .of(App, app, App.onDeleteBtn)),
            try lt.ToolBar.separator(gpa),
            try lt.ToolBar.button(gpa, "Budgets...", .of(App, app, App.onBudgetsBtn)),
            try lt.ToolBar.button(gpa, "Clear Filters", .of(App, app, App.onClearFilters)),
            try lt.ToolBar.separator(gpa),
            app.group_combo.widget(),
        },
    });

    // Filter bar
    app.search_box = try lt.TextBox.create(gpa, .{
        .placeholder = "Search payee, notes, category...",
        .icon = lt.icons.search,
        .clearable = true,
        .on_change = .of(App, app, App.onSearchChange),
        .layout = .{ .min_width = 210 },
    });
    app.filter_account = try lt.ComboBox.create(gpa, .{
        .on_change = .of(App, app, App.onFilterCombo),
        .layout = .{ .width = 140 },
    });
    app.filter_category = try lt.ComboBox.create(gpa, .{
        .on_change = .of(App, app, App.onFilterCombo),
        .layout = .{ .width = 150 },
    });
    app.filter_from = try lt.DatePicker.create(gpa, .{
        .placeholder = "From date",
        .on_change = .of(App, app, App.onFilterDate),
        .layout = .{ .width = 140 },
    });
    app.filter_to = try lt.DatePicker.create(gpa, .{
        .placeholder = "To date",
        .on_change = .of(App, app, App.onFilterDate),
        .layout = .{ .width = 140 },
    });
    app.filter_uncleared = try lt.CheckBox.create(gpa, .{
        .text = "Uncleared only",
        .on_change = .of(App, app, App.onFilterCheck),
        .layout = .{ .align_y = .center },
    });

    const filter_bar = try lt.Stack.create(gpa, .{
        .axis = .horizontal,
        .spacing = 8,
        .layout = .{ .row = 2, .padding = .{ .left = 10, .right = 10, .top = 6, .bottom = 6 } },
        .children = &.{
            app.search_box.widget(),
            app.filter_account.widget(),
            app.filter_category.widget(),
            app.filter_from.widget(),
            app.filter_to.widget(),
            app.filter_uncleared.widget(),
        },
    });

    // DataGrid + Inspector Splitter
    const cols = ledger.makeColumns(&app.store);
    app.grid = try lt.DataGrid.create(gpa, .{
        .source = .of(ledger.GridSource, &app.source),
        .columns = &cols,
        .on_current_change = .of(App, app, App.onGridCurrentChange),
    });
    app.context.attach(app.grid.widget());

    const inspector = try buildInspector(gpa, app);
    const split = try lt.Splitter.create(gpa, .{
        .first = app.grid.widget(),
        .second = inspector,
        .position = 790,
        .min_first = 420,
        .min_second = 320,
        .layout = .{ .row = 3, .padding = .{ .left = 10, .right = 10, .bottom = 6 } },
    });

    app.status_left = try lt.Label.create(gpa, .{ .text = "", .variant = .muted, .ellipsis = true });
    app.status_totals = try lt.Label.create(gpa, .{ .text = "", .variant = .muted });
    app.status_db = try lt.Label.create(gpa, .{ .text = "", .variant = .muted });
    const status_bar = try lt.StatusBar.create(gpa, .{
        .layout = .{ .row = 4 },
        .children = &.{ app.status_left.widget(), app.status_totals.widget(), app.status_db.widget() },
    });

    app.watcher = try ledger.DbWatcher.create(gpa, app.platform, &app.store, .of(App, app, App.onExternalChange));
    app.search_delay = try ledger.Debounce.create(gpa, search_delay_ms, .of(App, app, App.onSearchSettled));
    const root = try lt.Grid.create(gpa, .{
        .rows = &.{ .auto, .auto, .auto, .fill, .auto },
        .children = &.{ menus.widget(), toolbar.widget(), filter_bar.widget(), split.widget(), status_bar.widget(), app.watcher.widget(), app.search_delay.widget() },
    });
    return root.widget();
}

/// How long the search box waits after the last keystroke before querying SQLite.
const search_delay_ms: u32 = 150;

pub fn main(init: std.process.Init) !void {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var platform: lt.Platform = undefined;
    try platform.init(gpa, init.io, .{});
    defer platform.deinit();

    var app: App = .{
        .gpa = gpa,
        .platform = &platform,
        .store = ledger.Store.init(gpa),
    };
    defer app.store.deinit();
    // Filter and search reloads run on this worker; destroyed before the store (defer order).
    app.loader = try ledger.RowLoader.create(gpa, init.io, &platform, .of(App, &app, App.onRowsReady));
    defer app.loader.destroy();
    app.source = .{
        .store = &app.store,
        .on_mutated = .of(App, &app, App.onGridMutated),
        .on_error = .of(App, &app, App.onSourceError),
    };

    const db_path = try ledger.initialDbPath(gpa, init);
    defer gpa.free(db_path);
    app.store.open(db_path, true) catch |e| {
        std.log.err("SQLite open failed ({s}): {s}", .{ db_path, app.store.lastError() });
        return e;
    };

    app.context = try lt.ContextMenu.create(gpa);
    defer app.context.destroy();
    _ = try app.context.add(.{ .text = "&New Transaction", .shortcut = "Ctrl+N", .icon = lt.icons.add, .on_click = .of(App, &app, App.onNewTxMenu) });
    _ = try app.context.add(.{ .text = "D&uplicate", .shortcut = "Ctrl+D", .icon = lt.icons.copy, .on_click = .of(App, &app, App.onDuplicateMenu) });
    try app.context.addSeparator();
    _ = try app.context.add(.{ .text = "&Delete", .icon = lt.icons.delete, .on_click = .of(App, &app, App.onDeleteMenu) });

    app.ui = try lt.Ui.create(gpa, &platform, .{ .window = .{
        .title = "lattice · SQLite Ledger (Inspector)",
        .width = 1220,
        .height = 760,
        .min_width = 860,
        .min_height = 540,
    } });
    defer app.ui.destroy();

    app.ui.setRoot(try build(gpa, &app));
    app.refreshCombos();
    app.reloadAndSync(null);
    app.watcher.watchCurrent();
    app.ui.setFocus(app.grid.widget());
    app.ui.show();
    platform.run();
}
