//! Picking a date: `Calendar`, a month of days to click or move through with the keyboard,
//! and `DatePicker`, a text field for typing a date with a calendar in a drop-down.
//!
//! Calendar keys: arrows move a day or a week, Page Up/Down a month (Ctrl: a year),
//! Home/End the start/end of the month, Enter or Space picks. The wheel or the header
//! arrows change month. Today is ringed; days outside `min`..`max` can't be picked.
//!
//! DatePicker: type a date in the user's format (or ISO, or "5 Sep"; see
//! `datetime.parseDate`), Enter or leaving the field reads it. Down/Up step a day later or
//! earlier while closed. Alt+Down, F4 or the button opens the calendar; while open the keys above drive
//! it and Esc closes it.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const datetime = @import("../datetime.zig");
const TextBox = @import("textbox.zig").TextBox;
const Widget = core.Widget;
const Ui = core.Ui;
const Date = datetime.Date;
const Locale = datetime.Locale;
const Weekday = datetime.Weekday;

fn today(ui: ?*Ui) Date {
    if (ui) |u| return u.platform.now().date;
    return .{ .year = 2000, .month = 1, .day = 1 };
}

fn localeOf(ui: ?*Ui, override: ?Locale) Locale {
    if (override) |l| return l;
    if (ui) |u| return u.platform.locale();
    return .iso;
}

