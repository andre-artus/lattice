//! One SVG drawn as vectors: sharp at any zoom and DPI. It fits the picture into the view
//! (contain by default); the wheel zooms around the pointer, dragging pans, and a double
//! click goes back to the fit. The view binds no keys itself: the app chooses them in
//! `Options.keys` (or calls `resetView`, `zoomIn` and `zoomOut` from its own commands).
//!
//! The drawing is played through Direct2D with `Canvas.native`, and built again for the
//! light or dark theme when the app's theme changes (without parsing again). `setTheme`
//! gives it a host theme instead (a folder stylesheet's variables and text colour, say),
//! and `setBackground` a colour to paint behind it.
//!
//! `load` reads, parses and builds the file on a worker thread; the current picture stays
//! until the new one is ready (or "Loading…" shows if there is none), and a newer `load`
//! supersedes one still running. `on_load` reports the outcome.
//!
//! qwire draws what it can and reports every problem (malformed XML, unsupported
//! features, missing fonts, ...) as a diagnostic. The view keeps those of the picture it
//! shows, `diagnostics()`, and runs `on_diagnostics` when they change, so the app can show
//! them; the view itself never hides or drops them.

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
    /// The theme `drawing` was built for: the UI's dark mode, or `host_gen`.
    built_dark: bool = false,
    built_gen: u32 = 0,
    /// A theme from `setTheme` (owned copy), used instead of following the UI.
    host: ?OwnedTheme = null,
    /// Bumped by every `setTheme`.
    host_gen: u32 = 0,
    background: ?lt.Color = null,
    keys: Keys,
    fit: qsvg.Fit,
    /// 1 is the fitted size.
    zoom: f32 = 1,
    /// Offset of the picture's centre from the view's centre, in DIPs.
    pan: lt.Point = .{ .x = 0, .y = 0 },
    drag_from: ?lt.Point = null,
    /// Why the last load failed (owned), shown in the view.
    failure: ?[]u8 = null,
    /// The error behind `failure`.
    failure_error: ?anyerror = null,
    /// What qwire reported while parsing the picture shown (or the one that failed).
    parse_diags: qsvg.Diagnostics,
    /// What qwire reported building the drawing shown (rebuilt with the theme).
    build_diags: qsvg.Diagnostics,
    /// `parse_diags` or `build_diags` changed.
    on_diagnostics: lt.Callback(*SvgView),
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
        /// The diagnostics changed (a load finished or failed, the picture was rebuilt for
        /// a new theme, or it was cleared); read them with `diagnostics()`.
        on_diagnostics: lt.Callback(*SvgView) = .none,
        /// A `load` finished: the picture is showing, or `failure` says why not.
        on_load: lt.Callback(*SvgView) = .none,
        /// For posting load results to the UI thread; null uses the Ui's once the view
        /// is in a window.
        platform: ?*lt.Platform = null,
        /// Keys for the view's commands, active while it has focus. None by default: the app
        /// decides (for example Ctrl+0, Ctrl+Plus and Ctrl+Minus).
        keys: Keys = .{},
        layout: lt.Layout = .{},
    };

    pub const Keys = struct {
        /// Back to the fitted picture (`resetView`).
        fit: ?lt.Shortcut = null,
        zoom_in: ?lt.Shortcut = null,
        zoom_out: ?lt.Shortcut = null,
    };

    /// The zoom step of `zoomIn` and `zoomOut`.
    pub const zoom_step: f32 = 1.25;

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
            .on_diagnostics = opts.on_diagnostics,
            .parse_diags = .init(gpa),
            .build_diags = .init(gpa),
            .platform = opts.platform,
            .keys = opts.keys,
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
        // The worker gets its own copy: setTheme may free ours while it builds.
        var theme = try OwnedTheme.init(gpa, self.currentTheme(dark));
        errdefer theme.deinit();
        job.* = .{ .gpa = gpa, .platform = platform, .view = self, .io = io, .ctx = self.ctx, .path = owned, .theme = theme, .dark = dark, .gen = self.host_gen, .parse_diags = .init(gpa), .build_diags = .init(gpa) };
        // Run on the shared std.Io pool instead of spawning a fresh OS thread per SVG load.
        job.future = try io.concurrent(Load.run, .{job});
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
        var diags: qsvg.Diagnostics = .init(gpa);
        var doc = qsvg.Document.parse(gpa, bytes, .{ .diagnostics = &diags }) catch |e| {
            self.fail(e);
            self.takeParseDiags(&diags);
            self.on_diagnostics.call(self);
            return e;
        };
        errdefer doc.deinit();
        self.clear();
        self.doc = doc;
        self.takeParseDiags(&diags);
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
            self.takeParseDiags(&job.parse_diags);
        } else {
            self.clearPicture();
            self.doc = job.doc;
            self.drawing = job.drawing;
            job.doc = null;
            job.drawing = null;
            self.built_dark = job.dark;
            self.built_gen = job.gen;
            self.takeParseDiags(&job.parse_diags);
            std.mem.swap(qsvg.Diagnostics, &self.build_diags, &job.build_diags);
            // The theme changed while it was loading.
            if (self.stale()) self.rebuild() catch {};
            self.resetView();
        }
        job.destroy();
        self.base.invalidateLayout();
        self.on_load.call(self);
        self.on_diagnostics.call(self);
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
        self.failure_error = null;
        const had = self.parse_diags.count() + self.build_diags.count() + self.parse_diags.dropped + self.build_diags.dropped > 0;
        self.parse_diags.clear();
        self.build_diags.clear();
        self.resetView();
        self.base.invalidate();
        if (had) self.on_diagnostics.call(self);
    }

    /// Moves `diags` into `parse_diags` (and frees `diags`'s old contents).
    fn takeParseDiags(self: *SvgView, diags: *qsvg.Diagnostics) void {
        std.mem.swap(qsvg.Diagnostics, &self.parse_diags, diags);
        diags.deinit();
        diags.* = .init(self.base.gpa);
    }

    /// What qwire reported for the picture shown: parse problems first, then those of the
    /// latest build. Valid until the next load, rebuild or clear.
    pub fn diagnostics(self: *const SvgView) Diagnostics {
        return .{
            .parse = self.parse_diags.items.items,
            .build = self.build_diags.items.items,
            .dropped = self.parse_diags.dropped + self.build_diags.dropped,
        };
    }

    pub const Diagnostics = struct {
        parse: []const qsvg.Diagnostic,
        build: []const qsvg.Diagnostic,
        /// Reports qwire didn't keep (over its limit).
        dropped: u32,

        pub fn len(d: Diagnostics) usize {
            return d.parse.len + d.build.len;
        }

        pub fn at(d: Diagnostics, i: usize) qsvg.Diagnostic {
            return if (i < d.parse.len) d.parse[i] else d.build[i - d.parse.len];
        }
    };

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

    /// Zooms in one step around the view's centre.
    pub fn zoomIn(self: *SvgView) void {
        self.zoomBy(zoom_step, self.center());
    }

    /// Zooms out one step around the view's centre.
    pub fn zoomOut(self: *SvgView) void {
        self.zoomBy(1 / zoom_step, self.center());
    }

    /// Builds the picture with `theme` (copied, variables too) instead of the UI's light or
    /// dark theme; null goes back to following the UI. Rebuilds without parsing again.
    pub fn setTheme(self: *SvgView, theme: ?qsvg.Theme) !void {
        const next: ?OwnedTheme = if (theme) |t| try OwnedTheme.init(self.base.gpa, t) else null;
        if (self.host) |*h| h.deinit();
        self.host = next;
        self.host_gen +%= 1;
        if (self.doc != null) try self.rebuild();
    }

    /// A colour painted behind the picture over the whole view (null: none, the parent's
    /// background shows).
    pub fn setBackground(self: *SvgView, color: ?lt.Color) void {
        self.background = color;
        self.base.invalidate();
    }

    /// Changes the text shown while there is no picture (say, "Select a file" once a
    /// folder is open). Borrowed, as `Options.placeholder`: keep it alive (a literal).
    pub fn setPlaceholder(self: *SvgView, text: []const u8) void {
        if (std.mem.eql(u8, text, self.placeholder)) return;
        self.placeholder = text;
        if (self.drawing == null) self.base.invalidate();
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

    /// The theme to build with now.
    fn currentTheme(self: *const SvgView, dark: bool) qsvg.Theme {
        if (self.host) |h| return h.theme;
        return self.themeFor(dark);
    }

    /// The drawing was built for another theme than the current one.
    fn stale(self: *const SvgView) bool {
        if (self.host != null) return self.built_gen != self.host_gen;
        return self.built_dark != self.isDark() or self.built_gen != self.host_gen;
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
        var diags: qsvg.Diagnostics = .init(self.base.gpa);
        errdefer diags.deinit();
        const d = try doc.build(self.base.gpa, self.ctx, .{ .theme = self.currentTheme(dark), .viewport = doc.intrinsicSize(), .diagnostics = &diags });
        if (self.drawing) |*old| old.deinit();
        self.drawing = d;
        self.built_dark = dark;
        self.built_gen = self.host_gen;
        self.build_diags.deinit();
        self.build_diags = diags;
        self.base.invalidate();
        self.on_diagnostics.call(self);
    }

    fn fail(self: *SvgView, e: anyerror) void {
        self.clearPicture();
        self.failure = std.fmt.allocPrint(self.base.gpa, "Can't show this file: {s}", .{describeError(e)}) catch null;
        self.failure_error = e;
        self.base.invalidate();
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(SvgView);
        const gpa = w.gpa;
        self.on_zoom = .none;
        self.on_load = .none;
        self.on_diagnostics = .none;
        self.clear();
        // Workers use the context (perhaps ours): wait for them. Each has posted its
        // finish task by now; it frees the load when it runs, so run it now.
        var platform: ?*lt.Platform = null;
        for (self.loads.items) |job| {
            job.cancel.store(true, .release);
            // Cancel and await the Io future (also interrupts in-flight readFileAlloc on Windows).
            job.future.cancel(job.io);
            if (job.post_failed.load(.acquire)) {
                job.destroy(); // no finish task is coming
                continue;
            }
            job.view = null;
            platform = job.platform;
        }
        self.loads.deinit(gpa);
        if (platform) |p| p.runPostedTasks();
        if (self.host) |*h| h.deinit();
        self.parse_diags.deinit();
        self.build_diags.deinit();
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
        if (self.doc != null and self.stale()) self.rebuild() catch {};
    }

    fn paint(w: *Widget, ctx: *lt.core.PaintContext) void {
        const self = w.as(SvgView);
        const c = ctx.canvas;
        const r = w.contentRect();
        if (self.background) |bg| c.fillRect(w.localBounds(), bg);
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
            .key_down => |k| {
                if (bound(self.keys.fit, k)) {
                    self.resetView();
                } else if (bound(self.keys.zoom_in, k)) {
                    self.zoomIn();
                } else if (bound(self.keys.zoom_out, k)) {
                    self.zoomOut();
                } else return;
                ctx.handle();
            },
            else => {},
        }
    }

    pub fn bound(s: ?lt.Shortcut, k: lt.platform.KeyEvent) bool {
        return if (s) |x| x.matches(k) else false;
    }

    fn describe(w: *Widget) lt.core.a11y.Info {
        const self = w.as(SvgView);
        const name = if (self.doc) |*d| d.title() orelse "" else "";
        return .{ .role = .image, .name = name };
    }
};

