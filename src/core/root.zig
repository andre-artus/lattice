//! The widget layer: the tree, layout, events, focus and theme.

pub const Widget = @import("widget.zig").Widget;
pub const VTable = @import("widget.zig").VTable;
pub const Layout = @import("widget.zig").Layout;
pub const Align = @import("widget.zig").Align;
pub const Flags = @import("widget.zig").Flags;
pub const ContextMenuRef = @import("widget.zig").ContextMenuRef;
pub const widget = @import("widget.zig");
pub const Ui = @import("ui.zig").Ui;
pub const ThemeMode = @import("ui.zig").ThemeMode;
pub const keyChar = @import("ui.zig").keyChar;
pub const Theme = @import("theme.zig").Theme;
pub const Event = @import("event.zig").Event;
pub const EventContext = @import("event.zig").EventContext;
pub const PaintContext = @import("event.zig").PaintContext;
pub const Phase = @import("event.zig").Phase;
pub const TextCache = @import("event.zig").TextCache;
pub const Callback = @import("callback.zig").Callback;
pub const AccessText = @import("access_text.zig").AccessText;
pub const a11y = @import("a11y.zig");
pub const Popup = @import("popup.zig").Popup;

test {
    _ = @import("callback.zig");
    _ = @import("access_text.zig");
    _ = @import("ui.zig");
    _ = @import("popup.zig");
    _ = @import("tooltip.zig");
}
