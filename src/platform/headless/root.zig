//! The headless backend: no OS windows. Canvases record draw commands, text uses fixed
//! metrics, and tests feed events in by hand. Lets layout, input routing and widget logic
//! be tested anywhere, without a display.

const std = @import("std");
const types = @import("../../gfx/types.zig");
const Path = @import("../../gfx/path.zig").Path;
const image = @import("../../gfx/image.zig");
const event = @import("../event.zig");
const datetime = @import("../../datetime.zig");
const a11y = @import("../a11y.zig");

const Point = types.Point;
const Size = types.Size;
const Rect = types.Rect;
const Color = types.Color;
const Stroke = types.Stroke;
const TextStyle = types.TextStyle;
const TextOptions = types.TextOptions;
const TextHit = types.TextHit;

pub const Event = event.Event(Canvas);
pub const Handler = event.Handler(Window, Canvas);

/// A folder watch that never fires by itself: tests call `trigger`.
pub const DirWatch = struct {
    platform: *Platform,
    on_change: event.Task,
    path: []u8,

    pub fn destroy(self: *DirWatch) void {
        const p = self.platform;
        for (p.watches.items, 0..) |w, i| if (w == self) {
            _ = p.watches.swapRemove(i);
            break;
        };
        p.gpa.free(self.path);
        p.gpa.destroy(self);
    }
    /// Test driver: as if the folder changed.
    pub fn trigger(self: *DirWatch) void {
        self.on_change.run();
    }
};

