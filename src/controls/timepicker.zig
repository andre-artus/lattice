//! Picking a time of day: an editable drop-down of times at a fixed step (every 30 minutes
//! by default) that also takes any time typed in ("9", "930", "2:30 pm"; see
//! `datetime.parseTime`). Enter or leaving the field reads what was typed and writes it back
//! in the user's format. Down/Up step to the next or previous time on the list while it's
//! closed; Alt+Down, F4 or the chevron opens the list at the nearest time.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const datetime = @import("../datetime.zig");
const ComboBox = @import("combobox.zig").ComboBox;
const TextBox = @import("textbox.zig").TextBox;
const Widget = core.Widget;
const Ui = core.Ui;
const Time = datetime.Time;
const Locale = datetime.Locale;

pub const TimePicker = struct {
    base: Widget,
    combo: *ComboBox,
    value: ?Time,
    /// Minutes between the times on the list.
    step: u16,
    locale: ?Locale,
    on_change: core.Callback(*TimePicker),
    /// A time was chosen from the open list (after on_change, if it changed).
    on_pick: core.Callback(*TimePicker) = .none,
    /// The field lost keyboard focus (after reading what was typed).
    on_blur: core.Callback(*TimePicker) = .none,
    /// The list and the text were made before the locale was known (redone at arrange).
    stale: bool = true,
    custom_placeholder: bool,
    /// Ignore the combo box's on_change while we set its text.
    setting: bool = false,
    buf: [32]u8 = undefined,

    pub const Options = struct {
        /// The initial time (null: empty, showing the placeholder).
        value: ?Time = null,
        /// Minutes between the times on the list (1–720).
        step: u16 = 30,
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
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .combo = undefined,
            .value = opts.value,
            .step = std.math.clamp(opts.step, 1, 720),
            .locale = opts.locale,
            .on_change = opts.on_change,
            .custom_placeholder = opts.placeholder != null,
        };
        self.combo = try ComboBox.create(gpa, .{
            .editable = true,
            .placeholder = opts.placeholder orelse "",
            .max_rows = 8,
            .on_change = .of(TimePicker, self, onComboChange),
            .on_opened = .of(TimePicker, self, onOpened),
            .layout = .{},
        });
        self.combo.on_pick = .of(TimePicker, self, onPick);
        errdefer self.combo.base.destroy();
        const tb = self.combo.text_box.?;
        tb.on_submit = .of(TimePicker, self, onSubmit);
        tb.on_blur = .of(TimePicker, self, onBlur);
        try self.base.addChild(&self.combo.base);
        self.base.flags.enabled = opts.enabled;
        return self;
    }

    pub fn widget(self: *TimePicker) *Widget {
        return &self.base;
    }

    pub fn time(self: *const TimePicker) ?Time {
        return self.value;
    }

    /// Sets the time (null: empty) without calling on_change.
    pub fn setTime(self: *TimePicker, t: ?Time) void {
        self.value = t;
        self.showValue();
    }

    pub fn isOpen(self: *const TimePicker) bool {
        return self.combo.isOpen();
    }

    /// Changes the minutes between the times on the list (1–720).
    pub fn setStep(self: *TimePicker, minutes: u16) void {
        const s = std.math.clamp(minutes, 1, 720);
        if (s == self.step) return;
        self.step = s;
        self.stale = true;
        self.refresh();
    }

    /// Changes how times are written (null: the user's regional settings).
    pub fn setLocale(self: *TimePicker, l: ?Locale) void {
        self.locale = l;
        self.stale = true;
        self.refresh();
    }

    /// Builds the list and the text now if they wait on the locale (they're otherwise made
    /// at the next layout), so text set afterwards stays.
    pub fn prepare(self: *TimePicker) void {
        if (self.stale) self.refresh();
    }

    fn loc(self: *const TimePicker) Locale {
        if (self.locale) |l| return l;
        if (self.base.ui) |u| return u.platform.locale();
        return .iso;
    }

    fn itemCount(self: *const TimePicker) usize {
        return (24 * 60 + self.step - 1) / self.step;
    }

    /// The list item for `t`, if it's on the list.
    fn itemOf(self: *const TimePicker, t: Time) ?usize {
        return if (t.minutes() % self.step == 0) t.minutes() / self.step else null;
    }

    /// The list item nearest to `t`.
    fn nearestItem(self: *const TimePicker, t: Time) usize {
        const i = (t.minutes() + self.step / 2) / self.step;
        return @min(i, self.itemCount() - 1);
    }

    fn rebuildItems(self: *TimePicker) void {
        const gpa = self.base.gpa;
        const n = self.itemCount();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const items = a.alloc([]const u8, n) catch return;
        const l = self.loc();
        for (items, 0..) |*it, i| {
            var b: [32]u8 = undefined;
            it.* = a.dupe(u8, datetime.formatTime(Time.fromMinutes(@intCast(i * self.step)), l, &b)) catch return;
        }
        self.setting = true;
        defer self.setting = false;
        self.combo.setItems(items) catch {};
    }

    fn showValue(self: *TimePicker) void {
        self.setting = true;
        defer self.setting = false;
        const tb = self.combo.text_box.?;
        if (self.value) |v| {
            self.combo.setSelected(self.itemOf(v));
            tb.setText(datetime.formatTime(v, self.loc(), &self.buf)) catch {};
        } else {
            self.combo.setSelected(null);
        }
        self.base.invalidate();
        self.base.a11yChanged(.value);
    }

    fn change(self: *TimePicker, t: ?Time) void {
        const old = self.value;
        self.setTime(t);
        const same = if (old) |o| (if (t) |v| o.eql(v) else false) else t == null;
        if (!same) self.on_change.call(self);
    }

    /// Reads what was typed: a time becomes the value; empty clears it; anything else puts
    /// the old value back.
    pub fn commitText(self: *TimePicker) void {
        const t = std.mem.trim(u8, self.combo.text(), &std.ascii.whitespace);
        if (t.len == 0) return self.change(null);
        if (datetime.parseTime(t)) |v| return self.change(v);
        self.showValue();
    }

    fn onComboChange(self: *TimePicker, combo: *ComboBox) void {
        if (self.setting) return;
        // A pick from the list (or typing an item exactly) takes effect at once; other
        // typing waits for Enter or leaving the field.
        if (combo.selectedIndex()) |i| self.change(Time.fromMinutes(@intCast(i * self.step)));
    }

    fn onOpened(self: *TimePicker, combo: *ComboBox) void {
        const t = std.mem.trim(u8, combo.text(), &std.ascii.whitespace);
        const at = datetime.parseTime(t) orelse self.value orelse return;
        combo.list.centerOn(self.nearestItem(at));
    }

    fn onPick(self: *TimePicker, _: *ComboBox) void {
        self.on_pick.call(self);
    }

    fn onSubmit(self: *TimePicker, _: *TextBox) void {
        self.commitText();
        self.combo.text_box.?.selectAll();
    }

    fn onBlur(self: *TimePicker, _: *TextBox) void {
        self.combo.close();
        self.commitText();
        self.on_blur.call(self);
    }

    /// Down/Up while closed: the next or previous time on the list.
    fn stepTime(self: *TimePicker, later: bool) void {
        self.commitText();
        const base = self.value orelse {
            const now = if (self.base.ui) |u| u.platform.now().time else Time{ .hour = 0, .minute = 0 };
            return self.change(Time.fromMinutes(@as(i64, @intCast(self.nearestItem(now))) * self.step));
        };
        const m: i64 = base.minutes();
        const s: i64 = self.step;
        const next = if (later) @divFloor(m, s) * s + s else @divFloor(m + s - 1, s) * s - s;
        self.change(Time.fromMinutes(next));
        self.combo.text_box.?.selectAll();
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        w.gpa.destroy(w.as(TimePicker));
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(TimePicker);
        if (self.stale) self.refresh();
        return self.combo.base.measure(ui, available);
    }

    fn arrange(w: *Widget, ui: *Ui, r: gfx.Rect) void {
        const self = w.as(TimePicker);
        if (self.stale) self.refresh();
        self.combo.base.arrange(ui, r);
    }

    /// Builds the list and the text in the user's format, once the Ui (and locale) is known.
    fn refresh(self: *TimePicker) void {
        if (self.base.ui == null) return;
        self.stale = false;
        self.rebuildItems();
        self.showValue();
        if (!self.custom_placeholder) {
            const hint = if (self.loc().hour24) "hh:mm" else "h:mm am";
            self.combo.text_box.?.setPlaceholder(hint) catch {};
        }
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(TimePicker);
        if (ctx.phase != .tunnel) return;
        switch (e) {
            .key_down => |k| if (!self.combo.isOpen() and (k.key == .up or k.key == .down) and k.mods.only(.none)) {
                self.stepTime(k.key == .down);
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
            .value = self.combo.text(),
            .expand = if (self.isOpen()) .expanded else .collapsed,
        };
    }

    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        const self = w.as(TimePicker);
        switch (a) {
            .expand => self.combo.open(),
            .collapse => self.combo.close(),
            .set_value => |s| {
                self.combo.text_box.?.setText(s) catch return false;
                self.commitText();
            },
            else => return false,
        }
        return true;
    }
};
