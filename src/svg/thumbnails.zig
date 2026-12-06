//! SVG thumbnails rendered on worker threads, cached by size and theme.
//!
//! The UI thread asks for a thumbnail with `request` (from a TileView source's `tile` and
//! `visible` functions, say). If it isn't cached, a job is queued; a pool of workers reads
//! the file, parses and builds it with qwire, and renders it on its own WARP device. The
//! result comes back through `Platform.postToUi`, becomes an `lt.Image` in the cache, and
//! `on_ready` names the request's `user` value (a tile index) so the app can redraw it.
//!
//! Progressive: a drawing that is costly to render (filters, blends, large blurs) first
//! comes back as a quick draft (half size, filters skipped), then sharp. Visible requests
//! go before prefetch ones, and every visible draft before any visible final.
//!
//! Stale work is dropped: `retarget` marks every pending request unwanted; the app then
//! requests what it still needs, and the rest are skipped when a worker reaches them, or
//! stop between stages (and during the build) if a worker already has them.
//!
//! The cache keeps images up to a byte budget, dropping the least recently used ones that
//! weren't requested since the last `retarget`.
//!
//! Parsed documents are cached too (by path, shared by the workers), so a theme switch or
//! a new thumbnail size builds again without reading or parsing the file. Call
//! `forgetFile` when a file changes on disk.

const std = @import("std");
const lt = @import("lattice");
const qsvg = @import("qwire_svg");
const qwin = @import("qwire_win");

pub const Priority = enum(u8) { visible, prefetch };

pub const State = enum {
    /// Queued or rendering; `image` may hold a draft from an earlier pass.
    loading,
    /// A quick preview; the final image is on its way.
    draft,
    final,
    failed,
};

/// What the cache has for a request.
pub const Thumb = struct {
    /// Borrowed from the cache: draw it now, or `retain` it to keep it.
    image: ?*lt.Image = null,
    state: State = .loading,
    /// Width / height, as soon as the file's root tag has been read (before the image).
    aspect: ?f32 = null,
    /// Why it failed (static text).
    failure: []const u8 = "",
};

pub const Options = struct {
    /// Worker threads (default: one less than the CPU count, at least 1, at most 8).
    workers: ?usize = null,
    /// Bytes of images to keep cached (pixels; the GPU copies count again).
    budget_bytes: usize = 256 << 20,
    /// The theme drawings are built for (`color_scheme` for `prefers-color-scheme`).
    /// Its `variables` are borrowed: keep them alive while the loader uses this theme.
    theme: qsvg.Theme = .{},
    /// Render a quick draft first for drawings that are costly to render.
    draft: bool = true,
    /// Limits for one render; a render that runs past the deadline fails.
    limits: qsvg.DrawLimits = .{ .max_filter_area_px = 4096 * 4096, .max_blur_radius_px = 256, .deadline_ns = 2 * std.time.ns_per_s },
    /// Larger files fail without being read.
    max_file_bytes: usize = 32 << 20,
    /// Parsed documents kept for building again (theme switches, other sizes): at most
    /// this many, and at most `document_budget_bytes` of source files between them.
    documents: usize = 64,
    document_budget_bytes: usize = 64 << 20,
    /// A thumbnail (or its aspect ratio) arrived for the request made with this `user`
    /// value. On the UI thread.
    on_ready: lt.Callback(usize) = .none,
};

