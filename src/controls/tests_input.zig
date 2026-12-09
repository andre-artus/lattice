//! Headless tests for the milestone 3 controls: TextBox (typing, selection, clipboard, undo,
//! IME, caret blink), ScrollView, ListBox and ComboBox with its popup.
//!
//! Headless text: 0.5 em per code point, 1.25 em lines; body text is 7 DIPs per character.

const std = @import("std");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const gfx = @import("../gfx/root.zig");
const controls = @import("root.zig");
const Ui = core.Ui;
const Widget = core.Widget;
const TextBox = controls.TextBox;
const ListBox = controls.ListBox;
const ComboBox = controls.ComboBox;
const ScrollView = controls.ScrollView;
const Button = controls.Button;
const Stack = controls.Stack;

const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expect = std.testing.expect;

const Fixture = struct {
    platform: platform.Platform = undefined,
    ui: *Ui = undefined,

    fn init(self: *Fixture, w: f32, h: f32) !void {
        if (platform.backend != .headless) return error.SkipZigTest;
        try self.platform.init(gpa, std.testing.io, .{});
        errdefer self.platform.deinit();
        self.ui = try Ui.create(gpa, &self.platform, .{ .window = .{ .width = w, .height = h }, .theme_mode = .light });
    }
    fn deinit(self: *Fixture) void {
        self.ui.destroy();
        self.platform.deinit();
    }
    fn window(self: *Fixture) *platform.Window {
        return self.ui.window.?;
    }
    fn move(win: *platform.Window, x: f32, y: f32) void {
        win.inject(.{ .pointer_move = .{ .pos = .{ .x = x, .y = y }, .mods = .{}, .buttons = .{} } });
    }
    fn clickIn(win: *platform.Window, x: f32, y: f32, clicks: u8, mods: platform.Mods) void {
        move(win, x, y);
        win.inject(.{ .pointer_down = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = mods, .clicks = clicks } });
        win.inject(.{ .pointer_up = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = mods } });
    }
    fn click(self: *Fixture, x: f32, y: f32) void {
        clickIn(self.window(), x, y, 1, .{});
    }
    fn press(self: *Fixture, key: platform.Key, mods: platform.Mods) void {
        self.window().inject(.{ .key_down = .{ .key = key, .mods = mods } });
        self.window().inject(.{ .key_up = .{ .key = key, .mods = mods } });
    }
    fn typeText(self: *Fixture, s: []const u8) void {
        var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
        while (it.nextCodepoint()) |cp| self.window().inject(.{ .text = cp });
    }
    /// Paths (icons) painted wholly inside `r`.
    fn pathsIn(self: *Fixture, r: gfx.Rect) usize {
        self.window().paint() catch return 0;
        var n: usize = 0;
        for (self.window().last_frame.items) |cmd| {
            const b = switch (cmd) {
                .fill_path => |p| p.bounds,
                .stroke_path => |p| p.bounds,
                else => continue,
            };
            if (b.x >= r.x and b.y >= r.y and b.right() <= r.right() and b.bottom() <= r.bottom()) n += 1;
        }
        return n;
    }
    fn paintHas(self: *Fixture, s: []const u8) bool {
        self.window().paint() catch return false;
        for (self.window().last_frame.items) |cmd| {
            if (cmd == .text and std.mem.eql(u8, cmd.text.text, s)) return true;
        }
        return false;
    }
};

const Log = struct {
    changes: u32 = 0,
    submits: u32 = 0,
    selects: u32 = 0,
    activates: u32 = 0,
    fn onChange(self: *Log, _: *TextBox) void {
        self.changes += 1;
    }
    fn onSubmit(self: *Log, _: *TextBox) void {
        self.submits += 1;
    }
    fn onSelect(self: *Log, _: *ListBox) void {
        self.selects += 1;
    }
    fn onActivate(self: *Log, _: *ListBox) void {
        self.activates += 1;
    }
    fn onCombo(self: *Log, _: *ComboBox) void {
        self.changes += 1;
    }
};

