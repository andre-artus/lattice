//! One SVG drawn as vectors: sharp at any zoom and DPI. It fits the picture into the view
//! (contain by default); the wheel zooms around the pointer, dragging pans, and a double
//! click, Home or 0 goes back to the fit. + and - zoom from the keyboard.
//!
//! The drawing is played through Direct2D with `Canvas.native`, and built again for the
//! light or dark theme when the app's theme changes (without parsing again).
//!
//! `load` reads, parses and builds the file on a worker thread; the current picture stays
//! until the new one is ready (or "Loading…" shows if there is none), and a newer `load`
//! supersedes one still running. `on_load` reports the outcome.

const std = @import("std");
const lt = @import("lattice");
const qsvg = @import("qwire_svg");
const qwin = @import("qwire_win");
const Widget = lt.Widget;

pub const SvgView = struct {
    base: Widget,
    ctx: *qsvg.Context,
    owns_ctx: bool,
    doc: ?qsvg.Document = null,
    drawing: ?qsvg.Drawing = null,
    /// The theme `drawing` was built for.
    built_dark: bool = false,
    fit: qsvg.Fit,
    /// 1 is the fitted size.
    zoom: f32 = 1,
    /// Offset of the picture's centre from the view's centre, in DIPs.
    pan: lt.Point = .{ .x = 0, .y = 0 },
    drag_from: ?lt.Point = null,
    /// Why the last load failed (owned), shown in the view.
    failure: ?[]u8 = null,
    /// Shown while there is no picture.
    placeholder: []const u8,
    on_zoom: lt.Callback(*SvgView),
    on_load: lt.Callback(*SvgView),
    platform: ?*lt.Platform,
    /// Loads whose worker hasn't been joined yet; the last one started is `current`.
    loads: std.ArrayList(*Load) = .empty,
    current: ?*Load = null,

    pub const Options = struct {
        /// A shared qwire context (fonts, image decoding); null makes one for this view.
        context: ?*qsvg.Context = null,
        fit: qsvg.Fit = .contain,
        /// Shown while nothing is loaded. Borrowed: keep it alive (a literal).
        placeholder: []const u8 = "",
        /// The zoom or pan changed.
        on_zoom: lt.Callback(*SvgView) = .none,
        /// A `load` finished: the picture is showing, or `failure` says why not.
        on_load: lt.Callback(*SvgView) = .none,
        /// For posting load results to the UI thread; null uses the Ui's once the view
        /// is in a window.
        platform: ?*lt.Platform = null,
        layout: lt.Layout = .{},
    };

    pub const min_zoom: f32 = 0.05;
    pub const max_zoom: f32 = 64;

    const vtable: lt.core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*SvgView {
        const self = try gpa.create(SvgView);
        errdefer gpa.destroy(self);
        var ctx = opts.context;
        if (ctx == null) {
            const c = try gpa.create(qsvg.Context);
            errdefer gpa.destroy(c);
            c.* = try qsvg.Context.init(gpa, .{});
            ctx = c;
        }
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .ctx = ctx.?,
            .owns_ctx = opts.context == null,
            .fit = opts.fit,
            .placeholder = opts.placeholder,
            .on_zoom = opts.on_zoom,
            .on_load = opts.on_load,
            .platform = opts.platform,
        };
        self.base.flags.focusable = true;
        return self;
    }

    pub fn widget(self: *SvgView) *Widget {
        return &self.base;
    }

    /// Starts reading and showing the file at `path` on a worker thread (`io` must be
    /// usable from other threads, as `std.process.Init.io` is). Errors here are about
    /// starting the work; a file that can't be shown ends in `on_load` with `failure` set.
    pub fn load(self: *SvgView, io: std.Io, path: []const u8) !void {
        const gpa = self.base.gpa;
        const platform = self.platform orelse (self.base.ui orelse return error.NoPlatform).platform;
        self.supersede();
        const job = try gpa.create(Load);
        errdefer gpa.destroy(job);
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        try self.loads.ensureUnusedCapacity(gpa, 1);
        const dark = self.isDark();
        job.* = .{ .gpa = gpa, .platform = platform, .view = self, .io = io, .ctx = self.ctx, .path = owned, .theme = self.themeFor(dark), .dark = dark };
        job.thread = try std.Thread.spawn(.{}, Load.run, .{job});
        self.loads.appendAssumeCapacity(job);
        self.current = job;
        self.base.invalidate();
    }

    /// A load is running.
    pub fn isLoading(self: *const SvgView) bool {
        return self.current != null;
    }

    /// Shows SVG markup now, parsed on this thread (supersedes a running `load`).
    pub fn setBytes(self: *SvgView, bytes: []const u8) !void {
        const gpa = self.base.gpa;
        self.supersede();
        var doc = qsvg.Document.parse(gpa, bytes, .{}) catch |e| {
            self.fail(e);
            return e;
        };
        errdefer doc.deinit();
        self.clear();
        self.doc = doc;
        self.rebuild() catch |e| {
            self.fail(e);
            return e;
        };
    }

    /// The running load, if any, is no longer wanted: its build stops early and its
    /// result is dropped.
    fn supersede(self: *SvgView) void {
        if (self.current) |c| c.cancel.store(true, .release);
        self.current = null;
    }

    /// A worker finished (on the UI thread, from Load.finish).
    fn loaded(self: *SvgView, job: *Load) void {
        for (self.loads.items, 0..) |l, i| if (l == job) {
            _ = self.loads.swapRemove(i);
            break;
        };
        if (self.current != job) return job.destroy(); // superseded
        self.current = null;
        if (job.failure) |e| {
            self.fail(e);
        } else {
            self.clearPicture();
            self.doc = job.doc;
            self.drawing = job.drawing;
            job.doc = null;
            job.drawing = null;
            self.built_dark = job.dark;
            // The theme changed while it was loading.
            if (self.built_dark != self.isDark()) self.rebuild() catch {};
            self.resetView();
        }
        job.destroy();
        self.base.invalidateLayout();
        self.on_load.call(self);
    }

    /// Shows nothing (the placeholder) and stops a running load.
    pub fn clear(self: *SvgView) void {
        self.supersede();
        self.clearPicture();
    }

    fn clearPicture(self: *SvgView) void {
        if (self.drawing) |*d| d.deinit();
        if (self.doc) |*d| d.deinit();
        self.drawing = null;
        self.doc = null;
        if (self.failure) |f| self.base.gpa.free(f);
        self.failure = null;
        self.resetView();
        self.base.invalidate();
    }

    /// Back to the fitted picture.
    pub fn resetView(self: *SvgView) void {
        self.zoom = 1;
        self.pan = .{ .x = 0, .y = 0 };
        self.base.invalidate();
        self.on_zoom.call(self);
    }

    /// Zooms by `factor` keeping the point `at` (local DIPs) still.
    pub fn zoomBy(self: *SvgView, factor: f32, at: lt.Point) void {
        const z = std.math.clamp(self.zoom * factor, min_zoom, max_zoom);
        if (z == self.zoom) return;
        const c = self.center();
        // The picture point under `at` relative to the picture's centre, unzoomed.
        const qx = (at.x - c.x - self.pan.x) / self.zoom;
        const qy = (at.y - c.y - self.pan.y) / self.zoom;
        self.zoom = z;
        self.pan = .{ .x = at.x - c.x - qx * z, .y = at.y - c.y - qy * z };
        self.base.invalidate();
        self.on_zoom.call(self);
    }

    /// The picture's size in CSS px, if one is loaded.
    pub fn pictureSize(self: *const SvgView) ?[2]f32 {
        const d = self.doc orelse return null;
        return d.intrinsicSize();
    }

    /// The transform from drawing units to the view's local DIPs.
    pub fn transform(self: *const SvgView) qsvg.Matrix {
        const d = self.drawing orelse return .identity;
        const r = self.base.contentRect();
        const fitted = qsvg.fitTransform(d.width, d.height, .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }, self.fit);
        const c = self.center();
        return fitted
            .then(qsvg.Matrix.translate(-c.x, -c.y))
            .then(qsvg.Matrix.scale(self.zoom, self.zoom))
            .then(qsvg.Matrix.translate(c.x + self.pan.x, c.y + self.pan.y));
    }

    fn center(self: *const SvgView) lt.Point {
        const r = self.base.contentRect();
        return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
    }

    fn isDark(self: *const SvgView) bool {
        return if (self.base.ui) |ui| ui.theme.is_dark else false;
    }

    fn themeFor(self: *const SvgView, dark: bool) qsvg.Theme {
        const text = if (self.base.ui) |ui| ui.theme.text else lt.Color.hex(0x000000);
        return .{
            .color_scheme = if (dark) .dark else .light,
            .current_color = .{ .r = text.r, .g = text.g, .b = text.b, .a = text.a },
        };
    }

    fn rebuild(self: *SvgView) !void {
        const doc = &(self.doc orelse return);
        const dark = self.isDark();
        const d = try doc.build(self.base.gpa, self.ctx, .{ .theme = self.themeFor(dark), .viewport = doc.intrinsicSize() });
        if (self.drawing) |*old| old.deinit();
        self.drawing = d;
        self.built_dark = dark;
        self.base.invalidate();
    }

    fn fail(self: *SvgView, e: anyerror) void {
        self.clearPicture();
        self.failure = std.fmt.allocPrint(self.base.gpa, "Can't show this file: {s}", .{@errorName(e)}) catch null;
        self.base.invalidate();
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(SvgView);
        const gpa = w.gpa;
        self.on_zoom = .none;
        self.on_load = .none;
        self.clear();
        // Workers use the context (perhaps ours): wait for them. Each has posted its
        // finish task by now; it frees the load when it runs, so run it now.
        var platform: ?*lt.Platform = null;
        for (self.loads.items) |job| {
            job.cancel.store(true, .release);
            job.thread.join();
            if (job.post_failed.load(.acquire)) {
                job.destroy(); // no finish task is coming
                continue;
            }
            job.joined = true;
            job.view = null;
            platform = job.platform;
        }
        self.loads.deinit(gpa);
        if (platform) |p| p.runPostedTasks();
        if (self.owns_ctx) {
            self.ctx.deinit();
            gpa.destroy(self.ctx);
        }
        gpa.destroy(self);
    }

    fn measure(w: *Widget, _: *lt.Ui, available: lt.Size) lt.Size {
        const self = w.as(SvgView);
        const s = self.pictureSize() orelse return .{ .w = 100, .h = 100 };
        return .{ .w = @min(s[0], available.w), .h = @min(s[1], available.h) };
    }

    fn arrange(w: *Widget, _: *lt.Ui, _: lt.Rect) void {
        const self = w.as(SvgView);
        // The theme changed (that lays the window out again): build for the new one.
        if (self.doc != null and self.built_dark != self.isDark()) self.rebuild() catch {};
    }

    fn paint(w: *Widget, ctx: *lt.core.PaintContext) void {
        const self = w.as(SvgView);
        const c = ctx.canvas;
        const r = w.contentRect();
        if (self.drawing) |*d| {
            const n = c.native() orelse return;
            c.pushClip(r);
            defer c.popClip();
            const t = n.transform;
            const outer: qsvg.Matrix = .{ .a = t[0], .b = t[1], .c = t[2], .d = t[3], .e = t[4], .f = t[5] };
            const dc: *qwin.d2d.DeviceContext = @ptrCast(@alignCast(n.context));
            d.draw(dc, self.transform().then(outer)) catch {};
        } else {
            const msg = if (self.failure) |f| f else if (self.current != null) "Loading…" else self.placeholder;
            if (msg.len > 0) {
                var layout = lt.TextLayout.init(ctx.ui.textSystem(), msg, ctx.theme.body, .{ .max_width = r.w, .max_height = r.h, .align_x = .center, .align_y = .center, .wrap = true }) catch return;
                defer layout.deinit();
                c.drawText(&layout, r.origin(), ctx.theme.text_muted);
            }
        }
        ctx.focusRing(w, w.localBounds(), ctx.theme.radius);
    }

    fn event(w: *Widget, ctx: *lt.core.EventContext, e: lt.core.Event) void {
        const self = w.as(SvgView);
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .wheel => |wh| if (self.drawing != null) {
                self.zoomBy(std.math.pow(f32, 1.2, wh.delta.y), wh.pos);
                ctx.handle();
            },
            .pointer_down => |b| if (b.button == .left) {
                if (b.clicks == 2) {
                    self.resetView();
                } else {
                    self.drag_from = b.pos;
                    ctx.capture(w);
                }
                ctx.handle();
            },
            .pointer_move => |m| if (self.drag_from) |from| {
                self.pan = .{ .x = self.pan.x + m.pos.x - from.x, .y = self.pan.y + m.pos.y - from.y };
                self.drag_from = m.pos;
                w.invalidate();
                self.on_zoom.call(self);
            },
            .pointer_up => |b| if (b.button == .left and self.drag_from != null) {
                self.drag_from = null;
                ctx.handle();
            },
            .capture_lost => self.drag_from = null,
            .key_down => |k| if (k.key == .home and !k.mods.ctrl and !k.mods.alt) {
                self.resetView();
                ctx.handle();
            },
            // Typed characters, so + and - work on every keyboard layout and the keypad.
            .text => |cp| {
                const c = self.center();
                switch (cp) {
                    '+', '=' => self.zoomBy(1.25, c),
                    '-' => self.zoomBy(0.8, c),
                    '0' => self.resetView(),
                    else => return,
                }
                ctx.handle();
            },
            else => {},
        }
    }

    fn describe(w: *Widget) lt.core.a11y.Info {
        const self = w.as(SvgView);
        const name = if (self.doc) |*d| d.title() orelse "" else "";
        return .{ .role = .image, .name = name };
    }
};