pub const Platform = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    text: TextSystem,
    windows: std.ArrayList(*Window) = .empty,
    dark: bool = false,
    test_locale: datetime.Locale = .iso,
    test_now: datetime.DateTime = .{ .date = .{ .year = 2026, .month = 9, .day = 5 }, .time = .{ .hour = 10, .minute = 30 } },
    quit_requested: bool = false,
    /// Mirrors the win32 field (no rendering to switch).
    software: bool = false,
    /// Counts `deviceLost` calls (there is no device to lose).
    device_losses: u32 = 0,
    clipboard: ?std.ArrayList(u8) = null,
    /// Tests set what the next message box "clicks" and which files the next dialog "picks"
    /// (null: cancelled).
    next_message: event.MessageResult = .ok,
    messages_shown: usize = 0,
    /// Tasks posted from any thread; run by `run` or `runPostedTasks`.
    // std.Io.Mutex replaces spin-wait atomic Mutex.
    tasks_lock: std.Io.Mutex = .init,
    tasks: std.ArrayList(event.Task) = .empty,
    /// Open folder watches, for tests to `trigger`.
    watches: std.ArrayList(*DirWatch) = .empty,
    next_files: ?[]const []const u8 = null,

    pub const InitOptions = struct {
        software: bool = false,
    };

    pub fn init(self: *Platform, gpa: std.mem.Allocator, io: std.Io, opts: InitOptions) !void {
        _ = opts;
        self.* = .{ .gpa = gpa, .io = io, .text = try TextSystem.init(gpa) };
    }
    pub fn deinit(self: *Platform) void {
        while (self.windows.getLastOrNull()) |w| w.destroy();
        self.windows.deinit(self.gpa);
        if (self.clipboard) |*c| c.deinit(self.gpa);
        self.tasks.deinit(self.gpa);
        self.watches.deinit(self.gpa);
        self.text.deinit();
        self.* = undefined;
    }
    /// Closes windows that asked to close, then paints every window that asked for it,
    /// once; there is no event source to wait on.
    pub fn run(self: *Platform) void {
        self.runPostedTasks();
        var i: usize = self.windows.items.len;
        while (i > 0) {
            i -= 1;
            if (i >= self.windows.items.len) continue;
            const w = self.windows.items[i];
            if (w.close_pending) {
                w.close_pending = false;
                var cancel = false;
                w.handler.call(w, .{ .close_requested = &cancel });
                if (!cancel) w.destroy();
            }
        }
        for (self.windows.items) |w| if (w.needs_paint) w.paint() catch {};
    }
    /// Queues `task` for the UI thread (any thread may call this); `run` and
    /// `runPostedTasks` run the queue.
    pub fn postToUi(self: *Platform, task: event.Task) !void {
        self.tasks_lock.lockUncancelable(self.io);
        defer self.tasks_lock.unlock(self.io);
        try self.tasks.append(self.gpa, task);
    }

    /// A watch that only fires when a test calls `DirWatch.trigger` (see `watches`).
    pub fn watchDirectory(self: *Platform, path: []const u8, opts: event.DirWatchOptions, on_change: event.Task) !*DirWatch {
        _ = opts;
        const w = try self.gpa.create(DirWatch);
        errdefer self.gpa.destroy(w);
        w.* = .{ .platform = self, .on_change = on_change, .path = try self.gpa.dupe(u8, path) };
        errdefer self.gpa.free(w.path);
        try self.watches.append(self.gpa, w);
        return w;
    }

    /// Runs the queued tasks, in posting order (tests call this).
    pub fn runPostedTasks(self: *Platform) void {
        self.tasks_lock.lockUncancelable(self.io);
        var batch = self.tasks;
        self.tasks = .empty;
        self.tasks_lock.unlock(self.io);
        defer batch.deinit(self.gpa);
        for (batch.items) |t| t.run();
    }

    pub fn messageBox(self: *Platform, owner: ?*Window, opts: event.MessageOptions) event.MessageResult {
        _ = owner;
        _ = opts;
        self.messages_shown += 1;
        return self.next_message;
    }
    /// The picked paths (caller frees each and the slice), or null when cancelled.
    pub fn openFiles(self: *Platform, gpa: std.mem.Allocator, owner: ?*Window, opts: event.FileDialogOptions) !?[][]u8 {
        _ = owner;
        _ = opts;
        const files = self.next_files orelse return null;
        const out = try gpa.alloc([]u8, files.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |f| gpa.free(f);
            gpa.free(out);
        }
        for (files) |f| {
            out[n] = try gpa.dupe(u8, f);
            n += 1;
        }
        return out;
    }
    pub fn saveFile(self: *Platform, gpa: std.mem.Allocator, owner: ?*Window, opts: event.FileDialogOptions) !?[]u8 {
        _ = owner;
        _ = opts;
        const files = self.next_files orelse return null;
        if (files.len == 0) return null;
        return try gpa.dupe(u8, files[0]);
    }
    pub fn quit(self: *Platform) void {
        self.quit_requested = true;
    }
    /// Pretends the GPU was reset: every window repaints.
    pub fn deviceLost(self: *Platform) void {
        self.device_losses += 1;
        for (self.windows.items) |w| w.needs_paint = true;
    }
    pub fn isDarkMode(self: *const Platform) bool {
        return self.dark;
    }
    /// How dates and times are written: `test_locale` (ISO by default).
    pub fn locale(self: *const Platform) datetime.Locale {
        return self.test_locale;
    }
    /// The local date and time: `test_now` (fixed, so tests are repeatable).
    pub fn now(self: *const Platform) datetime.DateTime {
        return self.test_now;
    }
    /// The clipboard's text (caller frees), or null when it holds none.
    pub fn clipboardText(self: *Platform, gpa: std.mem.Allocator) !?[]u8 {
        const c = self.clipboard orelse return null;
        return try gpa.dupe(u8, c.items);
    }
    pub fn setClipboardText(self: *Platform, s: []const u8) !void {
        if (self.clipboard == null) self.clipboard = .empty;
        self.clipboard.?.clearRetainingCapacity();
        try self.clipboard.?.appendSlice(self.gpa, s);
    }
    /// Caret blink half-period in ms; null: don't blink.
    pub fn caretBlinkMs(self: *const Platform) ?u32 {
        _ = self;
        return 500;
    }
};

