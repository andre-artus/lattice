//! Milestone 1 smoke test: a window with shapes, paths and text that tracks the pointer,
//! keyboard, DPI and the OS light/dark setting, plus images made on a worker thread and
//! handed to the UI thread with postToUi. Esc closes it.

const std = @import("std");
const lt = @import("lattice");

const Palette = struct {
    bg: lt.Color,
    card: lt.Color,
    border: lt.Color,
    text: lt.Color,
    muted: lt.Color,
    accent: lt.Color,
    accent_hover: lt.Color,
    accent_pressed: lt.Color,
    on_accent: lt.Color,

    const light: Palette = .{
        .bg = .hex(0xF3F3F3),
        .card = .hex(0xFFFFFF),
        .border = .hex(0xE0E0E0),
        .text = .hex(0x1B1B1B),
        .muted = .hex(0x616161),
        .accent = .hex(0x0067C0),
        .accent_hover = .hex(0x1975C5),
        .accent_pressed = .hex(0x3183CA),
        .on_accent = .hex(0xFFFFFF),
    };
    const dark: Palette = .{
        .bg = .hex(0x202020),
        .card = .hex(0x2B2B2B),
        .border = .hex(0x3A3A3A),
        .text = .hex(0xFFFFFF),
        .muted = .hex(0xC5C5C5),
        .accent = .hex(0x4CC2FF),
        .accent_hover = .hex(0x47B1E8),
        .accent_pressed = .hex(0x42A1D2),
        .on_accent = .hex(0x000000),
    };
};

