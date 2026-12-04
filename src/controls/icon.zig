//! Icons: glyphs from the system icon font (Segoe MDL2 Assets, on Windows 10 and 11),
//! named by code point. Buttons, text boxes and tree nodes take an `Icon`; `icons` names
//! the common ones. Any code point of the font works.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Ui = core.Ui;

/// A code point in the theme's icon font (`Theme.icon`).
pub const Icon = u21;

/// Common glyphs of Segoe MDL2 Assets.
pub const icons = struct {
    pub const up: Icon = 0xE74A;
    pub const back: Icon = 0xE72B;
    pub const forward: Icon = 0xE72A;
    pub const refresh: Icon = 0xE72C;
    pub const search: Icon = 0xE721;
    pub const filter: Icon = 0xE71C;
    pub const clear: Icon = 0xE711;
    pub const add: Icon = 0xE710;
    pub const remove: Icon = 0xE738;
    pub const folder: Icon = 0xF12B;
    pub const folder_open: Icon = 0xED25;
    pub const page: Icon = 0xE7C3;
    pub const picture: Icon = 0xEB9F;
    pub const settings: Icon = 0xE713;
    pub const zoom_in: Icon = 0xE8A3;
    pub const zoom_out: Icon = 0xE71F;
    pub const fit: Icon = 0xE9A6;
};

/// The icon font at `size` DIPs.
pub fn style(theme: *const core.Theme, size: f32) gfx.TextStyle {
    var s = theme.icon;
    s.size = size;
    return s;
}

/// UTF-8 for `icon`.
pub fn encode(icon: Icon, buf: *[4]u8) []const u8 {
    const n = std.unicode.utf8Encode(icon, buf) catch return "";
    return buf[0..n];
}

/// A laid-out glyph, kept until the icon or its size changes.
pub const Glyph = struct {
    cache: core.TextCache = .{},
    icon: Icon = 0,

    pub fn get(self: *Glyph, ui: *Ui, icon: Icon, size: f32) ?*gfx.TextLayout {
        if (icon != self.icon) {
            self.cache.drop();
            self.icon = icon;
        }
        var buf: [4]u8 = undefined;
        return self.cache.get(ui, encode(icon, &buf), style(&ui.theme, size), .{});
    }

    /// Draws the glyph centred in `rect`.
    pub fn draw(self: *Glyph, ui: *Ui, c: *gfx.Canvas, icon: Icon, size: f32, rect: gfx.Rect, color: gfx.Color) void {
        const l = self.get(ui, icon, size) orelse return;
        const s = l.size();
        c.drawText(l, .{ .x = rect.x + (rect.w - s.w) / 2, .y = rect.y + (rect.h - s.h) / 2 }, color);
    }

    pub fn drop(self: *Glyph) void {
        self.cache.drop();
    }
};