pub const Window = struct {
    platform: *Platform,
    handler: Handler,
    title: std.ArrayList(u8) = .empty,
    size: Size,
    min_size: Size,
    dpi_scale: f32 = 1,
    cursor: event.Cursor = .arrow,
    visible: bool = false,
    needs_paint: bool = true,
    kind: Kind = .normal,
    owner: ?*Window = null,
    /// Running timers (ids); tests fire them with inject(.{ .timer = id }).
    timers: std.ArrayList(usize) = .empty,
    ime_enabled: bool = true,
    ime_caret: Rect = .{},
    ime_finished: usize = 0,
    /// Where the popup was last shown: the anchor in its owner's client coordinates.
    popup_anchor: Rect = .{},
    popup_placement: event.Placement = .below,
    enabled: bool = true,
    active: bool = false,
    click_through: bool = false,
    /// close() was called; Platform.run() delivers it (as the OS would, later).
    close_pending: bool = false,
    /// What the last paint drew.
    last_frame: std.ArrayList(Canvas.Command) = .empty,
    /// The accessibility tree the Ui handed over.
    access_tree: ?a11y.Tree = null,
    /// Tests set this to receive notifications in `a11y_log`, as if a screen reader ran.
    a11y_listening: bool = false,
    a11y_log: std.ArrayList(a11y.Notification) = .empty,
    /// The placement set by `Options.placement` or `setPlacement` (tests read it).
    saved_placement: ?event.WindowPlacement = null,

    pub const Kind = enum { normal, popup, dialog };

    pub const Options = struct {
        title: []const u8 = "lattice",
        width: f32 = 800,
        height: f32 = 600,
        min_width: f32 = 0,
        min_height: f32 = 0,
        resizable: bool = true,
        kind: Kind = .normal,
        owner: ?*Window = null,
        click_through: bool = false,
        /// An icon resource id (ignored here).
        icon: ?u16 = null,
        /// Kept and returned by `placement()` (headless windows have no screen position).
        placement: ?event.WindowPlacement = null,
        /// Tests inject `files_dropped` events either way.
        accept_files: bool = false,
    };

    pub fn create(p: *Platform, opts: Options, handler: Handler) !*Window {
        const self = try p.gpa.create(Window);
        errdefer p.gpa.destroy(self);
        self.* = .{
            .platform = p,
            .handler = handler,
            .size = .{ .w = @max(opts.width, opts.min_width), .h = @max(opts.height, opts.min_height) },
            .min_size = .{ .w = opts.min_width, .h = opts.min_height },
            .kind = opts.kind,
            .owner = opts.owner,
            .click_through = opts.click_through,
            .saved_placement = opts.placement,
        };
        try self.title.appendSlice(p.gpa, opts.title);
        errdefer self.title.deinit(p.gpa);
        try p.windows.append(p.gpa, self);
        return self;
    }
    pub fn destroy(self: *Window) void {
        const p = self.platform;
        // As on Windows: owned windows (popups, dialogs) go first.
        var k = p.windows.items.len;
        while (k > 0) {
            k -= 1;
            if (k >= p.windows.items.len) continue;
            if (p.windows.items[k].owner == self) p.windows.items[k].destroy();
        }
        self.handler.call(self, .destroyed);
        for (p.windows.items, 0..) |w, i| if (w == self) {
            _ = p.windows.orderedRemove(i);
            break;
        };
        self.title.deinit(p.gpa);
        self.timers.deinit(p.gpa);
        for (self.last_frame.items) |*c| c.deinit(p.gpa);
        self.last_frame.deinit(p.gpa);
        self.a11y_log.deinit(p.gpa);
        p.gpa.destroy(self);
    }
    /// Asks the window to close: Platform.run() sends close_requested and destroys it
    /// unless the handler cancels.
    pub fn close(self: *Window) void {
        self.close_pending = true;
    }
    pub fn setEnabled(self: *Window, on: bool) void {
        self.enabled = on;
    }
    pub fn isEnabled(self: *const Window) bool {
        return self.enabled;
    }
    pub fn activate(self: *Window) void {
        for (self.platform.windows.items) |w| w.active = false;
        self.active = true;
    }
    pub fn show(self: *Window) void {
        self.visible = true;
    }
    pub fn hide(self: *Window) void {
        self.visible = false;
    }
    /// Headless: the last placement set, or the client size at 0,0 at scale 1.
    pub fn placement(self: *const Window) ?event.WindowPlacement {
        if (self.saved_placement) |p| return p;
        return .{ .x = 0, .y = 0, .width = @intFromFloat(self.size.w), .height = @intFromFloat(self.size.h) };
    }
    pub fn setPlacement(self: *Window, p: event.WindowPlacement) void {
        self.saved_placement = p;
    }
    pub fn isVisible(self: *const Window) bool {
        return self.visible;
    }
    pub fn startTimer(self: *Window, id: usize, ms: u32) void {
        _ = ms;
        if (std.mem.indexOfScalar(usize, self.timers.items, id) == null) self.timers.append(self.platform.gpa, id) catch {};
    }
    pub fn stopTimer(self: *Window, id: usize) void {
        if (std.mem.indexOfScalar(usize, self.timers.items, id)) |i| _ = self.timers.swapRemove(i);
    }
    /// Shows a popup window next to `anchor` (its owner's client coordinates, DIPs) at
    /// `size`; returns the size it got. Headless: always below, never clamped.
    pub fn showPopup(self: *Window, anchor: Rect, size: Size, side: event.Placement) Size {
        self.popup_anchor = anchor;
        self.popup_placement = side;
        if (size.w != self.size.w or size.h != self.size.h) self.resize(size);
        self.visible = true;
        return self.size;
    }
    pub fn setImeEnabled(self: *Window, on: bool) void {
        self.ime_enabled = on;
    }
    pub fn setImeCaret(self: *Window, r: Rect) void {
        self.ime_caret = r;
    }
    /// Commits any composition in progress.
    pub fn finishIme(self: *Window) void {
        self.ime_finished += 1;
    }
    pub fn invalidate(self: *Window) void {
        self.needs_paint = true;
    }
    pub fn setTitle(self: *Window, title: []const u8) !void {
        self.title.clearRetainingCapacity();
        try self.title.appendSlice(self.platform.gpa, title);
    }
    pub fn scale(self: *const Window) f32 {
        return self.dpi_scale;
    }
    pub fn clientSize(self: *const Window) Size {
        return self.size;
    }
    pub fn setCursor(self: *Window, c: event.Cursor) void {
        self.cursor = c;
    }
    pub fn isDark(self: *const Window) bool {
        return self.platform.dark;
    }
    pub fn setAccessible(self: *Window, t: ?a11y.Tree) void {
        self.access_tree = t;
    }
    pub fn accessibleListening(self: *const Window) bool {
        return self.a11y_listening;
    }
    pub fn notifyAccessible(self: *Window, n: a11y.Notification) void {
        self.a11y_log.append(self.platform.gpa, n) catch {};
    }

    // ------------------------------------------------------------ test drivers

    /// Delivers an input event as if the OS had sent it.
    pub fn inject(self: *Window, e: Event) void {
        self.handler.call(self, e);
    }
    /// Resizes the client area and sends `resized`.
    pub fn resize(self: *Window, s: Size) void {
        self.size = .{ .w = @max(s.w, self.min_size.w), .h = @max(s.h, self.min_size.h) };
        self.handler.call(self, .{ .resized = self.size });
        self.needs_paint = true;
    }
    /// Runs the paint handler; the commands land in `last_frame`.
    pub fn paint(self: *Window) !void {
        const gpa = self.platform.gpa;
        var c: Canvas = .{ .gpa = gpa, .scale = self.dpi_scale };
        errdefer c.deinit();
        self.handler.call(self, .{ .paint = &c });
        if (c.failed) return error.OutOfMemory;
        for (self.last_frame.items) |*cmd| cmd.deinit(gpa);
        self.last_frame.deinit(gpa);
        self.last_frame = c.commands;
        self.needs_paint = false;
    }
};