/// A theme with its variables copied into an arena of its own.
const OwnedTheme = struct {
    arena: *std.heap.ArenaAllocator,
    theme: qsvg.Theme,

    fn init(gpa: std.mem.Allocator, t: qsvg.Theme) !OwnedTheme {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        const a = arena.allocator();
        const vars = try a.alloc(qsvg.Theme.Variable, t.variables.len);
        for (t.variables, vars) |src, *dst| dst.* = .{ .name = try a.dupe(u8, src.name), .value = try a.dupe(u8, src.value) };
        var copy = t;
        copy.variables = vars;
        return .{ .arena = arena, .theme = copy };
    }

    fn deinit(self: *OwnedTheme) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self.arena);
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
    theme: OwnedTheme,
    dark: bool,
    /// The view's `host_gen` when it started.
    gen: u32,
    cancel: std.atomic.Value(bool) = .init(false),
    future: std.Io.Future(void) = undefined,
    post_failed: std.atomic.Value(bool) = .init(false),
    doc: ?qsvg.Document = null,
    drawing: ?qsvg.Drawing = null,
    failure: ?anyerror = null,
    parse_diags: qsvg.Diagnostics,
    build_diags: qsvg.Diagnostics,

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
        var doc = try qsvg.Document.parse(job.gpa, bytes, .{ .diagnostics = &job.parse_diags });
        errdefer doc.deinit();
        if (job.cancel.load(.acquire)) return error.Canceled;
        job.drawing = try doc.build(job.gpa, job.ctx, .{ .theme = job.theme.theme, .viewport = doc.intrinsicSize(), .cancel = &job.cancel, .diagnostics = &job.build_diags });
        job.doc = doc;
    }

    /// On the UI thread.
    fn finish(job: *Load) void {
        // Idempotent await (no-op if destroy() already canceled/awaited the future).
        job.future.await(job.io);
        if (job.view) |v| v.loaded(job) else job.destroy();
    }

    fn destroy(job: *Load) void {
        if (job.drawing) |*d| d.deinit();
        if (job.doc) |*d| d.deinit();
        job.theme.deinit();
        job.parse_diags.deinit();
        job.build_diags.deinit();
        job.gpa.free(job.path);
        job.gpa.destroy(job);
    }
};

/// A failed load's error in words, for the view and for apps.
pub fn describeError(e: anyerror) []const u8 {
    return switch (e) {
        error.InvalidSvg => "not an SVG document (no <svg> root, or not XML at all)",
        error.LimitExceeded => "too large or too complex to draw (a qwire limit was reached)",
        error.FileNotFound => "the file doesn't exist (any more)",
        error.AccessDenied, error.PermissionDenied => "access to the file was denied",
        error.FileTooBig, error.StreamTooLong => "the file is larger than 64 MB",
        error.IsDir => "that is a folder, not a file",
        error.OutOfMemory => "out of memory",
        else => @errorName(e),
    };
}
