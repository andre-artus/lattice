//! Picking a time of day: a text field for typing any time ("9", "930", "2:30 pm"; see
//! `datetime.parseTime`) with a multi-column time picker drop-down (Hours | Minutes [| AM/PM])
//! and a clock glyph button.
//!
//! While closed: Up/Down (or the mouse wheel while focused) increment or decrement whichever
//! segment (hour, minute, AM/PM) the caret is in (Up increases, Down decreases) and keep that
//! segment selected. When the entire text is selected and `step > 1`, Up/Down step by `step`
//! minutes. Pressing `a`/`p` while the AM/PM segment is selected sets AM or PM directly.
//!
//! Alt+Down, F4 or the clock button opens the popup; while open, Left/Right switch columns,
//! Up/Down/PageUp/PageDown/Home/End move within the active column, N jumps to the current
//! time, Enter or OK confirms, and Esc reverts and closes.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const datetime = @import("../datetime.zig");
const TextBox = @import("textbox.zig").TextBox;
const Widget = core.Widget;
const Ui = core.Ui;
const Time = datetime.Time;
const Locale = datetime.Locale;

fn nowTime(ui: ?*Ui) Time {
    if (ui) |u| return u.platform.now().time;
    return .{ .hour = 0, .minute = 0 };
}

fn localeOf(ui: ?*Ui, override: ?Locale) Locale {
    if (override) |l| return l;
    if (ui) |u| return u.platform.locale();
    return .iso;
}

fn firstLine(s: []const u8) []const u8 {
    for (s, 0..) |c, i| if (c == '\r' or c == '\n') return s[0..i];
    return s;
}

fn simulateInsert(buf: []u8, cur: []const u8, s0: usize, s1: usize, ins: []const u8) ?[]const u8 {
    const new_len = s0 + ins.len + (cur.len - s1);
    if (new_len > buf.len) return null;
    @memcpy(buf[0..s0], cur[0..s0]);
    @memcpy(buf[s0 .. s0 + ins.len], ins);
    @memcpy(buf[s0 + ins.len .. new_len], cur[s1..]);
    return buf[0..new_len];
}

pub const TimePart = enum { hour, minute, period };

const TimeSegments = struct {
    hour: [2]usize,
    minute: [2]usize,
    period: ?[2]usize,
};