/// Records what was drawn, in DIPs after the current translation.
pub const Canvas = struct {
    gpa: std.mem.Allocator,
    scale: f32 = 1,
    commands: std.ArrayList(Command) = .empty,
    offsets: [64]Point = undefined,
    depth: usize = 0,
    origin: Point = .{},
    clip_depth: usize = 0,
    failed: bool = false,

    pub const Command = union(enum) {
        clear: Color,
        fill_rect: struct { rect: Rect, color: Color },
        stroke_rect: struct { rect: Rect, color: Color, width: f32 },
        fill_round_rect: struct { rect: Rect, radius: f32, color: Color },
        stroke_round_rect: struct { rect: Rect, radius: f32, color: Color, width: f32 },
        fill_ellipse: struct { rect: Rect, color: Color },
        stroke_ellipse: struct { rect: Rect, color: Color, width: f32 },
        line: struct { a: Point, b: Point, color: Color, stroke: Stroke },
        /// `bounds`: the points' bounding box (window coordinates, control points included).
        fill_path: struct { cmds: usize, color: Color, bounds: Rect },
        stroke_path: struct { cmds: usize, color: Color, stroke: Stroke, bounds: Rect },
        push_clip: Rect,
        pop_clip,
        /// The text is copied (owned by the command).
        text: struct { text: []u8, origin: Point, color: Color },
        /// `image` identifies the image (it may be gone by the time a test looks); `dst` is
        /// where it went (window coordinates) and `src` the part shown (image pixels).
        image: struct { image: *const anyopaque, dst: Rect, src: Rect, opacity: f32 },

        pub fn deinit(c: *Command, gpa: std.mem.Allocator) void {
            if (c.* == .text) gpa.free(c.text.text);
        }
    };

    pub fn deinit(self: *Canvas) void {
        for (self.commands.items) |*c| c.deinit(self.gpa);
        self.commands.deinit(self.gpa);
    }

    fn record(self: *Canvas, c: Command) void {
        self.commands.append(self.gpa, c) catch {
            var owned = c;
            owned.deinit(self.gpa);
            self.failed = true;
        };
    }
    fn at(self: *const Canvas, r: Rect) Rect {
        return r.offset(self.origin.x, self.origin.y);
    }
    fn atP(self: *const Canvas, p: Point) Point {
        return p.add(self.origin);
    }

    /// Records where `img` goes (see `Command.image`); nothing is uploaded.
    /// No native context: tests draw through the recorded commands only.
    pub fn native(_: *Canvas) ?types.NativeCanvas {
        return null;
    }

    pub fn drawImage(self: *Canvas, img: *image.Image, dst: Rect, opts: image.DrawImageOptions) void {
        const p = image.placement(img.width, img.height, dst, opts.fit);
        if (p.dst.w <= 0 or p.dst.h <= 0) return;
        self.record(.{ .image = .{ .image = img, .dst = self.at(p.dst), .src = p.src, .opacity = std.math.clamp(opts.opacity, 0, 1) } });
    }

    pub fn clear(self: *Canvas, c: Color) void {
        self.record(.{ .clear = c });
    }
    pub fn save(self: *Canvas) void {
        self.offsets[self.depth] = self.origin;
        self.depth += 1;
    }
    pub fn restore(self: *Canvas) void {
        self.depth -= 1;
        self.origin = self.offsets[self.depth];
    }
    pub fn translate(self: *Canvas, dx: f32, dy: f32) void {
        self.origin = self.origin.add(.{ .x = dx, .y = dy });
    }
    pub fn pushClip(self: *Canvas, r: Rect) void {
        self.clip_depth += 1;
        self.record(.{ .push_clip = self.at(r) });
    }
    pub fn popClip(self: *Canvas) void {
        self.clip_depth -= 1;
        self.record(.pop_clip);
    }
    pub fn snap(self: *const Canvas, v: f32) f32 {
        return @round(v * self.scale) / self.scale;
    }
    pub fn pixel(self: *const Canvas) f32 {
        return 1 / self.scale;
    }
    pub fn fillRect(self: *Canvas, r: Rect, c: Color) void {
        self.record(.{ .fill_rect = .{ .rect = self.at(r), .color = c } });
    }
    pub fn strokeRect(self: *Canvas, r: Rect, c: Color, width: f32) void {
        self.record(.{ .stroke_rect = .{ .rect = self.at(r), .color = c, .width = width } });
    }
    pub fn fillRoundRect(self: *Canvas, r: Rect, radius: f32, c: Color) void {
        self.record(.{ .fill_round_rect = .{ .rect = self.at(r), .radius = radius, .color = c } });
    }
    pub fn strokeRoundRect(self: *Canvas, r: Rect, radius: f32, c: Color, width: f32) void {
        self.record(.{ .stroke_round_rect = .{ .rect = self.at(r), .radius = radius, .color = c, .width = width } });
    }
    pub fn fillEllipse(self: *Canvas, r: Rect, c: Color) void {
        self.record(.{ .fill_ellipse = .{ .rect = self.at(r), .color = c } });
    }
    pub fn strokeEllipse(self: *Canvas, r: Rect, c: Color, width: f32) void {
        self.record(.{ .stroke_ellipse = .{ .rect = self.at(r), .color = c, .width = width } });
    }
    pub fn drawLine(self: *Canvas, a: Point, b: Point, c: Color, stroke: Stroke) void {
        self.record(.{ .line = .{ .a = self.atP(a), .b = self.atP(b), .color = c, .stroke = stroke } });
    }
    pub fn fillPath(self: *Canvas, path: *Path, c: Color) void {
        const cmds = path.finish() catch return self.markFailed();
        self.record(.{ .fill_path = .{ .cmds = cmds.len, .color = c, .bounds = self.at(pathBounds(cmds)) } });
    }
    pub fn strokePath(self: *Canvas, path: *Path, c: Color, stroke: Stroke) void {
        const cmds = path.finish() catch return self.markFailed();
        self.record(.{ .stroke_path = .{ .cmds = cmds.len, .color = c, .stroke = stroke, .bounds = self.at(pathBounds(cmds)) } });
    }
    pub fn drawText(self: *Canvas, layout: *const TextLayout, origin: Point, c: Color) void {
        const copy = self.gpa.dupe(u8, layout.text) catch return self.markFailed();
        self.record(.{ .text = .{ .text = copy, .origin = self.atP(origin), .color = c } });
    }
    fn pathBounds(cmds: []const Path.Cmd) Rect {
        var lo: Point = .{ .x = std.math.inf(f32), .y = std.math.inf(f32) };
        var hi: Point = .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) };
        for (cmds) |c| {
            const pts: [3]?Point = switch (c) {
                .move, .line => |p| .{ p, null, null },
                .quad => |q| .{ q.c, q.p, null },
                .cubic => |q| .{ q.c1, q.c2, q.p },
                .end => .{ null, null, null },
            };
            for (pts) |op| if (op) |p| {
                lo = .{ .x = @min(lo.x, p.x), .y = @min(lo.y, p.y) };
                hi = .{ .x = @max(hi.x, p.x), .y = @max(hi.y, p.y) };
            };
        }
        if (lo.x > hi.x) return .{};
        return Rect.fromPoints(lo, hi);
    }
    fn markFailed(self: *Canvas) void {
        self.failed = true;
    }
};