pub const Calendar = struct {
    base: Widget,
    /// The first day of the month on show.
    shown: Date,
    /// The keyboard's day.
    cursor: Date,
    selected: ?Date,
    min: ?Date,
    max: ?Date,
    /// The weeks' first column (null: the user's setting).
    first_weekday: ?Weekday,
    /// Drawn as a drop-down (popup background and border) rather than a framed control.
    in_popup: bool,
    on_pick: core.Callback(*Calendar),
    hot: Hot = .none,
    /// Created without a date: show today once the platform can say what day it is.
    needs_today: bool = false,
    day_text: [31]core.TextCache = @splat(.{}),
    weekday_text: [7]core.TextCache = @splat(.{}),

    const Hot = union(enum) { none, prev, next, day: Date };

    pub const pad: f32 = 8;
    pub const header_h: f32 = 40;
    pub const weekday_h: f32 = 28;
    pub const cell: f32 = 38;
    pub const width: f32 = 7 * cell + 2 * pad;
    pub const height: f32 = pad + header_h + weekday_h + 6 * cell + pad;

    pub const Options = struct {
        /// The month shown first and the keyboard's day (null: today).
        date: ?Date = null,
        /// The day drawn as picked (null: none).
        selected: ?Date = null,
        /// The earliest day that can be picked (null: no limit).
        min: ?Date = null,
        /// The latest day that can be picked (null: no limit).
        max: ?Date = null,
        /// The weeks' first column (null: the user's regional setting).
        first_weekday: ?Weekday = null,
        /// A day was picked (click, Enter or Space); read `selected`.
        on_pick: core.Callback(*Calendar) = .none,
        layout: core.Layout = .{ .align_x = .start, .align_y = .start },
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*Calendar {
        const self = try gpa.create(Calendar);
        const start = opts.date orelse opts.selected orelse Date{ .year = 2000, .month = 1, .day = 1 };
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .shown = start.firstOfMonth(),
            .cursor = start,
            .selected = opts.selected,
            .min = opts.min,
            .max = opts.max,
            .first_weekday = opts.first_weekday,
            .in_popup = false,
            .on_pick = opts.on_pick,
        };
        self.base.flags.focusable = true;
        if (opts.date == null and opts.selected == null) self.needs_today = true;
        return self;
    }

    pub fn widget(self: *Calendar) *Widget {
        return &self.base;
    }

    /// Shows `cursor`'s month with `cursor` as the keyboard's day.
    pub fn setView(self: *Calendar, cursor: Date, selected: ?Date) void {
        self.cursor = cursor.clamp(self.min, self.max);
        self.shown = self.cursor.firstOfMonth();
        self.selected = selected;
        self.hot = .none;
        self.needs_today = false;
        self.base.invalidate();
    }

    pub fn inRange(self: *const Calendar, d: Date) bool {
        if (self.min) |lo| if (d.order(lo) == .lt) return false;
        if (self.max) |hi| if (d.order(hi) == .gt) return false;
        return true;
    }

    fn firstWeekday(self: *const Calendar) Weekday {
        if (self.first_weekday) |w| return w;
        return localeOf(self.base.ui, null).first_weekday;
    }

    /// The date in the top-left cell.
    fn gridStart(self: *const Calendar) Date {
        const offset = @mod(@as(i64, @intFromEnum(self.shown.weekday())) - @intFromEnum(self.firstWeekday()), 7);
        return self.shown.addDays(-offset);
    }

    fn moveCursor(self: *Calendar, d: Date) void {
        self.cursor = d.clamp(self.min, self.max);
        self.shown = self.cursor.firstOfMonth();
        self.base.invalidate();
    }

    /// Shows the next (`n` > 0) or previous month; the keyboard's day follows.
    pub fn changeMonth(self: *Calendar, n: i64) void {
        self.moveCursor(self.cursor.addMonths(n));
    }

    /// Picks `d` (when it's in range): selects it and runs on_pick.
    pub fn pick(self: *Calendar, d: Date) void {
        if (!self.inRange(d)) return;
        self.selected = d;
        self.cursor = d;
        self.base.invalidate();
        self.on_pick.call(self);
    }

    /// The calendar keys; returns whether `k` was one.
    pub fn key(self: *Calendar, k: platform.KeyEvent) bool {
        if (k.mods.alt) return false;
        const c = self.cursor;
        const next: Date = switch (k.key) {
            .left => c.addDays(-1),
            .right => c.addDays(1),
            .up => c.addDays(-7),
            .down => c.addDays(7),
            .page_up => c.addMonths(if (k.mods.ctrl) -12 else -1),
            .page_down => c.addMonths(if (k.mods.ctrl) 12 else 1),
            .home => c.firstOfMonth(),
            .end => .{ .year = c.year, .month = c.month, .day = Date.daysInMonth(c.year, c.month) },
            .enter, .space => {
                self.pick(c);
                return true;
            },
            else => return false,
        };
        self.moveCursor(next);
        return true;
    }

    fn prevRect() gfx.Rect {
        return .{ .x = width - pad - 2 * 32 - 4, .y = pad + 4, .w = 32, .h = 32 };
    }
    fn nextRect() gfx.Rect {
        return .{ .x = width - pad - 32, .y = pad + 4, .w = 32, .h = 32 };
    }

    fn cellRect(i: usize) gfx.Rect {
        const col: f32 = @floatFromInt(i % 7);
        const row: f32 = @floatFromInt(i / 7);
        return .{ .x = pad + col * cell, .y = pad + header_h + weekday_h + row * cell, .w = cell, .h = cell };
    }

    fn hitTest(self: *const Calendar, p: gfx.Point) Hot {
        if (prevRect().contains(p)) return .prev;
        if (nextRect().contains(p)) return .next;
        const top = pad + header_h + weekday_h;
        if (p.x < pad or p.x >= pad + 7 * cell or p.y < top or p.y >= top + 6 * cell) return .none;
        const col: usize = @intFromFloat((p.x - pad) / cell);
        const row: usize = @intFromFloat((p.y - top) / cell);
        return .{ .day = self.gridStart().addDays(@intCast(row * 7 + col)) };
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(Calendar);
        for (&self.day_text) |*c| c.drop();
        for (&self.weekday_text) |*c| c.drop();
        w.gpa.destroy(self);
    }

    fn measure(_: *Widget, _: *Ui, _: gfx.Size) gfx.Size {
        return .{ .w = width, .h = height };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(Calendar);
        const t = ctx.theme;
        const c = ctx.canvas;
        const b = w.localBounds();
        if (self.needs_today) {
            // Created without a date: start on today once the platform can tell.
            self.needs_today = false;
            self.setView(today(ctx.ui), self.selected);
        }
        if (self.in_popup) {
            c.fillRect(b, t.popup_bg);
            c.strokeRect(b.inset(0.5), t.popup_border, 1);
        } else {
            c.fillRoundRect(b, t.card_radius, t.control_bg);
            c.strokeRoundRect(b.inset(0.5), t.card_radius, t.control_border, 1);
        }

        // Header: "September 2026" and the month arrows.
        var buf: [32]u8 = undefined;
        if (gfx.TextLayout.init(ctx.ui.textSystem(), datetime.formatMonthYear(self.shown, &buf), t.body_strong, .{})) |l| {
            var layout = l;
            defer layout.deinit();
            c.drawText(&layout, .{ .x = pad + 8, .y = pad + (header_h - layout.size().h) / 2 }, t.text);
        } else |_| {}
        for ([_]struct { r: gfx.Rect, hot: bool, dir: f32 }{
            .{ .r = prevRect(), .hot = self.hot == .prev, .dir = -1 },
            .{ .r = nextRect(), .hot = self.hot == .next, .dir = 1 },
        }) |a| {
            if (a.hot) c.fillRoundRect(a.r, t.radius, t.subtle_hover);
            const m = a.r.center();
            const s: gfx.Stroke = .{ .width = 1.25, .cap = .round };
            c.drawLine(.{ .x = m.x + 2 * a.dir * -1, .y = m.y - 4.5 }, .{ .x = m.x + 2.5 * a.dir, .y = m.y }, t.text_muted, s);
            c.drawLine(.{ .x = m.x + 2.5 * a.dir, .y = m.y }, .{ .x = m.x + 2 * a.dir * -1, .y = m.y + 4.5 }, t.text_muted, s);
        }

        // Weekday names.
        const first = @intFromEnum(self.firstWeekday());
        for (0..7) |col| {
            const wd = (first + col) % 7;
            const r: gfx.Rect = .{ .x = pad + @as(f32, @floatFromInt(col)) * cell, .y = pad + header_h, .w = cell, .h = weekday_h };
            if (self.weekday_text[wd].get(ctx.ui, datetime.weekday_short[wd], t.caption, .{})) |l| {
                c.drawText(l, .{ .x = r.x + (r.w - l.size().w) / 2, .y = r.y + (r.h - l.size().h) / 2 }, t.text_muted);
            }
        }

        // Days.
        const start = self.gridStart();
        const now = today(ctx.ui);
        const show_cursor = self.in_popup or (w.flags.focused and ctx.ui.focus_visible);
        for (0..42) |i| {
            const d = start.addDays(@intCast(i));
            const r = cellRect(i);
            const disc = r.inset(3);
            const outside = d.month != self.shown.month;
            const enabled = self.inRange(d);
            const is_selected = if (self.selected) |s| s.eql(d) else false;
            const is_today = now.eql(d);
            const is_hot = self.hot == .day and self.hot.day.eql(d) and enabled;
            if (is_selected) {
                c.fillEllipse(disc, if (is_hot) t.accent_hover else t.accent);
            } else if (is_hot) {
                c.fillEllipse(disc, t.subtle_hover);
            } else if (show_cursor and self.cursor.eql(d)) {
                c.fillEllipse(disc, t.subtle_selected);
            }
            if (is_today and !is_selected) c.strokeEllipse(disc.inset(0.5), t.accent, 1.5);
            if (show_cursor and self.cursor.eql(d) and w.flags.focused) c.strokeEllipse(disc.inset(-1.5), t.focus_ring, t.focus_ring_width);
            var nb: [2]u8 = undefined;
            const label = std.fmt.bufPrint(&nb, "{d}", .{d.day}) catch continue;
            const color = if (is_selected) t.on_accent else if (!enabled) t.text_disabled else if (outside) t.text_muted else if (is_today) t.accent else t.text;
            if (self.day_text[d.day - 1].get(ctx.ui, label, t.body, .{})) |l| {
                c.drawText(l, .{ .x = r.x + (r.w - l.size().w) / 2, .y = r.y + (r.h - l.size().h) / 2 }, color);
            }
        }
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(Calendar);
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
                if (!self.in_popup) ctx.focus(w);
                switch (self.hitTest(b.pos)) {
                    .prev => self.changeMonth(-1),
                    .next => self.changeMonth(1),
                    .day => |d| self.pick(d),
                    .none => {},
                }
                ctx.handle();
            },
            .wheel => |wh| {
                if (wh.delta.y != 0) self.changeMonth(if (wh.delta.y > 0) -1 else 1);
                ctx.handle();
            },
            .key_down => |k| if (self.key(k)) ctx.handle(),
            .focus_in, .focus_out => w.invalidate(),
            else => {},
        }
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(Calendar);
        const S = struct {
            var buf: [16]u8 = undefined;
        };
        return .{ .role = .calendar, .name = "Calendar", .value = if (self.selected) |s| s.iso(&S.buf) else null, .read_only = true };
    }
};