/// One `load`: a worker thread reads, parses and builds; the result is applied on the UI
/// thread. Outlives the view if the view is destroyed meanwhile (then `view` is null).
const Load = struct {
    gpa: std.mem.Allocator,
    platform: *lt.Platform,
    view: ?*SvgView,
    io: std.Io,
    ctx: *qsvg.Context,
    path: []u8,
    theme: qsvg.Theme,
    dark: bool,
    cancel: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    /// The view joined the thread already (when it was destroyed).
    joined: bool = false,
    post_failed: std.atomic.Value(bool) = .init(false),
    doc: ?qsvg.Document = null,
    drawing: ?qsvg.Drawing = null,
    failure: ?anyerror = null,

    fn run(job: *Load) void {
        const com = qwin.base.CoInitializeEx(null, qwin.base.COINIT_MULTITHREADED); // WIC, for <image>
        defer if (qwin.base.succeeded(com)) qwin.base.CoUninitialize();
        job.work() catch |e| {
            job.failure = e;
        };
        // If posting fails (the message queue is full), the finish task never runs: the
        // view frees the load when it is destroyed. The load shows as running until then.
        job.platform.postToUi(.of(Load, job, finish)) catch job.post_failed.store(true, .release);
    }

    fn work(job: *Load) !void {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(job.io, job.path, job.gpa, .limited(64 << 20));
        defer job.gpa.free(bytes);
        if (job.cancel.load(.acquire)) return error.Canceled;
        var doc = try qsvg.Document.parse(job.gpa, bytes, .{});
        errdefer doc.deinit();
        if (job.cancel.load(.acquire)) return error.Canceled;
        job.drawing = try doc.build(job.gpa, job.ctx, .{ .theme = job.theme, .viewport = doc.intrinsicSize(), .cancel = &job.cancel });
        job.doc = doc;
    }

    /// On the UI thread.
    fn finish(job: *Load) void {
        if (!job.joined) job.thread.join(); // it is just returning
        job.joined = true;
        if (job.view) |v| v.loaded(job) else job.destroy();
    }

    fn destroy(job: *Load) void {
        if (job.drawing) |*d| d.deinit();
        if (job.doc) |*d| d.deinit();
        job.gpa.free(job.path);
        job.gpa.destroy(job);
    }
};