pub const TextSystem = struct {
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator) !TextSystem {
        return .{ .gpa = gpa };
    }
    pub fn deinit(self: *TextSystem) void {
        self.* = undefined;
    }
};

/// Fixed metrics: every code point is 0.5 em wide, lines are 1.25 em tall with the baseline
/// at 1.0 em. Lines break only at '\n' (no word wrapping).
pub const TextLayout = struct {
    gpa: std.mem.Allocator,
    text: []u8,
    style: TextStyle,
    opts: TextOptions,

    pub fn init(ts: *TextSystem, text: []const u8, style: TextStyle, opts: TextOptions) !TextLayout {
        return .{ .gpa = ts.gpa, .text = try ts.gpa.dupe(u8, text), .style = style, .opts = opts };
    }
    pub fn deinit(self: *TextLayout) void {
        self.gpa.free(self.text);
        self.* = undefined;
    }

    fn advance(self: *const TextLayout) f32 {
        return self.style.size * 0.5;
    }
    fn lineHeight(self: *const TextLayout) f32 {
        return self.style.size * 1.25;
    }

    pub fn size(self: *const TextLayout) Size {
        var widest: usize = 0;
        var it = std.mem.splitScalar(u8, self.text, '\n');
        while (it.next()) |line| widest = @max(widest, codepoints(line));
        return .{ .w = @as(f32, @floatFromInt(widest)) * self.advance(), .h = @as(f32, @floatFromInt(self.lineCount())) * self.lineHeight() };
    }
    pub fn bounds(self: *const TextLayout) Rect {
        return Rect.fromSize(self.size());
    }
    pub fn baseline(self: *const TextLayout) f32 {
        return self.style.size;
    }
    pub fn lineCount(self: *const TextLayout) usize {
        return std.mem.count(u8, self.text, "\n") + 1;
    }
    pub fn setMaxWidth(self: *TextLayout, w: f32) void {
        self.opts.max_width = w;
    }

    pub fn hitTest(self: *const TextLayout, p: Point) TextHit {
        const lh = self.lineHeight();
        const n_lines = self.lineCount();
        const line_f = @floor(p.y / lh);
        const line: usize = if (line_f < 0) 0 else @min(n_lines - 1, @as(usize, @intFromFloat(line_f)));
        const start = lineStart(self.text, line);
        const end = std.mem.indexOfScalarPos(u8, self.text, start, '\n') orelse self.text.len;
        const col_f = p.x / self.advance();
        var index = start;
        var col: f32 = 0;
        var trailing = false;
        var it: std.unicode.Utf8Iterator = .{ .bytes = self.text[0..end], .i = start };
        while (it.i < end) {
            const before = it.i;
            _ = it.nextCodepointSlice();
            if (col_f < col + 1) {
                index = before;
                trailing = col_f >= col + 0.5;
                break;
            }
            col += 1;
            index = it.i;
        }
        if (index == end and end > start and !trailing) {
            // Past the end of the line: the last character, trailing side.
            index = prevCodepoint(self.text, end);
            trailing = true;
        }
        const s = self.size();
        return .{ .index = index, .trailing = trailing, .inside = p.x >= 0 and p.y >= 0 and p.x < s.w and p.y < s.h };
    }

    pub fn caretRect(self: *const TextLayout, index: usize) Rect {
        const i = @min(index, self.text.len);
        const line = std.mem.count(u8, self.text[0..i], "\n");
        const start = lineStart(self.text, line);
        const col = codepoints(self.text[start..i]);
        return .{ .x = @as(f32, @floatFromInt(col)) * self.advance(), .y = @as(f32, @floatFromInt(line)) * self.lineHeight(), .w = 0, .h = self.lineHeight() };
    }

    pub fn selectionRects(self: *const TextLayout, start: usize, end: usize, out: []Rect) usize {
        const s = @min(start, end, self.text.len);
        const e = @min(@max(start, end), self.text.len);
        if (e <= s or out.len == 0) return 0;
        var n: usize = 0;
        var line_begin = s;
        while (line_begin < e and n < out.len) {
            const nl = std.mem.indexOfScalarPos(u8, self.text, line_begin, '\n') orelse self.text.len;
            const line_end = @min(nl, e);
            const a = self.caretRect(line_begin);
            const b = self.caretRect(line_end);
            out[n] = .{ .x = a.x, .y = a.y, .w = b.x - a.x, .h = a.h };
            n += 1;
            line_begin = line_end + 1;
        }
        return n;
    }
};

