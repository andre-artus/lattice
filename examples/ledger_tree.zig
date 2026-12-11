//! SQLite Personal Expense & Budget Ledger — Layout 2: TreeView + DataGrid + Modal Dialog.
//!
//! Shares the same relational SQLite schema and default `ledger.db` file as
//! `ledger_inspector`, allowing side-by-side comparison of the two desktop layouts:
//!
//! - Left sidebar `TreeView` lists All Transactions, Accounts (with live SQL balances), and
//!   Categories (with live SQL spend vs monthly budget).
//! - Right pane shows a scope header + category budget `ProgressBar`, compact search & date
//!   range filter bar, and a full-width inline-editable `DataGrid`.
//! - Adding or editing full transaction details (including multiline notes) opens a modal
//!   `Dialog` with `DatePicker`, `TimePicker`, `ComboBox`, `NumberBox`, and `CheckBox`.

const std = @import("std");
const lt = @import("lattice");
const ledger = @import("ledger");

const tag_all: usize = 0;
const tag_accounts_hdr: usize = 1;
const tag_categories_hdr: usize = 2;
const tag_account_base: usize = 1 << 16;
const tag_category_base: usize = 2 << 16;

const Scope = union(enum) {
    all,
    account: i64,
    category: i64,
};

const TxDialogState = struct {
    app: *App,
    /// null when creating a new transaction.
    edit_id: ?i64,
    payee: *lt.TextBox,
    date: *lt.DatePicker,
    time: *lt.TimePicker,
    account: *lt.ComboBox,
    category: *lt.ComboBox,
    amount: *lt.NumberBox,
    cleared: *lt.CheckBox,
    notes: *lt.TextBox,

    fn onResult(self: *TxDialogState, dlg: *lt.Dialog) void {
        const app = self.app;
        defer app.gpa.destroy(self);
        if (dlg.result != lt.Dialog.ok) return;

        self.date.commitText();
        self.time.commitText();
        const ai = self.account.selectedIndex() orelse return app.showError("Choose an account");
        const ci = self.category.selectedIndex() orelse return app.showError("Choose a category");
        if (ai >= app.store.accounts.items.len or ci >= app.store.categories.items.len) return;

        const in: ledger.TransactionInput = .{
            .date = self.date.date() orelse app.platform.now().date,
            .time = self.time.time() orelse app.platform.now().time,
            .account_id = app.store.accounts.items[ai].id,
            .category_id = app.store.categories.items[ci].id,
            .payee = self.payee.text(),
            .amount_cents = @intFromFloat(@round(self.amount.value * 100.0)),
            .cleared = self.cleared.isChecked(),
            .notes = self.notes.text(),
        };
        if (self.edit_id) |id| {
            app.store.updateTransaction(id, in) catch return app.showError(app.store.lastError());
            app.reloadAll(id);
            app.setStatus("Updated transaction #{d}", .{id});
        } else {
            const new_id = app.store.insertTransaction(in) catch return app.showError(app.store.lastError());
            app.reloadAll(new_id);
            app.setStatus("Added transaction #{d}", .{new_id});
        }
    }
};

