//! Relational SQLite store for the Personal Expense / Budget Ledger examples.
//!
//! Tables: `accounts`, `categories` (with `monthly_budget_cents`), and `transactions`
//! (date, time, account, category, payee, exact integer `amount_cents`, cleared, notes).
//! Runs with `PRAGMA foreign_keys = ON`, WAL journal mode on disk files, parameterized
//! statements, and SQL aggregates for totals, account balances, and category spend.
//!
//! `reload` keeps every filtered row in memory for the grid. Row strings live in one arena
//! and the account/category strings in another, each reset when it is loaded again; rows
//! borrow account and category names from the cached lists, and notes are not loaded with
//! rows (`notesFor` reads one row's notes). `loadRows` and `adoptRows` let another Store,
//! on its own connection and thread, run the rows query (see `RowLoader`).

const std = @import("std");
const lt = @import("lattice");

// ---------------------------------------------------------------- minimal SQLite C ABI

const sqlite3 = opaque {};
const sqlite3_stmt = opaque {};
const Destructor = ?*const fn (?*anyopaque) callconv(.c) void;

const SQLITE_OK: c_int = 0;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_OPEN_READWRITE: c_int = 0x00000002;
const SQLITE_OPEN_CREATE: c_int = 0x00000004;
const SQLITE_TRANSIENT: Destructor = @ptrFromInt(std.math.maxInt(usize));

