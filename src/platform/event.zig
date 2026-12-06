//! Platform-free input and window events. Every backend delivers these to its windows'
//! handlers; positions are in DIPs relative to the window's client area.

const std = @import("std");
const types = @import("../gfx/types.zig");
const Point = types.Point;
const Size = types.Size;

pub const Mods = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    /// The Windows key, or Command on macOS.
    super: bool = false,
    _pad: u4 = 0,

    pub const none: Mods = .{};
    /// Only the given modifiers are held (shift-ctrl is not ctrl).
    pub fn only(m: Mods, want: Mods) bool {
        return @as(u8, @bitCast(m)) == @as(u8, @bitCast(want));
    }
};

pub const MouseButton = enum { left, right, middle, back, forward };

pub const Buttons = packed struct(u8) {
    left: bool = false,
    right: bool = false,
    middle: bool = false,
    back: bool = false,
    forward: bool = false,
    _pad: u3 = 0,

    pub fn any(b: Buttons) bool {
        return @as(u8, @bitCast(b)) != 0;
    }
    pub fn set(b: *Buttons, which: MouseButton, down: bool) void {
        switch (which) {
            .left => b.left = down,
            .right => b.right = down,
            .middle => b.middle = down,
            .back => b.back = down,
            .forward => b.forward = down,
        }
    }
};

pub const Cursor = enum {
    arrow,
    ibeam,
    hand,
    wait,
    crosshair,
    resize_ew,
    resize_ns,
    resize_nwse,
    resize_nesw,
    move,
    not_allowed,
};

/// Physical keys, independent of layout for non-character keys. Letters and digits name the
/// key that produces them on the current layout; typed text arrives separately as `text`.
pub const Key = enum {
    unknown,
    a,
    b,
    c,
    d,
    e,
    f,
    g,
    h,
    i,
    j,
    k,
    l,
    m,
    n,
    o,
    p,
    q,
    r,
    s,
    t,
    u,
    v,
    w,
    x,
    y,
    z,
    digit_0,
    digit_1,
    digit_2,
    digit_3,
    digit_4,
    digit_5,
    digit_6,
    digit_7,
    digit_8,
    digit_9,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    enter,
    escape,
    tab,
    backspace,
    delete,
    insert,
    home,
    end,
    page_up,
    page_down,
    left,
    right,
    up,
    down,
    space,
    shift,
    control,
    alt,
    super,
    menu,
    caps_lock,
    pause,
    print_screen,
    numpad_add,
    numpad_subtract,
    numpad_multiply,
    numpad_divide,
    numpad_decimal,
    /// The main keyboard's plus key (VK_OEM_PLUS: "=" and "+" on a US layout).
    plus,
    /// The main keyboard's minus key (VK_OEM_MINUS).
    minus,
};

pub const PointerEvent = struct {
    pos: Point,
    mods: Mods,
    /// Buttons held after this event.
    buttons: Buttons,
};

pub const ButtonEvent = struct {
    pos: Point,
    button: MouseButton,
    mods: Mods,
    /// 1 for a single click, 2 for a double click.
    clicks: u8 = 1,
};

/// Platform.watchDirectory.
pub const DirWatchOptions = struct {
    /// Watch subfolders too.
    subtree: bool = false,
    /// Wait this long after the last change before telling the app, so one save (often a
    /// delete, a rename and a write) arrives as one notification.
    debounce_ms: u32 = 150,
};

/// Files dropped on a window from Explorer or another app (`Window.Options.accept_files`).
pub const FileDrop = struct {
    /// Where they were dropped, in client DIPs.
    pos: Point,
    /// Full paths, UTF-8, in the order the source gave them. Valid only while the event is
    /// handled: copy what you keep.
    paths: []const []const u8,
};

pub const WheelEvent = struct {
    pos: Point,
    /// In wheel notches (one detent = 1.0; touchpads send fractions). Positive y scrolls
    /// towards the top of the content, positive x towards the right.
    delta: Point,
    mods: Mods,
};

pub const KeyEvent = struct {
    key: Key,
    mods: Mods,
    /// Auto-repeat from holding the key.
    repeat: bool = false,
};

/// The text an input method is composing (not yet part of the document). Shown inline at the
/// caret; committed text arrives afterwards as ordinary `text` events.
pub const ImeComposition = struct {
    /// UTF-8; valid only during the event. Empty: the composition was cleared.
    text: []const u8,
    /// The caret inside `text` (byte offset).
    caret: usize,
    /// The clause being converted (byte range), drawn with a thicker underline.
    target_start: usize = 0,
    target_end: usize = 0,
};

pub const MessageButtons = enum { ok, ok_cancel, yes_no, yes_no_cancel, retry_cancel };
pub const MessageIcon = enum { none, info, warning, err, question };
pub const MessageResult = enum { ok, cancel, yes, no, retry };

