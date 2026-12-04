//! Win32 and COM basics shared by every binding.
//!
//! COM interfaces are `extern struct { vtbl: *const Vtbl }`. Each vtable lists its slots in
//! order; slots lattice never calls are `Pad`, with slot numbers in comments so they can be
//! checked against the Windows SDK headers. Methods that return structs by value (GetSize,
//! GetPixelFormat, ...) use a hidden out-pointer in the MSVC ABI and are left as `Pad`.

const std = @import("std");

pub const BOOL = i32;
pub const TRUE: BOOL = 1;
pub const FALSE: BOOL = 0;
pub const HRESULT = i32;
pub const HANDLE = *anyopaque;
pub const HMODULE = *opaque {};
pub const WSTR = [*:0]const u16;

pub const Pad = ?*const anyopaque;
pub const Self = *anyopaque;

pub const GUID = extern struct {
    a: u32,
    b: u16,
    c: u16,
    d: [8]u8,

    /// From the registry form "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx", at compile time.
    pub fn parse(comptime s: []const u8) GUID {
        return comptime blk: {
            if (s.len != 36) @compileError("GUID must be 36 characters: " ++ s);
            var g: GUID = undefined;
            g.a = std.fmt.parseInt(u32, s[0..8], 16) catch unreachable;
            g.b = std.fmt.parseInt(u16, s[9..13], 16) catch unreachable;
            g.c = std.fmt.parseInt(u16, s[14..18], 16) catch unreachable;
            g.d[0] = std.fmt.parseInt(u8, s[19..21], 16) catch unreachable;
            g.d[1] = std.fmt.parseInt(u8, s[21..23], 16) catch unreachable;
            for (0..6) |i| g.d[2 + i] = std.fmt.parseInt(u8, s[24 + 2 * i .. 26 + 2 * i], 16) catch unreachable;
            break :blk g;
        };
    }
};

pub fn succeeded(hr: HRESULT) bool {
    return hr >= 0;
}

pub fn hresult(comptime x: u32) HRESULT {
    return @bitCast(x);
}

pub const S_OK: HRESULT = 0;
pub const S_FALSE: HRESULT = 1;
pub const E_NOINTERFACE = hresult(0x80004002);
pub const E_FAIL = hresult(0x80004005);

pub const IID_IUnknown = GUID.parse("00000000-0000-0000-c000-000000000046");

pub const IUnknownVtbl = extern struct {
    QueryInterface: *const fn (Self, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (Self) callconv(.winapi) u32,
    Release: *const fn (Self) callconv(.winapi) u32,
};

fn unknownVtbl(obj: anytype) *const IUnknownVtbl {
    return @as(*const *const IUnknownVtbl, @ptrCast(@alignCast(obj))).*;
}

/// Releases any COM interface pointer.
pub fn release(obj: anytype) void {
    _ = unknownVtbl(obj).Release(@ptrCast(obj));
}

/// Releases a COM pointer held in an optional and clears it.
pub fn releaseOpt(slot: anytype) void {
    if (slot.*) |p| release(p);
    slot.* = null;
}

/// QueryInterface for `T` (which declares `pub const iid`), or null.
pub fn query(comptime T: type, obj: anytype) ?*T {
    var out: ?*anyopaque = null;
    if (!succeeded(unknownVtbl(obj).QueryInterface(@ptrCast(obj), &T.iid, &out))) return null;
    return @ptrCast(@alignCast(out));
}

pub const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// UTF-8 to UTF-16 (invalid sequences become U+FFFD). When `map` is given, it receives, for
/// every UTF-16 unit plus one past the end, the byte offset in `s` where that unit's code
/// point starts (both halves of a surrogate pair map to the same offset).
pub fn wide(gpa: std.mem.Allocator, s: []const u8, map: ?*std.ArrayList(u32)) error{OutOfMemory}![:0]u16 {
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, s.len + 1);
    if (map) |m| try m.ensureTotalCapacity(gpa, s.len + 1);
    var i: usize = 0;
    while (i < s.len) {
        const start = i;
        var cp: u21 = 0xFFFD;
        if (std.unicode.utf8ByteSequenceLength(s[i])) |n| {
            if (i + n <= s.len) {
                if (std.unicode.utf8Decode(s[i .. i + n])) |c| {
                    cp = c;
                    i += n;
                } else |_| i += 1;
            } else i = s.len;
        } else |_| i += 1;
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            try out.append(gpa, @intCast(0xD800 + (v >> 10)));
            try out.append(gpa, @intCast(0xDC00 + (v & 0x3FF)));
            if (map) |m| try m.appendSlice(gpa, &.{ @intCast(start), @intCast(start) });
        } else {
            try out.append(gpa, @intCast(cp));
            if (map) |m| try m.append(gpa, @intCast(start));
        }
    }
    if (map) |m| try m.append(gpa, @intCast(s.len));
    return out.toOwnedSliceSentinel(gpa, 0);
}

