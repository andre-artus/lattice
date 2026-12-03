//! A popup window (drop-down list, menu) that belongs to a widget in another window.
//!
//! The popup has its own Ui and window (borderless, never activated, owned by the owner's
//! window), so it can extend past the owner window's edges. Keyboard input stays with the
//! owner window: the owning control drives the popup's content itself. The popup closes when
//! the user clicks or scrolls elsewhere in the owner window, or that window deactivates,
//! moves or resizes ("light dismiss").

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const Widget = @import("widget.zig").Widget;
const Ui = @import("ui.zig").Ui;
const Callback = @import("callback.zig").Callback;
const platform = @import("../platform/root.zig");

pub const Popup = struct {
    owner: *Widget,
    /// The content while no popup window exists yet; after that the popup's Ui owns it.
    pending: ?*Widget,
    ui: ?*Ui = null,
    /// The popup window was destroyed along with its owner window (its content is gone).
    closed: bool = false,
    open: bool = false,
    /// The popup closed by light dismiss (not by `hide`).
    on_dismissed: Callback(*Popup) = .none,
    /// Mouse input falls through the popup (tooltips). Set before the first `show`.
    click_through: bool = false,
    /// This popup registered light dismiss with the owner's Ui.
    dismissing: bool = false,

    pub const ShowOptions = struct {
        /// `.below` the anchor (or above when there's no room), or to its `.right` (submenus).
        placement: platform.Placement = .below,
        /// Close when the user clicks or scrolls elsewhere in the owner window.
        light_dismiss: bool = true,
        /// With light dismiss: a press on the owner closes it too (context menus).
        dismiss_on_owner: bool = false,
    };

    /// A popup showing `body` (owned from now on). The Popup must not move in memory
    /// once shown: embed it in a heap-allocated control.
    pub fn init(owner: *Widget, body: *Widget) Popup {
        return .{ .owner = owner, .pending = body };
    }

    /// Closes the popup and frees its window and content.
    pub fn deinit(self: *Popup) void {
        self.hide();
        if (self.ui) |pu| pu.destroy();
        if (self.pending) |c| c.destroy();
        self.* = undefined;
    }

    /// The content widget, or null once the popup window was destroyed with its owner.
    pub fn content(self: *const Popup) ?*Widget {
        if (self.pending) |c| return c;
        if (self.closed) return null;
        return if (self.ui) |pu| pu.root else null;
    }

    /// The popup's Ui (null until first shown).
    pub fn popupUi(self: *const Popup) ?*Ui {
        return if (self.closed) null else self.ui;
    }

    pub fn isOpen(self: *const Popup) bool {
        return self.open;
    }

    /// Shows the popup next to `anchor` (the owner's local coordinates): below it, or above
    /// when there's no room. Returns the size it got (it may be shorter than `size`).
    pub fn show(self: *Popup, anchor: gfx.Rect, size: gfx.Size) !gfx.Size {
        return self.showWith(anchor, size, .{});
    }

    pub fn showWith(self: *Popup, anchor: gfx.Rect, size: gfx.Size, opts: ShowOptions) !gfx.Size {
        if (self.closed) return error.PopupClosed;
        const oui = self.owner.ui orelse return error.NotInTree;
        const owner_window = oui.window orelse return error.NoWindow;
        if (self.ui == null) {
            const pu = try Ui.create(self.owner.gpa, oui.platform, .{ .window = .{
                .title = "",
                .width = size.w,
                .height = size.h,
                .kind = .popup,
                .owner = owner_window,
                .click_through = self.click_through,
            } });
            pu.follow = oui;
            pu.theme = oui.theme;
            pu.on_closed = .of(Popup, self, onClosed);
            pu.setRoot(self.pending.?);
            self.pending = null;
            self.ui = pu;
        }
        const pu = self.ui.?;
        const window = pu.window orelse return error.NoWindow;
        const origin = self.owner.absoluteOrigin();
        const got = window.showPopup(anchor.offset(origin.x, origin.y), size, opts.placement);
        pu.invalidateLayout();
        self.open = true;
        if (opts.light_dismiss) {
            oui.setDismissEx(.{ .owner = self.owner, .callback = .of(Popup, self, onDismiss), .anywhere = opts.dismiss_on_owner });
            self.dismissing = true;
        } else if (self.dismissing) {
            oui.clearDismiss(self.owner);
            self.dismissing = false;
        }
        return got;
    }

    /// Moves the popup to another owner widget in the same window (context menus).
    pub fn setOwner(self: *Popup, owner: *Widget) void {
        if (owner == self.owner) return;
        self.hide();
        self.owner = owner;
    }

    /// Closes the popup (it can be shown again).
    pub fn hide(self: *Popup) void {
        if (!self.open) return;
        self.open = false;
        if (self.dismissing) if (self.owner.ui) |oui| oui.clearDismiss(self.owner);
        self.dismissing = false;
        if (self.popupUi()) |pu| {
            pu.setHoverNone();
            if (pu.window) |w| w.hide();
        }
    }

    fn onDismiss(self: *Popup, _: *Widget) void {
        if (!self.open) return;
        self.hide();
        self.on_dismissed.call(self);
    }

    fn onClosed(self: *Popup, _: *Ui) void {
        self.closed = true;
        self.open = false;
    }
};
