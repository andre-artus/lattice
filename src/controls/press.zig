//! Shared push behaviour for buttons, check boxes and the like: press with the left button
//! (released inside to activate) or with Space (released to activate); optionally Enter.

const core = @import("../core/root.zig");
const Widget = core.Widget;

pub const Press = struct {
    /// Space is held on this widget.
    key_down: bool = false,

    /// Handles the press-related part of `e`; returns true when the widget was activated.
    pub fn event(self: *Press, w: *Widget, ctx: *core.EventContext, e: core.Event, enter_activates: bool) bool {
        if (!ctx.isTargetOrBubble() or ctx.target != w) return false;
        switch (e) {
            .pointer_down => |b| if (b.button == .left) {
                w.flags.pressed = true;
                ctx.capture(w);
                ctx.handle();
                w.invalidate();
            },
            .pointer_up => |b| if (b.button == .left and w.flags.pressed and !self.key_down) {
                w.flags.pressed = false;
                ctx.handle();
                w.invalidate();
                return w.localBounds().contains(b.pos);
            },
            .pointer_enter, .pointer_leave => w.invalidate(),
            .key_down => |k| if (k.mods.only(.none)) {
                if (k.key == .space) {
                    if (!k.repeat) {
                        self.key_down = true;
                        w.flags.pressed = true;
                        w.invalidate();
                    }
                    ctx.handle();
                } else if (k.key == .enter and enter_activates) {
                    ctx.handle();
                    return true;
                }
            },
            .key_up => |k| if (k.key == .space and self.key_down) {
                self.key_down = false;
                w.flags.pressed = false;
                ctx.handle();
                w.invalidate();
                return true;
            },
            .capture_lost, .focus_out => {
                self.key_down = false;
                if (w.flags.pressed) {
                    w.flags.pressed = false;
                    w.invalidate();
                }
            },
            else => {},
        }
        return false;
    }

    /// Show the pressed look: held by keyboard, or by mouse with the pointer still over it.
    pub fn looksPressed(self: *const Press, w: *const Widget) bool {
        return w.flags.pressed and (self.key_down or w.flags.hovered);
    }
};