extern "c" fn sqlite3_open_v2(filename: [*:0]const u8, ppDb: *?*sqlite3, flags: c_int, zVfs: ?[*:0]const u8) c_int;
extern "c" fn sqlite3_close_v2(db: *sqlite3) c_int;
extern "c" fn sqlite3_busy_timeout(db: *sqlite3, ms: c_int) c_int;
extern "c" fn sqlite3_exec(db: *sqlite3, sql: [*:0]const u8, cb: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
extern "c" fn sqlite3_free(ptr: ?*anyopaque) void;
extern "c" fn sqlite3_prepare_v2(db: *sqlite3, zSql: [*]const u8, nByte: c_int, ppStmt: *?*sqlite3_stmt, pzTail: ?*[*]const u8) c_int;
extern "c" fn sqlite3_step(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_finalize(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_reset(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_interrupt(db: *sqlite3) void;
extern "c" fn sqlite3_bind_int64(stmt: *sqlite3_stmt, idx: c_int, val: i64) c_int;
extern "c" fn sqlite3_bind_text(stmt: *sqlite3_stmt, idx: c_int, text: [*]const u8, nByte: c_int, dtor: Destructor) c_int;
extern "c" fn sqlite3_column_int64(stmt: *sqlite3_stmt, col: c_int) i64;
extern "c" fn sqlite3_column_text(stmt: *sqlite3_stmt, col: c_int) ?[*]const u8;
extern "c" fn sqlite3_column_bytes(stmt: *sqlite3_stmt, col: c_int) c_int;
extern "c" fn sqlite3_last_insert_rowid(db: *sqlite3) i64;
extern "c" fn sqlite3_errmsg(db: *sqlite3) [*:0]const u8;

pub const Error = error{
    SqliteOpenFailed,
    SqliteExecFailed,
    SqlitePrepareFailed,
    SqliteBindFailed,
    SqliteStepFailed,
    InvalidInput,
    NotFound,
    OutOfMemory,
};

// ---------------------------------------------------------------- domain types

pub const Account = struct {
    id: i64,
    name: []const u8,
    kind: []const u8,
    balance_cents: i64 = 0,
};

pub const Category = struct {
    id: i64,
    name: []const u8,
    is_income: bool,
    monthly_budget_cents: i64 = 0,
    /// Positive total of activity in this category (expense magnitude or income total).
    total_cents: i64 = 0,
};

/// A cached row. Its strings are valid until the next `reload` (or `close`); notes are
/// not cached, read them with `Store.notesFor`.
pub const Transaction = struct {
    id: i64,
    date: lt.Date,
    time: lt.Time,
    account_id: i64,
    /// Borrowed from `Store.accounts`.
    account_name: []const u8,
    category_id: i64,
    /// Borrowed from `Store.categories`.
    category_name: []const u8,
    is_income: bool,
    payee: []const u8,
    amount_cents: i64,
    cleared: bool,
};

pub const TransactionInput = struct {
    date: lt.Date,
    time: lt.Time,
    account_id: i64,
    category_id: i64,
    payee: []const u8,
    amount_cents: i64,
    cleared: bool,
    notes: []const u8,
};

pub const Filter = struct {
    query: []const u8 = "",
    account_id: ?i64 = null,
    category_id: ?i64 = null,
    date_from: ?lt.Date = null,
    date_to: ?lt.Date = null,
    uncleared_only: bool = false,
};

pub const Summary = struct {
    count: usize = 0,
    income_cents: i64 = 0,
    expense_cents: i64 = 0,
    net_cents: i64 = 0,
    uncleared_count: usize = 0,
};

const schema_sql: [:0]const u8 =
    \\PRAGMA foreign_keys = ON;
    \\CREATE TABLE IF NOT EXISTS accounts (
    \\    id   INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    name TEXT NOT NULL UNIQUE,
    \\    kind TEXT NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS categories (
    \\    id                   INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    name                 TEXT NOT NULL UNIQUE,
    \\    is_income            INTEGER NOT NULL DEFAULT 0,
    \\    monthly_budget_cents INTEGER NOT NULL DEFAULT 0
    \\);
    \\CREATE TABLE IF NOT EXISTS transactions (
    \\    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    tx_date      TEXT NOT NULL,
    \\    tx_time      TEXT NOT NULL,
    \\    account_id   INTEGER NOT NULL REFERENCES accounts(id),
    \\    category_id  INTEGER NOT NULL REFERENCES categories(id),
    \\    payee        TEXT NOT NULL,
    \\    amount_cents INTEGER NOT NULL,
    \\    cleared      INTEGER NOT NULL DEFAULT 0,
    \\    notes        TEXT NOT NULL DEFAULT ''
    \\);
    \\DROP INDEX IF EXISTS idx_tx_date;
    \\CREATE INDEX IF NOT EXISTS idx_tx_datetime ON transactions(tx_date, tx_time);
    \\CREATE INDEX IF NOT EXISTS idx_tx_account  ON transactions(account_id);
    \\CREATE INDEX IF NOT EXISTS idx_tx_category ON transactions(category_id);
;

const seed_accounts = [_]struct { name: []const u8, kind: []const u8 }{
    .{ .name = "Checking", .kind = "Bank" },
    .{ .name = "Savings", .kind = "Bank" },
    .{ .name = "Credit Card", .kind = "Credit" },
    .{ .name = "Cash", .kind = "Cash" },
};

const seed_cats = [_]struct { name: []const u8, income: i64, budget: i64 }{
    .{ .name = "Salary", .income = 1, .budget = 0 },
    .{ .name = "Freelance", .income = 1, .budget = 0 },
    .{ .name = "Housing", .income = 0, .budget = 1600_00 },
    .{ .name = "Groceries", .income = 0, .budget = 550_00 },
    .{ .name = "Dining", .income = 0, .budget = 250_00 },
    .{ .name = "Utilities", .income = 0, .budget = 220_00 },
    .{ .name = "Transport", .income = 0, .budget = 180_00 },
    .{ .name = "Entertainment", .income = 0, .budget = 150_00 },
    .{ .name = "Health", .income = 0, .budget = 120_00 },
    .{ .name = "Subscriptions", .income = 0, .budget = 90_00 },
};

// ---------------------------------------------------------------- Store

pub const Store = struct {
    gpa: std.mem.Allocator,
    db: ?*sqlite3 = null,
    path: []u8 = &.{},
    /// Holds the strings of `accounts` and `categories`; reset when they are loaded again.
    arena: std.heap.ArenaAllocator,
    /// Holds the strings of `rows`; reset when rows are loaded again, swapped by `adoptRows`.
    rows_arena: std.heap.ArenaAllocator,
    /// Backs the slice `notesFor` returns.
    notes_buf: std.ArrayList(u8) = .empty,
    /// Account balances by account id. They cover all transactions whatever the filter, so
    /// a reload sums them only after the data changed (`balances_valid` false): a mutation
    /// through this store, or a commit by another connection.
    balance_cache: std.AutoHashMapUnmanaged(i64, i64) = .empty,
    balances_valid: bool = false,
    accounts: std.ArrayList(Account) = .empty,
    categories: std.ArrayList(Category) = .empty,
    rows: std.ArrayList(Transaction) = .empty,
    /// Borrowed slices pointing into `accounts` / `categories` for ComboBox and DataGrid choices.
    account_names: std.ArrayList([]const u8) = .empty,
    category_names: std.ArrayList([]const u8) = .empty,
    summary: Summary = .{},
    /// Last observed SQLite `PRAGMA data_version` (changes only on commits by other connections).
    last_data_version: i64 = 0,
    err_buf: [256]u8 = @splat(0),
    err_len: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Store {
        return .{ .gpa = gpa, .arena = .init(gpa), .rows_arena = .init(gpa) };
    }

    pub fn deinit(self: *Store) void {
        self.close();
        self.accounts.deinit(self.gpa);
        self.categories.deinit(self.gpa);
        self.rows.deinit(self.gpa);
        self.account_names.deinit(self.gpa);
        self.category_names.deinit(self.gpa);
        self.notes_buf.deinit(self.gpa);
        self.balance_cache.deinit(self.gpa);
        self.arena.deinit();
        self.rows_arena.deinit();
    }

    pub fn close(self: *Store) void {
        self.balances_valid = false;
        self.freeCaches();
        self.last_data_version = 0;
        if (self.db) |h| {
            _ = sqlite3_close_v2(h);
            self.db = null;
        }
        if (self.path.len > 0) {
            self.gpa.free(self.path);
            self.path = &.{};
        }
    }

    pub fn lastError(self: *const Store) []const u8 {
        return self.err_buf[0..self.err_len];
    }

    fn setErr(self: *Store, msg: []const u8) void {
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.err_len = n;
    }

    fn captureDbErr(self: *Store) void {
        if (self.db) |h| {
            self.setErr(std.mem.span(sqlite3_errmsg(h)));
        }
    }

    fn freeCaches(self: *Store) void {
        self.freeLookups();
        self.freeRows();
    }

    fn freeLookups(self: *Store) void {
        self.accounts.clearRetainingCapacity();
        self.categories.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.account_names.clearRetainingCapacity();
        self.category_names.clearRetainingCapacity();
    }

    /// Drops the cached rows (keeping their memory for the next load).
    pub fn freeRows(self: *Store) void {
        self.rows.clearRetainingCapacity();
        _ = self.rows_arena.reset(.retain_capacity);
        self.summary = .{};
    }

    /// Makes a query running on this store's connection stop soon with an error. The one
    /// Store call that is safe from another thread while this store is in use; the
    /// connection must stay open meanwhile.
    pub fn interrupt(self: *Store) void {
        if (self.db) |h| sqlite3_interrupt(h);
    }

    fn execSql(self: *Store, sql: [:0]const u8) Error!void {
        const h = self.db orelse return Error.SqliteOpenFailed;
        var errmsg: ?[*:0]u8 = null;
        const rc = sqlite3_exec(h, sql, null, null, &errmsg);
        if (rc != SQLITE_OK) {
            if (errmsg) |m| {
                self.setErr(std.mem.span(m));
                sqlite3_free(m);
            } else self.captureDbErr();
            return Error.SqliteExecFailed;
        }
    }

    fn prepare(self: *Store, sql: []const u8) Error!*sqlite3_stmt {
        const h = self.db orelse return Error.SqliteOpenFailed;
        var stmt: ?*sqlite3_stmt = null;
        const rc = sqlite3_prepare_v2(h, sql.ptr, @intCast(sql.len), &stmt, null);
        if (rc != SQLITE_OK or stmt == null) {
            self.captureDbErr();
            return Error.SqlitePrepareFailed;
        }
        return stmt.?;
    }

    fn bindText(self: *Store, stmt: *sqlite3_stmt, idx: c_int, s: []const u8) Error!void {
        const ptr: [*]const u8 = if (s.len > 0) s.ptr else "".ptr;
        if (sqlite3_bind_text(stmt, idx, ptr, @intCast(s.len), SQLITE_TRANSIENT) != SQLITE_OK) {
            self.captureDbErr();
            return Error.SqliteBindFailed;
        }
    }

    fn bindInt(self: *Store, stmt: *sqlite3_stmt, idx: c_int, v: i64) Error!void {
        if (sqlite3_bind_int64(stmt, idx, v) != SQLITE_OK) {
            self.captureDbErr();
            return Error.SqliteBindFailed;
        }
    }

    fn colText(stmt: *sqlite3_stmt, col: c_int) []const u8 {
        const p = sqlite3_column_text(stmt, col) orelse return "";
        const len: usize = @intCast(@max(0, sqlite3_column_bytes(stmt, col)));
        return p[0..len];
    }

    /// Opens `path` (or `":memory:"`), ensures the schema exists, and seeds sample data if
    /// the database has no accounts yet. Loads only the account and category lists; call
    /// `reload` with the UI's filter to load rows and totals.
    pub fn open(self: *Store, path: []const u8, seed_if_empty: bool) Error!void {
        self.close();
        self.err_len = 0;
        const path_buf = try self.gpa.alloc(u8, path.len + 1);
        defer self.gpa.free(path_buf);
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const path_z: [*:0]const u8 = path_buf[0..path.len :0];

        var handle: ?*sqlite3 = null;
        const rc = sqlite3_open_v2(path_z, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, null);
        if (rc != SQLITE_OK or handle == null) {
            if (handle) |h| {
                self.setErr(std.mem.span(sqlite3_errmsg(h)));
                _ = sqlite3_close_v2(h);
            } else {
                self.setErr("Could not open SQLite database");
            }
            return Error.SqliteOpenFailed;
        }
        self.db = handle;
        errdefer self.close();

        self.path = try self.gpa.dupe(u8, path);
        _ = sqlite3_busy_timeout(handle.?, 5000);
        if (!std.mem.eql(u8, path, ":memory:")) {
            self.execSql("PRAGMA journal_mode = WAL;") catch {};
        }
        try self.execSql(schema_sql);

        if (seed_if_empty and try self.countAccounts() == 0) {
            try self.seedSampleData();
        }
        try self.loadLookupsOnly();
    }

    /// Drops and recreates all ledger tables in the current database and seeds fresh sample
    /// data. Like `open`, loads only the account and category lists; call `reload` next.
    pub fn resetSampleData(self: *Store) Error!void {
        self.balances_valid = false;
        try self.execSql(
            \\BEGIN TRANSACTION;
            \\DELETE FROM transactions;
            \\DELETE FROM categories;
            \\DELETE FROM accounts;
            \\DELETE FROM sqlite_sequence;
            \\COMMIT;
        );
        try self.seedSampleData();
        try self.loadLookupsOnly();
    }

    /// Opens a brand-new empty schema at `path` (dropping any existing ledger tables if `path`
    /// already existed) and optionally seeds sample data. Like `open`, loads only the account
    /// and category lists; call `reload` next.
    pub fn createNew(self: *Store, path: []const u8, seed: bool) Error!void {
        self.balances_valid = false;
        try self.open(path, false);
        try self.execSql(
            \\BEGIN TRANSACTION;
            \\DELETE FROM transactions;
            \\DELETE FROM categories;
            \\DELETE FROM accounts;
            \\COMMIT;
        );
        if (seed) try self.seedSampleData();
        try self.loadLookupsOnly();
    }

    fn countAccounts(self: *Store) Error!i64 {
        const stmt = try self.prepare("SELECT COUNT(*) FROM accounts");
        defer _ = sqlite3_finalize(stmt);
        return if (sqlite3_step(stmt) == SQLITE_ROW) sqlite3_column_int64(stmt, 0) else 0;
    }

    /// Inserts the fixed sample accounts and categories, returning their new row ids.
    fn insertSeedAccountsAndCategories(self: *Store, acc_ids: *[seed_accounts.len]i64, cat_ids: *[seed_cats.len]i64) Error!void {
        for (seed_accounts, 0..) |a, idx| {
            const s = try self.prepare("INSERT INTO accounts(name, kind) VALUES(?1, ?2)");
            defer _ = sqlite3_finalize(s);
            try self.bindText(s, 1, a.name);
            try self.bindText(s, 2, a.kind);
            if (sqlite3_step(s) != SQLITE_DONE) {
                self.captureDbErr();
                return Error.SqliteStepFailed;
            }
            acc_ids[idx] = sqlite3_last_insert_rowid(self.db.?);
        }
        for (seed_cats, 0..) |c, idx| {
            const s = try self.prepare("INSERT INTO categories(name, is_income, monthly_budget_cents) VALUES(?1, ?2, ?3)");
            defer _ = sqlite3_finalize(s);
            try self.bindText(s, 1, c.name);
            try self.bindInt(s, 2, c.income);
            try self.bindInt(s, 3, c.budget);
            if (sqlite3_step(s) != SQLITE_DONE) {
                self.captureDbErr();
                return Error.SqliteStepFailed;
            }
            cat_ids[idx] = sqlite3_last_insert_rowid(self.db.?);
        }
    }

    fn seedSampleData(self: *Store) Error!void {
        try self.execSql("BEGIN TRANSACTION;");
        errdefer self.execSql("ROLLBACK;") catch {};

        var acc_ids: [seed_accounts.len]i64 = undefined;
        var cat_ids: [seed_cats.len]i64 = undefined;
        try self.insertSeedAccountsAndCategories(&acc_ids, &cat_ids);

        // Seed 3 months of realistic transactions (Oct, Nov, Dec 2026).
        const TxSeed = struct {
            day: u8,
            hh: u8,
            mm: u8,
            acc: usize,
            cat: usize,
            payee: []const u8,
            cents: i64,
            cleared: i64,
            notes: []const u8,
        };
        const monthly = [_]TxSeed{
            .{ .day = 1, .hh = 8, .mm = 0, .acc = 0, .cat = 0, .payee = "Acme Corp Payroll", .cents = 4850_00, .cleared = 1, .notes = "Monthly salary deposit" },
            .{ .day = 1, .hh = 9, .mm = 15, .acc = 0, .cat = 2, .payee = "Harborview Apartments", .cents = -1550_00, .cleared = 1, .notes = "Monthly rent" },
            .{ .day = 3, .hh = 11, .mm = 30, .acc = 2, .cat = 3, .payee = "FreshMart Market", .cents = -142_85, .cleared = 1, .notes = "Weekly produce and pantry" },
            .{ .day = 5, .hh = 19, .mm = 10, .acc = 2, .cat = 4, .payee = "Bistro Verde", .cents = -64_50, .cleared = 1, .notes = "Dinner with friends" },
            .{ .day = 6, .hh = 7, .mm = 45, .acc = 0, .cat = 5, .payee = "Metro Electric & Gas", .cents = -118_40, .cleared = 1, .notes = "Auto-pay utility bill" },
            .{ .day = 8, .hh = 14, .mm = 20, .acc = 0, .cat = 5, .payee = "FiberNet Broadband", .cents = -69_99, .cleared = 1, .notes = "Home internet" },
            .{ .day = 9, .hh = 8, .mm = 35, .acc = 2, .cat = 6, .payee = "City Transit Pass", .cents = -72_00, .cleared = 1, .notes = "Commuter pass reload" },
            .{ .day = 10, .hh = 17, .mm = 50, .acc = 2, .cat = 3, .payee = "Greenleaf Grocers", .cents = -128_20, .cleared = 1, .notes = "Mid-month groceries" },
            .{ .day = 12, .hh = 12, .mm = 15, .acc = 3, .cat = 4, .payee = "Corner Coffee Roasters", .cents = -14_75, .cleared = 1, .notes = "Coffee and pastry" },
            .{ .day = 14, .hh = 20, .mm = 0, .acc = 2, .cat = 7, .payee = "Starlight Cinema", .cents = -38_00, .cleared = 1, .notes = "Two tickets and popcorn" },
            .{ .day = 15, .hh = 10, .mm = 0, .acc = 1, .cat = 1, .payee = "Design Advisory Invoice", .cents = 650_00, .cleared = 1, .notes = "Client UI review" },
            .{ .day = 16, .hh = 16, .mm = 10, .acc = 2, .cat = 9, .payee = "CloudStream & Music", .cents = -34_98, .cleared = 1, .notes = "Streaming bundle" },
            .{ .day = 18, .hh = 13, .mm = 40, .acc = 2, .cat = 3, .payee = "FreshMart Market", .cents = -136_10, .cleared = 1, .notes = "Household and produce" },
            .{ .day = 19, .hh = 9, .mm = 30, .acc = 0, .cat = 8, .payee = "Oakridge Pharmacy", .cents = -46_25, .cleared = 1, .notes = "Prescription refill" },
            .{ .day = 21, .hh = 18, .mm = 25, .acc = 2, .cat = 4, .payee = "Noodle House", .cents = -42_90, .cleared = 1, .notes = "Takeout dinner" },
            .{ .day = 23, .hh = 15, .mm = 5, .acc = 2, .cat = 6, .payee = "BlueSky Fuel", .cents = -54_60, .cleared = 1, .notes = "Fuel fill-up" },
            .{ .day = 25, .hh = 11, .mm = 45, .acc = 2, .cat = 3, .payee = "Farmers Co-op", .cents = -95_40, .cleared = 0, .notes = "Weekend farmers market" },
            .{ .day = 27, .hh = 21, .mm = 15, .acc = 2, .cat = 7, .payee = "Indie Bookshop", .cents = -52_30, .cleared = 0, .notes = "Technical books" },
            .{ .day = 28, .hh = 12, .mm = 50, .acc = 3, .cat = 4, .payee = "Harbor Bakery", .cents = -21_60, .cleared = 0, .notes = "Lunch sandwich" },
        };

        const months = [_]struct { year: i32, month: u8, variance: i64 }{
            .{ .year = 2026, .month = 10, .variance = 0 },
            .{ .year = 2026, .month = 11, .variance = 350 },
            .{ .year = 2026, .month = 12, .variance = -220 },
        };
        for (months) |mo| {
            for (monthly, 0..) |t, ti| {
                // Keep December mostly up to Dec 9 (plus a couple of scheduled/uncleared entries)
                // so the seed dates feel natural around December 2026.
                if (mo.month == 12 and t.day > 12) continue;
                const d: lt.Date = .{ .year = mo.year, .month = mo.month, .day = t.day };
                const tm: lt.Time = .{ .hour = t.hh, .minute = t.mm };
                const adj: i64 = if (t.cents < 0 and t.cat != 2) t.cents + (if (ti % 2 == 0) mo.variance else -mo.variance) else t.cents;
                const clr: i64 = if (mo.month == 12 and t.day >= 8) 0 else t.cleared;
                var dbuf: [16]u8 = undefined;
                var tbuf: [8]u8 = undefined;
                const dstr = d.iso(&dbuf);
                const tstr = std.fmt.bufPrint(&tbuf, "{d:0>2}:{d:0>2}", .{ tm.hour, tm.minute }) catch "00:00";

                const s = try self.prepare(
                    "INSERT INTO transactions(tx_date, tx_time, account_id, category_id, payee, amount_cents, cleared, notes) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
                );
                defer _ = sqlite3_finalize(s);
                try self.bindText(s, 1, dstr);
                try self.bindText(s, 2, tstr);
                try self.bindInt(s, 3, acc_ids[t.acc]);
                try self.bindInt(s, 4, cat_ids[t.cat]);
                try self.bindText(s, 5, t.payee);
                try self.bindInt(s, 6, adj);
                try self.bindInt(s, 7, clr);
                try self.bindText(s, 8, t.notes);
                if (sqlite3_step(s) != SQLITE_DONE) {
                    self.captureDbErr();
                    return Error.SqliteStepFailed;
                }
            }
        }

        try self.execSql("COMMIT;");
    }

    /// Fills the (empty) database with the sample accounts and categories plus `opts.rows`
    /// generated transactions, for testing the UI at scale. Values are deterministic for a
    /// given `opts.seed`; rows are inserted in date order, so ids follow the dates. Run it
    /// on a fresh file (`createNew(path, false)`); the in-memory caches are left empty, so
    /// call `reload` afterwards if this store is used further.
    pub fn generateBulk(self: *Store, opts: BulkOptions) Error!void {
        self.balances_valid = false;
        if (try self.countAccounts() != 0) {
            self.setErr("generateBulk needs an empty database");
            return Error.InvalidInput;
        }
        self.freeCaches();

        // Indexes are built once at the end, which is much faster than keeping them up to
        // date row by row; durability does not matter for a file built from scratch.
        try self.execSql(
            \\PRAGMA synchronous = OFF;
            \\DROP INDEX IF EXISTS idx_tx_datetime;
            \\DROP INDEX IF EXISTS idx_tx_account;
            \\DROP INDEX IF EXISTS idx_tx_category;
            \\BEGIN TRANSACTION;
        );
        errdefer self.execSql("ROLLBACK;") catch {};

        var acc_ids: [seed_accounts.len]i64 = undefined;
        var cat_ids: [seed_cats.len]i64 = undefined;
        try self.insertSeedAccountsAndCategories(&acc_ids, &cat_ids);

        const stmt = try self.prepare(
            "INSERT INTO transactions(tx_date, tx_time, account_id, category_id, payee, amount_cents, cleared, notes) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
        );
        defer _ = sqlite3_finalize(stmt);

        var prng = std.Random.DefaultPrng.init(opts.seed);
        const rnd = prng.random();

        const days: u64 = if (opts.days > 0) opts.days else std.math.clamp(opts.rows / 25, 90, 20 * 365);
        const start = opts.end_date.addDays(-@as(i64, @intCast(days - 1)));
        var total_weight: u32 = 0;
        for (bulk_profiles) |p| total_weight += p.weight;

        var minutes: std.ArrayList(u16) = .empty;
        defer minutes.deinit(self.gpa);
        var cats: std.ArrayList(u8) = .empty;
        defer cats.deinit(self.gpa);

        var done: u64 = 0;
        var day: u64 = 0;
        while (day < days) : (day += 1) {
            // Spread the rows evenly over the days, then put each day's rows in time order.
            const count: usize = @intCast(opts.rows * (day + 1) / days - opts.rows * day / days);
            if (count == 0) continue;
            const date = start.addDays(@intCast(day));
            var dbuf: [16]u8 = undefined;
            const dstr = date.iso(&dbuf);
            const recent = days - day <= 10; // the last ten days are partly uncleared

            try cats.resize(self.gpa, count);
            try minutes.resize(self.gpa, count);
            for (cats.items, minutes.items) |*c, *m| {
                c.* = pickProfile(rnd, total_weight);
                const p = bulk_profiles[c.*];
                const hour: u16 = rnd.intRangeAtMost(u8, p.hours[0], p.hours[1]);
                m.* = hour * 60 + rnd.uintLessThan(u16, 60);
            }
            // Sort (minute, category) pairs together by packing them into one key.
            const keys = minutes.items;
            for (keys, cats.items) |*k, c| k.* = k.* * 16 + c;
            std.mem.sortUnstable(u16, keys, {}, std.sort.asc(u16));

            for (keys) |key| {
                const p = bulk_profiles[key % 16];
                const minute = key / 16;
                var tbuf: [8]u8 = undefined;
                const tstr = std.fmt.bufPrint(&tbuf, "{d:0>2}:{d:0>2}", .{ minute / 60, minute % 60 }) catch "00:00";

                var pbuf: [64]u8 = undefined;
                const base = p.payees[rnd.uintLessThan(usize, p.payees.len)];
                const payee = if (p.branches and rnd.uintLessThan(u8, 100) < 45)
                    std.fmt.bufPrint(&pbuf, "{s} #{d:0>4}", .{ base, rnd.intRangeAtMost(u16, 1, 2400) }) catch base
                else
                    base;
                const notes = if (rnd.uintLessThan(u8, 100) < 15) "" else p.notes[rnd.uintLessThan(usize, p.notes.len)];

                // Skewed towards the low end of the range, like real spending.
                const f = rnd.float(f64);
                const span: f64 = @floatFromInt(p.cents[1] - p.cents[0]);
                const magnitude = p.cents[0] + @as(i64, @intFromFloat(span * f * f));
                const amount = if (seed_cats[p.cat].income != 0) magnitude else -magnitude;
                const account = acc_ids[p.accounts[rnd.uintLessThan(usize, p.accounts.len)]];
                const cleared: i64 = if (recent) @intFromBool(rnd.boolean()) else @intFromBool(rnd.uintLessThan(u8, 100) < 98);

                _ = sqlite3_reset(stmt);
                try self.bindText(stmt, 1, dstr);
                try self.bindText(stmt, 2, tstr);
                try self.bindInt(stmt, 3, account);
                try self.bindInt(stmt, 4, cat_ids[p.cat]);
                try self.bindText(stmt, 5, payee);
                try self.bindInt(stmt, 6, amount);
                try self.bindInt(stmt, 7, cleared);
                try self.bindText(stmt, 8, notes);
                if (sqlite3_step(stmt) != SQLITE_DONE) {
                    self.captureDbErr();
                    return Error.SqliteStepFailed;
                }
                done += 1;
                if (opts.progress) |cb| if (done % 100_000 == 0) cb(done, opts.rows);
            }
        }

        try self.execSql("COMMIT;");
        try self.execSql(schema_sql); // recreates the indexes
        self.execSql("PRAGMA wal_checkpoint(TRUNCATE);") catch {};
    }

    fn queryDataVersion(self: *Store) ?i64 {
        const stmt = self.prepare("PRAGMA data_version;") catch return null;
        defer _ = sqlite3_finalize(stmt);
        return if (sqlite3_step(stmt) == SQLITE_ROW) sqlite3_column_int64(stmt, 0) else null;
    }

    fn syncDataVersion(self: *Store) void {
        if (self.queryDataVersion()) |v| self.last_data_version = v;
    }

    /// Returns true when another connection or process has committed changes to the
    /// database since this store's last `reload`. Fast local header check; false for
    /// writes made by this same connection.
    pub fn hasExternalChange(self: *Store) bool {
        if (self.db == null) return false;
        const v = self.queryDataVersion() orelse return false;
        return v != self.last_data_version;
    }

    // ------------------------------------------------------------ queries

    /// Loads only the account and category lists, without balances, totals or rows: what
    /// a UI needs to build its pickers before its first `reload`.
    fn loadLookupsOnly(self: *Store) Error!void {
        self.freeCaches();
        self.summary = .{};
        try self.loadLookups(.{}, false);
        self.syncDataVersion();
    }

    /// Fills `accounts` and `categories` (and their name lists). With `totals`, also their
    /// balances and the category totals for the filter's date range (or the latest month).
    fn loadLookups(self: *Store, filter: Filter, totals: bool) Error!void {
        const arena = self.arena.allocator();
        // 1. Accounts, with balances summed again only when the data changed.
        {
            const sum_balances = totals and !self.balances_valid;
            const stmt = try self.prepare(if (sum_balances)
                \\SELECT a.id, a.name, a.kind, COALESCE(SUM(t.amount_cents), 0)
                \\FROM accounts a
                \\LEFT JOIN transactions t ON t.account_id = a.id
                \\GROUP BY a.id
                \\ORDER BY a.id ASC
            else
                \\SELECT id, name, kind, 0 FROM accounts ORDER BY id ASC
            );
            defer _ = sqlite3_finalize(stmt);
            while (true) {
                const rc = sqlite3_step(stmt);
                if (rc == SQLITE_DONE) break;
                if (rc != SQLITE_ROW) {
                    self.captureDbErr();
                    return Error.SqliteStepFailed;
                }
                const name = try arena.dupe(u8, colText(stmt, 1));
                const kind = try arena.dupe(u8, colText(stmt, 2));
                try self.accounts.append(self.gpa, .{
                    .id = sqlite3_column_int64(stmt, 0),
                    .name = name,
                    .kind = kind,
                    .balance_cents = if (sum_balances)
                        sqlite3_column_int64(stmt, 3)
                    else if (totals)
                        self.balance_cache.get(sqlite3_column_int64(stmt, 0)) orelse 0
                    else
                        0,
                });
            }
            for (self.accounts.items) |a| try self.account_names.append(self.gpa, a.name);
            if (sum_balances) {
                self.balance_cache.clearRetainingCapacity();
                for (self.accounts.items) |a| try self.balance_cache.put(self.gpa, a.id, a.balance_cents);
                self.balances_valid = true;
            }
        }

        // 2. Categories with totals for the active date range (or the latest month when
        //    unfiltered). The totals are summed in a subquery limited by date, so SQLite reads
        //    only that range through idx_tx_datetime instead of every transaction.
        {
            var from_buf: [16]u8 = undefined;
            var to_buf: [16]u8 = undefined;
            var from_s: []const u8 = "0000-01-01";
            var to_s: []const u8 = "9999-12-31";
            if (filter.date_from != null or filter.date_to != null) {
                if (filter.date_from) |d| from_s = d.iso(&from_buf);
                if (filter.date_to) |d| to_s = d.iso(&to_buf);
            } else if (totals) {
                // The month of the newest transaction: "YYYY-MM-01" to "YYYY-MM-31" (dates
                // are ISO strings, so this covers any month). No transactions: no range.
                from_s = "~";
                to_s = "";
                const latest = try self.prepare("SELECT MAX(tx_date) FROM transactions");
                defer _ = sqlite3_finalize(latest);
                if (sqlite3_step(latest) == SQLITE_ROW) {
                    const max = colText(latest, 0);
                    if (max.len >= 7) {
                        from_s = std.fmt.bufPrint(&from_buf, "{s}-01", .{max[0..7]}) catch unreachable;
                        to_s = std.fmt.bufPrint(&to_buf, "{s}-31", .{max[0..7]}) catch unreachable;
                    }
                }
            }
            const sql = if (!totals)
                \\SELECT id, name, is_income, monthly_budget_cents, 0
                \\FROM categories
                \\ORDER BY is_income DESC, name ASC
            else
                \\SELECT c.id, c.name, c.is_income, c.monthly_budget_cents, COALESCE(s.total, 0)
                \\FROM categories c
                \\LEFT JOIN (
                \\    SELECT category_id, SUM(ABS(amount_cents)) AS total
                \\    FROM transactions
                \\    WHERE tx_date >= ?1 AND tx_date <= ?2
                \\    GROUP BY category_id
                \\) s ON s.category_id = c.id
                \\ORDER BY c.is_income DESC, c.name ASC
            ;
            const stmt = try self.prepare(sql);
            defer _ = sqlite3_finalize(stmt);
            if (totals) {
                try self.bindText(stmt, 1, from_s);
                try self.bindText(stmt, 2, to_s);
            }
            while (true) {
                const rc = sqlite3_step(stmt);
                if (rc == SQLITE_DONE) break;
                if (rc != SQLITE_ROW) {
                    self.captureDbErr();
                    return Error.SqliteStepFailed;
                }
                const name = try arena.dupe(u8, colText(stmt, 1));
                try self.categories.append(self.gpa, .{
                    .id = sqlite3_column_int64(stmt, 0),
                    .name = name,
                    .is_income = sqlite3_column_int64(stmt, 2) != 0,
                    .monthly_budget_cents = sqlite3_column_int64(stmt, 3),
                    .total_cents = sqlite3_column_int64(stmt, 4),
                });
            }
            for (self.categories.items) |c| try self.category_names.append(self.gpa, c.name);
        }
    }

    /// Refreshes accounts (with live balances), categories (with spend/income totals),
    /// filtered transactions, and the summary from SQLite.
    pub fn reload(self: *Store, filter: Filter) Error!void {
        if (self.hasExternalChange()) self.balances_valid = false;
        self.freeCaches();
        try self.loadLookups(filter, true);
        try self.loadRows(filter);
        self.resolveNames();
        self.syncDataVersion();
    }

    /// Takes the rows and summary that `from` loaded (with `loadRows`, for `filter`) and
    /// refreshes this store's accounts and categories for the same filter, as `reload`
    /// would. `from` gets this store's old row buffers back, emptied, for its next load.
    /// The two stores must be on the same database and not in use elsewhere meanwhile.
    pub fn adoptRows(self: *Store, filter: Filter, from: *Store) Error!void {
        if (self.hasExternalChange()) self.balances_valid = false;
        self.freeLookups();
        try self.loadLookups(filter, true);
        std.mem.swap(std.ArrayList(Transaction), &self.rows, &from.rows);
        std.mem.swap(std.heap.ArenaAllocator, &self.rows_arena, &from.rows_arena);
        self.summary = from.summary;
        from.freeRows();
        self.resolveNames();
        self.syncDataVersion();
    }

    /// Points each row's account and category names at this store's cached lists.
    fn resolveNames(self: *Store) void {
        // Few accounts and categories: a linear search per row beats hashing here, with
        // the last match remembered since neighbouring rows often share them.
        var acc: ?*const Account = null;
        var cat: ?*const Category = null;
        for (self.rows.items) |*r| {
            if (acc == null or acc.?.id != r.account_id) {
                acc = null;
                for (self.accounts.items) |*a| if (a.id == r.account_id) {
                    acc = a;
                    break;
                };
            }
            if (cat == null or cat.?.id != r.category_id) {
                cat = null;
                for (self.categories.items) |*c| if (c.id == r.category_id) {
                    cat = c;
                    break;
                };
            }
            r.account_name = if (acc) |a| a.name else "";
            r.category_name = if (cat) |c| c.name else "";
        }
    }

    /// Loads the filtered transactions and their summary, replacing `rows`; account and
    /// category names are left empty (`reload` and `adoptRows` fill them). The summary is
    /// added up from the loaded rows, which are all the matching ones; a store that loads
    /// only a window of rows would need an SQL aggregate over the same filter instead.
    /// Fails with `SqliteStepFailed` (rows left empty) when `interrupt` stops it.
    pub fn loadRows(self: *Store, filter: Filter) Error!void {
        self.freeRows();
        errdefer self.freeRows();
        const arena = self.rows_arena.allocator();
        // Build the WHERE clause for the filtered transactions.
        var where: std.ArrayList(u8) = .empty;
        defer where.deinit(self.gpa);
        try where.appendSlice(self.gpa, " WHERE 1=1");
        const trimmed_q = std.mem.trim(u8, filter.query, &std.ascii.whitespace);
        if (trimmed_q.len > 0) try where.appendSlice(self.gpa, " AND (t.payee LIKE ?1 OR t.notes LIKE ?1 OR c.name LIKE ?1 OR a.name LIKE ?1)");
        if (filter.account_id != null) try where.appendSlice(self.gpa, " AND t.account_id = ?2");
        if (filter.category_id != null) try where.appendSlice(self.gpa, " AND t.category_id = ?3");
        if (filter.date_from != null) try where.appendSlice(self.gpa, " AND t.tx_date >= ?4");
        if (filter.date_to != null) try where.appendSlice(self.gpa, " AND t.tx_date <= ?5");
        if (filter.uncleared_only) try where.appendSlice(self.gpa, " AND t.cleared = 0");

        var like_buf: std.ArrayList(u8) = .empty;
        defer like_buf.deinit(self.gpa);
        if (trimmed_q.len > 0) {
            try like_buf.append(self.gpa, '%');
            try like_buf.appendSlice(self.gpa, trimmed_q);
            try like_buf.append(self.gpa, '%');
        }
        var from_buf: [16]u8 = undefined;
        var to_buf: [16]u8 = undefined;

        const bindFilter = struct {
            fn apply(st: *Store, stmt: *sqlite3_stmt, flt: Filter, like_s: []const u8, fb: *[16]u8, tb: *[16]u8) Error!void {
                if (like_s.len > 0) try st.bindText(stmt, 1, like_s);
                if (flt.account_id) |aid| try st.bindInt(stmt, 2, aid);
                if (flt.category_id) |cid| try st.bindInt(stmt, 3, cid);
                if (flt.date_from) |d| try st.bindText(stmt, 4, d.iso(fb));
                if (flt.date_to) |d| try st.bindText(stmt, 5, d.iso(tb));
            }
        }.apply;

        {
            var sql: std.ArrayList(u8) = .empty;
            defer sql.deinit(self.gpa);
            try sql.appendSlice(self.gpa,
                \\SELECT t.id, t.tx_date, t.tx_time, t.account_id,
                \\       t.category_id, c.is_income, t.payee,
                \\       t.amount_cents, t.cleared
                \\FROM transactions t
                \\JOIN accounts a ON a.id = t.account_id
                \\JOIN categories c ON c.id = t.category_id
            );
            try sql.appendSlice(self.gpa, where.items);
            // Newest first. idx_tx_datetime is ascending (ending in the rowid), so SQLite reads
            // it backwards in exactly this order; a DESC index made it sort the ties by id itself.
            try sql.appendSlice(self.gpa, " ORDER BY t.tx_date DESC, t.tx_time DESC, t.id DESC");

            const stmt = try self.prepare(sql.items);
            defer _ = sqlite3_finalize(stmt);
            try bindFilter(self, stmt, filter, like_buf.items, &from_buf, &to_buf);

            var sum: Summary = .{};
            while (true) {
                const rc = sqlite3_step(stmt);
                if (rc == SQLITE_DONE) break;
                if (rc != SQLITE_ROW) {
                    self.captureDbErr();
                    return Error.SqliteStepFailed;
                }
                const d = lt.datetime.parseDate(colText(stmt, 1), .iso, .{ .year = 2026, .month = 1, .day = 1 }) orelse lt.Date{ .year = 2026, .month = 1, .day = 1 };
                const tm = lt.datetime.parseTime(colText(stmt, 2)) orelse lt.Time{ .hour = 0, .minute = 0 };
                try self.rows.append(self.gpa, .{
                    .id = sqlite3_column_int64(stmt, 0),
                    .date = d,
                    .time = tm,
                    .account_id = sqlite3_column_int64(stmt, 3),
                    .account_name = "",
                    .category_id = sqlite3_column_int64(stmt, 4),
                    .category_name = "",
                    .is_income = sqlite3_column_int64(stmt, 5) != 0,
                    .payee = try arena.dupe(u8, colText(stmt, 6)),
                    .amount_cents = sqlite3_column_int64(stmt, 7),
                    .cleared = sqlite3_column_int64(stmt, 8) != 0,
                });
                const r = &self.rows.items[self.rows.items.len - 1];
                if (r.amount_cents > 0) sum.income_cents += r.amount_cents else sum.expense_cents -= r.amount_cents;
                if (!r.cleared) sum.uncleared_count += 1;
            }
            sum.count = self.rows.items.len;
            sum.net_cents = sum.income_cents - sum.expense_cents;
            self.summary = sum;
        }
    }

    /// Reads one transaction's notes (rows do not carry them). The slice stays valid until
    /// the next call; "" when the transaction does not exist.
    pub fn notesFor(self: *Store, id: i64) Error![]const u8 {
        const stmt = try self.prepare("SELECT notes FROM transactions WHERE id=?1");
        defer _ = sqlite3_finalize(stmt);
        try self.bindInt(stmt, 1, id);
        self.notes_buf.clearRetainingCapacity();
        switch (sqlite3_step(stmt)) {
            SQLITE_ROW => try self.notes_buf.appendSlice(self.gpa, colText(stmt, 0)),
            SQLITE_DONE => {},
            else => {
                self.captureDbErr();
                return Error.SqliteStepFailed;
            },
        }
        return self.notes_buf.items;
    }

    // ------------------------------------------------------------ mutations

    pub fn insertTransaction(self: *Store, in: TransactionInput) Error!i64 {
        self.balances_valid = false;
        const payee = std.mem.trim(u8, in.payee, &std.ascii.whitespace);
        if (payee.len == 0) {
            self.setErr("Payee cannot be empty");
            return Error.InvalidInput;
        }
        var dbuf: [16]u8 = undefined;
        var tbuf: [8]u8 = undefined;
        const dstr = in.date.iso(&dbuf);
        const tstr = std.fmt.bufPrint(&tbuf, "{d:0>2}:{d:0>2}", .{ in.time.hour, in.time.minute }) catch "00:00";

        const stmt = try self.prepare(
            "INSERT INTO transactions(tx_date, tx_time, account_id, category_id, payee, amount_cents, cleared, notes) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
        );
        defer _ = sqlite3_finalize(stmt);
        try self.bindText(stmt, 1, dstr);
        try self.bindText(stmt, 2, tstr);
        try self.bindInt(stmt, 3, in.account_id);
        try self.bindInt(stmt, 4, in.category_id);
        try self.bindText(stmt, 5, payee);
        try self.bindInt(stmt, 6, in.amount_cents);
        try self.bindInt(stmt, 7, if (in.cleared) 1 else 0);
        try self.bindText(stmt, 8, in.notes);
        if (sqlite3_step(stmt) != SQLITE_DONE) {
            self.captureDbErr();
            return Error.SqliteStepFailed;
        }
        return sqlite3_last_insert_rowid(self.db.?);
    }

    pub fn updateTransaction(self: *Store, id: i64, in: TransactionInput) Error!void {
        self.balances_valid = false;
        const payee = std.mem.trim(u8, in.payee, &std.ascii.whitespace);
        if (payee.len == 0) {
            self.setErr("Payee cannot be empty");
            return Error.InvalidInput;
        }
        var dbuf: [16]u8 = undefined;
        var tbuf: [8]u8 = undefined;
        const dstr = in.date.iso(&dbuf);
        const tstr = std.fmt.bufPrint(&tbuf, "{d:0>2}:{d:0>2}", .{ in.time.hour, in.time.minute }) catch "00:00";

        const stmt = try self.prepare(
            "UPDATE transactions SET tx_date=?1, tx_time=?2, account_id=?3, category_id=?4, payee=?5, amount_cents=?6, cleared=?7, notes=?8 WHERE id=?9",
        );
        defer _ = sqlite3_finalize(stmt);
        try self.bindText(stmt, 1, dstr);
        try self.bindText(stmt, 2, tstr);
        try self.bindInt(stmt, 3, in.account_id);
        try self.bindInt(stmt, 4, in.category_id);
        try self.bindText(stmt, 5, payee);
        try self.bindInt(stmt, 6, in.amount_cents);
        try self.bindInt(stmt, 7, if (in.cleared) 1 else 0);
        try self.bindText(stmt, 8, in.notes);
        try self.bindInt(stmt, 9, id);
        if (sqlite3_step(stmt) != SQLITE_DONE) {
            self.captureDbErr();
            return Error.SqliteStepFailed;
        }
    }

    pub fn deleteTransaction(self: *Store, id: i64) Error!void {
        self.balances_valid = false;
        const stmt = try self.prepare("DELETE FROM transactions WHERE id=?1");
        defer _ = sqlite3_finalize(stmt);
        try self.bindInt(stmt, 1, id);
        if (sqlite3_step(stmt) != SQLITE_DONE) {
            self.captureDbErr();
            return Error.SqliteStepFailed;
        }
    }

    pub fn duplicateTransaction(self: *Store, id: i64) Error!i64 {
        self.balances_valid = false;
        const stmt = try self.prepare(
            \\INSERT INTO transactions(tx_date, tx_time, account_id, category_id, payee, amount_cents, cleared, notes)
            \\SELECT tx_date, tx_time, account_id, category_id, payee, amount_cents, 0, notes
            \\FROM transactions WHERE id=?1
        );
        defer _ = sqlite3_finalize(stmt);
        try self.bindInt(stmt, 1, id);
        if (sqlite3_step(stmt) != SQLITE_DONE) {
            self.captureDbErr();
            return Error.SqliteStepFailed;
        }
        return sqlite3_last_insert_rowid(self.db.?);
    }

    pub fn updateCategoryBudget(self: *Store, category_id: i64, budget_cents: i64) Error!void {
        const clamped = @max(0, budget_cents);
        const stmt = try self.prepare("UPDATE categories SET monthly_budget_cents=?1 WHERE id=?2");
        defer _ = sqlite3_finalize(stmt);
        try self.bindInt(stmt, 1, clamped);
        try self.bindInt(stmt, 2, category_id);
        if (sqlite3_step(stmt) != SQLITE_DONE) {
            self.captureDbErr();
            return Error.SqliteStepFailed;
        }
    }

    // ------------------------------------------------------------ lookup helpers

    pub fn findAccountByName(self: *const Store, name: []const u8) ?i64 {
        for (self.accounts.items) |a| if (std.mem.eql(u8, a.name, name)) return a.id;
        return null;
    }

    pub fn findCategoryByName(self: *const Store, name: []const u8) ?i64 {
        for (self.categories.items) |c| if (std.mem.eql(u8, c.name, name)) return c.id;
        return null;
    }

    pub fn accountIndex(self: *const Store, id: i64) ?usize {
        for (self.accounts.items, 0..) |a, i| if (a.id == id) return i;
        return null;
    }

    pub fn categoryIndex(self: *const Store, id: i64) ?usize {
        for (self.categories.items, 0..) |c, i| if (c.id == id) return i;
        return null;
    }

    pub fn categoryById(self: *const Store, id: i64) ?*const Category {
        for (self.categories.items) |*c| if (c.id == id) return c;
        return null;
    }

    pub fn rowIndexById(self: *const Store, id: i64) ?usize {
        for (self.rows.items, 0..) |r, i| if (r.id == id) return i;
        return null;
    }
};

// ---------------------------------------------------------------- bulk data

pub const BulkOptions = struct {
    rows: u64,
    /// Seed for the generator: the same seed and options give the same file.
    seed: u64 = 1,
    /// Date of the newest transactions; the range runs back from here.
    end_date: lt.Date = .{ .year = 2026, .month = 12, .day = 9 },
    /// Days the transactions span; 0 picks about 25 a day, between 90 days and 20 years.
    days: u32 = 0,
    /// Called every 100,000 rows.
    progress: ?*const fn (done: u64, total: u64) void = null,
};

/// How generated transactions of one category look. Indexes refer to `seed_accounts`
/// and `seed_cats`.
const BulkProfile = struct {
    cat: u8,
    weight: u8,
    accounts: []const u8,
    cents: [2]i64,
    hours: [2]u8,
    /// Chains: some payees get a store number, e.g. "FreshMart Market #0412".
    branches: bool = false,
    payees: []const []const u8,
    notes: []const []const u8,
};

const bulk_profiles = [_]BulkProfile{
    .{ .cat = 0, .weight = 1, .accounts = &.{0}, .cents = .{ 3200_00, 6400_00 }, .hours = .{ 6, 9 }, .payees = &.{ "Acme Corp Payroll", "Northwind Payroll", "Contoso Ltd Payroll" }, .notes = &.{ "Monthly salary deposit", "Salary", "Bonus included", "Payroll deposit" } },
    .{ .cat = 1, .weight = 2, .accounts = &.{ 0, 1 }, .cents = .{ 150_00, 2400_00 }, .hours = .{ 8, 18 }, .payees = &.{ "Design Advisory Invoice", "Pixel & Grid Studio", "Brightline Consulting", "Open Source Sponsor", "Workshop Honorarium", "Technical Writing Gig" }, .notes = &.{ "Client UI review", "Invoice paid", "Prototype milestone", "Accessibility audit", "Conference talk" } },
    .{ .cat = 2, .weight = 2, .accounts = &.{0}, .cents = .{ 85_00, 1650_00 }, .hours = .{ 8, 12 }, .payees = &.{ "Harborview Apartments", "Lakeside Property Mgmt", "HomeFix Hardware", "Ace Plumbing", "Renters Insurance Co" }, .notes = &.{ "Monthly rent", "Repair", "Insurance premium", "Furniture", "Maintenance" } },
    .{ .cat = 3, .weight = 22, .accounts = &.{ 2, 2, 0, 3 }, .cents = .{ 4_50, 260_00 }, .hours = .{ 8, 21 }, .branches = true, .payees = &.{ "FreshMart Market", "Greenleaf Grocers", "Farmers Co-op", "Valley Foods", "SaveMore Supermarket", "Corner Deli", "Organic Pantry", "Bulk Barn" }, .notes = &.{ "Weekly produce and pantry", "Mid-month groceries", "Household and produce", "Weekend farmers market", "Snacks", "Party supplies", "Quick top-up" } },
    .{ .cat = 4, .weight = 20, .accounts = &.{ 2, 2, 3 }, .cents = .{ 3_25, 140_00 }, .hours = .{ 7, 22 }, .branches = true, .payees = &.{ "Bistro Verde", "Corner Coffee Roasters", "Noodle House", "Harbor Bakery", "Taco Fiesta", "Sushi Garden", "Pizza Napoli", "The Burger Joint", "Curry Leaf", "Juice Bar" }, .notes = &.{ "Dinner with friends", "Coffee and pastry", "Takeout dinner", "Lunch sandwich", "Team lunch", "Date night", "Breakfast meeting" } },
    .{ .cat = 5, .weight = 5, .accounts = &.{0}, .cents = .{ 25_00, 240_00 }, .hours = .{ 6, 15 }, .payees = &.{ "Metro Electric & Gas", "FiberNet Broadband", "City Water Dept", "Mobile One Wireless", "Waste Services" }, .notes = &.{ "Auto-pay utility bill", "Home internet", "Water and sewer", "Phone plan", "Quarterly bill" } },
    .{ .cat = 6, .weight = 15, .accounts = &.{ 2, 0, 3 }, .cents = .{ 2_75, 95_00 }, .hours = .{ 6, 22 }, .branches = true, .payees = &.{ "City Transit Pass", "BlueSky Fuel", "QuickRide Taxi", "Downtown Parking", "Metro Rail", "Bike Share", "AutoCare Service" }, .notes = &.{ "Commuter pass reload", "Fuel fill-up", "Ride home", "Parking", "Oil change", "Airport transfer" } },
    .{ .cat = 7, .weight = 12, .accounts = &.{ 2, 3 }, .cents = .{ 5_00, 180_00 }, .hours = .{ 10, 23 }, .payees = &.{ "Starlight Cinema", "Indie Bookshop", "Game Haven", "City Museum", "Concert Hall", "Bowling Lanes", "Vinyl Records", "Escape Room Co" }, .notes = &.{ "Two tickets and popcorn", "Technical books", "Board game night", "Exhibition", "Live music", "Birthday outing" } },
    .{ .cat = 8, .weight = 6, .accounts = &.{ 0, 2 }, .cents = .{ 8_00, 320_00 }, .hours = .{ 8, 19 }, .branches = true, .payees = &.{ "Oakridge Pharmacy", "Wellness Clinic", "Smile Dental", "FitLife Gym", "Vision Center" }, .notes = &.{ "Prescription refill", "Checkup copay", "Dental cleaning", "Gym membership", "Vitamins", "New glasses" } },
    .{ .cat = 9, .weight = 6, .accounts = &.{2}, .cents = .{ 2_99, 34_99 }, .hours = .{ 0, 23 }, .payees = &.{ "CloudStream & Music", "NewsDaily Digital", "CodeHost Pro", "PhotoCloud Storage", "Podcast Plus", "Language App" }, .notes = &.{ "Streaming bundle", "Monthly subscription", "Annual plan", "Cloud storage", "Renewal" } },
};

fn pickProfile(rnd: std.Random, total_weight: u32) u8 {
    var r = rnd.uintLessThan(u32, total_weight);
    for (bulk_profiles, 0..) |p, i| {
        if (r < p.weight) return @intCast(i);
        r -= p.weight;
    }
    return bulk_profiles.len - 1;
}

/// Formats exact integer cents as currency with thousands separators, e.g. "-$1,234.50" or "$42.00".
pub fn formatMoney(buf: []u8, cents: i64) []const u8 {
    const neg = cents < 0;
    const abs_val: u64 = @abs(cents);
    const whole = abs_val / 100;
    const frac = abs_val % 100;

    var wbuf: [32]u8 = undefined;
    const wstr = std.fmt.bufPrint(&wbuf, "{d}", .{whole}) catch return "";

    var out_i: usize = 0;
    const push = struct {
        fn ch(dst: []u8, pos: *usize, c: u8) void {
            if (pos.* < dst.len) {
                dst[pos.*] = c;
                pos.* += 1;
            }
        }
    }.ch;
    if (neg) push(buf, &out_i, '-');
    push(buf, &out_i, '$');
    for (wstr, 0..) |c, idx| {
        const rem = wstr.len - idx;
        if (idx > 0 and rem % 3 == 0) push(buf, &out_i, ',');
        push(buf, &out_i, c);
    }
    push(buf, &out_i, '.');
    push(buf, &out_i, @intCast('0' + frac / 10));
    push(buf, &out_i, @intCast('0' + frac % 10));
    return buf[0..out_i];
}

// ---------------------------------------------------------------- unit tests

const testing = std.testing;

test "sqlite store: open, seed, CRUD, filter, aggregates, budgets, errors" {
    var st = Store.init(testing.allocator);
    defer st.deinit();

    try st.open(":memory:", true);
    // open loads the lists but no rows.
    try testing.expect(st.accounts.items.len == 4);
    try testing.expectEqual(@as(usize, 0), st.rows.items.len);
    try st.reload(.{});
    try testing.expect(st.accounts.items.len == 4);
    try testing.expect(st.categories.items.len == 10);
    try testing.expect(st.rows.items.len > 30);
    try testing.expectEqual(st.rows.items.len, st.summary.count);
    try testing.expect(st.summary.income_cents > 0);
    try testing.expect(st.summary.expense_cents > 0);
    try testing.expectEqual(st.summary.income_cents - st.summary.expense_cents, st.summary.net_cents);

    // Insert a transaction and verify it appears under search + account + category + date filters.
    const checking_id = st.findAccountByName("Checking").?;
    const dining_id = st.findCategoryByName("Dining").?;
    const new_id = try st.insertTransaction(.{
        .date = .{ .year = 2026, .month = 12, .day = 9 },
        .time = .{ .hour = 13, .minute = 45 },
        .account_id = checking_id,
        .category_id = dining_id,
        .payee = "Unique Sushi Place",
        .amount_cents = -3750,
        .cleared = false,
        .notes = "Team lunch",
    });
    try st.reload(.{
        .query = "Sushi",
        .account_id = checking_id,
        .category_id = dining_id,
        .date_from = .{ .year = 2026, .month = 12, .day = 1 },
        .date_to = .{ .year = 2026, .month = 12, .day = 31 },
        .uncleared_only = true,
    });
    try testing.expectEqual(@as(usize, 1), st.rows.items.len);
    try testing.expectEqual(new_id, st.rows.items[0].id);
    try testing.expectEqual(@as(i64, -3750), st.summary.net_cents);
    try testing.expectEqual(@as(usize, 1), st.summary.uncleared_count);

    // Update transaction and mark cleared.
    try st.updateTransaction(new_id, .{
        .date = .{ .year = 2026, .month = 12, .day = 9 },
        .time = .{ .hour = 14, .minute = 0 },
        .account_id = checking_id,
        .category_id = dining_id,
        .payee = "Unique Sushi Place",
        .amount_cents = -4100,
        .cleared = true,
        .notes = "Updated tip",
    });
    try st.reload(.{ .query = "Sushi" });
    try testing.expectEqual(@as(usize, 1), st.rows.items.len);
    try testing.expectEqual(@as(i64, -4100), st.rows.items[0].amount_cents);
    try testing.expect(st.rows.items[0].cleared);
    try testing.expectEqualStrings("Checking", st.rows.items[0].account_name);
    try testing.expectEqualStrings("Dining", st.rows.items[0].category_name);
    try testing.expectEqualStrings("Updated tip", try st.notesFor(new_id));
    // Notes are still searchable even though rows do not carry them.
    try st.reload(.{ .query = "Updated tip" });
    try testing.expectEqual(@as(usize, 1), st.rows.items.len);

    // Duplicate creates an uncleared copy; Delete removes both.
    const dup_id = try st.duplicateTransaction(new_id);
    try testing.expect(dup_id != new_id);
    try st.reload(.{ .query = "Sushi" });
    try testing.expectEqual(@as(usize, 2), st.rows.items.len);
    try st.deleteTransaction(dup_id);
    try st.deleteTransaction(new_id);
    try st.reload(.{ .query = "Sushi" });
    try testing.expectEqual(@as(usize, 0), st.rows.items.len);

    // Balances follow mutations but are not summed again for a filter change.
    const checking_before = st.accounts.items[st.accountIndex(checking_id).?].balance_cents;
    const extra = try st.insertTransaction(.{
        .date = .{ .year = 2026, .month = 12, .day = 9 },
        .time = .{ .hour = 9, .minute = 0 },
        .account_id = checking_id,
        .category_id = dining_id,
        .payee = "Balance Check",
        .amount_cents = -1234,
        .cleared = true,
        .notes = "",
    });
    try st.reload(.{ .query = "Balance Check" });
    try testing.expectEqual(checking_before - 1234, st.accounts.items[st.accountIndex(checking_id).?].balance_cents);
    try testing.expect(st.balances_valid);
    try st.reload(.{});
    try testing.expectEqual(checking_before - 1234, st.accounts.items[st.accountIndex(checking_id).?].balance_cents);
    try st.deleteTransaction(extra);
    try st.reload(.{});
    try testing.expectEqual(checking_before, st.accounts.items[st.accountIndex(checking_id).?].balance_cents);

    // Budget update persists.
    try st.updateCategoryBudget(dining_id, 420_00);
    try st.reload(.{});
    try testing.expectEqual(@as(i64, 420_00), st.categoryById(dining_id).?.monthly_budget_cents);

    // Validation & foreign-key errors surface cleanly.
    try testing.expectError(Error.InvalidInput, st.insertTransaction(.{
        .date = .{ .year = 2026, .month = 12, .day = 9 },
        .time = .{ .hour = 9, .minute = 0 },
        .account_id = checking_id,
        .category_id = dining_id,
        .payee = "   ",
        .amount_cents = -100,
        .cleared = false,
        .notes = "",
    }));
    try testing.expect(st.lastError().len > 0);
    try testing.expectError(Error.SqliteStepFailed, st.insertTransaction(.{
        .date = .{ .year = 2026, .month = 12, .day = 9 },
        .time = .{ .hour = 9, .minute = 0 },
        .account_id = 999_999,
        .category_id = dining_id,
        .payee = "Bad FK",
        .amount_cents = -100,
        .cleared = false,
        .notes = "",
    }));
    try testing.expect(st.lastError().len > 0);
}

test "formatMoney" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("$0.00", formatMoney(&buf, 0));
    try testing.expectEqualStrings("$42.05", formatMoney(&buf, 4205));
    try testing.expectEqualStrings("-$1,234.50", formatMoney(&buf, -123450));
    try testing.expectEqualStrings("$1,000,000.99", formatMoney(&buf, 100000099));
}

test "sqlite store: PRAGMA data_version detects commits from another connection" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);
    const db_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "shared.db" });
    defer testing.allocator.free(db_path);

    var a = Store.init(testing.allocator);
    defer a.deinit();
    var b = Store.init(testing.allocator);
    defer b.deinit();

    try a.open(db_path, true);
    try b.open(db_path, false);
    try a.reload(.{});
    try b.reload(.{});
    try testing.expect(!a.hasExternalChange());
    try testing.expect(!b.hasExternalChange());

    // Connection A inserts a transaction: A does not see an external change, B does.
    const acc_id = a.findAccountByName("Checking").?;
    const cat_id = a.findCategoryByName("Groceries").?;
    const inserted = try a.insertTransaction(.{
        .date = .{ .year = 2026, .month = 12, .day = 9 },
        .time = .{ .hour = 15, .minute = 0 },
        .account_id = acc_id,
        .category_id = cat_id,
        .payee = "Cross-App Market",
        .amount_cents = -1999,
        .cleared = false,
        .notes = "Added in counterpart app",
    });
    const acc_idx = b.accountIndex(acc_id).?;
    const b_balance = b.accounts.items[acc_idx].balance_cents;
    try a.reload(.{});
    try testing.expect(!a.hasExternalChange());
    try testing.expect(b.hasExternalChange());

    // After B reloads, it sees the new row and clears the external-change flag.
    try b.reload(.{});
    try testing.expect(!b.hasExternalChange());
    try testing.expect(b.rowIndexById(inserted) != null);
    // B sums its balances again for A's commit.
    try testing.expectEqual(b_balance - 1999, b.accounts.items[acc_idx].balance_cents);
}