test "text box: typing, word selection, clipboard, undo, submit" {
    var f: Fixture = .{};
    try f.init(400, 200);
    defer f.deinit();
    var log: Log = .{};
    const tb = try TextBox.create(gpa, .{ .placeholder = "Name", .on_change = .of(Log, &log, Log.onChange), .on_submit = .of(Log, &log, Log.onSubmit) });
    const other = try Button.create(gpa, .{ .text = "Other" });
    const stack = try Stack.create(gpa, .{ .layout = .{ .padding = .all(10) }, .children = &.{ tb.widget(), other.widget() } });
    f.ui.setRoot(stack.widget());
    try expect(f.paintHas("Name")); // placeholder while empty
    try expect(!f.window().ime_enabled);

    f.click(50, 20);
    try expect(tb.base.flags.focused);
    try expect(f.window().ime_enabled); // a text field has focus
    f.typeText("hello world");
    try expectEqualStrings("hello world", tb.text());
    try expectEqual(11, log.changes);
    try expect(f.paintHas("hello world"));

    f.press(.left, .{ .ctrl = true, .shift = true });
    try expectEqualStrings("world", tb.edit.selectedText());
    f.press(.c, .{ .ctrl = true });
    f.press(.end, .{});
    f.press(.v, .{ .ctrl = true });
    try expectEqualStrings("hello worldworld", tb.text());
    f.press(.z, .{ .ctrl = true });
    try expectEqualStrings("hello world", tb.text());
    f.press(.a, .{ .ctrl = true });
    f.press(.x, .{ .ctrl = true });
    try expectEqualStrings("", tb.text());
    const clip = (try f.platform.clipboardText(gpa)).?;
    defer gpa.free(clip);
    try expectEqualStrings("hello world", clip);
    f.press(.z, .{ .ctrl = true });
    try expectEqualStrings("hello world", tb.text());
    f.press(.y, .{ .ctrl = true });
    try expectEqualStrings("", tb.text());
    f.press(.z, .{ .ctrl = true });

    f.press(.enter, .{});
    try expectEqual(1, log.submits);
    f.press(.c, .{}); // a plain letter key isn't a shortcut (its text event types it)
    try expectEqualStrings("hello world", tb.text());

    // Caret blink runs while focused; Tab moves on and stops it.
    try expectEqual(1, f.window().timers.items.len);
    f.window().inject(.{ .timer = f.window().timers.items[0] });
    try expect(!tb.caret_on);
    f.press(.tab, .{});
    try expect(f.ui.focused == &other.base);
    try expectEqual(0, f.window().timers.items.len);
    try expect(!f.window().ime_enabled);
    // Tabbing back selects everything.
    f.press(.tab, .{ .shift = true });
    try expectEqualStrings("hello world", tb.edit.selectedText());
}

test "text box: mouse placement, Shift+click, double-click word, drag" {
    var f: Fixture = .{};
    try f.init(400, 200);
    defer f.deinit();
    const tb = try TextBox.create(gpa, .{ .text = "alpha beta gamma" });
    f.ui.setRoot(tb.widget()); // fills the window; text starts at x = 11
    const x0: f32 = 11;
    const y: f32 = 16;
    const win = f.window();
    Fixture.clickIn(win, x0 + 7 * 6 + 1, y, 1, .{}); // inside "beta", left half of 'b'
    try expectEqual(6, tb.edit.caret);
    Fixture.clickIn(win, x0 + 7 * 10, y, 1, .{ .shift = true });
    try expectEqualStrings("beta", tb.edit.selectedText());
    Fixture.clickIn(win, x0 + 7 * 12, y, 2, .{});
    try expectEqualStrings("gamma", tb.edit.selectedText());

    // Drag from the start of "alpha" to inside "beta".
    Fixture.move(win, x0 + 1, y);
    win.inject(.{ .pointer_down = .{ .pos = .{ .x = x0 + 1, .y = y }, .button = .left, .mods = .{} } });
    win.inject(.{ .pointer_move = .{ .pos = .{ .x = x0 + 7 * 8, .y = y }, .mods = .{}, .buttons = .{ .left = true } } });
    win.inject(.{ .pointer_up = .{ .pos = .{ .x = x0 + 7 * 8, .y = y }, .button = .left, .mods = .{} } });
    try expectEqualStrings("alpha be", tb.edit.selectedText());
}

