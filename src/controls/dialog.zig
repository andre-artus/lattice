//! Modal dialogs: a captioned window over its owner, with your content above a row of
//! buttons. The owner window is disabled while the dialog is open. Enter presses the default
//! button, Escape (or the close box) the cancel button.
//!
//! The dialog frees itself after it closes; read its content in `on_result`, which runs
//! while the dialog's widgets still exist. Native message boxes are `Dialog.message`.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const platform = @import("../platform/root.zig");
const Button = @import("button.zig").Button;
const Stack = @import("stack.zig").Stack;
const Widget = core.Widget;
const Ui = core.Ui;

pub const DialogButton = struct {
    /// "&" marks the access key.
    text: []const u8,
    /// What `Dialog.result` becomes when it's pressed.
    result: u32,
    /// Pressed by Enter; drawn in the accent colour.
    default: bool = false,
    /// Pressed by Escape and the close box.
    cancel: bool = false,
};

pub const Dialog = struct {
    gpa: std.mem.Allocator,
    owner: *Ui,
    ui: *Ui,
    root: *DialogRoot,
    /// Set when the dialog closes: the pressed button's result (Escape: the cancel button's).
    result: ?u32 = null,
    cancel_result: u32 = 0,
    default_button: ?*Button = null,
    buttons: [max_buttons]Entry = undefined,
    button_count: usize = 0,
    on_result: core.Callback(*Dialog),
    /// For the application.
    tag: usize = 0,

    pub const max_buttons = 4;
    const Entry = struct { button: *Button, result: u32 };

    pub const ok = 1;
    pub const cancel = 2;

    pub const Options = struct {
        /// The window title.
        title: []const u8 = "",
        /// The dialog's body (owned).
        content: *Widget,
        /// Up to `max_buttons`, right-aligned in order. Each has the `result` it sets.
        buttons: []const DialogButton = &.{
            .{ .text = "OK", .result = ok, .default = true },
            .{ .text = "Cancel", .result = cancel, .cancel = true },
        },
        /// Client width; the height fits the content.
        width: f32 = 440,
        /// Let the user resize the dialog.
        resizable: bool = false,
        /// The dialog closed; read `result` and `content()`. The dialog is freed after this.
        on_result: core.Callback(*Dialog) = .none,
        /// For the application.
        tag: usize = 0,
    };

    /// Opens a dialog over `owner`'s window.
    pub fn show(gpa: std.mem.Allocator, owner: *Ui, opts: Options) !*Dialog {
        std.debug.assert(opts.buttons.len <= max_buttons);
        var content_owned = true;
        errdefer if (content_owned) opts.content.destroy();
        const owner_window = owner.window orelse return error.NoWindow;
        const self = try gpa.create(Dialog);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .owner = owner, .ui = undefined, .root = undefined, .on_result = opts.on_result, .tag = opts.tag };

        // The button row.
        var row_children: [max_buttons]*Widget = undefined;
        var made: usize = 0;
        errdefer for (row_children[0..made]) |b| b.destroy();
        for (opts.buttons) |spec| {
            const b = try Button.create(gpa, .{
                .text = spec.text,
                .variant = if (spec.default) .accent else .standard,
                .on_click = .of(Dialog, self, onButton),
                .layout = .{ .min_width = 96, .padding = .symmetric(16, 0) },
            });
            row_children[made] = b.widget();
            made += 1;
            self.buttons[self.button_count] = .{ .button = b, .result = spec.result };
            self.button_count += 1;
            if (spec.default) self.default_button = b;
            if (spec.cancel) self.cancel_result = spec.result;
        }
        if (self.cancel_result == 0 and opts.buttons.len > 0) self.cancel_result = opts.buttons[opts.buttons.len - 1].result;
        made = 0; // the Stack owns them now (and destroys them on failure)
        const row = try Stack.create(gpa, .{ .axis = .horizontal, .spacing = 8, .layout = .{ .align_x = .end }, .children = row_children[0..opts.buttons.len] });

        // DialogRoot owns the content and the row from here on, even if it fails.
        content_owned = false;
        const root = try DialogRoot.create(gpa, self, opts.content, row.widget());
        errdefer root.base.destroy();
        self.root = root;

        // Size the window to the content.
        const size = root.base.measure(owner, .{ .w = opts.width, .h = std.math.inf(f32) });
        const ui = try Ui.create(gpa, owner.platform, .{
            .window = .{
                .title = opts.title,
                .width = opts.width,
                .height = @max(120, size.h),
                .kind = .dialog,
                .owner = owner_window,
                .resizable = opts.resizable,
            },
            .theme_mode = owner.theme_mode,
        });
        self.ui = ui;
        ui.on_close_requested = .of(Dialog, self, onCloseRequested);
        ui.on_closed = .of(Dialog, self, onClosed);
        ui.setRoot(&root.base);
        owner.hideTip();
        owner_window.setEnabled(false);
        ui.show();
        // Focus the first control of the content, or the default button.
        ui.focus_visible = true;
        ui.moveFocus(true);
        if (self.default_button) |d| if (ui.focused == null or !opts.content.isAncestorOrSelf(ui.focused.?)) ui.setFocus(&d.base);
        return self;
    }

    /// The content widget passed to `show`.
    pub fn content(self: *Dialog) *Widget {
        return self.root.base.children.items[0];
    }

    /// Closes the dialog with `result` (after the current event).
    pub fn close(self: *Dialog, result: u32) void {
        if (self.result == null) self.result = result;
        if (self.ui.window) |w| w.close();
    }

    fn onButton(self: *Dialog, b: *Button) void {
        for (self.buttons[0..self.button_count]) |e| if (e.button == b) return self.close(e.result);
    }

    fn onCloseRequested(self: *Dialog, _: *bool) void {
        if (self.result == null) self.result = self.cancel_result;
        self.on_result.call(self);
        // Re-enable the owner before the dialog goes, so it gets the activation back.
        if (self.owner.window) |w| {
            w.setEnabled(true);
            w.activate();
        }
    }

    fn onClosed(self: *Dialog, ui: *Ui) void {
        // Last thing the dialog's Ui does: free it, then us.
        if (self.owner.window) |w| w.setEnabled(true);
        ui.destroy();
        self.gpa.destroy(self);
    }

    /// A native message box over `owner`'s window; waits for the answer.
    pub fn message(owner: *Ui, opts: platform.MessageOptions) platform.MessageResult {
        owner.hideTip();
        return owner.platform.messageBox(owner.window, opts);
    }
};