pub const DatePicker = struct {
    base: Widget,
    box: *TextBox,
    button: *CalButton,
    calendar: *Calendar,
    popup: core.Popup = undefined,
    value: ?Date,
    min: ?Date,
    max: ?Date,
    locale: ?Locale,
    on_change: core.Callback(*DatePicker),
    /// A day was picked in the calendar (after on_change, if it changed).
    on_pick: core.Callback(*DatePicker) = .none,
    /// The field lost keyboard focus (after reading what was typed).
    on_blur: core.Callback(*DatePicker) = .none,
    /// The field shows text from before the locale was known (set at the next arrange).
    text_stale: bool = true,
    /// The placeholder (the format hint) waits on the locale too.
    hint_stale: bool = true,
    custom_placeholder: bool,
    /// Suppress the WM_CHAR(' ') that follows picking a date with Space.
    swallow_space: bool = false,
    buf: [40]u8 = undefined,
    /// Cached sample date width for `sample_style` and `sample_buf[0..sample_len]`.
    sample_w: ?f32 = null,
    sample_style: gfx.TextStyle = .{},
    sample_buf: [40]u8 = undefined,
    sample_len: usize = 0,

    const button_w: f32 = 32;

    pub const Options = struct {
        /// The initial date (null: empty, showing the placeholder).
        value: ?Date = null,
        /// The earliest date that can be picked or typed (null: no limit).
        min: ?Date = null,
        /// The latest date that can be picked or typed (null: no limit).
        max: ?Date = null,
        /// How dates are written and read (null: the user's regional settings).
        locale: ?Locale = null,
        /// Shown while empty (null: the date format, such as "dd/mm/yyyy").
        placeholder: ?[]const u8 = null,
        /// The date changed (picked, stepped, or typed and confirmed).
        on_change: core.Callback(*DatePicker) = .none,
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

    pub fn create(gpa: std.mem.Allocator, opts: Options) !*DatePicker {
        const self = try gpa.create(DatePicker);
        errdefer gpa.destroy(self);
        const box = try TextBox.create(gpa, .{ .placeholder = opts.placeholder orelse "" });
        errdefer box.base.destroy();
        const button = try gpa.create(CalButton);
        errdefer gpa.destroy(button);
        const cal = try Calendar.create(gpa, .{ .selected = opts.value, .date = opts.value, .min = opts.min, .max = opts.max });
        errdefer cal.base.destroy();
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .box = box,
            .button = button,
            .calendar = cal,
            .value = opts.value,
            .min = opts.min,
            .max = opts.max,
            .locale = opts.locale,
            .on_change = opts.on_change,
            .custom_placeholder = opts.placeholder != null,
        };
        button.* = .{ .base = .init(&CalButton.vtable, gpa, .{}), .picker = self };
        cal.in_popup = true;
        cal.base.flags.focusable = false;
        cal.on_pick = .of(DatePicker, self, onPick);
        box.trailing = button_w;
        box.on_submit = .of(DatePicker, self, onSubmit);
        box.on_blur = .of(DatePicker, self, onBlur);
        try self.base.addChild(&box.base);
        try self.base.addChild(&button.base);
        self.popup = .init(&self.base, &cal.base);
        self.popup.on_dismissed = .of(DatePicker, self, onDismissed);
        self.base.flags.enabled = opts.enabled;
        return self;
    }

    pub fn widget(self: *DatePicker) *Widget {
        return &self.base;
    }

    pub fn date(self: *const DatePicker) ?Date {
        return self.value;
    }

    /// Sets the date (null: empty) without calling on_change.
    pub fn setDate(self: *DatePicker, d: ?Date) void {
        self.value = if (d) |v| v.clamp(self.min, self.max) else null;
        self.showValue();
    }

    pub fn setRange(self: *DatePicker, min: ?Date, max: ?Date) void {
        self.min = min;
        self.max = max;
        self.calendar.min = min;
        self.calendar.max = max;
        if (self.value) |v| self.setDate(v);
    }

    pub fn isOpen(self: *const DatePicker) bool {
        return self.popup.isOpen();
    }

    /// Changes how dates are written and read (null: the user's regional settings).
    pub fn setLocale(self: *DatePicker, l: ?Locale) void {
        self.locale = l;
        self.hint_stale = true;
        self.showValue();
    }

    fn loc(self: *const DatePicker) Locale {
        return localeOf(self.base.ui, self.locale);
    }

    /// Writes the value into the field in the user's format.
    fn showValue(self: *DatePicker) void {
        const text = if (self.value) |v| datetime.formatDate(v, self.loc(), &self.buf) else "";
        self.box.setText(text) catch {};
        self.text_stale = self.base.ui == null;
        self.base.invalidate();
        self.base.a11yChanged(.value);
    }

    /// Sets the value and, if it changed, tells on_change.
    fn change(self: *DatePicker, d: ?Date) void {
        const old = self.value;
        self.setDate(d);
        const same = if (old) |o| (if (self.value) |v| o.eql(v) else false) else self.value == null;
        if (!same) self.on_change.call(self);
    }

    /// Reads what was typed: a date (in range) becomes the value; empty clears it; anything
    /// else puts the old value back.
    pub fn commitText(self: *DatePicker) void {
        const t = std.mem.trim(u8, self.box.text(), &std.ascii.whitespace);
        if (t.len == 0) return self.change(null);
        const ref = self.value orelse today(self.base.ui);
        if (datetime.parseDate(t, self.loc(), ref)) |d| {
            if (self.calendar.inRange(d)) return self.change(d);
        }
        self.showValue();
    }

    pub fn open(self: *DatePicker) void {
        if (self.popup.isOpen() or !self.base.isEnabled()) return;
        const t = std.mem.trim(u8, self.box.text(), &std.ascii.whitespace);
        const now = today(self.base.ui);
        const start = (if (t.len > 0) datetime.parseDate(t, self.loc(), self.value orelse now) else null) orelse self.value orelse now;
        self.calendar.setView(start, self.value);
        _ = self.popup.show(self.base.localBounds(), .{ .w = Calendar.width, .h = Calendar.height }) catch return;
        self.button.base.invalidate();
        self.base.a11yChanged(.expand);
    }

    pub fn close(self: *DatePicker) void {
        if (!self.popup.isOpen()) return;
        self.popup.hide();
        self.button.base.invalidate();
        self.base.a11yChanged(.expand);
    }

    pub fn toggle(self: *DatePicker) void {
        if (self.popup.isOpen()) self.close() else self.open();
    }

    fn onPick(self: *DatePicker, cal: *Calendar) void {
        self.close();
        self.change(cal.selected);
        self.box.selectAll();
        self.on_pick.call(self);
    }

    fn onSubmit(self: *DatePicker, _: *TextBox) void {
        self.commitText();
        self.box.selectAll();
    }

    fn onBlur(self: *DatePicker, _: *TextBox) void {
        self.close();
        self.commitText();
        self.on_blur.call(self);
    }

    fn onDismissed(self: *DatePicker, _: *core.Popup) void {
        self.button.base.invalidate();
    }

    /// Returns whether the key was used.
    fn keyDown(self: *DatePicker, k: platform.KeyEvent) bool {
        const open_ = self.popup.isOpen();
        if ((k.key == .down or k.key == .up) and k.mods.only(.{ .alt = true }) or k.key == .f4 and k.mods.only(.none)) {
            if (open_) self.calendar.pick(self.calendar.cursor) else self.open();
            return true;
        }
        if (open_) {
            switch (k.key) {
                .escape => {
                    self.close();
                    return true;
                },
                .tab => {
                    self.close();
                    return false; // focus still moves; leaving the field reads it
                },
                else => {
                    const used = self.calendar.key(k);
                    if (used and k.key == .space) self.swallow_space = true;
                    return used;
                },
            }
        }
        if ((k.key == .up or k.key == .down) and k.mods.only(.none)) {
            self.commitText();
            const from = self.value orelse today(self.base.ui);
            self.change(if (self.value == null) from else from.addDays(if (k.key == .down) 1 else -1));
            self.box.selectAll();
            return true;
        }
        return false;
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(DatePicker);
        self.popup.deinit();
        w.gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(DatePicker);
        for (w.children.items) |c| _ = c.measure(ui, available);
        var sample: [40]u8 = undefined;
        const s = datetime.formatDate(.{ .year = 2088, .month = 12, .day = 28 }, self.loc(), &sample);
        const wide = if (self.sample_w != null and self.sample_style.eql(ui.theme.body) and std.mem.eql(u8, self.sample_buf[0..self.sample_len], s))
            self.sample_w.?
        else blk: {
            var w_: f32 = 90;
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
        return .{ .w = @max(150, wide + 2 * ui.theme.control_padding_x + button_w + 8), .h = ui.theme.control_height };
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(DatePicker);
        if (self.text_stale) {
            self.text_stale = false;
            if (self.value != null) self.showValue();
        }
        if (self.hint_stale) {
            self.hint_stale = false;
            if (!self.custom_placeholder) {
                var hint: [24]u8 = undefined;
                self.box.setPlaceholder(formatHint(self.loc(), &hint)) catch {};
            }
        }
        self.box.base.arrange(ui, r);
        self.button.base.arrange(ui, .{ .x = r.right() - button_w + 2, .y = r.y + 3, .w = button_w - 5, .h = @max(0, r.h - 6) });
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(DatePicker);
        // Keys typed into the field pass by here first.
        if (ctx.phase == .tunnel) switch (e) {
            .key_down => |k| {
                self.swallow_space = false;
                if (self.keyDown(k)) ctx.handle();
            },
            .text => |cp| {
                if (self.swallow_space and cp == ' ') {
                    self.swallow_space = false;
                    ctx.handle();
                } else if (self.popup.isOpen()) {
                    ctx.handle();
                }
            },
            else => {},
        };
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(DatePicker);
        return .{
            .role = .combo_box,
            .name = "Date",
            .value = self.box.text(),
            .expand = if (self.isOpen()) .expanded else .collapsed,
        };
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        const self = w.as(DatePicker);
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

/// "yyyy-mm-dd", "dd/mm/yyyy", "m/d/yyyy": what to type.
fn formatHint(l: Locale, buf: []u8) []const u8 {
    const d = if (l.pad_date) "dd" else "d";
    const m = if (l.pad_date) "mm" else "m";
    const s = l.date_separator;
    return (switch (l.date_order) {
        .ymd => std.fmt.bufPrint(buf, "yyyy{c}{s}{c}{s}", .{ s, m, s, d }),
        .dmy => std.fmt.bufPrint(buf, "{s}{c}{s}{c}yyyy", .{ d, s, m, s }),
        .mdy => std.fmt.bufPrint(buf, "{s}{c}{s}{c}yyyy", .{ m, s, d, s }),
    }) catch "";
}

/// The drop button: a small calendar glyph.
const CalButton = struct {
    base: Widget,
    picker: *DatePicker,

    const vtable: core.VTable = .{ .destroy = destroy, .measure = measure, .paint = paint, .event = event };

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(CalButton));
    }

    fn measure(_: *Widget, _: *Ui, _: gfx.Size) gfx.Size {
        return .{ .w = DatePicker.button_w, .h = 24 };
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const t = ctx.theme;
        const c = ctx.canvas;
        const r = w.localBounds();
        const enabled = w.isEnabled();
        if (enabled and (w.flags.hovered or w.as(CalButton).picker.isOpen())) {
            c.fillRoundRect(r, t.radius, if (w.flags.pressed) t.subtle_pressed else t.subtle_hover);
        }
        const color = if (enabled) t.text_muted else t.text_disabled;
        const m = r.center();
        const page: gfx.Rect = .{ .x = m.x - 7, .y = m.y - 6, .w = 14, .h = 13 };
        c.strokeRoundRect(page, 2, color, 1.2);
        c.drawLine(.{ .x = page.x, .y = page.y + 4 }, .{ .x = page.right(), .y = page.y + 4 }, color, .{ .width = 1.2 });
        c.drawLine(.{ .x = m.x - 3.5, .y = page.y - 2 }, .{ .x = m.x - 3.5, .y = page.y + 1.5 }, color, .{ .width = 1.2, .cap = .round });
        c.drawLine(.{ .x = m.x + 3.5, .y = page.y - 2 }, .{ .x = m.x + 3.5, .y = page.y + 1.5 }, color, .{ .width = 1.2, .cap = .round });
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(CalButton);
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