/// A native message box (Platform.messageBox).
pub const MessageOptions = struct {
    title: []const u8 = "",
    text: []const u8,
    buttons: MessageButtons = .ok,
    icon: MessageIcon = .none,
};

/// "Text files" with "*.txt;*.md".
pub const FileFilter = struct { name: []const u8, pattern: []const u8 };

/// Native open and save dialogs (Platform.openFiles, Platform.saveFile).
pub const FileDialogOptions = struct {
    title: []const u8 = "",
    filters: []const FileFilter = &.{},
    /// Pre-filled file name.
    file_name: []const u8 = "",
    /// Added to a saved name typed without one ("txt").
    default_ext: []const u8 = "",
    /// Open: allow picking several files.
    multiple: bool = false,
    /// Open: pick folders instead of files.
    folders: bool = false,
};

/// Where a top-level window sits, to save at exit and restore at the next start: its restored
/// frame (the size and place it returns to from maximized), in physical screen pixels, and
/// whether it is maximized. Restoring keeps it on a monitor that is still there.
pub const WindowPlacement = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    maximized: bool = false,
};

/// Where a popup goes relative to its anchor.
pub const Placement = enum {
    /// Below (or above, when there's no room): drop-downs, tooltips.
    below,
    /// To the right (or left): submenus.
    right,
};

/// Window events for a backend whose paint surface is `Canvas`.
pub fn Event(comptime Canvas: type) type {
    return union(enum) {
        /// The user asked to close the window. Set `cancel.*` to keep it open; otherwise the
        /// window is destroyed after the handler returns.
        close_requested: *bool,
        /// The window is gone; this is its last event.
        destroyed,
        /// New client size in DIPs.
        resized: Size,
        /// New DIP-to-pixel scale (1.0 = 96 dpi).
        scale_changed: f32,
        /// Draw the whole client area.
        paint: *Canvas,
        pointer_move: PointerEvent,
        pointer_down: ButtonEvent,
        pointer_up: ButtonEvent,
        /// The pointer left the client area.
        pointer_leave,
        /// The window lost OS pointer capture.
        capture_lost,
        wheel: WheelEvent,
        key_down: KeyEvent,
        key_up: KeyEvent,
        /// A typed character (control characters arrive only as key events).
        text: u21,
        focus_changed: bool,
        /// The OS switched between light (false) and dark (true) app mode.
        theme_changed: bool,
        /// A timer started with `Window.startTimer` fired (its id).
        timer: usize,
        /// The window moved on screen.
        moved,
        /// An input method (IME) updated its composition.
        ime_composition: ImeComposition,
        /// The input method finished or cancelled its composition.
        ime_end,
        /// Files were dropped on the window (only with `Options.accept_files`).
        files_dropped: FileDrop,
    };
}

/// Work for the UI thread, handed over from any thread with `Platform.postToUi`: a context
/// pointer and a function. The context must stay valid until the task has run.
pub const Task = struct {
    ctx: ?*anyopaque,
    func: *const fn (?*anyopaque) void,

    /// A task calling `f(ctx)` with `ctx` typed.
    pub fn of(comptime T: type, ctx: *T, comptime f: fn (*T) void) Task {
        const S = struct {
            fn thunk(p: ?*anyopaque) void {
                f(@ptrCast(@alignCast(p.?)));
            }
        };
        return .{ .ctx = ctx, .func = S.thunk };
    }
    /// A task calling `f()`.
    pub fn fromFn(comptime f: fn () void) Task {
        const S = struct {
            fn thunk(_: ?*anyopaque) void {
                f();
            }
        };
        return .{ .ctx = null, .func = S.thunk };
    }
    pub fn run(self: Task) void {
        self.func(self.ctx);
    }
};

/// A window's event callback: a context pointer and a function.
pub fn Handler(comptime Window: type, comptime Canvas: type) type {
    return struct {
        ctx: ?*anyopaque,
        func: *const fn (?*anyopaque, *Window, Event(Canvas)) void,

        const Self = @This();

        /// A handler calling `f(ctx, window, event)` with `ctx` typed.
        pub fn of(comptime T: type, ctx: *T, comptime f: fn (*T, *Window, Event(Canvas)) void) Self {
            const S = struct {
                fn thunk(p: ?*anyopaque, w: *Window, e: Event(Canvas)) void {
                    f(@ptrCast(@alignCast(p.?)), w, e);
                }
            };
            return .{ .ctx = ctx, .func = S.thunk };
        }
        pub fn call(self: Self, w: *Window, e: Event(Canvas)) void {
            self.func(self.ctx, w, e);
        }
    };
}

test "mods only" {
    const m: Mods = .{ .ctrl = true, .shift = true };
    try std.testing.expect(!m.only(.{ .ctrl = true }));
    try std.testing.expect(m.only(.{ .ctrl = true, .shift = true }));
}