test "sqlite store: generateBulk writes deterministic, date-ordered rows" {
    var sums: [2]i64 = undefined;
    for (&sums) |*sum| {
        var st = Store.init(testing.allocator);
        defer st.deinit();
        try st.open(":memory:", false);
        try st.generateBulk(.{ .rows = 5000, .seed = 7, .days = 30 });
        try st.reload(.{});
        try testing.expectEqual(@as(usize, 4), st.accounts.items.len);
        try testing.expectEqual(@as(usize, 10), st.categories.items.len);
        try testing.expectEqual(@as(usize, 5000), st.rows.items.len);
        // Newest first, ending on the default end date and spanning exactly 30 days.
        const newest = st.rows.items[0];
        const oldest = st.rows.items[st.rows.items.len - 1];
        try testing.expect(newest.date.eql(.{ .year = 2026, .month = 12, .day = 9 }));
        try testing.expect(oldest.date.eql(.{ .year = 2026, .month = 11, .day = 10 }));
        // Ids follow the dates.
        try testing.expect(newest.id > oldest.id);
        try testing.expect(st.summary.uncleared_count > 0);
        try testing.expect(st.summary.income_cents > 0 and st.summary.expense_cents > 0);
        sum.* = st.summary.net_cents;
        try expectTotalsMatchRows(&st, .{ .year = 2026, .month = 12, .day = 1 }, .{ .year = 2026, .month = 12, .day = 31 });
        try expectSummaryMatchesRows(&st);
        // With a date range, the totals cover that range; the summary covers the filtered rows.
        const from: lt.Date = .{ .year = 2026, .month = 11, .day = 20 };
        const to: lt.Date = .{ .year = 2026, .month = 11, .day = 30 };
        try st.reload(.{ .date_from = from, .date_to = to, .uncleared_only = false });
        try expectTotalsMatchRows(&st, from, to);
        try expectSummaryMatchesRows(&st);
        try st.reload(.{ .query = "#04", .uncleared_only = true });
        try testing.expect(st.rows.items.len > 0);
        try expectSummaryMatchesRows(&st);
        // Refuses a database that already has data.
        try testing.expectError(Error.InvalidInput, st.generateBulk(.{ .rows = 10 }));
    }
    try testing.expectEqual(sums[0], sums[1]);
}

/// Checks each category's total against a sum over the loaded rows dated `from`..`to`
/// (the rows must include every transaction in that range).
fn expectTotalsMatchRows(st: *const Store, from: lt.Date, to: lt.Date) !void {
    for (st.categories.items) |c| {
        var want: i64 = 0;
        for (st.rows.items) |r| {
            if (r.category_id == c.id and r.date.order(from) != .lt and r.date.order(to) != .gt) want += @intCast(@abs(r.amount_cents));
        }
        try testing.expectEqual(want, c.total_cents);
    }
}

fn expectSummaryMatchesRows(st: *const Store) !void {
    var want: Summary = .{ .count = st.rows.items.len };
    for (st.rows.items) |r| {
        if (r.amount_cents > 0) want.income_cents += r.amount_cents else want.expense_cents -= r.amount_cents;
        if (!r.cleared) want.uncleared_count += 1;
    }
    want.net_cents = want.income_cents - want.expense_cents;
    try testing.expectEqual(want, st.summary);
}
