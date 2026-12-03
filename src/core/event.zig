//! Widget events and the contexts handed to event and paint functions.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const platform = @import("../platform/root.zig");
const Widget = @import("widget.zig").Widget;
const Ui = @import("ui.zig").Ui;
const Theme = @import("theme.zig").Theme;
const AccessText = @import("access_text.zig").AccessText;

const Point = gfx.Point;
const Rect = gfx.Rect;
const Color = gfx.Color;

/// Events as widgets see them: positions are relative to the receiving widget.
pub const Event = union(enum) {
    pointer_enter,
    pointer_leave,
    pointer_move: platform.PointerEvent,
    pointer_down: platform.ButtonEvent,
    pointer_up: platform.ButtonEvent,
    wheel: platform.WheelEvent,
    key_down: platform.KeyEvent,
    key_up: platform.KeyEvent,
    text: u21,
    focus_in,
    focus_out,
    /// Pointer capture was taken away (window lost focus, widget disabled).
    capture_lost,
    /// A timer started with `Ui.startTimer` fired (its id). Sent to the widget that started it.
    timer: usize,
    /// The input method's composition changed (routed to the focused widget).
    ime_composition: platform.ImeComposition,
    /// The input method's composition ended.
    ime_end,
    /// Sent to a keyboard grab's handler (`Ui.grabKeys`) when the window lost focus.
    key_grab_lost,

    /// The same event with positions moved by -origin.
    pub fn localized(e: Event, origin: Point) Event {
        var out = e;
        switch (out) {
            .pointer_move => |*m| m.pos = m.pos.sub(origin),
            .pointer_down, .pointer_up => |*b| b.pos = b.pos.sub(origin),
            .wheel => |*w| w.pos = w.pos.sub(origin),
            else => {},
        }
        return out;
    }
};

/// Routed events travel root → target (tunnel), reach the target, then travel back up
/// (bubble) until a widget handles them.
pub const Phase = enum { tunnel, target, bubble };

pub const EventContext = struct {
    ui: *Ui,
    /// The widget the event is aimed at.
    target: *Widget,
    phase: Phase,
    handled: bool = false,

    /// Stops the event here.
    pub fn handle(self: *EventContext) void {
        self.handled = true;
    }
    /// Sends pointer events to `w` until the buttons are released.
    pub fn capture(self: *EventContext, w: *Widget) void {
        self.ui.captured = w;
    }
    pub fn focus(self: *EventContext, w: *Widget) void {
        self.ui.setFocus(w);
    }
    pub fn invalidate(self: *EventContext) void {
        self.ui.invalidate();
    }
    /// Not the tunnel pass: the event reached its target or is bubbling.
    pub fn isTargetOrBubble(self: *const EventContext) bool {
        return self.phase != .tunnel;
    }
};

pub const PaintContext = struct {
    canvas: *gfx.Canvas,
    ui: *Ui,
    theme: *const Theme,

    /// A focus ring around `r` (local), if `w` has keyboard-visible focus.
    pub fn focusRing(self: *PaintContext, w: *const Widget, r: Rect, radius: f32) void {
        if (!w.flags.focused or !self.ui.focus_visible or !self.ui.window_focused) return;
        const width = self.theme.focus_ring_width;
        self.canvas.strokeRoundRect(r.inset(-width - 1), radius + width + 1, self.theme.focus_ring, width);
    }

    /// Draws `layout` and, while Alt is held, underlines the access key.
    pub fn accessText(self: *PaintContext, layout: *const gfx.TextLayout, origin: Point, color: Color, access: *const AccessText) void {
        self.canvas.drawText(layout, origin, color);
        if (!self.ui.show_access_keys) return;
        const i = access.key_index orelse return;
        const a = layout.caretRect(i);
        const b = layout.caretRect(i + access.keyLen());
        const y = origin.y + a.y + layout.baseline() + 1.5;
        self.canvas.drawLine(.{ .x = origin.x + a.x, .y = y }, .{ .x = origin.x + b.x, .y = y }, color, .{ .width = 1 });
    }
};

/// A text layout kept between frames, rebuilt when the style or options change.
pub const TextCache = struct {
    layout: ?gfx.TextLayout = null,
    style: gfx.TextStyle = .{},
    opts: gfx.TextOptions = .{},

    /// The layout of `text`; null if it couldn't be made (out of memory, font error).
    /// Call `drop` whenever `text` changes.
    pub fn get(self: *TextCache, ui: *Ui, text: []const u8, style: gfx.TextStyle, opts: gfx.TextOptions) ?*gfx.TextLayout {
        if (self.layout != null and self.style.eql(style) and std.meta.eql(self.opts, opts)) return &self.layout.?;
        self.drop();
        self.layout = gfx.TextLayout.init(ui.textSystem(), text, style, opts) catch return null;
        self.style = style;
        self.opts = opts;
        return &self.layout.?;
    }

    pub fn drop(self: *TextCache) void {
        if (self.layout) |*l| l.deinit();
        self.layout = null;
    }
};
