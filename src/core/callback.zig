//! Typed callbacks: a context pointer plus a function, so controls can call back into app
//! state without closures.

const std = @import("std");

pub fn Callback(comptime Arg: type) type {
    return struct {
        ctx: ?*anyopaque = null,
        func: ?*const fn (?*anyopaque, Arg) void = null,

        const Self = @This();

        pub const none: Self = .{};

        /// Calls `f(ctx, arg)` with `ctx` typed.
        pub fn of(comptime T: type, ctx: *T, comptime f: fn (*T, Arg) void) Self {
            const S = struct {
                fn thunk(p: ?*anyopaque, a: Arg) void {
                    f(@ptrCast(@alignCast(p.?)), a);
                }
            };
            return .{ .ctx = ctx, .func = S.thunk };
        }

        /// Calls a plain function.
        pub fn fromFn(comptime f: fn (Arg) void) Self {
            const S = struct {
                fn thunk(_: ?*anyopaque, a: Arg) void {
                    f(a);
                }
            };
            return .{ .func = S.thunk };
        }

        pub fn call(self: Self, arg: Arg) void {
            if (self.func) |f| f(self.ctx, arg);
        }

        pub fn isSet(self: Self) bool {
            return self.func != null;
        }
    };
}

test "callback with context" {
    const Counter = struct {
        n: u32 = 0,
        fn add(self: *@This(), by: u32) void {
            self.n += by;
        }
    };
    var c: Counter = .{};
    const cb = Callback(u32).of(Counter, &c, Counter.add);
    cb.call(2);
    cb.call(3);
    try std.testing.expectEqual(5, c.n);
    Callback(u32).none.call(1); // no-op
}