pub const ThumbnailLoader = struct {
    gpa: std.mem.Allocator,
    platform: *lt.Platform,
    io: std.Io,
    ctx: qsvg.Context,
    opts: Options,

    // UI thread only.
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    tick: u64 = 0,
    epoch: u64 = 0,
    bytes: usize = 0,

    // Shared with the workers, under `lock` (std.Io primitives replace custom Win32 SRW/CV wrappers).
    lock: std.Io.Mutex = .init,
    work: std.Io.Condition = .init,
    queue: std.ArrayList(*Job) = .empty,
    stop: bool = false,
    seq: u64 = 0,
    /// Parsed documents, most recently used last.
    docs: std.ArrayList(*Doc) = .empty,
    doc_bytes: usize = 0,
    /// Files read and parsed so far (tests, diagnostics).
    parses: std.atomic.Value(usize) = .init(0),

    // Workers run on the caller's std.Io pool under structured Group ownership.
    group: std.Io.Group = .init,
    mailbox: *Mailbox,

    const Entry = struct {
        image: ?*lt.Image = null,
        state: State = .loading,
        aspect: ?f32 = null,
        failure: []const u8 = "",
        used: u64 = 0,
        epoch: u64 = 0,
        user: usize = 0,
        /// The pending job, if any.
        job: ?*Job = null,
    };

    /// `io` reads the files (it must be usable from other threads, as `std.process.Init.io`
    /// is). Starts the workers.
    pub fn create(gpa: std.mem.Allocator, platform: *lt.Platform, io: std.Io, opts: Options) !*ThumbnailLoader {
        const self = try gpa.create(ThumbnailLoader);
        errdefer gpa.destroy(self);
        const mailbox = try gpa.create(Mailbox);
        errdefer gpa.destroy(mailbox);
        mailbox.* = .{ .gpa = gpa, .io = io, .loader = self };
        self.* = .{
            .gpa = gpa,
            .platform = platform,
            .io = io,
            .ctx = try qsvg.Context.init(gpa, .{}),
            .opts = opts,
            .mailbox = mailbox,
        };
        errdefer self.ctx.deinit();
        const n = @max(1, opts.workers orelse std.math.clamp((std.Thread.getCpuCount() catch 2) -| 1, 1, 8));
        errdefer {
            self.lock.lockUncancelable(io);
            self.stop = true;
            self.work.broadcast(io);
            self.lock.unlock(io);
            self.group.cancel(io);
        }
        // Spawn persistent worker tasks on the std.Io pool (keeps each worker's WARP renderer & COM alive).
        for (0..n) |_| {
            try self.group.concurrent(io, worker, .{self});
        }
        return self;
    }

    /// Stops the workers (each finishes the render it is on) and frees everything.
    /// Runs pending UI tasks (`Platform.runPostedTasks`) to retire its own.
    pub fn destroy(self: *ThumbnailLoader) void {
        const gpa = self.gpa;
        self.lock.lockUncancelable(self.io);
        self.stop = true;
        self.work.broadcast(self.io);
        self.lock.unlock(self.io);
        self.group.cancel(self.io);

        for (self.queue.items) |job| job.destroy(gpa);
        self.queue.deinit(gpa);
        for (self.docs.items) |d| d.destroy(gpa); // no worker holds one now
        self.docs.deinit(gpa);

        const mb = self.mailbox;
        mb.lock.lockUncancelable(mb.io);
        for (mb.results.items) |r| r.free(gpa);
        mb.results.deinit(gpa);
        mb.results = .empty;
        const posted = mb.posted;
        mb.orphaned = true;
        mb.loader = null;
        mb.lock.unlock(mb.io);
        // A drain task still queued frees the mailbox when it runs; run it now.
        if (posted) self.platform.runPostedTasks() else gpa.destroy(mb);

        var it = self.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.image) |img| img.release();
            gpa.free(kv.key_ptr.*);
        }
        self.entries.deinit(gpa);
        self.ctx.deinit();
        gpa.destroy(self);
    }

    /// What the cache has for `path` at `w` × `h` pixels (the thumbnail fits inside,
    /// keeping its aspect ratio); queues nothing.
    pub fn get(self: *ThumbnailLoader, path: []const u8, w: u32, h: u32) Thumb {
        var buf: [1024]u8 = undefined;
        const key = self.keyFor(&buf, path, w, h) orelse return .{};
        const e = self.entries.getPtr(key) orelse return .{};
        self.touch(e);
        return thumbOf(e);
    }

    /// `get`, and queues the thumbnail if it isn't cached (or only as a draft). `user`
    /// comes back to `on_ready` (the latest value given for this path and size).
    pub fn request(self: *ThumbnailLoader, path: []const u8, w: u32, h: u32, priority: Priority, user: usize) Thumb {
        if (w == 0 or h == 0) return .{ .state = .failed, .failure = "empty size" };
        var buf: [1024]u8 = undefined;
        const key = self.keyFor(&buf, path, w, h) orelse return .{};
        if (self.entries.getPtr(key)) |e| {
            self.touch(e);
            e.user = user;
            if (e.job) |job| {
                job.cancel.store(false, .release);
                self.lock.lockUncancelable(self.io);
                job.priority = priority;
                self.lock.unlock(self.io);
            } else if (e.state == .loading or e.state == .draft) {
                e.job = self.enqueue(key, path, w, h, priority) catch null;
            }
            return thumbOf(e);
        }
        const owned = self.gpa.dupe(u8, key) catch return .{};
        const gop = self.entries.getOrPut(self.gpa, owned) catch {
            self.gpa.free(owned);
            return .{};
        };
        gop.value_ptr.* = .{ .user = user };
        self.touch(gop.value_ptr);
        gop.value_ptr.job = self.enqueue(key, path, w, h, priority) catch null;
        return .{};
    }

    /// Marks every pending request unwanted, until requested again. Call it before
    /// requesting what is wanted now (when the visible range changes); the rest is
    /// dropped. Also starts a new cache epoch: images requested from now on are kept
    /// over older ones when the budget is exceeded.
    pub fn retarget(self: *ThumbnailLoader) void {
        self.epoch += 1;
        var it = self.entries.valueIterator();
        while (it.next()) |e| if (e.job) |job| job.cancel.store(true, .release);
    }

    /// Builds drawings for another theme from now on (`variables` borrowed, as in
    /// `Options.theme`). Cached thumbnails for the old one stay until evicted (a theme
    /// switch back finds them), and cached documents build again without parsing.
    pub fn setTheme(self: *ThumbnailLoader, theme: qsvg.Theme) void {
        // Workers read opts.theme when they build: change it under the lock.
        self.lock.lockUncancelable(self.io);
        self.opts.theme = theme;
        self.lock.unlock(self.io);
        self.retarget();
    }

    /// The file at `path` changed: its parsed document and its thumbnails (other than
    /// ones still being rendered) are dropped, so the next request reads it again.
    pub fn forgetFile(self: *ThumbnailLoader, path: []const u8) void {
        self.lock.lockUncancelable(self.io);
        for (self.docs.items, 0..) |d, i| if (std.mem.eql(u8, d.path, path)) {
            d.stale = true;
            if (d.refs == 0) {
                _ = self.docs.orderedRemove(i);
                self.doc_bytes -= d.bytes;
                d.destroy(self.gpa);
            }
            break;
        };
        self.lock.unlock(self.io);
        while (true) {
            var victim: ?[]const u8 = null;
            var it = self.entries.iterator();
            while (it.next()) |kv| {
                const key = kv.key_ptr.*;
                if (kv.value_ptr.job != null) continue;
                // Keys are "WxH|scheme|path".
                if (std.mem.endsWith(u8, key, path) and key.len > path.len and key[key.len - path.len - 1] == '|') {
                    victim = key;
                    break;
                }
            }
            const key = victim orelse break;
            const kv = self.entries.fetchRemove(key).?;
            if (kv.value.image) |img| {
                self.bytes -= img.pixels.len;
                img.release();
            }
            self.gpa.free(kv.key);
        }
    }

    /// Bytes of images in the cache.
    pub fn cachedBytes(self: *const ThumbnailLoader) usize {
        return self.bytes;
    }

    // ------------------------------------------------------------ UI-thread internals

    fn keyFor(self: *ThumbnailLoader, buf: []u8, path: []const u8, w: u32, h: u32) ?[]const u8 {
        self.lock.lockUncancelable(self.io);
        const scheme: u8 = if (self.opts.theme.color_scheme == .dark) 'd' else 'l';
        self.lock.unlock(self.io);
        return std.fmt.bufPrint(buf, "{d}x{d}|{c}|{s}", .{ w, h, scheme, path }) catch null;
    }

    fn touch(self: *ThumbnailLoader, e: *Entry) void {
        self.tick += 1;
        e.used = self.tick;
        e.epoch = self.epoch;
    }

    fn thumbOf(e: *const Entry) Thumb {
        return .{ .image = e.image, .state = e.state, .aspect = e.aspect, .failure = e.failure };
    }

    fn enqueue(self: *ThumbnailLoader, key: []const u8, path: []const u8, w: u32, h: u32, priority: Priority) !*Job {
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        const owned = try self.gpa.dupe(u8, key);
        job.* = .{ .key = owned, .path = owned[owned.len - path.len ..], .w = w, .h = h, .priority = priority, .theme = undefined };
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        job.theme = self.opts.theme; // the theme its key names
        job.seq = self.seq;
        self.seq += 1;
        self.queue.append(self.gpa, job) catch |e| {
            job.destroy(self.gpa);
            return e;
        };
        self.work.signal(self.io);
        return job;
    }

    /// Applies the workers' results (from the mailbox's drain task).
    fn apply(self: *ThumbnailLoader, results: []const Result) void {
        for (results) |r| {
            const e = self.entries.getPtr(r.job.key) orelse {
                r.free(self.gpa);
                continue;
            };
            if (e.job != r.job) { // replaced meanwhile
                r.free(self.gpa);
                continue;
            }
            const user = e.user;
            var notify = true;
            switch (r.kind) {
                .aspect => e.aspect = r.aspect,
                .draft => if (e.state != .final) {
                    self.setImage(e, r, .draft);
                } else self.gpa.free(r.pixels),
                .final => {
                    self.setImage(e, r, .final);
                    e.job = null;
                    r.job.destroy(self.gpa);
                },
                .failed => {
                    e.state = .failed;
                    e.failure = r.failure;
                    e.job = null;
                    r.job.destroy(self.gpa);
                },
                .dropped => {
                    notify = false;
                    e.job = null;
                    const key = r.job.key;
                    if (e.image == null) {
                        // Nothing to keep: forget it, so a later request starts afresh.
                        const kv = self.entries.fetchRemove(key).?;
                        self.gpa.free(kv.key);
                    }
                    r.job.destroy(self.gpa);
                },
            }
            if (notify) self.opts.on_ready.call(user);
        }
        self.evict();
    }

    fn setImage(self: *ThumbnailLoader, e: *Entry, r: Result, state: State) void {
        const img = lt.Image.adopt(self.gpa, r.w, r.h, r.pixels) catch return;
        if (e.image) |old| {
            self.bytes -= old.pixels.len;
            old.release();
        }
        e.image = img;
        e.state = state;
        if (e.aspect == null) e.aspect = @as(f32, @floatFromInt(r.w)) / @as(f32, @floatFromInt(r.h));
        self.bytes += img.pixels.len;
    }

    /// Drops least recently used images, never ones requested in the current epoch or
    /// still pending, until the cache is within its budget.
    fn evict(self: *ThumbnailLoader) void {
        while (self.bytes > self.opts.budget_bytes) {
            var victim: ?[]const u8 = null;
            var oldest: u64 = std.math.maxInt(u64);
            var it = self.entries.iterator();
            while (it.next()) |kv| {
                const e = kv.value_ptr;
                if (e.image == null or e.job != null or e.epoch == self.epoch) continue;
                if (e.used < oldest) {
                    oldest = e.used;
                    victim = kv.key_ptr.*;
                }
            }
            const key = victim orelse return;
            const kv = self.entries.fetchRemove(key).?;
            if (kv.value.image) |img| {
                self.bytes -= img.pixels.len;
                img.release();
            }
            self.gpa.free(kv.key);
        }
    }

    // ------------------------------------------------------------ workers

    fn worker(self: *ThumbnailLoader) void {
        const com = qwin.base.CoInitializeEx(null, qwin.base.COINIT_MULTITHREADED); // WIC, for <image>
        defer if (qwin.base.succeeded(com)) qwin.base.CoUninitialize();
        var renderer: ?qsvg.Renderer = qsvg.Renderer.init(.{}) catch null;
        defer if (renderer) |*r| r.deinit();
        while (self.next()) |job| {
            if (renderer) |*r| self.process(job, r) else self.post(.{ .job = job, .kind = .failed, .failure = "no Direct2D renderer" });
        }
    }

    /// The most urgent job, waiting for one; null once stopping or canceled.
    fn next(self: *ThumbnailLoader) ?*Job {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        while (true) {
            if (self.stop) return null;
            var best: ?usize = null;
            var i: usize = 0;
            while (i < self.queue.items.len) {
                const job = self.queue.items[i];
                if (job.cancel.load(.acquire)) {
                    _ = self.queue.swapRemove(i);
                    self.post(.{ .job = job, .kind = .dropped });
                    continue;
                }
                if (best == null or job.before(self.queue.items[best.?])) best = i;
                i += 1;
            }
            if (best) |b| return self.queue.swapRemove(b);
            // Cancelable wait: `group.cancel(io)` in destroy() wakes idle workers immediately.
            self.work.wait(self.io, &self.lock) catch return null;
        }
    }

    fn requeue(self: *ThumbnailLoader, job: *Job) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.queue.append(self.gpa, job) catch {
            self.post(.{ .job = job, .kind = .failed, .failure = "out of memory" });
            return;
        };
        self.work.signal(self.io);
    }

    fn process(self: *ThumbnailLoader, job: *Job, renderer: *qsvg.Renderer) void {
        const gpa = self.gpa;
        if (job.stage == .start) {
            const d = self.document(job) catch |e| {
                if (e == error.Canceled) return self.post(.{ .job = job, .kind = .dropped });
                return self.post(.{ .job = job, .kind = .failed, .failure = failureText(e) });
            };
            defer self.releaseDoc(d);
            const size = d.doc.intrinsicSize();
            if (!(size[0] > 0 and size[1] > 0)) return self.post(.{ .job = job, .kind = .failed, .failure = "the picture has no size" });
            // Several workers may build one document at once: building only reads it.
            job.drawing = d.doc.build(gpa, &self.ctx, .{ .theme = job.theme, .viewport = size, .cancel = &job.cancel }) catch |e| {
                if (job.cancelled()) return self.post(.{ .job = job, .kind = .dropped });
                return self.post(.{ .job = job, .kind = .failed, .failure = failureText(e) });
            };
            job.size = size;
            if (self.opts.draft and job.drawing.?.cost().draftWorthwhile(job.fitScale())) {
                if (self.render(job, renderer, .draft)) |r| self.post(r) else |_| {} // a failed draft just waits for the final
                if (job.cancelled()) return self.post(.{ .job = job, .kind = .dropped });
                job.stage = .final;
                return self.requeue(job);
            }
        }
        if (job.cancelled()) return self.post(.{ .job = job, .kind = .dropped });
        const r = self.render(job, renderer, .normal) catch |e|
            return self.post(.{ .job = job, .kind = .failed, .failure = failureText(e) });
        self.post(r);
    }

    /// The parsed document for the job's file: from the cache, or read and parsed now
    /// (and cached). Posts the aspect ratio as soon as it is known. Release it with
    /// `releaseDoc`.
    fn document(self: *ThumbnailLoader, job: *Job) !*Doc {
        const gpa = self.gpa;
        if (self.acquireDoc(job.path)) |d| {
            if (d.aspect) |a| self.post(.{ .job = job, .kind = .aspect, .aspect = a });
            return d;
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, job.path, gpa, .limited(self.opts.max_file_bytes));
        defer gpa.free(bytes);
        var aspect: ?f32 = null;
        if (qsvg.probeSize(bytes)) |p| if (!p.default_size and p.width > 0 and p.height > 0) {
            aspect = p.width / p.height;
            self.post(.{ .job = job, .kind = .aspect, .aspect = aspect.? });
        };
        if (job.cancelled()) return error.Canceled;
        var doc = try qsvg.Document.parse(gpa, bytes, .{});
        errdefer doc.deinit();
        _ = self.parses.fetchAdd(1, .monotonic);
        const d = try gpa.create(Doc);
        errdefer gpa.destroy(d);
        const path = try gpa.dupe(u8, job.path);
        d.* = .{ .path = path, .doc = doc, .bytes = bytes.len, .aspect = aspect, .refs = 1 };
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        // Another worker may have parsed the same file meanwhile: keep both until
        // released; only the first is found by later lookups (it comes first).
        self.docs.append(gpa, d) catch {
            d.stale = true; // used by this job only
            return d;
        };
        self.doc_bytes += d.bytes;
        self.trimDocs();
        return d;
    }

    fn acquireDoc(self: *ThumbnailLoader, path: []const u8) ?*Doc {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        for (self.docs.items, 0..) |d, i| if (!d.stale and std.mem.eql(u8, d.path, path)) {
            d.refs += 1;
            // Most recently used last.
            _ = self.docs.orderedRemove(i);
            self.docs.appendAssumeCapacity(d);
            return d;
        };
        return null;
    }

    fn releaseDoc(self: *ThumbnailLoader, d: *Doc) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        d.refs -= 1;
        if (d.refs > 0) return;
        if (std.mem.indexOfScalar(*Doc, self.docs.items, d) == null) return d.destroy(self.gpa); // never listed
        if (d.stale) {
            _ = self.docs.orderedRemove(std.mem.indexOfScalar(*Doc, self.docs.items, d).?);
            self.doc_bytes -= d.bytes;
            return d.destroy(self.gpa);
        }
        self.trimDocs();
    }

    /// Drops least recently used documents nobody is building from, down to the limits.
    /// Under the lock.
    fn trimDocs(self: *ThumbnailLoader) void {
        var i: usize = 0;
        while (i < self.docs.items.len and (self.docs.items.len > self.opts.documents or self.doc_bytes > self.opts.document_budget_bytes)) {
            const d = self.docs.items[i];
            if (d.refs > 0) {
                i += 1;
                continue;
            }
            _ = self.docs.orderedRemove(i);
            self.doc_bytes -= d.bytes;
            d.destroy(self.gpa);
        }
    }

    /// Renders the job's drawing fitted into its box (a draft at half the size).
    fn render(self: *ThumbnailLoader, job: *Job, renderer: *qsvg.Renderer, quality: qsvg.Quality) !Result {
        const div: f32 = if (quality == .draft) 2 else 1;
        const s = job.fitScale() / div;
        const pw: u32 = @intFromFloat(std.math.clamp(@round(job.size[0] * s), 1, 4096));
        const ph: u32 = @intFromFloat(std.math.clamp(@round(job.size[1] * s), 1, 4096));
        const px = try self.gpa.alloc(u8, @as(usize, pw) * ph * 4);
        errdefer self.gpa.free(px);
        const m = qsvg.Matrix.scale(@as(f32, @floatFromInt(pw)) / job.size[0], @as(f32, @floatFromInt(ph)) / job.size[1]);
        try renderer.renderInto(&job.drawing.?, px, @as(usize, pw) * 4, pw, ph, m, .{ .draw = .{ .quality = quality, .limits = self.opts.limits } });
        return .{ .job = job, .kind = if (quality == .draft) .draft else .final, .pixels = px, .w = pw, .h = ph };
    }

    /// Hands a result to the UI thread (any thread).
    fn post(self: *ThumbnailLoader, r: Result) void {
        const mb = self.mailbox;
        mb.lock.lockUncancelable(mb.io);
        mb.results.append(self.gpa, r) catch {
            mb.lock.unlock(mb.io);
            // Out of memory: the pixels are lost; a terminal result's job leaks rather
            // than risk being freed twice.
            if (r.pixels.len > 0) self.gpa.free(r.pixels);
            return;
        };
        const first = !mb.posted;
        mb.posted = true;
        mb.lock.unlock(mb.io);
        if (first) self.platform.postToUi(.of(Mailbox, mb, Mailbox.drain)) catch {
            mb.lock.lockUncancelable(mb.io);
            mb.posted = false;
            mb.lock.unlock(mb.io);
        };
    }
};

