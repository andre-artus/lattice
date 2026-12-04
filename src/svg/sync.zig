//! A mutex and condition variable for the worker pool (Windows slim reader/writer locks:
//! no allocation, no destruction).

const std = @import("std");

const SRWLOCK = extern struct { ptr: ?*anyopaque = null };
const CONDITION_VARIABLE = extern struct { ptr: ?*anyopaque = null };
const INFINITE: u32 = 0xFFFF_FFFF;

extern "kernel32" fn AcquireSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
extern "kernel32" fn ReleaseSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
extern "kernel32" fn SleepConditionVariableSRW(*CONDITION_VARIABLE, *SRWLOCK, u32, u32) callconv(.winapi) i32;
extern "kernel32" fn WakeConditionVariable(*CONDITION_VARIABLE) callconv(.winapi) void;
extern "kernel32" fn WakeAllConditionVariable(*CONDITION_VARIABLE) callconv(.winapi) void;

pub const Mutex = struct {
    srw: SRWLOCK = .{},

    pub fn lock(m: *Mutex) void {
        AcquireSRWLockExclusive(&m.srw);
    }
    pub fn unlock(m: *Mutex) void {
        ReleaseSRWLockExclusive(&m.srw);
    }
};

pub const Condition = struct {
    cv: CONDITION_VARIABLE = .{},

    /// Releases `m`, sleeps until woken, takes `m` again (spurious wake-ups happen).
    pub fn wait(c: *Condition, m: *Mutex) void {
        _ = SleepConditionVariableSRW(&c.cv, &m.srw, INFINITE, 0);
    }
    pub fn signal(c: *Condition) void {
        WakeConditionVariable(&c.cv);
    }
    pub fn broadcast(c: *Condition) void {
        WakeAllConditionVariable(&c.cv);
    }
};

test "a worker waits on the condition until signalled" {
    const S = struct {
        m: Mutex = .{},
        c: Condition = .{},
        ready: bool = false,
        seen: bool = false,
        fn run(s: *@This()) void {
            s.m.lock();
            defer s.m.unlock();
            while (!s.ready) s.c.wait(&s.m);
            s.seen = true;
        }
    };
    var s: S = .{};
    const t = try std.Thread.spawn(.{}, S.run, .{&s});
    s.m.lock();
    s.ready = true;
    s.c.signal();
    s.m.unlock();
    t.join();
    try std.testing.expect(s.seen);
}