test "text box: inline IME composition, then commit" {
    var f: Fixture = .{};
    try f.init(400, 200);
    defer f.deinit();
    var log: Log = .{};
    const tb = try TextBox.create(gpa, .{ .text = "ab", .on_change = .of(Log, &log, Log.onChange) });
    f.ui.setRoot(tb.widget());
    f.ui.setFocus(tb.widget());
    tb.select(1, 1);
    const win = f.window();
    win.inject(.{ .ime_composition = .{ .text = "にほ", .caret = 6, .target_start = 0, .target_end = 6 } });
    try expectEqualStrings("ab", tb.text()); // not part of the text yet
    try expect(f.paintHas("aにほb"));
    try expectEqual(0, log.changes);
    // Keys belong to the IME while composing.
    f.press(.backspace, .{});
    try expectEqualStrings("ab", tb.text());
    // The IME was told where the caret is: after "aにほ" (3 code points * 7).
    try expectEqual(@as(f32, 11 + 21), win.ime_caret.x);

    win.inject(.{ .text = 'に' });
    win.inject(.{ .text = 'ほ' });
    win.inject(.{ .ime_composition = .{ .text = "", .caret = 0 } });
    win.inject(.ime_end);
    try expectEqualStrings("aにほb", tb.text());
    try expect(f.paintHas("aにほb"));
    try expectEqual(2, log.changes);

    // A composition replaces the selection; moving focus commits it first.
    tb.selectAll();
    win.inject(.{ .ime_composition = .{ .text = "x", .caret = 1 } });
    try expectEqualStrings("", tb.text());
    const before = win.ime_finished;
    f.ui.setFocus(null);
    try expectEqual(before + 1, win.ime_finished);
    try expect(!tb.composing);
}

test "text box: multi-line editing and line movement" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    const tb = try TextBox.create(gpa, .{ .multiline = true, .rows = 3 });
    f.ui.setRoot(tb.widget());
    f.ui.setFocus(tb.widget());
    f.typeText("one");
    f.press(.enter, .{});
    f.typeText("second");
    try expectEqualStrings("one\nsecond", tb.text());
    f.press(.up, .{}); // from column 6 to the end of "one"
    try expectEqual(3, tb.edit.caret);
    f.press(.down, .{}); // back to column 6: the goal column is kept
    try expectEqual(10, tb.edit.caret);
    f.press(.home, .{});
    try expectEqual(4, tb.edit.caret);
    f.press(.up, .{ .shift = true });
    try expectEqualStrings("one\n", tb.edit.selectedText());
    f.press(.end, .{ .ctrl = true });
    try expectEqual(tb.text().len, tb.edit.caret);
}

test "scroll view: wheel, clamping, focus scrolls into view" {
    var f: Fixture = .{};
    try f.init(300, 200);
    defer f.deinit();
    var buttons: [20]*Widget = undefined;
    for (&buttons, 0..) |*b, i| {
        var buf: [16]u8 = undefined;
        b.* = (try Button.create(gpa, .{ .text = try std.fmt.bufPrint(&buf, "Item {d}", .{i}) })).widget();
    }
    const content = try Stack.create(gpa, .{ .spacing = 8, .children = &buttons });
    const sv = try ScrollView.create(gpa, .{ .content = content.widget() });
    f.ui.setRoot(sv.widget());
    f.ui.layoutIfNeeded();
    // 20 * 32 + 19 * 8 = 792 tall, 200 visible.
    try expectEqual(@as(f32, 792), sv.extent.h);
    try expect(sv.vbar.needed());

    f.window().inject(.{ .wheel = .{ .pos = .{ .x = 50, .y = 50 }, .delta = .{ .y = -1 }, .mods = .{} } });
    try expectEqual(@as(f32, 48), sv.offset.y);
    try expectEqual(@as(f32, -48), content.base.bounds.y);
    // The button now under y = 50 is the second one (40..72 in content coordinates).
    try expect(f.ui.hitTest(.{ .x = 20, .y = 50 }) == buttons[2] or f.ui.hitTest(.{ .x = 20, .y = 50 }) == buttons[1]);
    for (0..30) |_| f.window().inject(.{ .wheel = .{ .pos = .{ .x = 50, .y = 50 }, .delta = .{ .y = -1 }, .mods = .{} } });
    try expectEqual(@as(f32, 592), sv.offset.y); // clamped at the end

    // Focusing the first button scrolls back to it.
    f.ui.setFocus(buttons[0]);
    try expectEqual(@as(f32, 0), sv.offset.y);
    f.ui.setFocus(buttons[10]); // 400..432: scrolled just enough
    try expectEqual(@as(f32, 232), sv.offset.y);
}