/// Content above a footer holding the buttons; Enter and Escape.
const DialogRoot = struct {
    base: Widget,
    dialog: *Dialog,

    const pad: f32 = 24;
    const footer_pad: f32 = 20;

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    /// Takes ownership of `body` and `footer`.
    fn create(gpa: std.mem.Allocator, dialog: *Dialog, body: *Widget, footer: *Widget) !*DialogRoot {
        const self = gpa.create(DialogRoot) catch |e| {
            body.destroy();
            footer.destroy();
            return e;
        };
        self.* = .{ .base = .init(&vtable, gpa, .{}), .dialog = dialog };
        errdefer self.base.destroy();
        try self.base.adopt(&.{ body, footer });
        return self;
    }

    fn footerHeight(self: *DialogRoot) f32 {
        return self.base.children.items[1].desired.h + 2 * footer_pad;
    }

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(DialogRoot));
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const inner_w = @max(0, available.w - 2 * pad);
        const body = w.children.items[0].measure(ui, .{ .w = inner_w, .h = std.math.inf(f32) });
        const footer = w.children.items[1].measure(ui, .{ .w = inner_w, .h = std.math.inf(f32) });
        return .{ .w = @max(body.w, footer.w) + 2 * pad, .h = body.h + 2 * pad + footer.h + 2 * footer_pad };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(DialogRoot);
        const fh = self.footerHeight();
        const body_h = @max(0, r.h - fh - 2 * pad);
        w.children.items[0].arrange(ui, .{ .x = r.x + pad, .y = r.y + pad, .w = @max(0, r.w - 2 * pad), .h = body_h });
        w.children.items[1].arrange(ui, .{ .x = r.x + pad, .y = r.bottom() - fh + footer_pad, .w = @max(0, r.w - 2 * pad), .h = fh - 2 * footer_pad });
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(DialogRoot);
        const b = w.localBounds();
        const fh = self.footerHeight();
        ctx.canvas.fillRect(.{ .x = 0, .y = 0, .w = b.w, .h = b.h - fh }, ctx.theme.surface);
        ctx.canvas.fillRect(.{ .x = 0, .y = b.h - fh, .w = b.w, .h = 1 }, ctx.theme.divider);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(DialogRoot);
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .key_down => |k| if (k.mods.only(.none)) switch (k.key) {
                .enter => if (self.dialog.default_button) |b| {
                    ctx.handle();
                    b.click();
                },
                .escape => {
                    ctx.handle();
                    self.dialog.close(self.dialog.cancel_result);
                },
                else => {},
            },
            else => {},
        }
    }

    fn describe(_: *Widget) core.a11y.Info {
        return .{ .role = .dialog };
    }
};
