//! Runs the ledger's rows query on a worker thread, so the window stays responsive while
//! SQLite scans a large table (a search, a filter change).
//!
//! The worker has its own `Store` (its own connection to the same file; SQLite's WAL mode
//! lets it read while the UI's connection reads or writes). A new `request` or `cancel`
//! interrupts a query still running, and results of older requests are dropped, so typing
//! fast never queues up stale scans. When rows are ready, `on_ready` runs on the UI thread
//! (through `Platform.postToUi`); it calls `take`, which hands the rows to the UI's store
//! with `Store.adoptRows`. The UI's store keeps its old rows until then, so the grid always
//! has valid rows to paint.

const std = @import("std");
const lt = @import("lattice");
const db = @import("db.zig");

pub const RowLoader = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Where `on_ready` is posted; null calls it directly on the worker thread (tests).
    platform: ?*lt.Platform,
    on_ready: lt.Task,
    future: ?std.Io.Future(void) = null,

    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,

    // ---- shared, under `mutex`
    stop: bool = false,
    /// Bumped by every `request` and `cancel`; results of older generations are dropped.
    gen: u64 = 0,
    has_request: bool = false,
    path: std.ArrayList(u8) = .empty,
    filter: db.Filter = .{},
    query: std.ArrayList(u8) = .empty,
    /// The worker is running a query on `store` (`interrupt` stops it).
    busy: bool = false,
    /// `store` holds the finished rows (or the error) of generation `ready_gen`, and the
    /// worker waits until `take` collects them.
    ready: bool = false,
    ready_gen: u64 = 0,
    failed: bool = false,

    // ---- the worker's (and `take`'s, while `ready`)
    store: db.Store,
    work_filter: db.Filter = .{},
    work_query: std.ArrayList(u8) = .empty,
    work_path: std.ArrayList(u8) = .empty,
    err_buf: [256]u8 = @splat(0),
    err_len: usize = 0,

    /// Starts the worker thread. `on_ready` runs (on the UI thread when `platform` is set)
    /// after a request's rows are ready; it should call `take`.
    pub fn create(gpa: std.mem.Allocator, io: std.Io, platform: ?*lt.Platform, on_ready: lt.Task) !*RowLoader {
        const self = try gpa.create(RowLoader);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .platform = platform, .on_ready = on_ready, .store = .init(gpa) };
        self.future = try io.concurrent(worker, .{self});
        return self;
    }

    pub fn destroy(self: *RowLoader) void {
        self.mutex.lockUncancelable(self.io);
        self.stop = true;
        if (self.busy) self.store.interrupt();
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (self.future) |*f| f.await(self.io);
        self.store.deinit();
        self.path.deinit(self.gpa);
        self.query.deinit(self.gpa);
        self.work_query.deinit(self.gpa);
        self.work_path.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Whether a database at `path` can be read from another connection (not `:memory:`).
    pub fn canLoad(path: []const u8) bool {
        return path.len > 0 and !std.mem.eql(u8, path, ":memory:");
    }

    /// Loads the rows of `path` matching `filter` in the background, replacing (and
    /// interrupting) any earlier request.
    pub fn request(self: *RowLoader, path: []const u8, filter: db.Filter) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.path.clearRetainingCapacity();
        try self.path.appendSlice(self.gpa, path);
        self.query.clearRetainingCapacity();
        try self.query.appendSlice(self.gpa, filter.query);
        self.filter = filter;
        self.filter.query = self.query.items;
        self.gen += 1;
        self.has_request = true;
        if (self.busy) self.store.interrupt();
        self.cond.signal(self.io);
    }

    /// Drops the pending request, if any, and any result not taken yet; e.g. before a
    /// synchronous `Store.reload`, which makes them stale.
    pub fn cancel(self: *RowLoader) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.gen += 1;
        self.has_request = false;
        if (self.busy) self.store.interrupt();
    }

    /// A request has not been answered (or cancelled) yet.
    pub fn pending(self: *RowLoader) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.has_request or self.busy or (self.ready and self.ready_gen == self.gen);
    }

    /// On the UI thread: moves the latest request's rows into `into` (see
    /// `Store.adoptRows`) and returns true. Returns false when nothing is ready or what is
    /// ready is stale. On a failed query, returns the error; `lastError` says why.
    pub fn take(self: *RowLoader, into: *db.Store) db.Error!bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.ready) return false;
        self.ready = false;
        defer self.cond.signal(self.io);
        errdefer self.store.freeRows();
        if (self.ready_gen != self.gen) {
            self.store.freeRows();
            return false;
        }
        if (self.failed) return db.Error.SqliteStepFailed;
        try into.adoptRows(self.work_filter, &self.store);
        return true;
    }

    /// Why the last taken request failed.
    pub fn lastError(self: *const RowLoader) []const u8 {
        return self.err_buf[0..self.err_len];
    }

    fn setErr(self: *RowLoader, msg: []const u8) void {
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.err_len = n;
    }

    fn worker(self: *RowLoader) void {
        while (true) {
            // Wait for a request (while no result waits to be taken), and copy it.
            self.mutex.lockUncancelable(self.io);
            while (!self.stop and (!self.has_request or self.ready)) self.cond.waitUncancelable(self.io, &self.mutex);
            if (self.stop) {
                self.mutex.unlock(self.io);
                return;
            }
            const gen = self.gen;
            self.has_request = false;
            const copied = blk: {
                self.work_query.clearRetainingCapacity();
                self.work_query.appendSlice(self.gpa, self.query.items) catch break :blk false;
                self.work_path.clearRetainingCapacity();
                self.work_path.appendSlice(self.gpa, self.path.items) catch break :blk false;
                break :blk true;
            };
            self.work_filter = self.filter;
            self.work_filter.query = self.work_query.items;
            self.mutex.unlock(self.io);

            var ok = copied;
            if (!copied) self.setErr("Out of memory");
            // (Re)open the worker's connection when the database file changed.
            if (ok and (self.store.db == null or !std.mem.eql(u8, self.store.path, self.work_path.items))) {
                self.store.open(self.work_path.items, false) catch {
                    self.setErr(self.store.lastError());
                    ok = false;
                };
            }

            if (ok) {
                self.mutex.lockUncancelable(self.io);
                const stale = gen != self.gen or self.stop;
                if (!stale) self.busy = true;
                self.mutex.unlock(self.io);
                if (stale) continue;
                self.store.loadRows(self.work_filter) catch {
                    self.setErr(self.store.lastError());
                    ok = false;
                };
            }

            self.mutex.lockUncancelable(self.io);
            self.busy = false;
            const current = gen == self.gen and !self.stop;
            if (current) {
                self.ready = true;
                self.ready_gen = gen;
                self.failed = !ok;
            } else {
                self.store.freeRows();
            }
            self.mutex.unlock(self.io);
            if (current) self.notify();
        }
    }

    fn notify(self: *RowLoader) void {
        if (self.platform) |p| {
            p.postToUi(self.on_ready) catch {};
        } else {
            self.on_ready.func(self.on_ready.ctx);
        }
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

const TestSink = struct {
    count: std.atomic.Value(u32) = .init(0),
    fn onReady(self: *TestSink) void {
        _ = self.count.fetchAdd(1, .release);
    }
};

/// Polls `take` until it hands over the latest request's rows.
fn takeLatest(loader: *RowLoader, into: *db.Store) !void {
    var tries: usize = 0;
    while (tries < 2000) : (tries += 1) {
        if (try loader.take(into)) return;
        try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    }
    return error.TimedOut;
}

test "RowLoader: background rows match a synchronous reload; newer requests win" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);
    const db_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "loader.db" });
    defer testing.allocator.free(db_path);

    var ui = db.Store.init(testing.allocator);
    defer ui.deinit();
    try ui.open(db_path, false);
    try ui.generateBulk(.{ .rows = 20_000, .seed = 3, .days = 60 });

    var sync = db.Store.init(testing.allocator);
    defer sync.deinit();
    try sync.open(db_path, false);

    var sink: TestSink = .{};
    const loader = try RowLoader.create(testing.allocator, testing.io, null, .of(TestSink, &sink, TestSink.onReady));
    defer loader.destroy();
    try testing.expect(RowLoader.canLoad(db_path));
    try testing.expect(!RowLoader.canLoad(":memory:"));

    // Several requests in a row: only the last one's rows arrive.
    try loader.request(db_path, .{ .query = "a" });
    try loader.request(db_path, .{ .query = "ma" });
    try loader.request(db_path, .{ .query = "#04", .uncleared_only = true });
    try takeLatest(loader, &ui);
    try testing.expect(!loader.pending());
    try sync.reload(.{ .query = "#04", .uncleared_only = true });
    try testing.expect(ui.rows.items.len > 0);
    try testing.expectEqual(sync.rows.items.len, ui.rows.items.len);
    try testing.expectEqual(sync.summary, ui.summary);
    for (sync.rows.items, ui.rows.items) |a, b| {
        try testing.expectEqual(a.id, b.id);
        try testing.expectEqualStrings(a.payee, b.payee);
        try testing.expectEqualStrings(a.account_name, b.account_name);
        try testing.expectEqualStrings(a.category_name, b.category_name);
    }
    try testing.expect(sink.count.load(.acquire) >= 1);

    // A large result, then a cancel: nothing is taken, and the old rows stay.
    const kept = ui.rows.items.len;
    try loader.request(db_path, .{});
    loader.cancel();
    try std.Io.sleep(testing.io, .fromMilliseconds(50), .awake);
    try testing.expect(!try loader.take(&ui));
    try testing.expectEqual(kept, ui.rows.items.len);

    // The worker still serves requests after a cancel; all rows this time.
    try loader.request(db_path, .{});
    try takeLatest(loader, &ui);
    try testing.expectEqual(@as(usize, 20_000), ui.rows.items.len);
}