test "list box: virtualized painting, selection, keyboard, type-ahead" {
    var f: Fixture = .{};
    try f.init(300, 300);
    defer f.deinit();
    var log: Log = .{};
    var items: [1000][]const u8 = undefined;
    var storage: [1000][12]u8 = undefined;
    for (&items, &storage, 0..) |*it, *st, i| it.* = try std.fmt.bufPrint(st, "row {d}", .{i});
    items[500] = "Zebra";
    const list = try ListBox.create(gpa, .{
        .items = &items,
        .on_select = .of(Log, &log, Log.onSelect),
        .on_activate = .of(Log, &log, Log.onActivate),
        .layout = .{ .height = 168 }, // 5 rows of 32 + 2 * 4 padding
    });
    f.ui.setRoot(list.widget());
    try f.window().paint();
    var texts: usize = 0;
    for (f.window().last_frame.items) |cmd| if (cmd == .text) {
        texts += 1;
    };
    try expect(texts >= 5 and texts <= 7);

    try expectEqual(@as(?usize, 1), list.itemAt(.{ .x = 50, .y = 4 + 32 + 10 }));
    try expectEqual(@as(?usize, null), list.itemAt(.{ .x = 50, .y = 1 })); // padding
    f.click(50, 4 + 32 * 2 + 10); // row 2
    try expectEqual(2, list.selectedIndex().?);
    try expect(list.base.flags.focused);
    try expectEqual(1, log.selects);
    f.press(.down, .{});
    try expectEqual(3, list.selectedIndex().?);
    f.press(.end, .{});
    try expectEqual(999, list.selectedIndex().?);
    try expectEqual(@as(f32, 1000 * 32 - 160), list.offset); // scrolled to the end
    f.press(.enter, .{});
    try expectEqual(1, log.activates);
    f.typeText("z");
    try expectEqual(500, list.selectedIndex().?);
    f.press(.home, .{});
    try expectEqual(@as(f32, 0), list.offset);
    try expectEqual(1, list.selectedCount());
}

test "list box: multiple selection with Shift and Ctrl" {
    var f: Fixture = .{};
    try f.init(300, 400);
    defer f.deinit();
    const list = try ListBox.create(gpa, .{ .items = &.{ "a", "b", "c", "d", "e" }, .multiple = true });
    f.ui.setRoot(list.widget());
    const win = f.window();
    Fixture.clickIn(win, 50, 4 + 16, 1, .{}); // a
    Fixture.clickIn(win, 50, 4 + 32 * 2 + 16, 1, .{ .shift = true }); // a..c
    try expectEqual(3, list.selectedCount());
    Fixture.clickIn(win, 50, 4 + 32 * 4 + 16, 1, .{ .ctrl = true }); // + e
    try expectEqual(4, list.selectedCount());
    Fixture.clickIn(win, 50, 4 + 32 + 16, 1, .{ .ctrl = true }); // - b
    try expect(!list.isSelected(1) and list.isSelected(4));
    f.press(.a, .{ .ctrl = true });
    try expectEqual(5, list.selectedCount());
    f.press(.up, .{});
    try expectEqual(1, list.selectedCount());
}