const App = struct {
    gpa: std.mem.Allocator,
    platform: *lt.Platform,
    ui: *lt.Ui = undefined,
    store: ledger.Store,
    source: ledger.GridSource = undefined,

    // Sidebar tree
    tree: *lt.TreeView = undefined,
    scope: Scope = .all,
    rebuilding_tree: bool = false,

    // Right pane header, budget meter & filter bar
    scope_title: *lt.Label = undefined,
    scope_sub: *lt.Label = undefined,
    budget_bar: *lt.ProgressBar = undefined,
    search_box: *lt.TextBox = undefined,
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

    // Status bar
    status_left: *lt.Label = undefined,
    status_totals: *lt.Label = undefined,
    status_db: *lt.Label = undefined,

    left_buf: [256]u8 = undefined,
    totals_buf: [256]u8 = undefined,
    scope_title_buf: [128]u8 = undefined,
    scope_sub_buf: [200]u8 = undefined,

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
        return .{
            .query = self.search_box.text(),
            .account_id = if (self.scope == .account) self.scope.account else null,
            .category_id = if (self.scope == .category) self.scope.category else null,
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

    fn rebuildTree(self: *App) void {
        self.rebuilding_tree = true;
        defer self.rebuilding_tree = false;

        self.tree.clear();
        const all_node = self.tree.add(null, "All Transactions") catch return;
        all_node.tag = tag_all;
        all_node.icon = lt.icons.home;

        const acc_hdr = self.tree.add(null, "Accounts") catch return;
        acc_hdr.tag = tag_accounts_hdr;
        acc_hdr.icon = lt.icons.folder;
        acc_hdr.icon_open = lt.icons.folder_open;

        var select_node: *lt.TreeNode = all_node;

        for (self.store.accounts.items) |acc| {
            var mbuf: [32]u8 = undefined;
            var lbuf: [96]u8 = undefined;
            const text = std.fmt.bufPrint(&lbuf, "{s}  ({s})", .{ acc.name, ledger.formatMoney(&mbuf, acc.balance_cents) }) catch acc.name;
            const node = self.tree.add(acc_hdr, text) catch continue;
            node.tag = tag_account_base | @as(usize, @intCast(acc.id));
            node.icon = lt.icons.page;
            if (self.scope == .account and self.scope.account == acc.id) select_node = node;
        }

        const cat_hdr = self.tree.add(null, "Categories") catch return;
        cat_hdr.tag = tag_categories_hdr;
        cat_hdr.icon = lt.icons.folder;
        cat_hdr.icon_open = lt.icons.folder_open;

        for (self.store.categories.items) |cat| {
            var sbuf: [32]u8 = undefined;
            var bbuf: [32]u8 = undefined;
            var lbuf: [112]u8 = undefined;
            const text = if (!cat.is_income and cat.monthly_budget_cents > 0)
                (std.fmt.bufPrint(&lbuf, "{s}  ({s} / {s})", .{
                    cat.name,
                    ledger.formatMoney(&sbuf, cat.total_cents),
                    ledger.formatMoney(&bbuf, cat.monthly_budget_cents),
                }) catch cat.name)
            else
                (std.fmt.bufPrint(&lbuf, "{s}  ({s})", .{
                    cat.name,
                    ledger.formatMoney(&sbuf, cat.total_cents),
                }) catch cat.name);
            const node = self.tree.add(cat_hdr, text) catch continue;
            node.tag = tag_category_base | @as(usize, @intCast(cat.id));
            node.icon = if (cat.is_income) lt.icons.star else lt.icons.page;
            if (self.scope == .category and self.scope.category == cat.id) select_node = node;
        }

        self.tree.setExpanded(acc_hdr, true);
        self.tree.setExpanded(cat_hdr, true);
        self.tree.select(select_node);
    }

    fn updateScopeHeader(self: *App) void {
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        switch (self.scope) {
            .all => {
                self.scope_title.setText("All Transactions") catch {};
                const s = self.store.summary;
                const sub = std.fmt.bufPrint(&self.scope_sub_buf, "{d} transactions · Net {s} ({d} uncleared)", .{
                    s.count,
                    ledger.formatMoney(&b1, s.net_cents),
                    s.uncleared_count,
                }) catch "";
                self.scope_sub.setText(sub) catch {};
                self.budget_bar.base.setVisible(false);
            },
            .account => |aid| {
                if (self.store.accountIndex(aid)) |ai| {
                    const acc = &self.store.accounts.items[ai];
                    const title = std.fmt.bufPrint(&self.scope_title_buf, "{s} ({s})", .{ acc.name, acc.kind }) catch acc.name;
                    self.scope_title.setText(title) catch {};
                    const sub = std.fmt.bufPrint(&self.scope_sub_buf, "Account balance: {s} · Showing {d} matching transactions", .{
                        ledger.formatMoney(&b1, acc.balance_cents),
                        self.store.summary.count,
                    }) catch "";
                    self.scope_sub.setText(sub) catch {};
                }
                self.budget_bar.base.setVisible(false);
            },
            .category => |cid| {
                if (self.store.categoryById(cid)) |cat| {
                    self.scope_title.setText(cat.name) catch {};
                    if (!cat.is_income and cat.monthly_budget_cents > 0) {
                        const ratio: f32 = @min(1.0, @as(f32, @floatFromInt(cat.total_cents)) / @as(f32, @floatFromInt(cat.monthly_budget_cents)));
                        const pct: u32 = @intFromFloat(@round((@as(f64, @floatFromInt(cat.total_cents)) / @as(f64, @floatFromInt(cat.monthly_budget_cents))) * 100.0));
                        const sub = std.fmt.bufPrint(&self.scope_sub_buf, "Monthly budget: {s} of {s} ({d}%)", .{
                            ledger.formatMoney(&b1, cat.total_cents),
                            ledger.formatMoney(&b2, cat.monthly_budget_cents),
                            pct,
                        }) catch "";
                        self.scope_sub.setText(sub) catch {};
                        self.budget_bar.setValue(ratio);
                        self.budget_bar.base.setVisible(true);
                    } else {
                        const sub = std.fmt.bufPrint(&self.scope_sub_buf, "{s} total: {s} ({d} transactions)", .{
                            if (cat.is_income) "Income" else "Spent",
                            ledger.formatMoney(&b1, cat.total_cents),
                            self.store.summary.count,
                        }) catch "";
                        self.scope_sub.setText(sub) catch {};
                        self.budget_bar.base.setVisible(false);
                    }
                }
            },
        }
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

    fn findViewRow(self: *const App, src_row: usize) ?usize {
        const n = self.grid.rowCount();
        for (0..n) |vr| {
            if (self.grid.view.sourceRow(vr)) |sr| if (sr == src_row) return vr;
        }
        return null;
    }

    /// Reloads now, on the UI thread: after edits, opening a file, or an external change.
    fn reloadAll(self: *App, keep_id: ?i64) void {
        // This reload already uses the current filter and search text.
        self.search_delay.cancel();
        self.loader.cancel();
        self.store.reload(self.currentFilter()) catch {
            self.showError(self.store.lastError());
            return;
        };
        self.afterReload(keep_id);
    }

    /// Reloads for a filter, scope or search change, in the background where the database
    /// allows it; the grid keeps its rows until the new ones arrive.
    fn requestReload(self: *App) void {
        if (!ledger.RowLoader.canLoad(self.store.path)) return self.reloadAll(if (self.selectedTx()) |t| t.id else null);
        self.search_delay.cancel();
        self.loader.request(self.store.path, self.currentFilter()) catch
            return self.reloadAll(if (self.selectedTx()) |t| t.id else null);
        self.setStatus("Searching...", .{});
    }

    /// The background rows are ready (UI thread).
    fn onRowsReady(self: *App) void {
        const keep = if (self.selectedTx()) |t| t.id else null;
        const took = self.loader.take(&self.store) catch return self.showError(self.loader.lastError());
        if (took) self.afterReload(keep);
    }

    /// Brings the grid, tree, header and totals up to date with freshly loaded rows.
    fn afterReload(self: *App, keep_id: ?i64) void {
        ledger.syncGridChoices(self.grid, &self.store);
        self.grid.dataChanged();

        if (self.store.rows.items.len > 0) {
            const target_src = if (keep_id) |id| (self.store.rowIndexById(id) orelse 0) else 0;
            const vr = self.findViewRow(target_src) orelse 0;
            const col = if (self.grid.currentCell()) |c| c.col else 2;
            self.grid.setCurrent(.{ .row = vr, .col = col });
        } else {
            self.grid.setCurrent(null);
        }

        self.rebuildTree();
        self.updateScopeHeader();
        self.updateTotals();
        self.setStatus("{d} transactions ({d} uncleared)", .{ self.store.summary.count, self.store.summary.uncleared_count });
    }

    // ------------------------------------------------------------ modal add/edit dialog

    fn openTxDialog(self: *App, existing: ?*const ledger.Transaction) void {
        const gpa = self.gpa;
        const st = gpa.create(TxDialogState) catch return;
        errdefer gpa.destroy(st);

        const now = self.platform.now();
        const default_acc: usize = if (existing) |r|
            (self.store.accountIndex(r.account_id) orelse 0)
        else if (self.scope == .account)
            (self.store.accountIndex(self.scope.account) orelse 0)
        else
            0;

        var default_cat: usize = 0;
        if (existing) |r| {
            default_cat = self.store.categoryIndex(r.category_id) orelse 0;
        } else if (self.scope == .category) {
            default_cat = self.store.categoryIndex(self.scope.category) orelse 0;
        } else {
            for (self.store.categories.items, 0..) |c, i| if (!c.is_income) {
                default_cat = i;
                break;
            };
        }

        const payee = lt.TextBox.create(gpa, .{
            .text = if (existing) |r| r.payee else "",
            .placeholder = "Merchant or payee",
        }) catch return;
        const dp = lt.DatePicker.create(gpa, .{
            .value = if (existing) |r| r.date else now.date,
            .layout = .{},
        }) catch return;
        const tp = lt.TimePicker.create(gpa, .{
            .value = if (existing) |r| r.time else now.time,
            .layout = .{},
        }) catch return;
        const acc = lt.ComboBox.create(gpa, .{
            .items = self.store.account_names.items,
            .selected = if (self.store.account_names.items.len > 0) default_acc else null,
            .layout = .{},
        }) catch return;
        const cat = lt.ComboBox.create(gpa, .{
            .items = self.store.category_names.items,
            .selected = if (self.store.category_names.items.len > 0) default_cat else null,
            .layout = .{},
        }) catch return;
        const amount = lt.NumberBox.create(gpa, .{
            .value = if (existing) |r| @as(f64, @floatFromInt(r.amount_cents)) / 100.0 else -25.0,
            .min = -1_000_000,
            .max = 1_000_000,
            .step = 5,
            .decimals = 2,
        }) catch return;
        const cleared = lt.CheckBox.create(gpa, .{
            .text = "C&leared / reconciled",
            .state = if (existing != null and existing.?.cleared) .checked else .unchecked,
        }) catch return;
        const notes = lt.TextBox.create(gpa, .{
            .multiline = true,
            .rows = 4,
            .text = if (existing) |r| self.store.notesFor(r.id) catch "" else "",
            .placeholder = "Optional notes...",
        }) catch return;

        st.* = .{
            .app = self,
            .edit_id = if (existing) |r| r.id else null,
            .payee = payee,
            .date = dp,
            .time = tp,
            .account = acc,
            .category = cat,
            .amount = amount,
            .cleared = cleared,
            .notes = notes,
        };

        const dt_row = lt.Grid.create(gpa, .{
            .columns = &.{ .{ .star = 3 }, .{ .star = 2 } },
            .column_spacing = 10,
            .children = &.{
                fieldRow(gpa, "D&ate", dp.widget()) catch return,
                blk: {
                    const w = fieldRow(gpa, "Ti&me", tp.widget()) catch return;
                    w.layout.col = 1;
                    break :blk w;
                },
            },
        }) catch return;
        const ac_row = lt.Grid.create(gpa, .{
            .columns = &.{ .{ .star = 1 }, .{ .star = 1 } },
            .column_spacing = 10,
            .children = &.{
                fieldRow(gpa, "Acc&ount", acc.widget()) catch return,
                blk: {
                    const w = fieldRow(gpa, "Cate&gory", cat.widget()) catch return;
                    w.layout.col = 1;
                    break :blk w;
                },
            },
        }) catch return;

        const form = lt.Stack.create(gpa, .{
            .spacing = 10,
            .children = &.{
                fieldRow(gpa, "&Payee", payee.widget()) catch return,
                dt_row.widget(),
                ac_row.widget(),
                fieldRow(gpa, "A&mount (negative = expense, positive = income)", amount.widget()) catch return,
                cleared.widget(),
                fieldRow(gpa, "N&otes", notes.widget()) catch return,
            },
        }) catch return;

        _ = lt.Dialog.show(gpa, self.ui, .{
            .title = if (existing != null) "Edit Transaction" else "New Transaction",
            .content = form.widget(),
            .width = 460,
            .buttons = &.{
                .{ .text = if (existing != null) "&Save" else "&Add", .result = lt.Dialog.ok, .default = true },
                .{ .text = "Cancel", .result = lt.Dialog.cancel, .cancel = true },
            },
            .on_result = .of(TxDialogState, st, TxDialogState.onResult),
        }) catch {
            gpa.destroy(st);
        };
    }

    // ------------------------------------------------------------ callbacks

    fn onTreeSelect(self: *App, tv: *lt.TreeView) void {
        if (self.rebuilding_tree) return;
        const node = tv.selected orelse return;
        const next_scope: Scope = if (node.tag >= tag_category_base)
            .{ .category = @intCast(node.tag - tag_category_base) }
        else if (node.tag >= tag_account_base)
            .{ .account = @intCast(node.tag - tag_account_base) }
        else
            .all;
        if (std.meta.eql(next_scope, self.scope)) return;
        self.scope = next_scope;
        self.requestReload();
    }

    fn onGridMutated(self: *App, tx_id: i64) void {
        self.reloadAll(tx_id);
        self.setStatus("Updated transaction #{d} in SQLite", .{tx_id});
    }

    fn onExternalChange(self: *App, _: void) void {
        if (self.grid.isEditing()) return; // defer until inline edit finishes
        self.reloadAll(if (self.selectedTx()) |t| t.id else null);
        self.setStatus("Refreshed from external database change ({d} transactions)", .{self.store.summary.count});
    }

    fn onSearchChange(self: *App, _: *lt.TextBox) void {
        self.search_delay.trigger();
    }
    fn onSearchSettled(self: *App, _: void) void {
        self.requestReload();
    }
    fn onFilterDate(self: *App, _: *lt.DatePicker) void {
        self.requestReload();
    }
    fn onFilterCheck(self: *App, _: *lt.CheckBox) void {
        self.requestReload();
    }

    fn onClearFilters(self: *App, _: *lt.Button) void {
        self.scope = .all;
        self.search_box.setText("") catch {};
        self.filter_from.setDate(null);
        self.filter_to.setDate(null);
        self.filter_uncleared.setChecked(false);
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

    fn deleteSelected(self: *App) void {
        const tx = self.selectedTx() orelse return;
        const id = tx.id;
        const ans = lt.Dialog.message(self.ui, .{
            .title = "Delete Transaction",
            .text = "Delete the selected transaction from SQLite?",
            .buttons = .yes_no,
            .icon = .warning,
        });
        if (ans != .yes) return;
        self.store.deleteTransaction(id) catch return self.showError(self.store.lastError());
        self.reloadAll(null);
        self.setStatus("Deleted transaction #{d}", .{id});
    }

    fn duplicateSelected(self: *App) void {
        const tx = self.selectedTx() orelse return;
        const new_id = self.store.duplicateTransaction(tx.id) catch return self.showError(self.store.lastError());
        self.reloadAll(new_id);
        self.setStatus("Duplicated transaction #{d} -> #{d}", .{ tx.id, new_id });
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
        self.reloadAll(if (self.selectedTx()) |t| t.id else null);
        self.setStatus("Monthly budgets saved to SQLite", .{});
    }

    // ------------------------------------------------------------ menu & toolbar handlers

    fn onNewTxBtn(self: *App, _: *lt.Button) void {
        self.openTxDialog(null);
    }
    fn onNewTxMenu(self: *App, _: *lt.MenuItem) void {
        self.openTxDialog(null);
    }
    fn onEditTxBtn(self: *App, _: *lt.Button) void {
        if (self.selectedTx()) |tx| self.openTxDialog(tx);
    }
    fn onEditTxMenu(self: *App, _: *lt.MenuItem) void {
        if (self.selectedTx()) |tx| self.openTxDialog(tx);
    }
    fn onDuplicateBtn(self: *App, _: *lt.Button) void {
        self.duplicateSelected();
    }
    fn onDuplicateMenu(self: *App, _: *lt.MenuItem) void {
        self.duplicateSelected();
    }
    fn onDeleteBtn(self: *App, _: *lt.Button) void {
        self.deleteSelected();
    }
    fn onDeleteMenu(self: *App, _: *lt.MenuItem) void {
        self.deleteSelected();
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
        self.scope = .all;
        self.store.open(list[0], true) catch return self.showError(self.store.lastError());
        self.reloadAll(null);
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
        self.scope = .all;
        self.store.createNew(p, true) catch return self.showError(self.store.lastError());
        self.reloadAll(null);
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
        self.scope = .all;
        self.store.resetSampleData() catch return self.showError(self.store.lastError());
        self.reloadAll(null);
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
    _ = try tx.add(.{ .text = "&New Transaction...", .shortcut = "Ctrl+N", .icon = lt.icons.add, .on_click = .of(App, app, App.onNewTxMenu) });
    _ = try tx.add(.{ .text = "&Edit Details...", .shortcut = "Ctrl+E", .icon = lt.icons.edit, .on_click = .of(App, app, App.onEditTxMenu) });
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
            try lt.ToolBar.button(gpa, "+ New...", .of(App, app, App.onNewTxBtn)),
            try lt.ToolBar.button(gpa, "Edit Details...", .of(App, app, App.onEditTxBtn)),
            try lt.ToolBar.iconButton(gpa, lt.icons.copy, "Duplicate transaction (Ctrl+D)", .of(App, app, App.onDuplicateBtn)),
            try lt.ToolBar.iconButton(gpa, lt.icons.delete, "Delete transaction", .of(App, app, App.onDeleteBtn)),
            try lt.ToolBar.separator(gpa),
            try lt.ToolBar.button(gpa, "Budgets...", .of(App, app, App.onBudgetsBtn)),
            try lt.ToolBar.button(gpa, "Clear Filters", .of(App, app, App.onClearFilters)),
            try lt.ToolBar.separator(gpa),
            app.group_combo.widget(),
        },
    });

    // Left sidebar TreeView
    app.tree = try lt.TreeView.create(gpa, .{
        .on_select = .of(App, app, App.onTreeSelect),
    });

    // Right pane: scope header + budget bar, compact filter bar, and DataGrid
    app.scope_title = try lt.Label.create(gpa, .{ .text = "All Transactions", .variant = .subtitle });
    app.scope_sub = try lt.Label.create(gpa, .{ .text = "", .variant = .muted, .ellipsis = true });
    app.budget_bar = try lt.ProgressBar.create(gpa, .{ .value = 0 });
    app.budget_bar.base.setVisible(false);
    const scope_header = try lt.Panel.create(gpa, .{
        .variant = .card,
        .layout = .{ .padding = .symmetric(12, 8) },
        .children = &.{(try lt.Stack.create(gpa, .{
            .spacing = 4,
            .children = &.{ app.scope_title.widget(), app.scope_sub.widget(), app.budget_bar.widget() },
        })).widget()},
    });

    app.search_box = try lt.TextBox.create(gpa, .{
        .placeholder = "Search payee, notes...",
        .icon = lt.icons.search,
        .clearable = true,
        .on_change = .of(App, app, App.onSearchChange),
        .layout = .{ .min_width = 210 },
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
        .layout = .{ .row = 1 },
        .children = &.{
            app.search_box.widget(),
            app.filter_from.widget(),
            app.filter_to.widget(),
            app.filter_uncleared.widget(),
        },
    });

    const cols = ledger.makeColumns(&app.store);
    app.grid = try lt.DataGrid.create(gpa, .{
        .source = .of(ledger.GridSource, &app.source),
        .columns = &cols,
        .layout = .{ .row = 2 },
    });
    app.context.attach(app.grid.widget());

    const right_pane = try lt.Grid.create(gpa, .{
        .rows = &.{ .auto, .auto, .fill },
        .row_spacing = 8,
        .children = &.{ scope_header.widget(), filter_bar.widget(), app.grid.widget() },
    });

    const split = try lt.Splitter.create(gpa, .{
        .first = app.tree.widget(),
        .second = right_pane.widget(),
        .position = 270,
        .min_first = 180,
        .min_second = 480,
        .layout = .{ .row = 2, .padding = .{ .left = 10, .right = 10, .top = 6, .bottom = 6 } },
    });

    app.status_left = try lt.Label.create(gpa, .{ .text = "", .variant = .muted, .ellipsis = true });
    app.status_totals = try lt.Label.create(gpa, .{ .text = "", .variant = .muted });
    app.status_db = try lt.Label.create(gpa, .{ .text = "", .variant = .muted });
    const status_bar = try lt.StatusBar.create(gpa, .{
        .layout = .{ .row = 3 },
        .children = &.{ app.status_left.widget(), app.status_totals.widget(), app.status_db.widget() },
    });

    app.watcher = try ledger.DbWatcher.create(gpa, app.platform, &app.store, .of(App, app, App.onExternalChange));
    app.search_delay = try ledger.Debounce.create(gpa, search_delay_ms, .of(App, app, App.onSearchSettled));
    const root = try lt.Grid.create(gpa, .{
        .rows = &.{ .auto, .auto, .fill, .auto },
        .children = &.{ menus.widget(), toolbar.widget(), split.widget(), status_bar.widget(), app.watcher.widget(), app.search_delay.widget() },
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
    _ = try app.context.add(.{ .text = "&New Transaction...", .shortcut = "Ctrl+N", .icon = lt.icons.add, .on_click = .of(App, &app, App.onNewTxMenu) });
    _ = try app.context.add(.{ .text = "&Edit Details...", .shortcut = "Ctrl+E", .icon = lt.icons.edit, .on_click = .of(App, &app, App.onEditTxMenu) });
    _ = try app.context.add(.{ .text = "D&uplicate", .shortcut = "Ctrl+D", .icon = lt.icons.copy, .on_click = .of(App, &app, App.onDuplicateMenu) });
    try app.context.addSeparator();
    _ = try app.context.add(.{ .text = "&Delete", .icon = lt.icons.delete, .on_click = .of(App, &app, App.onDeleteMenu) });

    app.ui = try lt.Ui.create(gpa, &platform, .{ .window = .{
        .title = "lattice · SQLite Ledger (Tree + Dialog)",
        .width = 1220,
        .height = 760,
        .min_width = 860,
        .min_height = 540,
    } });
    defer app.ui.destroy();

    app.ui.setRoot(try build(gpa, &app));
    app.reloadAll(null);
    app.watcher.watchCurrent();
    app.ui.setFocus(app.grid.widget());
    app.ui.show();
    platform.run();
}
