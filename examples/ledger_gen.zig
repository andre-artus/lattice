//! Writes a large SQLite ledger database for testing the ledger examples at scale.
//!
//!     zig build gen-ledger -- 100k                 -> ledger-100k.db
//!     zig build gen-ledger -- 1m --seed 7 --out big.db
//!     zig build run-ledger_inspector -- ledger-100k.db
//!
//! Rows look like the built-in sample data (same accounts, categories and budgets; varied
//! payees, notes, amounts and times) and are the same for the same row count, seed and
//! span. An existing output file is replaced.

const std = @import("std");
const ledger = @import("ledger");

const usage =
    \\usage: ledger_gen ROWS [--seed N] [--days N] [--out PATH]
    \\  ROWS        number of transactions; k and m suffixes allowed (10k, 100k, 1m)
    \\  --seed N    generator seed (default 1); same seed, same data
    \\  --days N    days the rows span, ending 2026-12-09 (default: about 25 rows a day,
    \\              90 days to 20 years)
    \\  --out PATH  output file (default ledger-ROWS.db, e.g. ledger-100k.db);
    \\              an existing file is replaced
    \\
;

fn parseCount(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    const mult: u64 = switch (s[s.len - 1]) {
        'k', 'K' => 1_000,
        'm', 'M' => 1_000_000,
        else => 1,
    };
    const digits = if (mult == 1) s else s[0 .. s.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    return std.math.mul(u64, n, mult) catch null;
}

fn progress(done: u64, total: u64) void {
    std.debug.print("\r  {d} / {d} rows", .{ done, total });
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n\n" ++ usage, args);
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var rows_arg: ?[]const u8 = null;
    var opts: ledger.db.BulkOptions = .{ .rows = 0, .progress = progress };
    var out: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        }
        const is_opt = std.mem.eql(u8, a, "--seed") or std.mem.eql(u8, a, "--days") or std.mem.eql(u8, a, "--out");
        if (is_opt) {
            i += 1;
            if (i >= args.len) fail("{s} needs a value", .{a});
            const v = args[i];
            if (std.mem.eql(u8, a, "--seed")) {
                opts.seed = std.fmt.parseInt(u64, v, 10) catch fail("bad seed: {s}", .{v});
            } else if (std.mem.eql(u8, a, "--days")) {
                opts.days = std.fmt.parseInt(u32, v, 10) catch fail("bad day count: {s}", .{v});
                if (opts.days == 0) fail("--days must be at least 1", .{});
            } else out = v;
        } else if (rows_arg == null) {
            rows_arg = a;
            opts.rows = parseCount(a) orelse fail("bad row count: {s}", .{a});
        } else fail("unexpected argument: {s}", .{a});
    }
    const rows_text = rows_arg orelse fail("missing row count", .{});
    const path = out orelse try std.fmt.allocPrint(init.arena.allocator(), "ledger-{s}.db", .{rows_text});

    // Start from a clean file so ids begin at 1 (deleting rows keeps AUTOINCREMENT counters).
    const cwd = std.Io.Dir.cwd();
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        const p = try std.mem.concat(init.arena.allocator(), u8, &.{ path, suffix });
        cwd.deleteFile(io, p) catch |e| switch (e) {
            error.FileNotFound => {},
            else => fail("cannot replace {s}: {s}", .{ p, @errorName(e) }),
        };
    }

    std.debug.print("Writing {d} transactions to {s} (seed {d})\n", .{ opts.rows, path, opts.seed });
    const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;

    var store = ledger.Store.init(gpa);
    defer store.deinit();
    store.open(path, false) catch fail("cannot open {s}: {s}", .{ path, store.lastError() });
    store.generateBulk(opts) catch fail("generation failed: {s}", .{store.lastError()});
    store.close();

    const ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - t0, std.time.ns_per_ms);
    std.debug.print("\r  done: {d} rows in {d} ms\n", .{ opts.rows, ms });
}