test "combo box: open, pick with keys and clicks, light dismiss" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var log: Log = .{};
    const combo = try ComboBox.create(gpa, .{
        .items = &.{ "Red", "Green", "Blue" },
        .placeholder = "Colour",
        .on_change = .of(Log, &log, Log.onCombo),
    });
    const other = try Button.create(gpa, .{ .text = "Other" });
    const stack = try Stack.create(gpa, .{ .spacing = 10, .children = &.{ combo.widget(), other.widget() } });
    f.ui.setRoot(stack.widget());
    try expect(f.paintHas("Colour"));

    f.click(20, 10);
    try expect(combo.isOpen());
    try expectEqual(2, f.platform.windows.items.len);
    const pop = combo.popup.popupUi().?.window.?;
    try expect(pop.visible and pop.kind == .popup);
    try expectEqual(@as(f32, 32), pop.popup_anchor.h); // anchored to the combo box
    try expectEqual(@as(f32, 3 * 32 + 8), pop.size.h);
    // Popups draw their own shade (no CS_DROPSHADOW); the main window doesn't.
    const shade = f.ui.theme.popup_shadow;
    try pop.paint();
    var shaded = false;
    for (pop.last_frame.items) |cmd| {
        if (cmd == .fill_rect and std.meta.eql(cmd.fill_rect.color, shade)) shaded = true;
    }
    try expect(shaded);
    try f.ui.window.?.paint();
    for (f.ui.window.?.last_frame.items) |cmd| {
        try expect(!(cmd == .fill_rect and std.meta.eql(cmd.fill_rect.color, shade)));
    }

    // Keys go to the combo box (its window has focus) and move the list's highlight.
    f.press(.down, .{});
    f.press(.down, .{});
    try expectEqual(null, combo.selectedIndex()); // not picked yet
    f.press(.enter, .{});
    try expect(!combo.isOpen() and !pop.visible);
    try expectEqual(1, combo.selectedIndex().?);
    try expectEqual(1, log.changes);
    try expect(f.paintHas("Green"));

    // Esc closes without picking.
    f.press(.down, .{ .alt = true });
    try expect(combo.isOpen());
    f.press(.down, .{});
    f.press(.escape, .{});
    try expect(!combo.isOpen());
    try expectEqual(1, combo.selectedIndex().?);

    // Clicking a row in the popup window picks it.
    f.press(.f4, .{});
    Fixture.clickIn(pop, 30, 4 + 32 * 2 + 16, 1, .{});
    try expectEqual(2, combo.selectedIndex().?);
    try expect(!combo.isOpen());
    try expectEqual(2, log.changes);

    // Clicking elsewhere in the window dismisses; so does the window losing focus.
    f.press(.space, .{});
    try expect(combo.isOpen());
    const ob = other.base.absoluteBounds();
    f.click(ob.x + 5, ob.y + 5);
    try expect(!combo.isOpen());
    f.ui.setFocus(combo.widget());
    f.press(.space, .{});
    f.window().inject(.{ .focus_changed = false });
    try expect(!combo.isOpen());

    // Closed: arrows and typing change the selection directly.
    f.window().inject(.{ .focus_changed = true });
    f.press(.up, .{});
    try expectEqual(1, combo.selectedIndex().?);
    f.typeText("r");
    try expectEqual(0, combo.selectedIndex().?);
    try expectEqual(4, log.changes);
}

test "combo box: editable, typed text matches items" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var log: Log = .{};
    const combo = try ComboBox.create(gpa, .{
        .items = &.{ "Apple", "Apricot", "Banana" },
        .editable = true,
        .on_change = .of(Log, &log, Log.onCombo),
        .layout = .{ .width = 200, .align_x = .start, .align_y = .start },
    });
    f.ui.setRoot(combo.widget());
    const tb = combo.text_box.?;
    f.click(20, 10);
    try expect(f.ui.focused == &tb.base);
    f.typeText("apr");
    try expectEqual(null, combo.selectedIndex());
    f.press(.down, .{ .alt = true });
    try expect(combo.isOpen());
    try expectEqual(1, combo.list.current.?); // the first item starting with "apr"
    f.press(.enter, .{});
    try expectEqualStrings("Apricot", combo.text());
    try expectEqual(1, combo.selectedIndex().?);
    f.press(.a, .{ .ctrl = true });
    f.typeText("banana");
    try expectEqual(2, combo.selectedIndex().?); // exact match, any case
    // The chevron toggles the list.
    f.click(200 - 14, 16);
    try expect(combo.isOpen());
    f.click(200 - 14, 16);
    try expect(!combo.isOpen());
}