const App = struct {
    gpa: std.mem.Allocator,
    platform: *lt.Platform,
    pointer: ?lt.Point = null,
    hover: bool = false,
    pressed: bool = false,
    /// null: follow the OS.
    dark_override: ?bool = null,
    last_key: ?lt.platform.KeyEvent = null,
    wheel: f32 = 0,
    typed: std.ArrayList(u8) = .empty,
    window: ?*lt.Window = null,
    /// Made by `makePixels` on a worker thread, wrapped on the UI thread (`onPixels`).
    pixels: ?[]u8 = null,
    image: ?*lt.Image = null,

    const image_w = 64;
    const image_h = 40;

    /// Worker thread: computes a picture (a checkerboard fading out to the right, so the
    /// premultiplied alpha shows) and posts it to the UI thread. Touches no widgets.
    fn makePixels(self: *App) void {
        const px = self.gpa.alloc(u8, image_w * image_h * 4) catch return;
        for (0..image_h) |y| for (0..image_w) |x| {
            const a: u32 = 255 - @as(u32, @intCast(x)) * 200 / image_w;
            const dark = ((x / 8) + (y / 8)) % 2 == 0;
            const rgb: [3]u32 = if (dark) .{ 0, 103, 192 } else .{ 255, 185, 0 };
            const i = (y * image_w + x) * 4;
            px[i + 0] = @intCast(rgb[2] * a / 255);
            px[i + 1] = @intCast(rgb[1] * a / 255);
            px[i + 2] = @intCast(rgb[0] * a / 255);
            px[i + 3] = @intCast(a);
        };
        self.pixels = px;
        self.platform.postToUi(.of(App, self, onPixels)) catch {};
    }

    /// UI thread: wraps the worker's pixels in an image and redraws.
    fn onPixels(self: *App) void {
        const px = self.pixels orelse return;
        self.pixels = null;
        self.image = lt.Image.adopt(self.gpa, image_w, image_h, px) catch null;
        if (self.window) |w| w.invalidate();
    }

    const margin: f32 = 24;

    fn isDark(self: *const App, w: *lt.Window) bool {
        return self.dark_override orelse w.isDark();
    }

    fn buttonRect(w: *lt.Window) lt.Rect {
        _ = w;
        return .{ .x = margin, .y = 330, .w = 180, .h = 36 };
    }

    fn onEvent(self: *App, w: *lt.Window, e: lt.Event) void {
        switch (e) {
            .paint => |c| self.paint(w, c) catch |err| std.log.err("paint failed: {t}", .{err}),
            .pointer_move => |m| {
                self.pointer = m.pos;
                self.hover = buttonRect(w).contains(m.pos);
                w.setCursor(if (self.hover) .hand else .arrow);
                w.invalidate();
            },
            .pointer_leave => {
                self.pointer = null;
                self.hover = false;
                w.invalidate();
            },
            .pointer_down => |b| if (b.button == .left and self.hover) {
                self.pressed = true;
                w.invalidate();
            },
            .pointer_up => |b| if (b.button == .left and self.pressed) {
                self.pressed = false;
                if (self.hover) self.dark_override = !self.isDark(w);
                w.invalidate();
            },
            .wheel => |wh| {
                self.wheel += wh.delta.y;
                w.invalidate();
            },
            .key_down => |k| {
                self.last_key = k;
                switch (k.key) {
                    .escape => w.close(),
                    .backspace => {
                        // Drop the last code point.
                        var i = self.typed.items.len;
                        while (i > 0) {
                            i -= 1;
                            if (self.typed.items[i] & 0xC0 != 0x80) break;
                        }
                        self.typed.shrinkRetainingCapacity(i);
                    },
                    else => {},
                }
                w.invalidate();
            },
            .text => |cp| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return;
                self.typed.appendSlice(self.gpa, buf[0..n]) catch return;
                w.invalidate();
            },
            .theme_changed => {
                self.dark_override = null;
                w.invalidate();
            },
            .resized, .scale_changed, .focus_changed => w.invalidate(),
            .timer, .moved, .ime_composition, .ime_end, .files_dropped, .capture_lost => {},
            .key_up, .close_requested, .destroyed => {},
        }
    }

    /// Lays out `s` and draws it at `pos`; returns its size.
    fn label(self: *App, c: *lt.Canvas, s: []const u8, style: lt.TextStyle, pos: lt.Point, color: lt.Color, opts: lt.TextOptions) !lt.Size {
        var t = try lt.TextLayout.init(&self.platform.text, s, style, opts);
        defer t.deinit();
        c.drawText(&t, pos, color);
        return t.size();
    }

    fn paint(self: *App, w: *lt.Window, c: *lt.Canvas) !void {
        const pal = if (self.isDark(w)) Palette.dark else Palette.light;
        const size = w.clientSize();
        c.clear(pal.bg);

        // ---------------------------------------------------------------- header
        _ = try self.label(c, "lattice", .{ .size = 28, .weight = .semibold }, .{ .x = margin, .y = 18 }, pal.text, .{});
        _ = try self.label(c, "Milestone 1 · Direct2D and DirectWrite on a flip-model swap chain", .{ .size = 13 }, .{ .x = margin, .y = 60 }, pal.muted, .{});

        // ---------------------------------------------------------------- info card
        const card: lt.Rect = .{ .x = margin, .y = 92, .w = @max(200, size.w - 2 * margin), .h = 220 };
        c.fillRoundRect(card, 8, pal.card);
        c.strokeRoundRect(card, 8, pal.border, c.pixel());

        var buf: [256]u8 = undefined;
        const rows = [_][]const u8{
            try std.fmt.bufPrint(buf[0..64], "Backend: {s}", .{lt.platform.backend_name}),
            try std.fmt.bufPrint(buf[64..128], "Scale: {d:.2} ({d} dpi)", .{ w.scale(), @as(u32, @intFromFloat(@round(w.scale() * 96))) }),
            try std.fmt.bufPrint(buf[128..192], "Client: {d:.0} × {d:.0} DIPs", .{ size.w, size.h }),
            if (self.pointer) |p|
                try std.fmt.bufPrint(buf[192..256], "Pointer: {d:.1}, {d:.1}   wheel {d:.2}", .{ p.x, p.y, self.wheel })
            else
                try std.fmt.bufPrint(buf[192..256], "Pointer: outside   wheel {d:.2}", .{self.wheel}),
        };
        var y = card.y + 16;
        for (rows) |row| {
            y += (try self.label(c, row, .{}, .{ .x = card.x + 16, .y = y }, pal.text, .{})).h + 4;
        }

        var key_buf: [96]u8 = undefined;
        const key_text = if (self.last_key) |k| try std.fmt.bufPrint(&key_buf, "Last key: {s}{s}{s}{s}{t}{s}", .{
            if (k.mods.ctrl) "ctrl+" else "",
            if (k.mods.alt) "alt+" else "",
            if (k.mods.shift) "shift+" else "",
            if (k.mods.super) "super+" else "",
            k.key,
            if (k.repeat) " (repeat)" else "",
        }) else "Last key: none (press keys; Esc closes)";
        y += (try self.label(c, key_text, .{}, .{ .x = card.x + 16, .y = y }, pal.text, .{})).h + 4;

        // Typed text with a caret drawn from the layout's caret rect.
        const typed_origin: lt.Point = .{ .x = card.x + 16, .y = y };
        var prefix = try lt.TextLayout.init(&self.platform.text, "Typed: ", .{}, .{});
        defer prefix.deinit();
        c.drawText(&prefix, typed_origin, pal.muted);
        var typed = try lt.TextLayout.init(&self.platform.text, self.typed.items, .{ .family = "Consolas" }, .{});
        defer typed.deinit();
        // Line the two fonts up on a shared baseline.
        const typed_pos: lt.Point = .{
            .x = typed_origin.x + prefix.size().w,
            .y = typed_origin.y + prefix.baseline() - typed.baseline(),
        };
        c.drawText(&typed, typed_pos, pal.text);
        const caret = typed.caretRect(self.typed.items.len);
        c.fillRect(.{ .x = c.snap(typed_pos.x + caret.x), .y = typed_pos.y + caret.y, .w = c.pixel() * 2, .h = caret.h }, pal.accent);

        // ---------------------------------------------------------------- button
        const br = buttonRect(w);
        const bg = if (self.pressed) pal.accent_pressed else if (self.hover) pal.accent_hover else pal.accent;
        c.fillRoundRect(br, 4, bg);
        _ = try self.label(c, if (self.isDark(w)) "Switch to light" else "Switch to dark", .{ .weight = .semibold }, br.origin(), pal.on_accent, .{
            .max_width = br.w,
            .max_height = br.h,
            .align_x = .center,
            .align_y = .center,
        });

        // ---------------------------------------------------------------- shapes and paths
        const sx = br.right() + 32;
        const sy = br.y;
        c.fillEllipse(.{ .x = sx, .y = sy, .w = 36, .h = 36 }, pal.accent);
        c.strokeEllipse(.{ .x = sx + 48, .y = sy, .w = 36, .h = 36 }, pal.text, 2);

        var path = lt.Path.init(self.gpa);
        defer path.deinit();
        try path.moveTo(.{ .x = sx + 100, .y = sy + 18 });
        try path.lineTo(.{ .x = sx + 112, .y = sy + 30 });
        try path.lineTo(.{ .x = sx + 134, .y = sy + 6 });
        c.strokePath(&path, pal.accent, .{ .width = 3, .cap = .round, .join = .round });

        path.reset();
        try path.moveTo(.{ .x = sx + 150, .y = sy + 36 });
        try path.cubicTo(.{ .x = sx + 150, .y = sy - 6 }, .{ .x = sx + 196, .y = sy - 6 }, .{ .x = sx + 196, .y = sy + 36 });
        try path.close();
        c.fillPath(&path, pal.border);
        c.strokePath(&path, pal.muted, .{ .width = 1 });

        c.drawLine(.{ .x = margin, .y = 384 }, .{ .x = size.w - margin, .y = 384 }, pal.border, .{ .width = c.pixel() });

        // ---------------------------------------------------------------- wrapped, clipped, trimmed text
        const para_box: lt.Rect = .{ .x = margin, .y = 396, .w = @min(420, size.w - 2 * margin), .h = 58 };
        c.pushClip(para_box);
        _ = try self.label(c, "Text wraps inside its box and ends with an ellipsis when it runs out of room: " ++
            "DirectWrite shapes it, handles font fallback (日本語, Ελληνικά, emoji 🎉) and reports caret positions in UTF-8 offsets.", .{ .size = 13 }, para_box.origin(), pal.muted, .{
            .max_width = para_box.w,
            .max_height = para_box.h,
            .wrap = true,
            .ellipsis = true,
        });
        c.popClip();

        // ---------------------------------------------------------------- images
        const iy: f32 = 470;
        _ = try self.label(c, "Images (contain · cover · center · nearest-neighbour · 50% opacity):", .{ .size = 13 }, .{ .x = margin, .y = iy }, pal.muted, .{});
        if (self.image) |img| {
            const fits = [_]lt.DrawImageOptions{
                .{ .fit = .contain },
                .{ .fit = .cover },
                .{ .fit = .center },
                .{ .fit = .stretch, .smooth = false },
                .{ .fit = .stretch, .opacity = 0.5 },
            };
            for (fits, 0..) |o, i| {
                const box: lt.Rect = .{ .x = margin + @as(f32, @floatFromInt(i)) * 112, .y = iy + 24, .w = 100, .h = 80 };
                c.strokeRect(box, pal.border, c.pixel());
                c.drawImage(img, box, o);
            }
        } else _ = try self.label(c, "(rendering on a worker thread…)", .{ .size = 13 }, .{ .x = margin, .y = iy + 24 }, pal.muted, .{});

        // ---------------------------------------------------------------- pointer marker
        if (self.pointer) |p| {
            c.strokeEllipse(.{ .x = p.x - 6, .y = p.y - 6, .w = 12, .h = 12 }, pal.accent, 1.5);
        }
    }
};

pub fn main(init: std.process.Init) !void {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var platform: lt.Platform = undefined;
    try platform.init(gpa, init.io, .{});
    defer platform.deinit();

    var app: App = .{ .gpa = gpa, .platform = &platform };
    defer app.typed.deinit(gpa);
    defer if (app.image) |img| img.release();
    defer if (app.pixels) |px| gpa.free(px); // posted but never run

    const window = try lt.Window.create(&platform, .{
        .title = "lattice · hello",
        .width = 760,
        .height = 600,
        .min_width = 480,
        .min_height = 420,
    }, .of(App, &app, App.onEvent));
    app.window = window;
    window.show();
    var worker = try init.io.concurrent(App.makePixels, .{&app});
    defer worker.await(init.io);
    platform.run();
}