const Stage = enum { start, final };

const Job = struct {
    /// Owned: the cache key, "WxH|scheme|path".
    key: []u8,
    /// The end of `key`.
    path: []const u8,
    w: u32,
    h: u32,
    /// Written by the UI thread under the loader's lock.
    priority: Priority,
    /// The theme when it was queued (its key's scheme).
    theme: qsvg.Theme,
    seq: u64 = 0,
    stage: Stage = .start,
    cancel: std.atomic.Value(bool) = .init(false),
    /// Built in the first stage, rendered again for the final one.
    drawing: ?qsvg.Drawing = null,
    size: [2]f32 = .{ 0, 0 },

    fn destroy(job: *Job, gpa: std.mem.Allocator) void {
        if (job.drawing) |*d| d.deinit();
        gpa.free(job.key);
        gpa.destroy(job);
    }

    fn cancelled(job: *const Job) bool {
        return job.cancel.load(.acquire);
    }

    /// Visible before prefetch; within those, first passes before finals; then FIFO.
    fn before(a: *const Job, b: *const Job) bool {
        const ra = a.rank();
        const rb = b.rank();
        if (ra != rb) return ra < rb;
        return a.seq < b.seq;
    }
    fn rank(job: *const Job) u8 {
        return @as(u8, if (job.priority == .visible) 0 else 2) + @as(u8, if (job.stage == .final) 1 else 0);
    }

    /// Drawing units to pixels, fitting the drawing inside w × h.
    fn fitScale(job: *const Job) f32 {
        const fw: f32 = @floatFromInt(job.w);
        const fh: f32 = @floatFromInt(job.h);
        return @min(fw / job.size[0], fh / job.size[1]);
    }
};