test "icons: a text box's icon and clear button, an icon-only button, tree node icons" {
    var f: Fixture = .{};
    try f.init(400, 200);
    defer f.deinit();
    var log: Log = .{};
    const tb = try TextBox.create(gpa, .{ .text = "logo", .icon = controls.icons.filter, .clearable = true, .on_change = .of(Log, &log, Log.onChange) });
    f.ui.setRoot(tb.widget()); // fills the window
    // The filter icon at the left, the clear button's × at the right.
    try expect(f.pathsIn(.{ .x = 0, .y = 0, .w = 36, .h = 200 }) > 0);
    try expect(f.pathsIn(.{ .x = 360, .y = 0, .w = 40, .h = 200 }) > 0);
    // The text starts after the icon: x = 11 + 24.
    f.click(35 + 7 * 2 + 1, 100);
    try expectEqual(2, tb.edit.caret);
    // The clear button sits at the right end; it empties the field, undoably.
    f.click(380, 100);
    try expectEqualStrings("", tb.text());
    try expectEqual(1, log.changes);
    try expectEqual(0, f.pathsIn(.{ .x = 360, .y = 0, .w = 40, .h = 200 }));
    tb.undo();
    try expectEqualStrings("logo", tb.text());
    tb.clear();
    try expectEqualStrings("", tb.text());

    const b = try Button.create(gpa, .{ .icon = controls.icons.up });
    try b.widget().setTooltip("Up one level");
    f.ui.setRoot(b.widget());
    const size = b.widget().measure(f.ui, .{ .w = 400, .h = 200 });
    try expectEqual(f.ui.theme.control_height, size.w);
    try expectEqualStrings("Up one level", b.widget().vtable.describe(b.widget()).name);

    const tree = try controls.TreeView.create(gpa, .{});
    f.ui.setRoot(tree.widget());
    const n = try tree.add(null, "images");
    n.icon = controls.icons.folder;
    n.icon_open = controls.icons.folder_open;
    _ = try tree.add(n, "sub");
    const all: gfx.Rect = .{ .w = 400, .h = 200 };
    try expect(controls.Icon.eql(controls.icons.folder, n.currentIcon()));
    // At 16 px the closed folder is one outline (its detail line is for larger sizes).
    try expectEqual(1, f.pathsIn(all));
    n.expanded = true;
    try expect(controls.Icon.eql(controls.icons.folder_open, n.currentIcon()));
    try expectEqual(2, f.pathsIn(all));
}