pub const TimePicker = struct {
    base: Widget,
    box: *TextBox,
    button: *ClockButton,
    panel: *TimePopup,
    popup: core.Popup = undefined,
    value: ?Time,
    min: ?Time,
    max: ?Time,
    /// Minutes between entries in the Minutes column (1–60) and whole-field stepping.
    step: u16,
    locale: ?Locale,
    on_change: core.Callback(*TimePicker),
    /// A time was confirmed from the open popup (after on_change, if it changed).
    on_pick: core.Callback(*TimePicker) = .none,
    /// The field lost keyboard focus (after reading what was typed).
    on_blur: core.Callback(*TimePicker) = .none,
    /// The field shows text from before the locale was known (redone at arrange).
    text_stale: bool = true,
    /// The placeholder (the format hint) waits on the locale too.
    hint_stale: bool = true,
    custom_placeholder: bool,
    /// Saved when the popup opens so Escape restores the pre-open value.
    before_open: ?Time = null,
    /// Suppress a following WM_CHAR produced by a handled key (Space, 'a', 'p').
    swallow_char: ?u21 = null,
    /// Wheel movement not yet turned into a step (touchpads send fractions of a notch).
    wheel_acc: f32 = 0,
    buf: [32]u8 = undefined,
    /// Cached sample time width for `sample_style` and `sample_buf[0..sample_len]`.
    sample_w: ?f32 = null,
    sample_style: gfx.TextStyle = .{},
    sample_buf: [32]u8 = undefined,
    sample_len: usize = 0,

    const button_w: f32 = 32;

    pub const Options = struct {
        /// The initial time (null: empty, showing the placeholder).
        value: ?Time = null,
        /// The earliest time that can be picked or typed (null: no limit).
        min: ?Time = null,
        /// The latest time that can be picked or typed (null: no limit).
        max: ?Time = null,
        /// Minutes between choices in the Minutes column (1–60; default 1 for any minute).
        step: u16 = 1,
        /// How times are written (null: the user's regional settings).
        locale: ?Locale = null,
        /// Shown while empty (null: the format, such as "hh:mm").
        placeholder: ?[]const u8 = null,
        /// The time changed (picked, stepped, or typed and confirmed).
        on_change: core.Callback(*TimePicker) = .none,
        /// Disabled controls are greyed out, ignore input and are skipped by Tab.
        enabled: bool = true,
        layout: core.Layout = .{ .align_x = .start, .align_y = .start },
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .event = event,
        .describe = describe,
        .act = act,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*TimePicker {
        const self = try gpa.create(TimePicker);
        errdefer gpa.destroy(self);
        const box = try TextBox.create(gpa, .{ .placeholder = opts.placeholder orelse "" });
        errdefer box.base.destroy();
        const button = try gpa.create(ClockButton);
        errdefer gpa.destroy(button);
        const panel = try TimePopup.create(gpa);
        errdefer panel.base.destroy();
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .box = box,
            .button = button,
            .panel = panel,
            .value = if (opts.value) |v| v.clamp(opts.min, opts.max) else null,
            .min = opts.min,
            .max = opts.max,
            .step = std.math.clamp(opts.step, 1, 60),
            .locale = opts.locale,
            .on_change = opts.on_change,
            .custom_placeholder = opts.placeholder != null,
        };
        button.* = .{ .base = .init(&ClockButton.vtable, gpa, .{}), .picker = self };
        panel.picker = self;
        box.trailing = button_w;
        box.on_submit = .of(TimePicker, self, onSubmit);
        box.on_blur = .of(TimePicker, self, onBlur);
        try self.base.addChild(&box.base);
        try self.base.addChild(&button.base);
        self.popup = .init(&self.base, &panel.base);
        self.popup.on_dismissed = .of(TimePicker, self, onDismissed);
        self.base.flags.enabled = opts.enabled;
        return self;
    }

    pub fn widget(self: *TimePicker) *Widget {
        return &self.base;
    }

    pub fn time(self: *const TimePicker) ?Time {
        return self.value;
    }

    /// The text currently in the field.
    pub fn text(self: *const TimePicker) []const u8 {
        return self.box.text();
    }

    /// Sets the time (null: empty) without calling on_change.
    pub fn setTime(self: *TimePicker, t: ?Time) void {
        self.value = if (t) |v| v.clamp(self.min, self.max) else null;
        self.showValue();
    }

    pub fn setRange(self: *TimePicker, min: ?Time, max: ?Time) void {
        self.min = min;
        self.max = max;
        if (self.value) |v| self.setTime(v);
        self.panel.base.invalidate();
    }

    pub fn inRange(self: *const TimePicker, t: Time) bool {
        if (self.min) |lo| if (t.order(lo) == .lt) return false;
        if (self.max) |hi| if (t.order(hi) == .gt) return false;
        return true;
    }

    pub fn isOpen(self: *const TimePicker) bool {
        return self.popup.isOpen();
    }

    /// Changes the minutes between entries in the Minutes column (1–60).
    pub fn setStep(self: *TimePicker, minutes: u16) void {
        const s = std.math.clamp(minutes, 1, 60);
        if (s == self.step) return;
        self.step = s;
        self.panel.base.invalidate();
    }

    /// Changes how times are written (null: the user's regional settings).
    pub fn setLocale(self: *TimePicker, l: ?Locale) void {
        self.locale = l;
        self.hint_stale = true;
        self.showValue();
    }

    /// Formats the text and placeholder now if they wait on the locale (they're otherwise
    /// updated at the next layout), so text set afterwards stays.
    pub fn prepare(self: *TimePicker) void {
        if (self.base.ui == null) return;
        if (self.text_stale) {
            self.text_stale = false;
            if (self.value != null) self.showValue();
        }
        if (self.hint_stale) {
            self.hint_stale = false;
            if (!self.custom_placeholder) {
                const hint = if (self.loc().hour24) "hh:mm" else "h:mm am";
                self.box.setPlaceholder(hint) catch {};
            }
        }
    }

    fn loc(self: *const TimePicker) Locale {
        return localeOf(self.base.ui, self.locale);
    }

    fn showValue(self: *TimePicker) void {
        const s = if (self.value) |v| datetime.formatTime(v, self.loc(), &self.buf) else "";
        self.box.setText(s) catch {};
        self.text_stale = self.base.ui == null;
        self.base.invalidate();
        self.base.a11yChanged(.value);
    }

    /// Previews a popup draft time in the text box without firing on_change yet.
    fn previewDraft(self: *TimePicker, t: Time) void {
        const s = datetime.formatTime(t, self.loc(), &self.buf);
        self.box.setText(s) catch {};
        self.base.invalidate();
    }

    fn change(self: *TimePicker, t: ?Time) void {
        const old = self.value;
        self.setTime(t);
        const same = if (old) |o| (if (self.value) |v| o.eql(v) else false) else self.value == null;
        if (!same) self.on_change.call(self);
    }

    /// Reads what was typed: a time (in range) becomes the value; empty clears it; anything
    /// else puts the old value back.
    pub fn commitText(self: *TimePicker) void {
        const t = std.mem.trim(u8, self.box.text(), &std.ascii.whitespace);
        if (t.len == 0) return self.change(null);
        if (datetime.parseTime(t)) |v| {
            if (self.inRange(v)) return self.change(v);
        }
        self.showValue();
    }

    // ------------------------------------------------------------ segment stepping

    fn timeSegments(s: []const u8, l: Locale) ?TimeSegments {
        var h0: usize = 0;
        var h1: usize = 0;
        var m0: usize = 0;
        var m1: usize = 0;
        var i: usize = 0;
        while (i < s.len and !std.ascii.isDigit(s[i])) i += 1;
        if (i >= s.len) return null;
        h0 = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        h1 = i;
        while (i < s.len and !std.ascii.isDigit(s[i])) i += 1;
        if (i >= s.len) return null;
        m0 = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        m1 = i;
        var period: ?[2]usize = null;
        if (!l.hour24) {
            while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
            if (i < s.len) {
                var end = s.len;
                while (end > i and std.ascii.isWhitespace(s[end - 1])) end -= 1;
                if (end > i) period = .{ i, end };
            }
        }
        return .{ .hour = .{ h0, h1 }, .minute = .{ m0, m1 }, .period = period };
    }

    /// Returns which segment the caret is in, or null when the entire field is selected or unsegmented.
    fn activePart(self: *const TimePicker) ?TimePart {
        const s = self.box.text();
        const segs = timeSegments(s, self.loc()) orelse return null;
        const s0 = self.box.edit.selStart();
        const s1 = self.box.edit.selEnd();
        if (s0 == 0 and s1 == s.len) return null;
        const pos = if (s0 != s1) s1 else self.box.edit.caret;
        if (pos <= segs.hour[1]) return .hour;
        if (pos <= segs.minute[1]) return .minute;
        if (segs.period != null) return .period;
        return .minute;
    }

    fn selectPart(self: *TimePicker, part: TimePart) void {
        const segs = timeSegments(self.box.text(), self.loc()) orelse {
            self.box.selectAll();
            return;
        };
        const span: [2]usize = switch (part) {
            .hour => segs.hour,
            .minute => segs.minute,
            .period => segs.period orelse segs.minute,
        };
        self.box.select(span[0], span[1]);
    }

    fn isPeriodSelected(self: *const TimePicker) bool {
        const l = self.loc();
        if (l.hour24) return false;
        const segs = timeSegments(self.box.text(), l) orelse return false;
        const p = segs.period orelse return false;
        return self.box.edit.selStart() == p[0] and self.box.edit.selEnd() == p[1];
    }

    /// Jumps selection to the next time segment when typing a delimiter in a segmented time.
    fn jumpNextSegment(self: *TimePicker, cp: u21) bool {
        const l = self.loc();
        const s = self.box.text();
        const segs = timeSegments(s, l) orelse return false;
        const s0 = self.box.edit.selStart();
        const s1 = self.box.edit.selEnd();
        const cur: TimePart = if (s0 == 0 and s1 == s.len)
            .hour
        else blk: {
            const pos = if (s0 != s1) s1 else self.box.edit.caret;
            if (pos <= segs.hour[1]) break :blk .hour;
            if (pos <= segs.minute[1]) break :blk .minute;
            break :blk if (segs.period != null) .period else .minute;
        };
        if (cp == ':' or (cp == '.' and cur != .period)) {
            switch (cur) {
                .hour => self.box.select(segs.minute[0], segs.minute[1]),
                .minute => if (segs.period) |p| self.box.select(p[0], p[1]) else self.box.select(segs.minute[0], segs.minute[1]),
                .period => if (segs.period) |p| self.box.select(p[0], p[1]),
            }
            return true;
        }
        if (cp == ' ' and cur == .minute) if (segs.period) |p| {
            self.box.select(p[0], p[1]);
            return true;
        };
        return false;
    }

    fn canPaste(self: *TimePicker) bool {
        const ui = self.base.ui orelse return true;
        const clip = (ui.platform.clipboardText(self.base.gpa) catch return true) orelse return true;
        defer self.base.gpa.free(clip);
        var sim: [64]u8 = undefined;
        const cur = self.box.text();
        const cand = simulateInsert(&sim, cur, self.box.edit.selStart(), self.box.edit.selEnd(), firstLine(clip)) orelse return false;
        return datetime.isValidTimeInput(cand, self.loc());
    }

    fn shiftMinutes(self: *const TimePicker, base: Time, delta: i64) Time {
        const raw = @as(i64, base.minutes()) + delta;
        if (self.min == null and self.max == null) return Time.fromMinutes(raw);
        const lo: i64 = if (self.min) |m| m.minutes() else 0;
        const hi: i64 = if (self.max) |m| m.minutes() else 23 * 60 + 59;
        return Time.fromMinutes(std.math.clamp(raw, lo, hi));
    }

    /// Steps whichever segment the caret is in (+1 = Up/increase, -1 = Down/decrease).
    fn stepSegment(self: *TimePicker, delta: i64, page: bool) void {
        const part = self.activePart();
        self.commitText();
        if (self.value == null) {
            const now = nowTime(self.base.ui);
            const s: i64 = self.step;
            const snapped = if (s > 1)
                Time.fromMinutes(@divFloor(@as(i64, now.minutes()) + @divFloor(s, 2), s) * s)
            else
                now;
            self.change(snapped.clamp(self.min, self.max));
            if (part) |p| self.selectPart(p) else if (self.step == 1) self.selectPart(.minute) else self.box.selectAll();
            return;
        }
        const from = self.value.?;
        if (part) |p| {
            switch (p) {
                .hour => {
                    const step_h: i64 = if (page) delta * 3 else delta;
                    self.change(self.shiftMinutes(from, step_h * 60));
                },
                .minute => {
                    const mult: i64 = if (page) @as(i64, @max(5, self.step)) else 1;
                    self.change(self.shiftMinutes(from, delta * mult));
                },
                .period => {
                    const toggled: Time = .{ .hour = (from.hour + 12) % 24, .minute = from.minute };
                    if (self.inRange(toggled)) self.change(toggled);
                },
            }
            self.selectPart(p);
        } else {
            // Whole field selected: step by `step` minutes (or 1 minute if step == 1).
            const s: i64 = if (page) @as(i64, @max(5, self.step)) else self.step;
            const m: i64 = from.minutes();
            const target: i64 = if (s == 1)
                m + delta
            else if (delta > 0)
                (@divFloor(m, s) + delta) * s
            else
                (@divFloor(m + s - 1, s) + delta) * s;
            const next = if (self.min == null and self.max == null)
                Time.fromMinutes(target)
            else blk: {
                const lo: i64 = if (self.min) |x| x.minutes() else 0;
                const hi: i64 = if (self.max) |x| x.minutes() else 23 * 60 + 59;
                break :blk Time.fromMinutes(std.math.clamp(target, lo, hi));
            };
            self.change(next);
            if (self.step == 1) self.selectPart(.minute) else self.box.selectAll();
        }
    }

    fn setPeriod(self: *TimePicker, pm: bool) void {
        self.commitText();
        const from = self.value orelse nowTime(self.base.ui).clamp(self.min, self.max);
        const h12 = from.hour % 12;
        const candidate: Time = .{ .hour = if (pm) h12 + 12 else h12, .minute = from.minute };
        if (self.inRange(candidate)) self.change(candidate);
        self.selectPart(.period);
    }

    // ------------------------------------------------------------ popup lifecycle

    pub fn open(self: *TimePicker) void {
        if (self.popup.isOpen() or !self.base.isEnabled()) return;
        const part = self.activePart() orelse .hour;
        self.before_open = self.value;
        const t = std.mem.trim(u8, self.box.text(), &std.ascii.whitespace);
        const now = nowTime(self.base.ui);
        const parsed: ?Time = if (t.len > 0) datetime.parseTime(t) else null;
        const base_time: Time = parsed orelse (self.value orelse now);
        const start = base_time.clamp(self.min, self.max);
        const l = self.loc();
        self.panel.configure(start, l, self.step, self.min, self.max, part);
        const sz = self.panel.preferredSize();
        _ = self.popup.show(self.base.localBounds(), sz) catch return;
        self.button.base.invalidate();
        self.base.a11yChanged(.expand);
    }

    pub fn close(self: *TimePicker) void {
        if (!self.popup.isOpen()) return;
        self.popup.hide();
        self.button.base.invalidate();
        self.base.a11yChanged(.expand);
    }

    pub fn toggle(self: *TimePicker) void {
        if (self.popup.isOpen()) self.close() else self.open();
    }

    /// Commits the popup's chosen time, closes the popup, and fires on_change / on_pick.
    fn confirmPopup(self: *TimePicker, chosen: Time) void {
        self.close();
        self.change(chosen);
        self.box.selectAll();
        self.on_pick.call(self);
    }

    /// Cancels the popup and restores the value from before it opened.
    fn cancelPopup(self: *TimePicker) void {
        self.close();
        self.value = self.before_open;
        self.showValue();
        self.box.selectAll();
    }

    fn onSubmit(self: *TimePicker, _: *TextBox) void {
        self.commitText();
        self.box.selectAll();
    }

    fn onBlur(self: *TimePicker, _: *TextBox) void {
        if (self.popup.isOpen()) {
            const dirty = self.panel.dirty;
            const draft = self.panel.draft;
            self.close();
            if (dirty) self.change(draft);
        }
        self.commitText();
        self.on_blur.call(self);
    }

    fn onDismissed(self: *TimePicker, _: *core.Popup) void {
        if (self.panel.dirty) self.change(self.panel.draft);
        self.button.base.invalidate();
        self.base.a11yChanged(.expand);
    }

    fn keyDown(self: *TimePicker, k: platform.KeyEvent) bool {
        const open_ = self.popup.isOpen();
        if ((k.key == .down or k.key == .up) and k.mods.only(.{ .alt = true }) or k.key == .f4 and k.mods.only(.none)) {
            if (open_) self.confirmPopup(self.panel.draft) else self.open();
            return true;
        }
        if (open_) {
            switch (k.key) {
                .escape => {
                    self.cancelPopup();
                    return true;
                },
                .tab => {
                    const dirty = self.panel.dirty;
                    const draft = self.panel.draft;
                    self.close();
                    if (dirty) self.change(draft);
                    return false; // focus still moves
                },
                else => {
                    const used = self.panel.key(k);
                    if (used and k.key == .space) self.swallow_char = ' ';
                    return used;
                },
            }
        }
        if ((k.key == .up or k.key == .down) and k.mods.only(.none)) {
            self.stepSegment(if (k.key == .up) 1 else -1, false);
            return true;
        }
        if ((k.key == .page_up or k.key == .page_down) and k.mods.only(.none)) {
            self.stepSegment(if (k.key == .page_up) 1 else -1, true);
            return true;
        }
        if ((k.key == .a or k.key == .p) and !k.mods.ctrl and !k.mods.alt and self.isPeriodSelected()) {
            self.setPeriod(k.key == .p);
            self.swallow_char = if (k.key == .p) (if (k.mods.shift) 'P' else 'p') else (if (k.mods.shift) 'A' else 'a');
            return true;
        }
        if ((k.key == .v and k.mods.only(.{ .ctrl = true })) or (k.key == .insert and k.mods.only(.{ .shift = true }))) {
            return !self.canPaste();
        }
        return false;
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(TimePicker);
        self.popup.deinit();
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(TimePicker);
        for (w.children.items) |c| _ = c.measure(ui, available);
        var sample: [32]u8 = undefined;
        const s = datetime.formatTime(.{ .hour = 22, .minute = 55 }, self.loc(), &sample);
        const wide = if (self.sample_w != null and self.sample_style.eql(ui.theme.body) and std.mem.eql(u8, self.sample_buf[0..self.sample_len], s))
            self.sample_w.?
        else blk: {
            var w_: f32 = 70;
            if (gfx.TextLayout.init(ui.textSystem(), s, ui.theme.body, .{})) |l| {
                var layout = l;
                defer layout.deinit();
                w_ = layout.size().w;
                @memcpy(self.sample_buf[0..s.len], s);
                self.sample_len = s.len;
                self.sample_style = ui.theme.body;
                self.sample_w = w_;
            } else |_| {}
            break :blk w_;
        };
        return .{ .w = @max(120, wide + 2 * ui.theme.control_padding_x + button_w + 8), .h = ui.theme.control_height };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(TimePicker);
        self.prepare();
        self.box.base.arrange(ui, r);
        self.button.base.arrange(ui, .{ .x = r.right() - button_w + 2, .y = r.y + 3, .w = button_w - 5, .h = @max(0, r.h - 6) });
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(TimePicker);
        if (ctx.phase == .tunnel) {
            switch (e) {
                .key_down => |k| {
                    self.swallow_char = null;
                    if (self.keyDown(k)) ctx.handle();
                },
                .text => |cp| {
                    if (self.swallow_char) |sc| if (std.ascii.toLower(@intCast(@min(cp, 127))) == std.ascii.toLower(@intCast(@min(sc, 127)))) {
                        self.swallow_char = null;
                        ctx.handle();
                        return;
                    };
                    if (self.popup.isOpen()) {
                        ctx.handle();
                    } else if (!self.box.read_only) {
                        if (self.jumpNextSegment(cp)) {
                            ctx.handle();
                        } else {
                            var ubuf: [4]u8 = undefined;
                            const n = std.unicode.utf8Encode(cp, &ubuf) catch {
                                ctx.handle();
                                return;
                            };
                            var sim: [64]u8 = undefined;
                            const cur = self.box.text();
                            const cand = simulateInsert(&sim, cur, self.box.edit.selStart(), self.box.edit.selEnd(), ubuf[0..n]) orelse {
                                ctx.handle();
                                return;
                            };
                            if (!datetime.isValidTimeInput(cand, self.loc())) {
                                ctx.handle();
                            }
                        }
                    }
                },
                else => {},
            }
            return;
        }
        switch (e) {
            .wheel => |wh| if (!self.popup.isOpen() and self.box.base.flags.focused) {
                self.wheel_acc += wh.delta.y;
                const notches = @trunc(self.wheel_acc);
                if (notches != 0) {
                    self.wheel_acc -= notches;
                    self.stepSegment(@intFromFloat(notches), false);
                }
                ctx.handle();
            },
            else => {},
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(TimePicker);
        return .{
            .role = .combo_box,
            .name = "Time",
            .value = self.box.text(),
            .expand = if (self.isOpen()) .expanded else .collapsed,
        };
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        const self = w.as(TimePicker);
        switch (a) {
            .expand => self.open(),
            .collapse => self.close(),
            .set_value => |s| {
                self.box.setText(s) catch return false;
                self.commitText();
            },
            else => return false,
        }
        return true;
    }
};

/// The drop button: a small clock glyph.
const ClockButton = struct {
    base: Widget,
    picker: *TimePicker,

    const vtable: core.VTable = .{ .destroy = destroy, .measure = measure, .paint = paint, .event = event };

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(ClockButton));
    }

    fn measure(_: *Widget, _: *Ui, _: gfx.Size) gfx.Size {
        return .{ .w = TimePicker.button_w, .h = 24 };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const t = ctx.theme;
        const c = ctx.canvas;
        const r = w.localBounds();
        const enabled = w.isEnabled();
        if (enabled and (w.flags.hovered or w.as(ClockButton).picker.isOpen())) {
            c.fillRoundRect(r, t.radius, if (w.flags.pressed) t.subtle_pressed else t.subtle_hover);
        }
        const color = if (enabled) t.text_muted else t.text_disabled;
        const m = r.center();
        const face: gfx.Rect = .{ .x = m.x - 6.5, .y = m.y - 6.5, .w = 13, .h = 13 };
        c.strokeEllipse(face, color, 1.2);
        const s: gfx.Stroke = .{ .width = 1.2, .cap = .round };
        c.drawLine(.{ .x = m.x, .y = m.y - 3.8 }, .{ .x = m.x, .y = m.y }, color, s);
        c.drawLine(.{ .x = m.x, .y = m.y }, .{ .x = m.x + 3.0, .y = m.y + 1.5 }, color, s);
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(ClockButton);
        if (ctx.target != w or !ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_enter, .pointer_leave => w.invalidate(),
            .pointer_down => |b| if (b.button == .left) {
                w.flags.pressed = true;
                ctx.focus(&self.picker.box.base);
                self.picker.toggle();
                ctx.capture(w);
                ctx.handle();
            },
            .pointer_up => |b| if (b.button == .left) {
                w.flags.pressed = false;
                w.invalidate();
                ctx.handle();
            },
            .capture_lost => w.flags.pressed = false,
            else => {},
        }
    }
};