fn codepoints(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

fn lineStart(text: []const u8, line: usize) usize {
    var start: usize = 0;
    var i: usize = 0;
    while (i < line) : (i += 1) {
        start = (std.mem.indexOfScalarPos(u8, text, start, '\n') orelse return text.len) + 1;
    }
    return start;
}

fn prevCodepoint(text: []const u8, i: usize) usize {
    var j = i;
    while (j > 0) {
        j -= 1;
        if (text[j] & 0xC0 != 0x80) return j;
    }
    return 0;
}

test "fixed-metric text" {
    var ts = try TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    var t = try TextLayout.init(&ts, "héllo\nwo", .{ .size = 10 }, .{});
    defer t.deinit();
    try std.testing.expectEqual(Size{ .w = 25, .h = 25 }, t.size());
    try std.testing.expectEqual(2, t.lineCount());
    // 'é' (bytes 1..2) spans x 5..10.
    try std.testing.expectEqual(1, t.hitTest(.{ .x = 6, .y = 1 }).index);
    try std.testing.expect(!t.hitTest(.{ .x = 6, .y = 1 }).trailing);
    try std.testing.expect(t.hitTest(.{ .x = 9, .y = 1 }).trailing);
    try std.testing.expectEqual(3, t.hitTest(.{ .x = 9, .y = 1 }).caretIndex(t.text));
    // Second line, past its end: after 'o'.
    const h = t.hitTest(.{ .x = 100, .y = 15 });
    try std.testing.expectEqual(8, h.index);
    try std.testing.expectEqual(9, h.caretIndex(t.text));
    try std.testing.expectEqual(Rect{ .x = 10, .y = 12.5, .w = 0, .h = 12.5 }, t.caretRect(9));
    var rects: [4]Rect = undefined;
    try std.testing.expectEqual(2, t.selectionRects(4, 9, &rects));
}

test "window paints into a recording canvas" {
    const State = struct {
        painted: usize = 0,
        resized: ?Size = null,
        fn on(self: *@This(), w: *Window, e: Event) void {
            switch (e) {
                .paint => |c| {
                    self.painted += 1;
                    c.clear(.white);
                    c.save();
                    c.translate(10, 10);
                    c.fillRect(.{ .w = 5, .h = 5 }, .black);
                    c.restore();
                    var t = TextLayout.init(&w.platform.text, "hi", .{}, .{}) catch return;
                    defer t.deinit();
                    c.drawText(&t, .{ .x = 1, .y = 2 }, .black);
                },
                .resized => |s| self.resized = s,
                else => {},
            }
        }
    };
    var p: Platform = undefined;
    try p.init(std.testing.allocator, std.testing.io, .{});
    defer p.deinit();
    var state: State = .{};
    const w = try Window.create(&p, .{ .width = 300, .height = 200, .min_width = 400 }, .of(State, &state, State.on));
    try std.testing.expectEqual(Size{ .w = 400, .h = 200 }, w.clientSize());
    p.run();
    try std.testing.expectEqual(1, state.painted);
    try std.testing.expectEqual(3, w.last_frame.items.len);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 10, .w = 5, .h = 5 }, w.last_frame.items[1].fill_rect.rect);
    try std.testing.expectEqualStrings("hi", w.last_frame.items[2].text.text);
    w.resize(.{ .w = 500, .h = 500 });
    try std.testing.expectEqual(Size{ .w = 500, .h = 500 }, state.resized.?);
}