test "list box and combo box: scroll_mode .center keeps selection centered" {
    var f: Fixture = .{};
    // 328 tall - 2*4 pad_y = 320 view height (10 rows of 32 -> half = 144).
    try f.init(300, 328);
    defer f.deinit();
    var names: [30][]const u8 = undefined;
    var bufs: [30][8]u8 = undefined;
    for (0..30) |i| names[i] = std.fmt.bufPrint(&bufs[i], "Item {d}", .{i}) catch unreachable;

    const lb = try ListBox.create(gpa, .{ .items = &names, .selected = 0, .scroll_mode = .center });
    f.ui.setRoot(lb.widget());
    f.ui.setFocus(lb.widget());
    f.ui.layoutIfNeeded();
    try expectEqual(@as(f32, 0), lb.offset);

    // Rows 1..4 walk down without scrolling; row 5 starts sticking at the center (16).
    for (0..4) |_| f.press(.down, .{});
    try expectEqual(@as(?usize, 4), lb.current);
    try expectEqual(@as(f32, 0), lb.offset);
    f.press(.down, .{});
    try expectEqual(@as(?usize, 5), lb.current);
    try expectEqual(@as(f32, 16), lb.offset);
    f.press(.down, .{});
    try expectEqual(@as(?usize, 6), lb.current);
    try expectEqual(@as(f32, 48), lb.offset);

    // Clicking visible row 9 near the bottom keeps the viewport steady.
    f.click(50, 4 + 9 * 32 - 48 + 16);
    try expectEqual(@as(?usize, 9), lb.current);
    try expectEqual(@as(f32, 48), lb.offset);

    // Up walks back toward the middle without scrolling down, then sticks at row 5.
    for (0..3) |_| f.press(.up, .{});
    try expectEqual(@as(?usize, 6), lb.current);
    try expectEqual(@as(f32, 48), lb.offset);
    f.press(.up, .{});
    try expectEqual(@as(?usize, 5), lb.current);
    try expectEqual(@as(f32, 16), lb.offset);

    // End and Home clamp cleanly to bottom and top.
    f.press(.end, .{});
    try expectEqual(@as(?usize, 29), lb.current);
    try expectEqual(@as(f32, 30 * 32 - 320), lb.offset);
    f.press(.home, .{});
    try expectEqual(@as(?usize, 0), lb.current);
    try expectEqual(@as(f32, 0), lb.offset);

    // ComboBox drop-down with .scroll_mode = .center centers on open and follows arrows.
    const combo = try ComboBox.create(gpa, .{
        .items = &names,
        .selected = 15,
        .max_rows = 8,
        .scroll_mode = .center,
        .layout = .{ .width = 200, .align_x = .start, .align_y = .start },
    });
    f.ui.setRoot(combo.widget());
    f.ui.setFocus(combo.widget());
    f.ui.layoutIfNeeded();
    combo.open();
    combo.popup.popupUi().?.layoutIfNeeded();
    // 8 visible rows of 32 -> view = 256, half = 112; row 15 centered at 15*32 - 112 = 368.
    try expectEqual(@as(f32, 368), combo.list.offset);
    f.press(.down, .{});
    try expectEqual(@as(?usize, 16), combo.list.current);
    try expectEqual(@as(f32, 400), combo.list.offset);
    f.press(.up, .{});
    try expectEqual(@as(?usize, 15), combo.list.current);
    try expectEqual(@as(f32, 368), combo.list.offset);
}

test "cached measure widths invalidate on item, locale, and font changes" {
    var f: Fixture = .{};
    try f.init(600, 400);
    defer f.deinit();

    // ComboBox: setItems and theme.body changes recompute width.
    const cb = try ComboBox.create(gpa, .{ .items = &.{"A"} });
    f.ui.setRoot(cb.widget());
    const w0 = cb.widget().measure(f.ui, .{ .w = 600, .h = 400 }).w;
    try cb.setItems(&.{"A much wider combo box item label"});
    const w1 = cb.widget().measure(f.ui, .{ .w = 600, .h = 400 }).w;
    try expect(w1 > w0);
    f.ui.theme.body.size *= 2;
    const w2 = cb.widget().measure(f.ui, .{ .w = 600, .h = 400 }).w;
    try expect(w2 > w1);
    f.ui.theme.body.size /= 2;

    // ListBox: setItems and Source mutations with itemsChanged recompute width.
    const lb = try ListBox.create(gpa, .{ .items = &.{"x"} });
    f.ui.setRoot(lb.widget());
    const lw0 = lb.widget().measure(f.ui, .{ .w = 600, .h = 400 }).w;
    try lb.setItems(&.{"A much wider list box item label"});
    const lw1 = lb.widget().measure(f.ui, .{ .w = 600, .h = 400 }).w;
    try expect(lw1 > lw0);

    // DatePicker: theme.body size change recomputes sample width.
    const dp = try controls.DatePicker.create(gpa, .{});
    f.ui.setRoot(dp.widget());
    const dw0 = dp.widget().measure(f.ui, .{ .w = 600, .h = 400 }).w;
    f.ui.theme.body.size *= 3;
    const dw1 = dp.widget().measure(f.ui, .{ .w = 600, .h = 400 }).w;
    try expect(dw1 > dw0);
}
