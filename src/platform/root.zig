//! The platform layer, with the backend chosen at build time (`-Dbackend=...`, default:
//! from the target OS). Everything above this layer uses these names only.

const std = @import("std");
const options = @import("lattice_options");
const contract = @import("contract.zig");
pub const event = @import("event.zig");
pub const a11y = @import("a11y.zig");
pub const datetime = @import("../datetime.zig");

pub const backend = options.backend;
pub const backend_name = @tagName(options.backend);

pub const impl = switch (options.backend) {
    .win32 => @import("win32/root.zig"),
    .headless => @import("headless/root.zig"),
    .auto => @compileError("build.zig resolves .auto before passing it on"),
};

comptime {
    contract.check(impl);
}

pub const Platform = impl.Platform;
pub const Window = impl.Window;
pub const Canvas = impl.Canvas;
pub const TextSystem = impl.TextSystem;
pub const TextLayout = impl.TextLayout;
pub const Event = impl.Event;
pub const Handler = impl.Handler;
pub const DirWatch = impl.DirWatch;
pub const DirWatchOptions = event.DirWatchOptions;

pub const Task = event.Task;
pub const Key = event.Key;
pub const Mods = event.Mods;
pub const MouseButton = event.MouseButton;
pub const Buttons = event.Buttons;
pub const Cursor = event.Cursor;
pub const PointerEvent = event.PointerEvent;
pub const ButtonEvent = event.ButtonEvent;
pub const WheelEvent = event.WheelEvent;
pub const FileDrop = event.FileDrop;
pub const KeyEvent = event.KeyEvent;
pub const ImeComposition = event.ImeComposition;
pub const MessageOptions = event.MessageOptions;
pub const MessageButtons = event.MessageButtons;
pub const MessageIcon = event.MessageIcon;
pub const MessageResult = event.MessageResult;
pub const FileFilter = event.FileFilter;
pub const FileDialogOptions = event.FileDialogOptions;
pub const Placement = event.Placement;
pub const WindowPlacement = event.WindowPlacement;

test {
    _ = event;
    _ = impl;
    // The headless backend is always checked, whichever backend is active.
    contract.check(@import("headless/root.zig"));
}
