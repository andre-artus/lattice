//! Icons: small SVG drawings in one colour, drawn by lattice itself on every backend (see
//! `gfx.Vector` for the SVG subset). A control paints an icon in the colour of its state
//! (normal, hovered, pressed, disabled, selected), so `fill` and `stroke` mean the current
//! colour whatever they say. Buttons, tool bars, text boxes, tree nodes, menu items, tabs and
//! list rows take an `Icon`; `icons` has the built-in set. See docs/icons.md.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const core = @import("../core/root.zig");
const Ui = core.Ui;

pub const Icon = struct {
    /// SVG text. It must outlive every Ui that draws it (`@embedFile` or other static
    /// text): it is parsed once per Ui and cached by its address.
    svg: []const u8,

    /// An icon from SVG text, e.g. `Icon.fromSvg(@embedFile("icons/sync.svg"))`.
    pub fn fromSvg(svg: []const u8) Icon {
        return .{ .svg = svg };
    }

    pub fn eql(a: ?Icon, b: ?Icon) bool {
        if (a == null or b == null) return a == null and b == null;
        return a.?.svg.ptr == b.?.svg.ptr and a.?.svg.len == b.?.svg.len;
    }

    /// Draws the icon `size` DIPs square, centred in `rect`.
    pub fn draw(self: Icon, ui: *Ui, c: *gfx.Canvas, size: f32, rect: gfx.Rect, color: gfx.Color) void {
        const box: gfx.Rect = .{ .x = rect.x + (rect.w - size) / 2, .y = rect.y + (rect.h - size) / 2, .w = size, .h = size };
        ui.drawVector(c, self.svg, box, color);
    }
};

fn builtin(comptime name: []const u8) Icon {
    return .fromSvg(@embedFile("icons/" ++ name ++ ".svg"));
}

/// The built-in icons: 16-unit drawings with 1-unit strokes, sharp at 16 DIPs.
pub const icons = struct {
    pub const up = builtin("up");
    pub const down = builtin("down");
    pub const back = builtin("back");
    pub const forward = builtin("forward");
    pub const refresh = builtin("refresh");
    pub const search = builtin("search");
    pub const filter = builtin("filter");
    pub const clear = builtin("clear");
    pub const close = builtin("close");
    pub const add = builtin("add");
    pub const remove = builtin("remove");
    pub const folder = builtin("folder");
    pub const folder_open = builtin("folder-open");
    pub const page = builtin("page");
    pub const new = builtin("new");
    pub const open = builtin("open");
    pub const save = builtin("save");
    pub const picture = builtin("picture");
    pub const settings = builtin("settings");
    pub const zoom_in = builtin("zoom-in");
    pub const zoom_out = builtin("zoom-out");
    pub const fit = builtin("fit");
    pub const cut = builtin("cut");
    pub const copy = builtin("copy");
    pub const paste = builtin("paste");
    pub const undo = builtin("undo");
    pub const redo = builtin("redo");
    pub const delete = builtin("delete");
    pub const edit = builtin("edit");
    pub const help = builtin("help");
    pub const info = builtin("info");
    pub const warning = builtin("warning");
    pub const @"error" = builtin("error");
    pub const check = builtin("check");
    pub const home = builtin("home");
    pub const more = builtin("more");
    pub const menu = builtin("menu");
    pub const star = builtin("star");
    pub const expand_all = builtin("expand-all");
    pub const collapse_all = builtin("collapse-all");
    pub const sidebar = builtin("sidebar");
    pub const history = builtin("history");
    pub const contents = builtin("contents");
};

test "every built-in icon parses and has something to draw" {
    inline for (comptime std.meta.declarations(icons)) |name| {
        const ic: Icon = @field(icons, name);
        var v = gfx.Vector.parse(std.testing.allocator, ic.svg) catch |e| {
            std.debug.print("icon {s}: {t}\n", .{ name, e });
            return e;
        };
        defer v.deinit();
        try std.testing.expect(v.shapes.len > 0);
        try std.testing.expectEqual(@as(f32, 16), v.view.w);
    }
}

test "the settings icon drops its detail at 16 pixels" {
    var v = try gfx.Vector.parse(std.testing.allocator, icons.settings.svg);
    defer v.deinit();
    var shown16: usize = 0;
    var shown32: usize = 0;
    for (v.shapes) |s| {
        if (v.resolve(s, 16) != null) shown16 += 1;
        if (v.resolve(s, 32) != null) shown32 += 1;
    }
    try std.testing.expectEqual(shown32 - 1, shown16);
}