/// A parsed document, shared by the workers (under the loader's lock: `refs`, `stale`,
/// the list order).
const Doc = struct {
    /// Owned.
    path: []u8,
    doc: qsvg.Document,
    /// The source file's size (the cache budget's measure).
    bytes: usize,
    aspect: ?f32,
    /// Workers building from it.
    refs: u32,
    /// Not to be found again (the file changed); freed when the last user is done.
    stale: bool = false,

    fn destroy(d: *Doc, gpa: std.mem.Allocator) void {
        d.doc.deinit();
        gpa.free(d.path);
        gpa.destroy(d);
    }
};

const Result = struct {
    job: *Job,
    kind: Kind,
    pixels: []u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    aspect: f32 = 0,
    failure: []const u8 = "",

    const Kind = enum { aspect, draft, final, failed, dropped };

    fn terminal(r: Result) bool {
        return r.kind == .final or r.kind == .failed or r.kind == .dropped;
    }

    /// Frees what nobody will apply (destroying the job if this was its last result).
    fn free(r: Result, gpa: std.mem.Allocator) void {
        if (r.pixels.len > 0) gpa.free(r.pixels);
        if (r.terminal()) r.job.destroy(gpa);
    }
};

/// Where workers leave results for the UI thread. Outlives the loader if a drain task is
/// still queued when it is destroyed.
const Mailbox = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    lock: std.Io.Mutex = .init,
    results: std.ArrayList(Result) = .empty,
    /// A drain task is queued and hasn't run yet.
    posted: bool = false,
    /// The loader is gone: the drain task frees the mailbox.
    orphaned: bool = false,
    loader: ?*ThumbnailLoader,

    fn drain(mb: *Mailbox) void {
        mb.lock.lockUncancelable(mb.io);
        if (mb.orphaned) {
            mb.lock.unlock(mb.io);
            mb.gpa.destroy(mb);
            return;
        }
        var batch = mb.results;
        mb.results = .empty;
        mb.posted = false;
        const loader = mb.loader.?;
        mb.lock.unlock(mb.io);
        defer batch.deinit(mb.gpa);
        loader.apply(batch.items);
    }
};

fn failureText(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "file not found",
        error.AccessDenied => "access denied",
        error.StreamTooLong, error.FileTooBig => "file too large",
        error.OutOfMemory => "out of memory",
        error.DeadlineExceeded => "took too long to render",
        error.LimitExceeded => "too large or too complex",
        error.InvalidSvg, error.InvalidXml => "not an SVG file",
        else => @errorName(e),
    };
}
