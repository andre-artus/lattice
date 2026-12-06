//! A text field: single-line (scrolls sideways) or multi-line (wraps, scrolls down).
//!
//! Selection with mouse (drag, double-click for words, Shift+click) and keyboard (arrows,
//! Ctrl for words, Home/End, Shift to extend); clipboard (Ctrl+C/X/V, Ctrl/Shift+Insert,
//! Shift+Delete); undo and redo (Ctrl+Z, Ctrl+Y, Ctrl+Shift+Z); input method composition
//! drawn inline at the caret with the candidate window placed beside it.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const TextEdit = @import("text_edit.zig").TextEdit;
const text_edit = @import("text_edit.zig");
const ScrollBar = @import("scrollbar.zig").ScrollBar;
const icon_mod = @import("icon.zig");
const Widget = core.Widget;
const Ui = core.Ui;

/// A text field. Create with `TextBox.create`; read it with `text()`.
pub const TextBox = struct {
    base: Widget,
    edit: TextEdit,
    placeholder: []u8,
    multiline: bool,
    wrap: bool,
    read_only: bool,
    rows: usize,
    on_change: core.Callback(*TextBox),
    on_submit: core.Callback(*TextBox),
    on_blur: core.Callback(*TextBox),
    /// Shows a dot per character; no copying, cutting or input method.
    password: bool,
    vbar: ?*ScrollBar = null,
    /// Room kept free on the right for a button drawn over the field (combo boxes).
    trailing: f32 = 0,
    /// An icon drawn before the text (a search or filter field).
    icon: ?icon_mod.Icon = null,
    /// A clear button (×) shows at the end while there is text.
    clearable: bool = false,
    clear_hot: bool = false,

    /// The text with the IME composition spliced in at the caret: what gets drawn.
    display: std.ArrayList(u8) = .empty,
    dirty: bool = true,
    cache: core.TextCache = .{},
    hint_cache: core.TextCache = .{},

    comp: std.ArrayList(u8) = .empty,
    composing: bool = false,
    comp_caret: usize = 0,
    comp_target: [2]usize = .{ 0, 0 },

    scroll: gfx.Point = .{},
    caret_on: bool = true,
    blink_timer: usize = 0,
    /// Up/Down keep aiming for this x (layout coordinates).
    goal_x: ?f32 = null,
    drag: Drag = .none,
    /// The word a double-click selected (word-wise dragging grows from it).
    drag_word: [2]usize = .{ 0, 0 },

    const Drag = enum { none, chars, words };

    pub const Options = struct {
        /// Initial text (copied).
        text: []const u8 = "",
        /// Shown in muted text while the field is empty.
        placeholder: []const u8 = "",
        /// Several lines: Enter inserts a line break, and the field scrolls vertically.
        multiline: bool = false,
        /// Multi-line only: wrap long lines (otherwise scroll sideways).
        wrap: bool = true,
        /// Multi-line only: height in lines when sized to content.
        rows: usize = 4,
        /// The text can be selected and copied but not changed.
        read_only: bool = false,
        /// In code points.
        max_length: ?usize = null,
        /// The user changed the text: typing, deleting, cut, paste, undo or redo.
        /// Not called by `setText`.
        on_change: core.Callback(*TextBox) = .none,
        /// Enter in a single-line field.
        on_submit: core.Callback(*TextBox) = .none,
        /// The field lost keyboard focus.
        on_blur: core.Callback(*TextBox) = .none,
        /// Single-line only: a password field (see `password`).
        password: bool = false,
        /// Disabled fields are greyed out, ignore input and are skipped by Tab.
        enabled: bool = true,
        /// Single-line only: an icon before the text (see `icons`), e.g. `icons.filter`.
        icon: ?icon_mod.Icon = null,
        /// Single-line only: a clear button (×) at the end while there is text. Clicking it
        /// empties the field as `clear` does.
        clearable: bool = false,
        layout: core.Layout = .{},
    };

    const vtable: core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .event = event,
        .describe = describe,
        .act = act,
    };

    const pad_x: f32 = 11;
    const pad_y: f32 = 6;

    /// Creates a text field (strings are copied). The caller owns it until it is added to a
    /// container.
    pub fn create(gpa: std.mem.Allocator, opts: Options) !*TextBox {
        const self = try gpa.create(TextBox);
        errdefer gpa.destroy(self);
        self.* = .{
            .base = .init(&vtable, gpa, opts.layout),
            .edit = .init(gpa, .{ .multiline = opts.multiline, .max_len = opts.max_length }),
            .placeholder = try gpa.dupe(u8, opts.placeholder),
            .multiline = opts.multiline,
            .wrap = opts.wrap,
            .read_only = opts.read_only,
            .rows = @max(1, opts.rows),
            .on_change = opts.on_change,
            .on_submit = opts.on_submit,
            .on_blur = opts.on_blur,
            .password = opts.password and !opts.multiline,
            .icon = if (opts.multiline) null else opts.icon,
            .clearable = opts.clearable and !opts.multiline,
        };
        errdefer gpa.free(self.placeholder);
        errdefer self.edit.deinit();
        try self.edit.setText(opts.text);
        if (opts.multiline) {
            const bar = try ScrollBar.create(gpa, .{ .on_scroll = .of(TextBox, self, onBar) });
            self.base.addChild(&bar.base) catch |e| {
                bar.base.destroy();
                return e;
            };
            self.vbar = bar;
        }
        self.edit.moveTo(0, false);
        self.base.flags.focusable = true;
        self.base.flags.text_input = !opts.read_only and !self.password;
        self.base.flags.enabled = opts.enabled;
        self.base.cursor = .ibeam;
        return self;
    }

    /// The field's tree node, for containers and the `Widget` methods.
    pub fn widget(self: *TextBox) *Widget {
        return &self.base;
    }

    /// The current text (UTF-8). The slice is valid until the next edit or `setText`.
    pub fn text(self: *const TextBox) []const u8 {
        return self.edit.text();
    }

    /// Replaces the text (no on_change; clears undo); the caret goes to the start.
    pub fn setText(self: *TextBox, s: []const u8) !void {
        try self.edit.setText(s);
        self.composing = false;
        self.comp.clearRetainingCapacity();
        self.comp_caret = 0;
        self.comp_target = .{ 0, 0 };
        self.edit.moveTo(0, false);
        self.scroll = .{};
        self.changed(false);
    }

    /// Empties the field as the user would: undoable, and runs on_change if there was text.
    pub fn clear(self: *TextBox) void {
        if (self.read_only or self.edit.text().len == 0) return;
        if (self.edit.replace(0, self.edit.text().len, "", .other) catch false) self.changed(true);
    }

    /// Replaces the placeholder text (copied).
    pub fn setPlaceholder(self: *TextBox, s: []const u8) !void {
        const owned = try self.base.gpa.dupe(u8, s);
        self.base.gpa.free(self.placeholder);
        self.placeholder = owned;
        self.hint_cache.drop();
        self.base.invalidate();
    }

    /// Makes the field read-only (selectable, not editable) or editable again.
    pub fn setReadOnly(self: *TextBox, ro: bool) void {
        self.read_only = ro;
        self.base.flags.text_input = !ro and !self.password;
        if (self.base.ui) |ui| if (ui.window) |win| if (self.base.flags.focused) win.setImeEnabled(self.base.flags.text_input);
        self.base.invalidate();
    }

    /// Selects all the text, with the caret at the end.
    pub fn selectAll(self: *TextBox) void {
        self.edit.selectAll();
        self.moved();
    }

    /// Selects bytes `anchor..caret` (the caret end is where typing continues).
    pub fn select(self: *TextBox, anchor: usize, caret: usize) void {
        self.edit.select(anchor, caret);
        self.moved();
    }

    // ------------------------------------------------------------ editing actions

    /// Copies the selection to the clipboard (does nothing in a password field).
    pub fn copy(self: *TextBox) void {
        if (self.password or !self.edit.hasSelection()) return;
        const ui = self.base.ui orelse return;
        ui.platform.setClipboardText(self.edit.selectedText()) catch {};
    }

    /// Copies the selection to the clipboard and deletes it; calls on_change. Does nothing
    /// when read-only or in a password field.
    pub fn cut(self: *TextBox) void {
        if (self.password or self.read_only or !self.edit.hasSelection()) return;
        self.copy();
        const did = self.edit.backspace(false) catch false;
        if (did) self.changed(true);
    }

    /// Replaces the selection with the clipboard text; calls on_change. A single-line field
    /// keeps only the first line.
    pub fn paste(self: *TextBox) void {
        if (self.read_only) return;
        const ui = self.base.ui orelse return;
        const s = (ui.platform.clipboardText(self.base.gpa) catch return) orelse return;
        defer self.base.gpa.free(s);
        const did = self.edit.paste(s) catch false;
        if (did) self.changed(true);
    }

    /// Undoes the last edit (Ctrl+Z); calls on_change if something changed.
    pub fn undo(self: *TextBox) void {
        if (self.read_only) return;
        if (self.edit.undo() catch false) self.changed(true);
    }

    /// Redoes the last undone edit (Ctrl+Y); calls on_change if something changed.
    pub fn redo(self: *TextBox) void {
        if (self.read_only) return;
        if (self.edit.redo() catch false) self.changed(true);
    }

    /// After an edit (`edited`: tell on_change) or a programmatic change.
    fn changed(self: *TextBox, edited: bool) void {
        self.dirty = true;
        self.goal_x = null;
        self.afterCaretMove();
        if (!self.password) self.base.a11yChanged(.value);
        if (edited) self.on_change.call(self);
    }

    /// After the selection moved (no text change).
    fn moved(self: *TextBox) void {
        self.goal_x = null;
        self.afterCaretMove();
    }

    fn afterCaretMove(self: *TextBox) void {
        self.restartBlink();
        if (self.base.ui) |ui| self.ensureCaretVisible(ui);
        self.base.invalidate();
    }

    fn restartBlink(self: *TextBox) void {
        self.caret_on = true;
        const ui = self.base.ui orelse return;
        if (self.blink_timer != 0) {
            ui.stopTimer(self.blink_timer);
            self.blink_timer = 0;
        }
        if (!self.base.flags.focused) return;
        if (ui.platform.caretBlinkMs()) |ms| self.blink_timer = ui.startTimer(&self.base, ms);
    }

    // ------------------------------------------------------------ layout helpers

    /// Where the composition is inserted (the caret; the selection was removed).
    fn compAt(self: *const TextBox) usize {
        return self.edit.caret;
    }

    const mask = "\u{25CF}";

    /// Text offset to display offset.
    fn toDisplay(self: *const TextBox, i: usize) usize {
        if (self.password) return mask.len * (std.unicode.utf8CountCodepoints(self.edit.text()[0..i]) catch i);
        if (self.composing and i >= self.compAt()) return i + self.comp.items.len;
        return i;
    }

    /// Display offset to text offset (inside the composition: its insertion point).
    fn fromDisplay(self: *const TextBox, i: usize) usize {
        if (self.password) {
            // The (i / mask.len)th code point's byte offset.
            const t = self.edit.text();
            var left = i / mask.len;
            var at: usize = 0;
            while (left > 0 and at < t.len) : (left -= 1) {
                at += std.unicode.utf8ByteSequenceLength(t[at]) catch 1;
            }
            return @min(at, t.len);
        }
        if (!self.composing) return i;
        const at = self.compAt();
        if (i <= at) return i;
        if (i < at + self.comp.items.len) return at;
        return i - self.comp.items.len;
    }

    fn displayCaret(self: *const TextBox) usize {
        if (self.composing) return self.compAt() + self.comp_caret;
        return self.toDisplay(self.edit.caret);
    }

    fn rebuildDisplay(self: *TextBox) void {
        self.display.clearRetainingCapacity();
        const t = self.edit.text();
        if (self.password) {
            const n = std.unicode.utf8CountCodepoints(t) catch t.len;
            for (0..n) |_| self.display.appendSlice(self.base.gpa, mask) catch {};
        } else if (!self.composing) {
            self.display.appendSlice(self.base.gpa, t) catch {};
        } else {
            const at = self.compAt();
            self.display.appendSlice(self.base.gpa, t[0..at]) catch {};
            self.display.appendSlice(self.base.gpa, self.comp.items) catch {};
            self.display.appendSlice(self.base.gpa, t[at..]) catch {};
        }
    }

    /// The text area in local coordinates.
    fn textArea(self: *const TextBox, ui: *const Ui) gfx.Rect {
        const b = self.base.localBounds();
        const bar: f32 = if (self.multiline) ui.theme.scrollbar_size - 4 else 0;
        const lead: f32 = if (self.icon != null) icon_w else 0;
        const clear_room: f32 = if (self.clearable) clear_w else 0;
        return .{ .x = pad_x + lead, .y = pad_y, .w = @max(0, b.w - 2 * pad_x - lead - bar - self.trailing - clear_room), .h = @max(0, b.h - 2 * pad_y) };
    }

    const icon_w: f32 = 24;
    const clear_w: f32 = 28;

    /// The clear button, when it shows (local coordinates).
    fn clearRect(self: *const TextBox) ?gfx.Rect {
        if (!self.clearable or self.read_only or !self.base.isEnabled() or self.edit.text().len == 0) return null;
        const b = self.base.localBounds();
        return .{ .x = b.w - self.trailing - clear_w - 4, .y = 4, .w = clear_w, .h = @max(0, b.h - 8) };
    }

    fn layoutFor(self: *TextBox, ui: *Ui) ?*gfx.TextLayout {
        if (self.dirty) {
            self.cache.drop();
            self.rebuildDisplay();
            self.dirty = false;
        }
        const opts: gfx.TextOptions = if (self.multiline and self.wrap)
            .{ .max_width = self.textArea(ui).w, .wrap = true }
        else
            .{};
        return self.cache.get(ui, self.display.items, ui.theme.body, opts);
    }

    fn lineHeight(self: *TextBox, ui: *Ui) f32 {
        if (self.layoutFor(ui)) |l| return l.caretRect(0).h;
        return ui.theme.body.size * 1.3;
    }

    /// The layout's origin in local coordinates.
    fn textOrigin(self: *TextBox, ui: *Ui) gfx.Point {
        const a = self.textArea(ui);
        if (self.multiline) return .{ .x = a.x - self.scroll.x, .y = a.y - self.scroll.y };
        const lh = self.lineHeight(ui);
        return .{ .x = a.x - self.scroll.x, .y = a.y + (a.h - lh) / 2 };
    }

    fn ensureCaretVisible(self: *TextBox, ui: *Ui) void {
        if (self.base.bounds.w <= 0) return; // not laid out yet
        const l = self.layoutFor(ui) orelse return;
        const a = self.textArea(ui);
        const cr = l.caretRect(self.displayCaret());
        const size = l.size();
        const wide = !self.multiline or !self.wrap;
        if (wide) {
            const margin: f32 = 2;
            if (cr.x - self.scroll.x > a.w - margin) self.scroll.x = cr.x - a.w + margin;
            if (cr.x - self.scroll.x < 0) self.scroll.x = cr.x;
            self.scroll.x = std.math.clamp(self.scroll.x, 0, @max(0, size.w + margin - a.w));
        } else self.scroll.x = 0;
        if (self.multiline) {
            if (cr.y + cr.h - self.scroll.y > a.h) self.scroll.y = cr.y + cr.h - a.h;
            if (cr.y - self.scroll.y < 0) self.scroll.y = cr.y;
            self.syncBar(ui, l);
        }
    }

    fn syncBar(self: *TextBox, ui: *Ui, l: *gfx.TextLayout) void {
        const bar = self.vbar orelse return;
        const a = self.textArea(ui);
        bar.setRange(l.size().h, a.h);
        self.scroll.y = std.math.clamp(self.scroll.y, 0, bar.maxValue());
        _ = bar.setValue(self.scroll.y);
    }

    fn onBar(self: *TextBox, bar: *ScrollBar) void {
        self.scroll.y = bar.value;
        self.base.invalidate();
    }

    /// The text offset under local point `p`.
    fn hitIndex(self: *TextBox, ui: *Ui, p: gfx.Point) usize {
        const l = self.layoutFor(ui) orelse return 0;
        const o = self.textOrigin(ui);
        const hit = l.hitTest(p.sub(o));
        const d = self.display.items;
        // Past the end of a line: stay on that line, before its line break.
        var i = hit.caretIndex(d);
        if (hit.index < d.len and d[hit.index] == '\n') i = hit.index;
        return self.fromDisplay(i);
    }

    // ------------------------------------------------------------ widget

    fn destroy(w: *Widget) void {
        const self = w.as(TextBox);
        const gpa = w.gpa;
        self.cache.drop();
        self.hint_cache.drop();
        self.display.deinit(gpa);
        self.comp.deinit(gpa);
        self.edit.deinit();
        gpa.free(self.placeholder);
        gpa.destroy(self);
    }

    fn measure(w: *Widget, ui: *Ui, available: gfx.Size) gfx.Size {
        const self = w.as(TextBox);
        if (self.vbar) |bar| _ = bar.base.measure(ui, available);
        const width = @min(available.w, 200);
        if (!self.multiline) return .{ .w = width, .h = ui.theme.control_height };
        var probe = gfx.TextLayout.init(ui.textSystem(), "Ag", ui.theme.body, .{}) catch return .{ .w = width, .h = 80 };
        defer probe.deinit();
        const lines: f32 = @floatFromInt(self.rows);
        return .{ .w = width, .h = lines * probe.size().h + 2 * pad_y };
    }

    fn arrange(w: *Widget, ui: *Ui, _: gfx.Rect) void {
        const self = w.as(TextBox);
        if (self.vbar) |bar| {
            const b = w.localBounds();
            const t = ui.theme.scrollbar_size;
            bar.base.arrange(ui, .{ .x = b.w - t - 1, .y = 2, .w = t, .h = b.h - 4 });
        }
        self.ensureCaretVisible(ui);
    }

    fn paint(w: *Widget, ctx: *core.PaintContext) void {
        const self = w.as(TextBox);
        const t = ctx.theme;
        const c = ctx.canvas;
        const ui = ctx.ui;
        const b = w.localBounds();
        const enabled = w.isEnabled();
        const focused = w.flags.focused and ui.window_focused;

        const bg = if (!enabled) t.control_bg_disabled else if (w.flags.focused) t.field_bg_focused else if (w.flags.hovered) t.control_bg_hover else t.control_bg;
        c.fillRoundRect(b, t.radius, bg);
        c.strokeRoundRect(b, t.radius, t.control_border, 1);
        // The bottom edge: accent and thicker while focused.
        const thick: f32 = if (w.flags.focused and enabled) 2 else 1;
        const edge = if (w.flags.focused and enabled) t.accent else if (enabled) t.control_border_strong else t.control_border;
        c.fillRect(.{ .x = t.radius / 2, .y = b.h - thick, .w = b.w - t.radius, .h = thick }, edge);

        if (self.icon) |ic| {
            ic.draw(ui, c, t.icon_size, .{ .x = pad_x - 4, .y = 0, .w = icon_w, .h = b.h }, if (enabled) t.text_muted else t.text_disabled);
        }
        if (self.clearRect()) |cr| {
            if (self.clear_hot) c.fillRoundRect(cr, t.radius, t.subtle_hover);
            icon_mod.icons.clear.draw(ui, c, t.icon_size, cr, t.text_muted);
        }

        const a = self.textArea(ui);
        c.pushClip(.{ .x = a.x - 2, .y = 1, .w = a.w + 4, .h = b.h - 2 });
        defer c.popClip();
        const o = self.textOrigin(ui);
        const l = self.layoutFor(ui);

        if (self.edit.text().len == 0 and !self.composing) {
            if (self.placeholder.len > 0) {
                if (self.hint_cache.get(ui, self.placeholder, t.body, .{})) |hint| {
                    c.drawText(hint, .{ .x = a.x, .y = o.y + self.scroll.y * @as(f32, if (self.multiline) 1 else 0) }, t.text_muted);
                }
            }
        } else if (l) |layout| {
            if (self.edit.hasSelection()) {
                var rects: [32]gfx.Rect = undefined;
                const n = layout.selectionRects(self.toDisplay(self.edit.selStart()), self.toDisplay(self.edit.selEnd()), &rects);
                const color = if (focused) t.selection else t.selection_inactive;
                for (rects[0..n]) |r| c.fillRect(.{ .x = o.x + r.x, .y = o.y + r.y, .w = @max(r.w, 4), .h = r.h }, color);
            }
            c.drawText(layout, o, if (enabled) t.text else t.text_disabled);
            if (self.composing) self.paintComposition(c, layout, o, t.text);
        }

        if (focused and self.caret_on) {
            const cr = if (l) |layout| layout.caretRect(self.displayCaret()) else gfx.Rect{ .h = t.body.size * 1.3 };
            const x = c.snap(o.x + cr.x);
            c.fillRect(.{ .x = x, .y = o.y + cr.y, .w = 1, .h = cr.h }, t.text);
        }
        if (w.flags.focused) {
            const cr = if (l) |layout| layout.caretRect(self.displayCaret()) else gfx.Rect{ .h = t.body.size * 1.3 };
            const abs = w.absoluteOrigin();
            ui.setImeCaret(.{ .x = abs.x + o.x + cr.x, .y = abs.y + o.y + cr.y, .w = 1, .h = cr.h });
        }
    }

    /// Underlines the composition: thin under all of it, thick under the clause being converted.
    fn paintComposition(self: *TextBox, c: *gfx.Canvas, l: *gfx.TextLayout, o: gfx.Point, color: gfx.Color) void {
        const at = self.compAt();
        var rects: [16]gfx.Rect = undefined;
        const n = l.selectionRects(at, at + self.comp.items.len, &rects);
        for (rects[0..n]) |r| {
            const y = o.y + r.y + r.h - 1.5;
            c.drawLine(.{ .x = o.x + r.x, .y = y }, .{ .x = o.x + r.x + r.w, .y = y }, color, .{ .width = 1 });
        }
        const t0 = self.comp_target[0];
        const t1 = self.comp_target[1];
        if (t1 > t0) {
            const m = l.selectionRects(at + t0, at + t1, &rects);
            for (rects[0..m]) |r| {
                const y = o.y + r.y + r.h - 1.5;
                c.drawLine(.{ .x = o.x + r.x, .y = y }, .{ .x = o.x + r.x + r.w, .y = y }, color, .{ .width = 2.5 });
            }
        }
    }

    fn event(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
        const self = w.as(TextBox);
        const ui = ctx.ui;
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .pointer_enter => w.invalidate(),
            .pointer_leave => {
                if (self.clear_hot) {
                    self.clear_hot = false;
                    w.cursor = .ibeam;
                    ui.updateCursor();
                }
                w.invalidate();
            },
            .pointer_down => |b| {
                if (b.button != .left or ctx.target != w) return;
                if (self.clearRect()) |cr| if (cr.contains(b.pos)) {
                    ctx.handle();
                    if (self.composing) if (ui.window) |win| win.finishIme();
                    self.clear();
                    self.clear_hot = false;
                    w.cursor = .ibeam;
                    ui.updateCursor();
                    return;
                };
                if (self.composing) if (ui.window) |win| win.finishIme();
                const i = self.hitIndex(ui, b.pos);
                if (b.clicks >= 2 and self.password) {
                    self.edit.selectAll();
                    self.drag = .none;
                } else if (b.clicks >= 2) {
                    self.edit.selectWordAt(i);
                    self.drag_word = .{ self.edit.selStart(), self.edit.selEnd() };
                    self.drag = .words;
                } else {
                    self.edit.moveTo(i, b.mods.shift);
                    self.drag = .chars;
                }
                ctx.capture(w);
                ctx.handle();
                self.moved();
            },
            .pointer_move => |m| if (self.drag == .none) {
                const hot = if (self.clearRect()) |cr| cr.contains(m.pos) else false;
                if (hot != self.clear_hot) {
                    self.clear_hot = hot;
                    w.cursor = if (hot) .arrow else .ibeam;
                    ui.updateCursor();
                    w.invalidate();
                }
            } else if (m.buttons.left) {
                const i = self.hitIndex(ui, m.pos);
                switch (self.drag) {
                    .chars => self.edit.moveTo(i, true),
                    .words => {
                        const r = text_edit.wordAt(self.edit.text(), i);
                        if (i < self.drag_word[0]) {
                            self.edit.select(self.drag_word[1], r[0]);
                        } else self.edit.select(self.drag_word[0], @max(r[1], self.drag_word[1]));
                    },
                    .none => {},
                }
                ctx.handle();
                self.moved();
            },
            .pointer_up => |b| if (b.button == .left and self.drag != .none) {
                self.drag = .none;
                ctx.handle();
            },
            .capture_lost => self.drag = .none,
            .wheel => |wh| if (self.vbar) |bar| {
                const before = bar.value;
                bar.scrollTo(bar.value - wh.delta.y * bar.step);
                if (bar.value != before) ctx.handle();
            },
            .focus_in => {
                // Tabbing into a single-line field selects its text, as Windows does.
                if (!self.multiline and ui.focus_visible) self.edit.selectAll();
                self.moved();
            },
            .focus_out => {
                if (self.blink_timer != 0) ui.stopTimer(self.blink_timer);
                self.blink_timer = 0;
                if (self.composing) {
                    self.composing = false;
                    self.dirty = true;
                }
                self.drag = .none;
                w.invalidate();
                self.on_blur.call(self);
            },
            .timer => |id| if (id == self.blink_timer) {
                self.caret_on = !self.caret_on;
                w.invalidate();
            },
            .key_down => |k| if (self.keyDown(ui, k)) ctx.handle(),
            .text => |cp| {
                if (self.read_only) return;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return;
                if (self.edit.insert(buf[0..n]) catch false) self.changed(true);
                ctx.handle();
            },
            .ime_composition => |comp| {
                self.setComposition(comp);
                ctx.handle();
            },
            .ime_end => {
                if (self.composing) {
                    self.composing = false;
                    self.changed(false);
                }
                ctx.handle();
            },
            else => {},
        }
    }

    fn setComposition(self: *TextBox, c: platform.ImeComposition) void {
        if (self.read_only) return;
        if (c.text.len == 0) {
            if (!self.composing) return;
            self.composing = false;
            self.comp.clearRetainingCapacity();
            self.changed(false);
            return;
        }
        var edited = false;
        if (!self.composing and self.edit.hasSelection()) {
            // Composing replaces the selection.
            edited = self.edit.backspace(false) catch false;
        }
        self.comp.clearRetainingCapacity();
        self.comp.appendSlice(self.base.gpa, c.text) catch return;
        self.composing = true;
        self.comp_caret = @min(c.caret, c.text.len);
        self.comp_target = .{ @min(c.target_start, c.text.len), @min(c.target_end, c.text.len) };
        self.changed(edited);
    }

    /// Returns whether the key was used.
    fn keyDown(self: *TextBox, ui: *Ui, k: platform.KeyEvent) bool {
        if (self.composing) return false; // the input method owns the keyboard
        const ctrl = k.mods.ctrl and !k.mods.alt;
        // Word jumps in a password field would give away where the spaces are.
        const word = ctrl and !self.password;
        const shift = k.mods.shift;
        if (k.mods.alt and !k.mods.ctrl) return false; // access keys, menus
        const e = &self.edit;
        switch (k.key) {
            .left => {
                e.moveLeft(shift, word);
                self.moved();
            },
            .right => {
                e.moveRight(shift, word);
                self.moved();
            },
            .up, .down => {
                if (!self.multiline) return false;
                self.lineMove(ui, if (k.key == .up) -1 else 1, shift);
            },
            .page_up, .page_down => {
                if (!self.multiline) return false;
                const lines = @max(1, @floor(self.textArea(ui).h / self.lineHeight(ui)) - 1);
                self.lineMove(ui, if (k.key == .page_up) -lines else lines, shift);
            },
            .home => {
                if (ctrl or !self.multiline) e.moveTo(0, shift) else e.moveTo(self.lineEdge(ui, false), shift);
                self.moved();
            },
            .end => {
                if (ctrl or !self.multiline) e.moveTo(e.text().len, shift) else e.moveTo(self.lineEdge(ui, true), shift);
                self.moved();
            },
            .backspace => if (!self.read_only) {
                if (e.backspace(word) catch false) self.changed(true);
            },
            .delete => {
                if (shift and !ctrl) {
                    self.cut();
                } else if (!self.read_only) {
                    if (e.deleteForward(word) catch false) self.changed(true);
                }
            },
            .insert => {
                if (ctrl and !shift) {
                    self.copy();
                } else if (shift and !ctrl) {
                    self.paste();
                } else return false;
            },
            .enter => {
                if (self.multiline and !ctrl) {
                    if (!self.read_only) if (e.insert("\n") catch false) self.changed(true);
                } else if (self.on_submit.isSet()) {
                    self.on_submit.call(self);
                } else return false;
            },
            .a, .c, .x, .v, .z, .y => {
                if (!ctrl) return false;
                switch (k.key) {
                    .a => {
                        e.selectAll();
                        self.moved();
                    },
                    .c => self.copy(),
                    .x => self.cut(),
                    .v => self.paste(),
                    .z => if (shift) self.redo() else self.undo(),
                    .y => self.redo(),
                    else => unreachable,
                }
            },
            else => return false,
        }
        return true;
    }

    /// Moves the caret `lines` visual lines up (negative) or down, keeping its x.
    fn lineMove(self: *TextBox, ui: *Ui, lines: f32, extend: bool) void {
        const l = self.layoutFor(ui) orelse return;
        const cr = l.caretRect(self.displayCaret());
        const x = self.goal_x orelse cr.x;
        const y = cr.y + cr.h / 2 + lines * cr.h;
        const d = self.display.items;
        var pos: usize = undefined;
        if (y < 0) {
            pos = 0;
        } else if (y >= l.size().h) {
            pos = d.len;
        } else {
            const hit = l.hitTest(.{ .x = x, .y = y });
            pos = hit.caretIndex(d);
            if (hit.index < d.len and d[hit.index] == '\n') pos = hit.index;
        }
        self.edit.moveTo(self.fromDisplay(pos), extend);
        self.afterCaretMove();
        self.goal_x = x;
    }

    /// The start (or end) of the caret's visual line.
    fn lineEdge(self: *TextBox, ui: *Ui, end: bool) usize {
        const l = self.layoutFor(ui) orelse return 0;
        const cr = l.caretRect(self.displayCaret());
        const hit = l.hitTest(.{ .x = if (end) 1e7 else -1e7, .y = cr.y + cr.h / 2 });
        const d = self.display.items;
        var pos = hit.caretIndex(d);
        if (hit.index < d.len and d[hit.index] == '\n') pos = hit.index;
        if (!end) pos = hit.index;
        return self.fromDisplay(pos);
    }

    fn describe(w: *Widget) core.a11y.Info {
        const self = w.as(TextBox);
        return .{
            .role = .text_box,
            .name = self.placeholder,
            .value = if (self.password) null else self.edit.text(),
            .password = self.password,
            .read_only = self.read_only,
        };
    }

    /// Assistive technology sets the text as typing would (undoable, runs on_change).
    fn act(w: *Widget, _: *Ui, a: core.a11y.Action) bool {
        const self = w.as(TextBox);
        switch (a) {
            .set_value => |s| {
                if (self.read_only) return false;
                self.edit.selectAll();
                const did = self.edit.paste(s) catch return false;
                if (did or s.len == 0) self.changed(true);
            },
            else => return false,
        }
        return true;
    }
};