test "postToUi queues tasks from any thread; run executes them in order" {
    const io = std.testing.io;
    var p: Platform = undefined;
    try p.init(std.testing.allocator, io, .{});
    defer p.deinit();
    const Log = struct {
        n: std.atomic.Value(usize) = .init(0),
        fn bump(l: *@This()) void {
            _ = l.n.fetchAdd(1, .monotonic);
        }
        fn worker(pl: *Platform, l: *@This()) void {
            for (0..100) |_| pl.postToUi(event.Task.of(@This(), l, bump)) catch {};
        }
    };
    var log: Log = .{};
    var group: std.Io.Group = .init;
    for (0..4) |_| try group.concurrent(io, Log.worker, .{ &p, &log });
    group.await(io) catch {};
    try std.testing.expectEqual(@as(usize, 0), log.n.load(.monotonic));
    p.run();
    try std.testing.expectEqual(@as(usize, 400), log.n.load(.monotonic));
}

test "drawImage records where the image went" {
    var c: Canvas = .{ .gpa = std.testing.allocator };
    defer c.deinit();
    const img = try image.Image.filled(std.testing.allocator, 100, 50, .{ 0, 0, 0, 255 });
    defer img.release();
    c.translate(10, 20);
    c.drawImage(img, .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .{ .fit = .contain, .opacity = 2 });
    const cmd = c.commands.items[0].image;
    try std.testing.expectEqual(@as(*const anyopaque, img), cmd.image);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 45, .w = 100, .h = 50 }, cmd.dst);
    try std.testing.expectEqual(@as(f32, 1), cmd.opacity);
}