/// UTF-16 (possibly with unpaired surrogates) to UTF-8; unpaired surrogates become U+FFFD.
pub fn narrow(gpa: std.mem.Allocator, s: []const u16) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        var cp: u21 = s[i];
        if (cp >= 0xD800 and cp <= 0xDBFF and i + 1 < s.len and s[i + 1] >= 0xDC00 and s[i + 1] <= 0xDFFF) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (s[i + 1] - 0xDC00);
            i += 1;
        } else if (cp >= 0xD800 and cp <= 0xDFFF) cp = 0xFFFD;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(gpa, buf[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

/// Like `narrow`, and fills `map` with the UTF-8 byte offset of every UTF-16 unit plus one
/// past the end (the low half of a pair maps to the offset after its code point).
pub fn narrowMap(gpa: std.mem.Allocator, s: []const u16, map: *std.ArrayList(u32)) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try map.ensureTotalCapacity(gpa, s.len + 1);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        try map.append(gpa, @intCast(out.items.len));
        var cp: u21 = s[i];
        if (cp >= 0xD800 and cp <= 0xDBFF and i + 1 < s.len and s[i + 1] >= 0xDC00 and s[i + 1] <= 0xDFFF) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (s[i + 1] - 0xDC00);
            i += 1;
        } else if (cp >= 0xD800 and cp <= 0xDFFF) cp = 0xFFFD;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(gpa, buf[0..n]);
        if (cp >= 0x10000) try map.append(gpa, @intCast(out.items.len));
    }
    try map.append(gpa, @intCast(out.items.len));
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- kernel32 / ole32 / advapi32
pub extern "kernel32" fn GetModuleHandleW(?WSTR) callconv(.winapi) ?HMODULE;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
/// A slim reader/writer lock (zero-initialised; never moved while in use).
pub const SRWLOCK = extern struct { ptr: ?*anyopaque = null };
pub extern "kernel32" fn AcquireSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
pub extern "kernel32" fn ReleaseSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
pub extern "kernel32" fn OutputDebugStringW(WSTR) callconv(.winapi) void;

pub extern "kernel32" fn GlobalAlloc(flags: u32, bytes: usize) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn GlobalFree(?HANDLE) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn GlobalLock(HANDLE) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GlobalUnlock(HANDLE) callconv(.winapi) BOOL;
pub const GMEM_MOVEABLE = 0x2;

pub const SYSTEMTIME = extern struct {
    wYear: u16 = 0,
    wMonth: u16 = 0,
    wDayOfWeek: u16 = 0,
    wDay: u16 = 0,
    wHour: u16 = 0,
    wMinute: u16 = 0,
    wSecond: u16 = 0,
    wMilliseconds: u16 = 0,
};
pub extern "kernel32" fn GetLocalTime(*SYSTEMTIME) callconv(.winapi) void;
/// `name` null: the user's default locale.
pub extern "kernel32" fn GetLocaleInfoEx(name: ?WSTR, lctype: u32, data: ?[*]u16, len: i32) callconv(.winapi) i32;
pub const LOCALE_SSHORTDATE = 0x1F;
pub const LOCALE_STIMEFORMAT = 0x1003;
pub const LOCALE_S1159 = 0x28; // AM designator
pub const LOCALE_S2359 = 0x29; // PM designator
pub const LOCALE_IFIRSTDAYOFWEEK = 0x100C; // "0" Monday ... "6" Sunday

pub extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoUninitialize() callconv(.winapi) void;
pub const COINIT_APARTMENTTHREADED = 0x2;
pub const COINIT_DISABLE_OLE1DDE = 0x4;

pub const HKEY = *opaque {};
pub const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x80000001);
pub const RRF_RT_REG_DWORD = 0x00000010;
pub extern "advapi32" fn RegGetValueW(HKEY, ?WSTR, ?WSTR, u32, ?*u32, ?*anyopaque, ?*u32) callconv(.winapi) i32;

test "GUID.parse" {
    const g = GUID.parse("7279FC81-709D-4095-B63D-69FE4B0D9030");
    try std.testing.expectEqual(0x7279FC81, g.a);
    try std.testing.expectEqual(0x709D, g.b);
    try std.testing.expectEqual(0x4095, g.c);
    try std.testing.expectEqualSlices(u8, &.{ 0xB6, 0x3D, 0x69, 0xFE, 0x4B, 0x0D, 0x90, 0x30 }, &g.d);
}

test narrowMap {
    const gpa = std.testing.allocator;
    var map: std.ArrayList(u32) = .empty;
    defer map.deinit(gpa);
    const s = try narrowMap(gpa, L("aé𝑥b"), &map);
    defer gpa.free(s);
    try std.testing.expectEqualStrings("aé𝑥b", s);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 3, 7, 7, 8 }, map.items);
}

test "wide with offset map, astral plane" {
    const gpa = std.testing.allocator;
    var map: std.ArrayList(u32) = .empty;
    defer map.deinit(gpa);
    const w = try wide(gpa, "aé𝑥b", &map);
    defer gpa.free(w);
    try std.testing.expectEqual(5, w.len); // a, é, surrogate pair, b
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 3, 3, 7, 8 }, map.items);
    const n = try narrow(gpa, w);
    defer gpa.free(n);
    try std.testing.expectEqualStrings("aé𝑥b", n);
}
