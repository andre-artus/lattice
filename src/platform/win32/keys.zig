//! Virtual-key codes to lattice keys, and the modifier state.

const std = @import("std");
const event = @import("../event.zig");
const u = @import("bindings/user32.zig");
const Key = event.Key;

pub fn fromVk(vk: usize) Key {
    return switch (vk) {
        'A'...'Z' => @fromBackingInt(@intCast(@backingInt(Key.a) + (vk - 'A'))),
        '0'...'9' => @fromBackingInt(@intCast(@backingInt(Key.digit_0) + (vk - '0'))),
        u.VK_NUMPAD0...u.VK_NUMPAD0 + 9 => @fromBackingInt(@intCast(@backingInt(Key.digit_0) + (vk - u.VK_NUMPAD0))),
        u.VK_F1...u.VK_F1 + 11 => @fromBackingInt(@intCast(@backingInt(Key.f1) + (vk - u.VK_F1))),
        u.VK_RETURN => .enter,
        u.VK_ESCAPE => .escape,
        u.VK_TAB => .tab,
        u.VK_BACK => .backspace,
        u.VK_DELETE => .delete,
        u.VK_INSERT => .insert,
        u.VK_HOME => .home,
        u.VK_END => .end,
        u.VK_PRIOR => .page_up,
        u.VK_NEXT => .page_down,
        u.VK_LEFT => .left,
        u.VK_RIGHT => .right,
        u.VK_UP => .up,
        u.VK_DOWN => .down,
        u.VK_SPACE => .space,
        u.VK_SHIFT => .shift,
        u.VK_CONTROL => .control,
        u.VK_MENU => .alt,
        u.VK_LWIN, u.VK_RWIN => .super,
        u.VK_APPS => .menu,
        u.VK_CAPITAL => .caps_lock,
        u.VK_PAUSE => .pause,
        u.VK_SNAPSHOT => .print_screen,
        u.VK_ADD => .numpad_add,
        u.VK_SUBTRACT => .numpad_subtract,
        u.VK_MULTIPLY => .numpad_multiply,
        u.VK_DIVIDE => .numpad_divide,
        u.VK_DECIMAL => .numpad_decimal,
        u.VK_OEM_PLUS => .plus,
        u.VK_OEM_MINUS => .minus,
        else => .unknown,
    };
}

pub fn mods() event.Mods {
    return .{
        .shift = u.GetKeyState(u.VK_SHIFT) < 0,
        .ctrl = u.GetKeyState(u.VK_CONTROL) < 0,
        .alt = u.GetKeyState(u.VK_MENU) < 0,
        .super = u.GetKeyState(u.VK_LWIN) < 0 or u.GetKeyState(u.VK_RWIN) < 0,
    };
}

test fromVk {
    try std.testing.expectEqual(Key.a, fromVk('A'));
    try std.testing.expectEqual(Key.z, fromVk('Z'));
    try std.testing.expectEqual(Key.digit_7, fromVk('7'));
    try std.testing.expectEqual(Key.digit_3, fromVk(u.VK_NUMPAD0 + 3));
    try std.testing.expectEqual(Key.f12, fromVk(u.VK_F1 + 11));
    try std.testing.expectEqual(Key.unknown, fromVk(u.VK_F1 + 12));
    try std.testing.expectEqual(Key.page_down, fromVk(u.VK_NEXT));
}