/// Multi-column time picker popup: scrollable Hours | Minutes [| AM/PM] + Now / OK footer.
pub const TimePopup = struct {
    base: Widget,
    picker: *TimePicker = undefined,
    draft: Time = .{ .hour = 0, .minute = 0 },
    locale: Locale = .iso,
    step: u16 = 1,
    min: ?Time = null,
    max: ?Time = null,
    active_col: TimePart = .hour,
    /// True once the user clicked or stepped a value inside the open popup.
    dirty: bool = false,
    /// Vertical scroll offsets in DIPs for [hour, minute, period].
    scroll: [3]f32 = .{ 0, 0, 0 },
    hot: Hot = .none,

    const Hot = union(enum) {
        none,
        item: struct { col: TimePart, row: usize },
        now_btn,
        ok_btn,
    };

    pub const pad: f32 = 6;
    pub const header_h: f32 = 24;
    pub const row_h: f32 = 32;
    pub const visible_rows: usize = 7;
    pub const list_h: f32 = @as(f32, visible_rows) * row_h;
    pub const footer_h: f32 = 38;
    pub const total_h: f32 = pad + header_h + list_h + footer_h + pad;

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .event = event,
    };

    fn create(gpa: std.mem.Allocator) !*TimePopup {
        const self = try gpa.create(TimePopup);
        self.* = .{ .base = .init(&vtable, gpa, .{}) };
        return self;
    }

    fn colWidth(self: *const TimePopup) f32 {
        return if (self.locale.hour24) 76 else 66;
    }

    pub fn preferredSize(self: *const TimePopup) gfx.Size {
        const cols: f32 = if (self.locale.hour24) 2 else 3;
        const dividers: f32 = cols - 1;
        return .{ .w = 2 * pad + cols * self.colWidth() + dividers, .h = total_h };
    }

    fn configure(self: *TimePopup, start: Time, l: Locale, step: u16, min: ?Time, max: ?Time, initial_col: TimePart) void {
        self.draft = start;
        self.locale = l;
        self.step = std.math.clamp(step, 1, 60);
        self.min = min;
        self.max = max;
        self.active_col = if (l.hour24 and initial_col == .period) .minute else initial_col;
        self.dirty = false;
        self.hot = .none;
        self.scroll = .{ 0, 0, 0 };
        self.centerAll();
        self.base.invalidate();
    }

    fn inRange(self: *const TimePopup, t: Time) bool {
        if (self.min) |lo| if (t.order(lo) == .lt) return false;
        if (self.max) |hi| if (t.order(hi) == .gt) return false;
        return true;
    }

    pub fn colCount(self: *const TimePopup, col: TimePart) usize {
        return switch (col) {
            .hour => if (self.locale.hour24) 24 else 12,
            .minute => (60 + self.step - 1) / self.step,
            .period => 2,
        };
    }

    fn hourAtRow(self: *const TimePopup, row: usize) u8 {
        if (self.locale.hour24) return @intCast(@min(23, row));
        const h12: u8 = @intCast(@min(12, row + 1));
        const pm = self.draft.hour >= 12;
        return if (pm) (if (h12 == 12) 12 else h12 + 12) else (if (h12 == 12) 0 else h12);
    }

    pub fn rowOfHour(self: *const TimePopup, h: u8) usize {
        if (self.locale.hour24) return h;
        const h12 = if (h % 12 == 0) 12 else h % 12;
        return h12 - 1;
    }

    fn minuteAtRow(self: *const TimePopup, row: usize) u8 {
        return @intCast(@min(59, row * self.step));
    }

    pub fn nearestMinuteRow(self: *const TimePopup, m: u8) usize {
        const i = (@as(usize, m) + self.step / 2) / self.step;
        return @min(i, self.colCount(.minute) - 1);
    }

    pub fn selectedRow(self: *const TimePopup, col: TimePart) usize {
        return switch (col) {
            .hour => self.rowOfHour(self.draft.hour),
            .minute => self.nearestMinuteRow(self.draft.minute),
            .period => if (self.draft.hour >= 12) 1 else 0,
        };
    }

    fn rowEnabled(self: *const TimePopup, col: TimePart, row: usize) bool {
        switch (col) {
            .hour => {
                const h = self.hourAtRow(row);
                const mc = self.colCount(.minute);
                for (0..mc) |mr| {
                    if (self.inRange(.{ .hour = h, .minute = self.minuteAtRow(mr) })) return true;
                }
                return false;
            },
            .minute => return self.inRange(.{ .hour = self.draft.hour, .minute = self.minuteAtRow(row) }),
            .period => {
                const start: Time = if (row == 0) .{ .hour = 0, .minute = 0 } else .{ .hour = 12, .minute = 0 };
                const end: Time = if (row == 0) .{ .hour = 11, .minute = 59 } else .{ .hour = 23, .minute = 59 };
                if (self.min) |lo| if (end.order(lo) == .lt) return false;
                if (self.max) |hi| if (start.order(hi) == .gt) return false;
                return true;
            },
        }
    }

    fn maxScroll(self: *const TimePopup, col: TimePart) f32 {
        const content_h = @as(f32, @floatFromInt(self.colCount(col))) * row_h;
        return @max(0, content_h - list_h);
    }

    fn centerRow(self: *TimePopup, col: TimePart, row: usize) void {
        const idx = @backingInt(col);
        const y = @as(f32, @floatFromInt(row)) * row_h;
        self.scroll[idx] = std.math.clamp(y - (list_h - row_h) / 2, 0, self.maxScroll(col));
    }

    fn ensureVisible(self: *TimePopup, col: TimePart, row: usize) void {
        const idx = @backingInt(col);
        const top = @as(f32, @floatFromInt(row)) * row_h;
        const bot = top + row_h;
        if (top < self.scroll[idx]) {
            self.scroll[idx] = top;
        } else if (bot > self.scroll[idx] + list_h) {
            self.scroll[idx] = bot - list_h;
        }
        self.scroll[idx] = std.math.clamp(self.scroll[idx], 0, self.maxScroll(col));
    }

    fn centerAll(self: *TimePopup) void {
        self.centerRow(.hour, self.selectedRow(.hour));
        self.centerRow(.minute, self.selectedRow(.minute));
        if (!self.locale.hour24) self.scroll[@backingInt(TimePart.period)] = 0;
    }

    fn pickRow(self: *TimePopup, col: TimePart, row: usize) void {
        if (!self.rowEnabled(col, row)) return;
        self.active_col = col;
        var next = self.draft;
        switch (col) {
            .hour => {
                next.hour = self.hourAtRow(row);
                next = next.clamp(self.min, self.max);
            },
            .minute => {
                next.minute = self.minuteAtRow(row);
            },
            .period => {
                const h12 = next.hour % 12;
                next.hour = if (row == 1) h12 + 12 else h12;
                next = next.clamp(self.min, self.max);
            },
        }
        self.draft = next;
        self.dirty = true;
        self.ensureVisible(col, self.selectedRow(col));
        if (col != .minute) self.ensureVisible(.minute, self.selectedRow(.minute));
        if (col == .period) self.ensureVisible(.hour, self.selectedRow(.hour));
        self.picker.previewDraft(self.draft);
        self.base.invalidate();
    }

    fn moveInCol(self: *TimePopup, col: TimePart, delta: i64) void {
        const n = self.colCount(col);
        if (n == 0) return;
        const cur = self.selectedRow(col);
        const dir: i64 = if (delta >= 0) 1 else -1;
        const target: i64 = std.math.clamp(@as(i64, @intCast(cur)) + delta, 0, @as(i64, @intCast(n - 1)));
        // Walk from target in the movement direction (then back) to find an enabled row.
        var r = target;
        while (r >= 0 and r < @as(i64, @intCast(n))) : (r += dir) {
            if (self.rowEnabled(col, @intCast(r))) {
                self.pickRow(col, @intCast(r));
                return;
            }
        }
        r = target - dir;
        while (r >= 0 and r < @as(i64, @intCast(n))) : (r -= dir) {
            if (self.rowEnabled(col, @intCast(r))) {
                self.pickRow(col, @intCast(r));
                return;
            }
        }
    }

    fn jumpEdge(self: *TimePopup, col: TimePart, end: bool) void {
        const n = self.colCount(col);
        if (n == 0) return;
        if (!end) {
            for (0..n) |r| if (self.rowEnabled(col, r)) {
                self.pickRow(col, r);
                return;
            };
        } else {
            var r = n;
            while (r > 0) {
                r -= 1;
                if (self.rowEnabled(col, r)) {
                    self.pickRow(col, r);
                    return;
                }
            }
        }
    }

    pub fn key(self: *TimePopup, k: platform.KeyEvent) bool {
        if (k.mods.alt or k.mods.ctrl) return false;
        const max_col: usize = if (self.locale.hour24) 1 else 2;
        switch (k.key) {
            .left => {
                const c = @backingInt(self.active_col);
                if (c > 0) self.active_col = @fromBackingInt(@intCast(c - 1));
                self.base.invalidate();
                return true;
            },
            .right => {
                const c = @backingInt(self.active_col);
                if (c < max_col) self.active_col = @fromBackingInt(@intCast(c + 1));
                self.base.invalidate();
                return true;
            },
            .up => {
                self.moveInCol(self.active_col, -1);
                return true;
            },
            .down => {
                self.moveInCol(self.active_col, 1);
                return true;
            },
            .page_up => {
                self.moveInCol(self.active_col, -5);
                return true;
            },
            .page_down => {
                self.moveInCol(self.active_col, 5);
                return true;
            },
            .home => {
                self.jumpEdge(self.active_col, false);
                return true;
            },
            .end => {
                self.jumpEdge(self.active_col, true);
                return true;
            },
            .n => {
                const now = nowTime(self.picker.base.ui);
                if (self.inRange(now)) {
                    self.draft = now;
                    self.dirty = true;
                    self.centerAll();
                    self.picker.previewDraft(self.draft);
                    self.base.invalidate();
                }
                return true;
            },
            .enter, .space => {
                self.picker.confirmPopup(self.draft);
                return true;
            },
            else => return false,
        }
    }

    // ------------------------------------------------------------ geometry & hit-testing

    pub fn colRect(self: *const TimePopup, col: TimePart) gfx.Rect {
        const idx = @backingInt(col);
        const cw = self.colWidth();
        return .{
            .x = pad + @as(f32, @floatFromInt(idx)) * (cw + 1),
            .y = pad + header_h,
            .w = cw,
            .h = list_h,
        };
    }

    pub fn nowRect(self: *const TimePopup) gfx.Rect {
        _ = self;
        const fy = pad + header_h + list_h;
        return .{ .x = pad + 2, .y = fy + 7, .w = 54, .h = 26 };
    }

    pub fn okRect(self: *const TimePopup) gfx.Rect {
        const sz = self.preferredSize();
        const fy = pad + header_h + list_h;
        return .{ .x = sz.w - pad - 56, .y = fy + 7, .w = 54, .h = 26 };
    }

    fn hitTest(self: *const TimePopup, p: gfx.Point) Hot {
        if (self.nowRect().contains(p)) return .now_btn;
        if (self.okRect().contains(p)) return .ok_btn;
        const cols: []const TimePart = if (self.locale.hour24) &.{ .hour, .minute } else &.{ .hour, .minute, .period };
        for (cols) |col| {
            const r = self.colRect(col);
            if (r.contains(p)) {
                const y = p.y - r.y + self.scroll[@backingInt(col)];
                if (y < 0) return .none;
                const row: usize = @intFromFloat(y / row_h);
                if (row < self.colCount(col)) return .{ .item = .{ .col = col, .row = row } };
                return .none;
            }
        }
        return .none;
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(TimePopup));
    }

    fn measure(w: *Widget, _: *Ui, _: gfx.Size) gfx.Size {
        return w.as(TimePopup).preferredSize();
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(TimePopup);
        const t = ctx.theme;
        const c = ctx.canvas;
        const b = w.localBounds();

        c.fillRect(b, t.popup_bg);
        c.strokeRect(b.inset(0.5), t.popup_border, 1);

        const cols: []const TimePart = if (self.locale.hour24) &.{ .hour, .minute } else &.{ .hour, .minute, .period };
        const titles = [_][]const u8{ "Hour", "Min", "AM/PM" };

        for (cols, 0..) |col, ci| {
            const cr = self.colRect(col);
            // Column divider to the left of columns 1 and 2.
            if (ci > 0) {
                c.fillRect(.{ .x = cr.x - 1, .y = pad + 4, .w = 1, .h = header_h + list_h - 8 }, t.divider);
            }
            // Header caption.
            const hr: gfx.Rect = .{ .x = cr.x, .y = pad, .w = cr.w, .h = header_h };
            if (gfx.TextLayout.init(ctx.ui.textSystem(), titles[@backingInt(col)], t.caption, .{})) |l| {
                var layout = l;
                defer layout.deinit();
                c.drawText(&layout, .{ .x = hr.x + (hr.w - layout.size().w) / 2, .y = hr.y + (hr.h - layout.size().h) / 2 }, t.text_muted);
            } else |_| {}

            // Scrollable rows.
            c.pushClip(cr);
            const n = self.colCount(col);
            const sc = self.scroll[@backingInt(col)];
            const sel_row = self.selectedRow(col);
            const first_vis: usize = @intFromFloat(@max(0, @floor(sc / row_h)));
            const last_vis: usize = @min(n, first_vis + visible_rows + 2);
            for (first_vis..last_vis) |row| {
                const ry = cr.y + @as(f32, @floatFromInt(row)) * row_h - sc;
                const pill: gfx.Rect = .{ .x = cr.x + 4, .y = ry + 2, .w = cr.w - 10, .h = row_h - 4 };
                const enabled = self.rowEnabled(col, row);
                const is_sel = row == sel_row;
                const is_hot = enabled and switch (self.hot) {
                    .item => |it| it.col == col and it.row == row,
                    else => false,
                };
                if (is_sel) {
                    c.fillRoundRect(pill, t.radius, if (is_hot) t.subtle_hover else t.subtle_selected);
                    const ind_h = @min(16, pill.h - 8);
                    c.fillRoundRect(.{ .x = pill.x, .y = pill.y + (pill.h - ind_h) / 2, .w = 3, .h = ind_h }, 1.5, if (enabled) t.accent else t.text_disabled);
                } else if (is_hot) {
                    c.fillRoundRect(pill, t.radius, t.subtle_hover);
                }
                if (is_sel and self.active_col == col) {
                    c.strokeRoundRect(pill.inset(0.5), t.radius, t.focus_ring, t.focus_ring_width);
                }
                var tb: [16]u8 = undefined;
                const label: []const u8 = switch (col) {
                    .hour => if (self.locale.hour24)
                        (std.fmt.bufPrint(&tb, "{d:0>2}", .{row}) catch "")
                    else
                        (std.fmt.bufPrint(&tb, "{d}", .{row + 1}) catch ""),
                    .minute => std.fmt.bufPrint(&tb, "{d:0>2}", .{self.minuteAtRow(row)}) catch "",
                    .period => if (row == 0) self.locale.am else self.locale.pm,
                };
                const fg = if (!enabled) t.text_disabled else t.text;
                if (gfx.TextLayout.init(ctx.ui.textSystem(), label, t.body, .{})) |l| {
                    var layout = l;
                    defer layout.deinit();
                    c.drawText(&layout, .{ .x = pill.x + (pill.w - layout.size().w) / 2, .y = pill.y + (pill.h - layout.size().h) / 2 }, fg);
                } else |_| {}
            }
            // Slim scrollbar thumb when column scrolls.
            const max_sc = self.maxScroll(col);
            if (max_sc > 0) {
                const content_h = @as(f32, @floatFromInt(n)) * row_h;
                const thumb_h = @max(20, (list_h / content_h) * list_h);
                const thumb_y = cr.y + (sc / max_sc) * (list_h - thumb_h);
                c.fillRoundRect(.{ .x = cr.right() - 4, .y = thumb_y, .w = 3, .h = thumb_h }, 1.5, t.scrollbar_thumb);
            }
            c.popClip();
        }

        // Footer: divider, "Now" button, "OK" button.
        const fy = pad + header_h + list_h;
        c.fillRect(.{ .x = pad, .y = fy + 2, .w = b.w - 2 * pad, .h = 1 }, t.divider);

        const now_ok = self.inRange(nowTime(self.picker.base.ui));
        const nr = self.nowRect();
        if (now_ok and self.hot == .now_btn) c.fillRoundRect(nr, t.radius, t.subtle_hover);
        if (gfx.TextLayout.init(ctx.ui.textSystem(), "Now", t.body, .{})) |l| {
            var layout = l;
            defer layout.deinit();
            c.drawText(&layout, .{ .x = nr.x + (nr.w - layout.size().w) / 2, .y = nr.y + (nr.h - layout.size().h) / 2 }, if (now_ok) t.accent else t.text_disabled);
        } else |_| {}

        const or_ = self.okRect();
        c.fillRoundRect(or_, t.radius, if (self.hot == .ok_btn) t.accent_hover else t.accent);
        if (gfx.TextLayout.init(ctx.ui.textSystem(), "OK", t.body, .{})) |l| {
            var layout = l;
            defer layout.deinit();
            c.drawText(&layout, .{ .x = or_.x + (or_.w - layout.size().w) / 2, .y = or_.y + (or_.h - layout.size().h) / 2 }, t.on_accent);
        } else |_| {}
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(TimePopup);
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_move => |m| {
                const h = self.hitTest(m.pos);
                if (!std.meta.eql(h, self.hot)) {
                    self.hot = h;
                    w.invalidate();
                }
            },
            .pointer_leave => {
                self.hot = .none;
                w.invalidate();
            },
            .pointer_down => |b| if (b.button == .left) {
                switch (self.hitTest(b.pos)) {
                    .item => |it| self.pickRow(it.col, it.row),
                    .now_btn => {
                        const now = nowTime(self.picker.base.ui);
                        if (self.inRange(now)) self.picker.confirmPopup(now);
                    },
                    .ok_btn => self.picker.confirmPopup(self.draft),
                    .none => {},
                }
                ctx.handle();
            },
            .wheel => |wh| {
                const cols: []const TimePart = if (self.locale.hour24) &.{ .hour, .minute } else &.{ .hour, .minute, .period };
                for (cols) |col| {
                    if (self.colRect(col).contains(wh.pos)) {
                        const idx = @backingInt(col);
                        self.scroll[idx] = std.math.clamp(self.scroll[idx] - wh.delta.y * row_h, 0, self.maxScroll(col));
                        self.hot = self.hitTest(wh.pos);
                        w.invalidate();
                        break;
                    }
                }
                ctx.handle();
            },
            else => {},
        }
    }
};
