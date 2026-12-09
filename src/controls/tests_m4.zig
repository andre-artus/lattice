//! Headless tests for the milestone 4 controls: radio groups, toggle, slider, number and
//! password boxes, tabs, splitter, tree view, tooltips, menus (bar, shortcuts, context),
//! dialogs and posted work.
//!
//! Headless text: 0.5 em per code point, 1.25 em lines; body text is 7 DIPs per character.

const std = @import("std");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const gfx = @import("../gfx/root.zig");
const controls = @import("root.zig");
const Ui = core.Ui;
const Widget = core.Widget;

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
    fn move(self: *Fixture, x: f32, y: f32) void {
        self.window().inject(.{ .pointer_move = .{ .pos = .{ .x = x, .y = y }, .mods = .{}, .buttons = .{} } });
    }
    fn clickButton(self: *Fixture, x: f32, y: f32, button: platform.MouseButton) void {
        self.move(x, y);
        self.window().inject(.{ .pointer_down = .{ .pos = .{ .x = x, .y = y }, .button = button, .mods = .{} } });
        self.window().inject(.{ .pointer_up = .{ .pos = .{ .x = x, .y = y }, .button = button, .mods = .{} } });
    }
    fn click(self: *Fixture, x: f32, y: f32) void {
        self.clickButton(x, y, .left);
    }
    fn dblClick(self: *Fixture, x: f32, y: f32) void {
        self.click(x, y);
        self.window().inject(.{ .pointer_down = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = .{}, .clicks = 2 } });
        self.window().inject(.{ .pointer_up = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = .{} } });
    }
    fn keyDown(self: *Fixture, key: platform.Key, mods: platform.Mods) void {
        self.window().inject(.{ .key_down = .{ .key = key, .mods = mods } });
    }
    fn keyUp(self: *Fixture, key: platform.Key, mods: platform.Mods) void {
        self.window().inject(.{ .key_up = .{ .key = key, .mods = mods } });
    }
    fn press(self: *Fixture, key: platform.Key, mods: platform.Mods) void {
        self.keyDown(key, mods);
        self.keyUp(key, mods);
    }
    fn typeText(self: *Fixture, s: []const u8) void {
        for (s) |ch| self.window().inject(.{ .text = ch });
    }
    fn layout(self: *Fixture) void {
        self.ui.layoutIfNeeded();
    }
    fn center(w: *Widget) [2]f32 {
        const b = w.absoluteBounds();
        return .{ b.x + b.w / 2, b.y + b.h / 2 };
    }
    fn clickOn(self: *Fixture, w: *Widget) void {
        self.layout();
        const c = center(w);
        self.click(c[0], c[1]);
    }
};

const Count = struct {
    n: u32 = 0,
    fn radio(self: *Count, _: *controls.RadioButton) void {
        self.n += 1;
    }
    fn item(self: *Count, _: *controls.MenuItem) void {
        self.n += 1;
    }
    fn tree(self: *Count, _: *controls.TreeView) void {
        self.n += 1;
    }
    fn number(self: *Count, _: *controls.NumberBox) void {
        self.n += 1;
    }
    fn posted(self: *Count, _: *Ui) void {
        self.n += 1;
    }
};

test "radio group: one checked, arrows move, only the checked one is a Tab stop" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var count: Count = .{};
    const a = try controls.RadioButton.create(gpa, .{ .text = "&Small", .on_change = .of(Count, &count, Count.radio) });
    const b = try controls.RadioButton.create(gpa, .{ .text = "&Medium", .checked = true, .on_change = .of(Count, &count, Count.radio) });
    const c = try controls.RadioButton.create(gpa, .{ .text = "&Large", .on_change = .of(Count, &count, Count.radio) });
    const other = try controls.RadioButton.create(gpa, .{ .text = "Other group", .group = 1 });
    const stack = try controls.Stack.create(gpa, .{ .children = &.{ a.widget(), b.widget(), c.widget(), other.widget() } });
    f.ui.setRoot(stack.widget());
    f.layout();
    try expect(!a.base.flags.focusable and b.base.flags.focusable and !c.base.flags.focusable);
    try expect(other.base.flags.focusable); // first of its own group

    f.clickOn(c.widget());
    try expect(c.checked and !b.checked and !a.checked);
    try expect(c.base.flags.focused);
    try expectEqual(1, count.n);
    try expect(c.base.flags.focusable and !b.base.flags.focusable);

    f.press(.up, .{});
    try expect(b.checked and !c.checked and b.base.flags.focused);
    f.press(.down, .{});
    f.press(.down, .{}); // wraps to the first
    try expect(a.checked);
    try expectEqual(4, count.n);
    try expect(!other.checked); // other groups are untouched

    _ = f.ui.accessKey('l');
    try expect(c.checked);
}

test "toggle switch, slider and progress bar" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    const sw = try controls.ToggleSwitch.create(gpa, .{ .text = "Wi-Fi" });
    const sl = try controls.Slider.create(gpa, .{ .min = 0, .max = 10, .value = 3, .step = 1, .layout = .{ .width = 220 } });
    const pb = try controls.ProgressBar.create(gpa, .{ .indeterminate = true });
    const stack = try controls.Stack.create(gpa, .{ .children = &.{ sw.widget(), sl.widget(), pb.widget() } });
    f.ui.setRoot(stack.widget());
    f.layout();

    f.clickOn(sw.widget());
    try expect(sw.on);
    f.press(.space, .{});
    try expect(!sw.on);

    f.ui.setFocus(sl.widget());
    f.press(.right, .{});
    try expectEqual(@as(f64, 4), sl.value);
    f.press(.end, .{});
    try expectEqual(@as(f64, 10), sl.value);
    f.press(.page_down, .{});
    try expectEqual(@as(f64, 0), sl.value);
    // A click on the track jumps there: the travel is 200 DIPs wide (thumb 20).
    const b = sl.base.absoluteBounds();
    f.click(b.x + 10 + 200 * 0.7, b.y + b.h / 2);
    try expectEqual(@as(f64, 7), sl.value);

    // The indeterminate bar animates from a timer started when first drawn.
    try f.window().paint();
    try expect(f.ui.hasTimer(pb.timer));
    const before = pb.phase;
    f.window().inject(.{ .timer = pb.timer });
    try expect(pb.phase > before);
    pb.setIndeterminate(false);
    try expect(!f.ui.hasTimer(pb.timer));
}

test "number box: typing commits on Enter, arrows step, values clamp" {
    var f: Fixture = .{};
    try f.init(400, 200);
    defer f.deinit();
    var count: Count = .{};
    const nb = try controls.NumberBox.create(gpa, .{ .value = 5, .min = 0, .max = 20, .step = 1, .decimals = 1, .on_change = .of(Count, &count, Count.number) });
    f.ui.setRoot(nb.widget());
    try expectEqualStrings("5.0", nb.box.text());
    f.ui.setFocus(nb.box.widget());
    nb.box.selectAll();
    f.typeText("12.5");
    f.press(.enter, .{});
    try expectEqual(@as(f64, 12.5), nb.value);
    try expectEqualStrings("12.5", nb.box.text());
    f.press(.up, .{});
    try expectEqual(@as(f64, 13.5), nb.value);
    f.press(.page_up, .{});
    try expectEqual(@as(f64, 20), nb.value); // clamped
    nb.box.selectAll();
    f.typeText("abc");
    f.press(.enter, .{});
    try expectEqual(@as(f64, 20), nb.value); // bad text goes back
    try expectEqualStrings("20.0", nb.box.text());
    try expectEqual(3, count.n);
}

test "password box hides the text and refuses to copy it" {
    var f: Fixture = .{};
    try f.init(400, 200);
    defer f.deinit();
    const pw = try controls.TextBox.create(gpa, .{ .password = true });
    f.ui.setRoot(pw.widget());
    f.ui.setFocus(pw.widget());
    try expect(!f.window().ime_enabled);
    f.typeText("s3cret");
    try expectEqualStrings("s3cret", pw.text());
    try f.platform.setClipboardText("before");
    f.press(.a, .{ .ctrl = true });
    f.press(.c, .{ .ctrl = true });
    const clip = (try f.platform.clipboardText(gpa)).?;
    defer gpa.free(clip);
    try expectEqualStrings("before", clip);
    try f.window().paint();
    var masked = false;
    for (f.window().last_frame.items) |cmd| {
        if (cmd == .text) {
            try expect(std.mem.indexOf(u8, cmd.text.text, "s3cret") == null);
            if (std.mem.eql(u8, cmd.text.text, "\u{25CF}\u{25CF}\u{25CF}\u{25CF}\u{25CF}\u{25CF}")) masked = true;
        }
    }
    try expect(masked);
    // Backspace removes one character, not one byte of a dot.
    f.press(.end, .{});
    f.press(.backspace, .{});
    try expectEqualStrings("s3cre", pw.text());
}

test "tab view: Ctrl+Tab, arrows and access keys switch pages" {
    var f: Fixture = .{};
    try f.init(500, 300);
    defer f.deinit();
    const p1 = try controls.Button.create(gpa, .{ .text = "One" });
    const p2 = try controls.Button.create(gpa, .{ .text = "Two" });
    const p3 = try controls.Button.create(gpa, .{ .text = "Three" });
    const tv = try controls.TabView.create(gpa, .{ .pages = &.{
        .{ .title = "&General", .content = p1.widget() },
        .{ .title = "&Advanced", .content = p2.widget() },
        .{ .title = "A&bout", .content = p3.widget() },
    } });
    f.ui.setRoot(tv.widget());
    f.layout();
    try expect(p1.base.flags.visible and !p2.base.flags.visible);
    f.ui.setFocus(p1.widget());
    f.press(.tab, .{ .ctrl = true });
    try expectEqual(1, tv.selected);
    try expect(tv.base.flags.focused); // focus left the hidden page
    f.press(.right, .{});
    try expectEqual(2, tv.selected);
    f.press(.tab, .{ .ctrl = true, .shift = true });
    try expectEqual(1, tv.selected);
    f.press(.g, .{ .alt = true });
    try expectEqual(0, tv.selected);
    // Clicking a title: "General" is 7 chars (49) + 24 padding wide, "Advanced" follows.
    f.click(73 + 20, 20);
    try expectEqual(1, tv.selected);
    try expect(p2.base.flags.visible and !p1.base.flags.visible);
}

test "splitter: dragging the divider resizes the panes" {
    var f: Fixture = .{};
    try f.init(600, 300);
    defer f.deinit();
    const left = try controls.Panel.create(gpa, .{});
    const right = try controls.Panel.create(gpa, .{});
    const sp = try controls.Splitter.create(gpa, .{ .first = left.widget(), .second = right.widget(), .position = 200 });
    f.ui.setRoot(sp.widget());
    f.layout();
    try expectEqual(@as(f32, 200), left.base.bounds.w);
    try expectEqual(@as(f32, 600 - 200 - 6), right.base.bounds.w);
    const w = f.window();
    f.move(203, 100);
    try expectEqual(platform.Cursor.resize_ew, w.cursor);
    w.inject(.{ .pointer_down = .{ .pos = .{ .x = 203, .y = 100 }, .button = .left, .mods = .{} } });
    // Two moves without an intermediate layout must not double-add the delta.
    w.inject(.{ .pointer_move = .{ .pos = .{ .x = 233, .y = 100 }, .mods = .{}, .buttons = .{ .left = true } } });
    w.inject(.{ .pointer_move = .{ .pos = .{ .x = 263, .y = 100 }, .mods = .{}, .buttons = .{ .left = true } } });
    try expect(f.ui.needs_layout);
    w.inject(.{ .pointer_up = .{ .pos = .{ .x = 263, .y = 100 }, .button = .left, .mods = .{} } });
    f.layout();
    try expectEqual(@as(f32, 260), left.base.bounds.w);
    // Never past the second pane's minimum.
    sp.setFirstSize(10_000);
    f.layout();
    try expectEqual(@as(f32, 600 - 6 - 48), left.base.bounds.w);
    // A hidden pane leaves all the space to the other one, with no divider.
    left.base.setVisible(false);
    f.layout();
    try expectEqual(@as(f32, 0), right.base.bounds.x);
    try expectEqual(@as(f32, 600), right.base.bounds.w);
    try expectEqual(@as(f32, 0), sp.divider.base.bounds.w);
    left.base.setVisible(true);
    f.layout();
    try expectEqual(@as(f32, 600 - 6 - 48), left.base.bounds.w);
}

const Lazy = struct {
    tv: *controls.TreeView = undefined,
    filled: u32 = 0,
    fn onExpand(self: *Lazy, tv: *controls.TreeView) void {
        const node = tv.expanding.?;
        if (!node.lazy or node.children.items.len > 0) return;
        _ = tv.add(node, "loaded 1") catch return;
        _ = tv.add(node, "loaded 2") catch return;
        self.filled += 1;
    }
};

test "tree view: expand, collapse, keyboard walk, lazy children" {
    var f: Fixture = .{};
    try f.init(400, 400);
    defer f.deinit();
    var lazy: Lazy = .{};
    var count: Count = .{};
    const tv = try controls.TreeView.create(gpa, .{ .on_expand = .of(Lazy, &lazy, Lazy.onExpand), .on_select = .of(Count, &count, Count.tree) });
    f.ui.setRoot(tv.widget());
    const docs = try tv.add(null, "Documents");
    _ = try tv.add(docs, "report.txt");
    _ = try tv.add(docs, "notes.md");
    const pics = try tv.add(null, "Pictures");
    pics.lazy = true;
    try expectEqual(2, tv.visibleRows().len);

    f.ui.setFocus(tv.widget());
    f.press(.down, .{}); // selects the first row
    try expect(tv.selected == docs);
    f.press(.right, .{}); // expands
    try expectEqual(4, tv.visibleRows().len);
    f.press(.right, .{}); // into the first child
    try expectEqualStrings("report.txt", tv.selected.?.text);
    f.press(.left, .{}); // back to the parent
    try expect(tv.selected == docs);
    f.press(.left, .{}); // collapses
    try expectEqual(2, tv.visibleRows().len);

    f.press(.end, .{});
    try expect(tv.selected == pics);
    f.press(.right, .{}); // a lazy node fills itself when expanded
    try expectEqual(1, lazy.filled);
    try expectEqual(4, tv.visibleRows().len);

    // Collapsing an ancestor moves the selection up to it.
    f.press(.down, .{});
    try expectEqualStrings("loaded 1", tv.selected.?.text);
    tv.setExpanded(pics, false);
    try expect(tv.selected == pics);

    // Clicking a chevron toggles without selecting.
    f.layout();
    const b = tv.base.absoluteBounds();
    f.click(b.x + 4 + 4 + 10, b.y + 4 + 16); // first row's chevron
    try expect(docs.expanded);
    try expect(tv.selected == pics);

    // Typing jumps by prefix.
    f.typeText("n");
    try expectEqualStrings("notes.md", tv.selected.?.text);
    tv.remove(docs);
    try expectEqual(1, tv.visibleRows().len);
    try expect(tv.selected == pics or tv.selected == null);
}

test "tooltips show after a rest and hide on input" {
    var f: Fixture = .{};
    try f.init(400, 200);
    defer f.deinit();
    const b = try controls.Button.create(gpa, .{ .text = "Save" });
    try b.base.setTooltip("Save the document (Ctrl+S)");
    f.ui.setRoot(b.widget());
    f.layout();
    const c = Fixture.center(b.widget());
    f.move(c[0], c[1]);
    try expect(f.ui.shownTooltip() == null);
    try expect(std.mem.indexOfScalar(usize, f.window().timers.items, std.math.maxInt(usize)) != null);
    f.window().inject(.{ .timer = std.math.maxInt(usize) });
    try expectEqualStrings("Save the document (Ctrl+S)", f.ui.shownTooltip().?);
    const tip = f.ui.tip.?.window.?;
    try expect(tip.visible and tip.click_through and tip.kind == .popup);
    f.move(c[0] + 1, c[1]); // moving within the widget keeps it
    try expect(f.ui.shownTooltip() != null);
    f.press(.a, .{});
    try expect(f.ui.shownTooltip() == null and !tip.visible);
    // It doesn't come back until the pointer moves to another widget.
    f.move(c[0] + 2, c[1]);
    try expect(std.mem.indexOfScalar(usize, f.window().timers.items, std.math.maxInt(usize)) == null);
    try b.base.setTooltip(null);
}

test "menu bar: shortcuts, Alt+letter, Alt alone and keyboard navigation" {
    var f: Fixture = .{};
    try f.init(600, 400);
    defer f.deinit();
    var save: Count = .{};
    var open: Count = .{};
    var recent: Count = .{};
    const bar = try controls.MenuBar.create(gpa, .{});
    const file = try bar.addMenu("&File");
    _ = try file.add(.{ .text = "&Open...", .shortcut = "Ctrl+O", .on_click = .of(Count, &open, Count.item) });
    _ = try file.add(.{ .text = "&Save", .shortcut = "Ctrl+S", .on_click = .of(Count, &save, Count.item) });
    try file.addSeparator();
    const sub = try file.addSubmenu("&Recent");
    _ = try sub.add(.{ .text = "&1 notes.txt", .on_click = .of(Count, &recent, Count.item) });
    const view = try bar.addMenu("&View");
    const wrap = try view.add(.{ .text = "&Word wrap", .checkable = true });
    const tb = try controls.TextBox.create(gpa, .{});
    const stack = try controls.Stack.create(gpa, .{ .children = &.{ bar.widget(), tb.widget() } });
    f.ui.setRoot(stack.widget());
    f.layout();
    f.ui.setFocus(tb.widget());

    // A shortcut runs from anywhere in the window (the text box doesn't want Ctrl+S).
    f.press(.s, .{ .ctrl = true });
    try expectEqual(1, save.n);

    // Alt+F opens File with its first item selected; Down, Enter runs Save after the event.
    f.press(.f, .{ .alt = true });
    try expect(bar.controller.isOpen() and bar.open == 0);
    const list0 = bar.controller.list(0).?;
    try expectEqual(@as(?usize, 0), list0.hot);
    try expect(f.ui.key_grab != null);
    f.press(.down, .{});
    try expectEqual(@as(?usize, 1), list0.hot);
    f.press(.enter, .{});
    try expect(!bar.controller.isOpen());
    try expect(f.ui.key_grab == null);
    try expectEqual(1, save.n); // not yet: it's posted
    f.ui.runPosted();
    try expectEqual(2, save.n);
    try expect(tb.base.flags.focused); // focus never left the text box

    // Alt pressed and released alone activates the bar; Right moves; Down opens View.
    f.keyDown(.alt, .{ .alt = true });
    f.keyUp(.alt, .{});
    try expect(bar.active and bar.bar_hot == 0 and !bar.controller.isOpen());
    f.press(.right, .{});
    try expectEqual(@as(?usize, 1), bar.bar_hot);
    f.press(.down, .{});
    try expect(bar.open == 1);
    f.press(.w, .{}); // the access key runs the item
    f.ui.runPosted();
    try expect(wrap.checked);

    // Submenus: File, Right on Recent opens it; Escape closes only the submenu.
    f.press(.f, .{ .alt = true });
    f.press(.r, .{});
    try expectEqual(2, bar.controller.depth);
    const sub_win = bar.controller.levels[1].popup.popupUi().?.window.?;
    try expectEqual(platform.Placement.right, sub_win.popup_placement);
    f.press(.escape, .{});
    try expectEqual(1, bar.controller.depth);
    f.press(.escape, .{}); // closes File but stays in menu mode
    try expect(!bar.controller.isOpen() and bar.active);
    f.press(.escape, .{});
    try expect(!bar.active and f.ui.key_grab == null);

    // The mouse: a click opens a menu; a click elsewhere in the window closes it.
    f.click(20, 18);
    try expect(bar.open == 0);
    f.move(80, 18); // sliding over View switches menus
    try expect(bar.open == 1);
    f.click(300, 300);
    try expect(!bar.controller.isOpen() and !bar.active);

    // Clicking an item in the popup window runs it.
    f.click(20, 18);
    const pop = bar.controller.levels[0].popup.popupUi().?;
    pop.window.?.inject(.{ .pointer_move = .{ .pos = .{ .x = 30, .y = 4 + 15 }, .mods = .{}, .buttons = .{} } });
    pop.window.?.inject(.{ .pointer_down = .{ .pos = .{ .x = 30, .y = 4 + 15 }, .button = .left, .mods = .{} } });
    pop.window.?.inject(.{ .pointer_up = .{ .pos = .{ .x = 30, .y = 4 + 15 }, .button = .left, .mods = .{} } });
    f.ui.runPosted();
    try expectEqual(1, open.n);
    try expectEqual(0, recent.n);

    // Losing the window's focus leaves menu mode.
    f.press(.f, .{ .alt = true });
    f.window().inject(.{ .focus_changed = false });
    try expect(!bar.active and !bar.controller.isOpen());
}

test "context menu: right click opens it, Escape closes, items run" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var cut: Count = .{};
    const cm = try controls.ContextMenu.create(gpa);
    defer cm.destroy();
    _ = try cm.add(.{ .text = "Cu&t", .shortcut = "Ctrl+X", .on_click = .of(Count, &cut, Count.item) });
    _ = try cm.add(.{ .text = "&Copy" });
    const panel = try controls.Panel.create(gpa, .{});
    cm.attach(panel.widget());
    f.ui.setRoot(panel.widget());
    f.layout();

    f.clickButton(100, 120, .right);
    try expect(cm.isOpen());
    const pop = cm.controller.levels[0].popup.popupUi().?.window.?;
    try expectEqual(@as(f32, 100), pop.popup_anchor.x);
    try expectEqual(@as(f32, 120), pop.popup_anchor.y);
    f.press(.escape, .{});
    try expect(!cm.isOpen() and f.ui.key_grab == null);

    // Shift+F10 opens it for the focused widget (or the root); access keys run items.
    f.press(.f10, .{ .shift = true });
    try expect(cm.isOpen());
    f.press(.t, .{});
    try expect(!cm.isOpen());
    f.ui.runPosted();
    try expectEqual(1, cut.n);

    // A left click anywhere, even on the owner, closes it.
    f.clickButton(100, 120, .right);
    try expect(cm.isOpen());
    f.click(110, 130);
    try expect(!cm.isOpen());
}

const DialogLog = struct {
    result: ?u32 = null,
    text: [32]u8 = undefined,
    len: usize = 0,
    fn onResult(self: *DialogLog, d: *controls.Dialog) void {
        self.result = d.result;
        // The content still exists here.
        const tb = d.content().as(controls.TextBox);
        self.len = tb.text().len;
        @memcpy(self.text[0..self.len], tb.text());
    }
};

test "dialog: modal over its owner, Enter and Escape, frees itself" {
    var f: Fixture = .{};
    try f.init(600, 400);
    defer f.deinit();
    f.ui.setRoot((try controls.Button.create(gpa, .{ .text = "Main" })).widget());
    var log: DialogLog = .{};
    const tb = try controls.TextBox.create(gpa, .{ .text = "draft" });
    const d = try controls.Dialog.show(gpa, f.ui, .{ .title = "Rename", .content = tb.widget(), .on_result = .of(DialogLog, &log, DialogLog.onResult) });
    const dw = d.ui.window.?;
    try expect(!f.window().isEnabled());
    try expect(dw.kind == .dialog and dw.owner == f.window() and dw.visible);
    try expect(tb.base.flags.focused); // the content's first control
    dw.inject(.{ .text = '!' });
    dw.inject(.{ .key_down = .{ .key = .end, .mods = .{} } });
    dw.inject(.{ .text = '2' });
    dw.inject(.{ .key_down = .{ .key = .enter, .mods = .{} } }); // the default button: OK
    try expect(dw.close_pending);
    f.platform.run(); // the posted close: on_result, then the dialog frees itself
    try expectEqual(@as(?u32, controls.Dialog.ok), log.result);
    try expectEqualStrings("!2", log.text[0..log.len]);
    try expect(f.window().isEnabled() and f.window().active);
    try expectEqual(1, f.platform.windows.items.len);

    // Escape and the close box give the cancel result.
    log = .{};
    const tb2 = try controls.TextBox.create(gpa, .{});
    const d2 = try controls.Dialog.show(gpa, f.ui, .{ .content = tb2.widget(), .on_result = .of(DialogLog, &log, DialogLog.onResult) });
    d2.ui.window.?.inject(.{ .key_down = .{ .key = .escape, .mods = .{} } });
    f.platform.run();
    try expectEqual(@as(?u32, controls.Dialog.cancel), log.result);

    // Closing the owner takes an open dialog with it (no leak).
    _ = try controls.Dialog.show(gpa, f.ui, .{ .content = (try controls.Label.create(gpa, .{ .text = "Bye" })).widget() });
}

test "posted callbacks run after the event, in order" {
    var f: Fixture = .{};
    try f.init(200, 100);
    defer f.deinit();
    var c: Count = .{};
    f.ui.post(.of(Count, &c, Count.posted));
    f.ui.post(.of(Count, &c, Count.posted));
    try expectEqual(0, c.n);
    f.window().inject(.{ .timer = std.math.maxInt(usize) - 2 });
    try expectEqual(2, c.n);
}

test "message box and file dialogs go to the platform" {
    var f: Fixture = .{};
    try f.init(200, 100);
    defer f.deinit();
    f.platform.next_message = .yes;
    try expectEqual(platform.MessageResult.yes, controls.Dialog.message(f.ui, .{ .text = "Save changes?", .buttons = .yes_no_cancel }));
    try expectEqual(1, f.platform.messages_shown);
    f.platform.next_files = &.{ "C:/a.txt", "C:/b.txt" };
    const files = (try f.platform.openFiles(gpa, f.window(), .{ .multiple = true })).?;
    defer {
        for (files) |p| gpa.free(p);
        gpa.free(files);
    }
    try expectEqual(2, files.len);
    try expectEqualStrings("C:/b.txt", files[1]);
}

test "toggle switch copies its on and off text" {
    var f: Fixture = .{};
    try f.init(300, 200);
    defer f.deinit();
    var on_buf = "Yes".*;
    var off_buf = "No".*;
    const sw = try controls.ToggleSwitch.create(gpa, .{ .on_text = &on_buf, .off_text = &off_buf });
    f.ui.setRoot(sw.widget());
    on_buf = "XXX".*;
    off_buf = "XX".*;
    try expectEqualStrings("Yes", sw.on_text);
    try expectEqualStrings("No", sw.off_text);
}

test "mouse wheel steps a focused number box or slider; otherwise the page scrolls" {
    var f: Fixture = .{};
    try f.init(400, 200);
    defer f.deinit();
    const nb = try controls.NumberBox.create(gpa, .{ .value = 5, .min = 0, .max = 20, .step = 2 });
    const sl = try controls.Slider.create(gpa, .{ .min = 0, .max = 10, .value = 3, .step = 1, .layout = .{ .width = 220 } });
    const tall = try controls.Panel.create(gpa, .{ .layout = .{ .height = 1000 } });
    const sv = try controls.ScrollView.create(gpa, .{ .content = (try controls.Stack.create(gpa, .{
        .children = &.{ nb.widget(), sl.widget(), tall.widget() },
    })).widget() });
    f.ui.setRoot(sv.widget());
    f.layout();

    const wheel = struct {
        fn at(fx: *Fixture, w: *Widget, dy: f32) void {
            const b = w.absoluteBounds();
            fx.window().inject(.{ .wheel = .{ .pos = .{ .x = b.x + 10, .y = b.y + b.h / 2 }, .delta = .{ .x = 0, .y = dy }, .mods = .{} } });
        }
    };

    // Focused: one notch up is one step up; half notches add up.
    f.ui.setFocus(nb.box.widget());
    wheel.at(&f, nb.widget(), 1);
    try expectEqual(@as(f64, 7), nb.value);
    wheel.at(&f, nb.widget(), -0.5);
    try expectEqual(@as(f64, 7), nb.value);
    wheel.at(&f, nb.widget(), -0.5);
    try expectEqual(@as(f64, 5), nb.value);
    try expectEqual(@as(f32, 0), sv.offset.y);

    f.ui.setFocus(sl.widget());
    wheel.at(&f, sl.widget(), 2);
    try expectEqual(@as(f64, 5), sl.value);
    wheel.at(&f, sl.widget(), -10);
    try expectEqual(@as(f64, 0), sl.value); // clamped
    try expectEqual(@as(f32, 0), sv.offset.y);

    // Not focused: the ScrollView scrolls and the value stays.
    f.ui.setFocus(null);
    wheel.at(&f, sl.widget(), -1);
    try expectEqual(@as(f64, 0), sl.value);
    try expect(sv.offset.y > 0);
}

fn flowItems(out: []*Widget) !void {
    for (out) |*w| w.* = (try controls.Panel.create(gpa, .{ .layout = .{ .width = 100, .height = 50 } })).widget();
}

test "flow panel wraps rows, reflows on resize, and justifies" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var items: [5]*Widget = undefined;
    try flowItems(&items);
    const fp = try controls.FlowPanel.create(gpa, .{ .spacing = 10, .children = &items });
    f.ui.setRoot(fp.widget());
    f.layout();

    // 3 fit in 400 (100+10+100+10+100 = 320), then 2.
    try expectEqual(gfx.Rect{ .x = 0, .y = 0, .w = 100, .h = 50 }, items[0].bounds);
    try expectEqual(gfx.Rect{ .x = 220, .y = 0, .w = 100, .h = 50 }, items[2].bounds);
    try expectEqual(gfx.Rect{ .x = 0, .y = 60, .w = 100, .h = 50 }, items[3].bounds);
    try expectEqual(@as(f32, 110), fp.base.desired.h);

    // Narrower: 2 per row, 3 rows.
    f.window().resize(.{ .w = 250, .h = 300 });
    f.layout();
    try expectEqual(gfx.Rect{ .x = 0, .y = 60, .w = 100, .h = 50 }, items[2].bounds);
    try expectEqual(gfx.Rect{ .x = 0, .y = 120, .w = 100, .h = 50 }, items[4].bounds);

    // Centred rows.
    f.window().resize(.{ .w = 400, .h = 300 });
    fp.setJustify(.center);
    f.layout();
    try expectEqual(@as(f32, 40), items[0].bounds.x);
    try expectEqual(@as(f32, 95), items[3].bounds.x); // (400 - 210) / 2

    // Space between: the spare 80 goes into the 2 gaps of the full row.
    fp.setJustify(.space_between);
    f.layout();
    try expectEqual(@as(f32, 300), items[2].bounds.x);
}

test "flow panel stretch keeps a short last row's tiles the same width" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    // No fixed width on the tiles: `item_width` sets the cell, and the tiles fill it.
    var items: [5]*Widget = undefined;
    for (&items) |*w| w.* = (try controls.Panel.create(gpa, .{ .layout = .{ .height = 50 } })).widget();
    const fp = try controls.FlowPanel.create(gpa, .{ .spacing = 10, .item_width = 100, .justify = .stretch, .children = &items });
    f.ui.setRoot(fp.widget());
    f.layout();
    const full = items[0].bounds.w;
    try expect(full > 126 and full < 127); // 100 + 80 / 3
    try expectEqual(full, items[3].bounds.w);
    try expectEqual(full, items[4].bounds.w);
    try expectEqual(items[1].bounds.x, items[4].bounds.x); // columns line up
}

test "flow panel skips hidden children and is one row when unbounded" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var items: [5]*Widget = undefined;
    try flowItems(&items);
    const fp = try controls.FlowPanel.create(gpa, .{ .spacing = 10, .children = &items });
    const sv = try controls.ScrollView.create(gpa, .{ .vertical = false, .horizontal = true, .content = fp.widget() });
    f.ui.setRoot(sv.widget());
    items[1].setVisible(false);
    f.layout();
    try expectEqual(@as(f32, 110), items[2].bounds.x);
    try expectEqual(items[0].bounds.y, items[4].bounds.y);
    try expectEqual(@as(f32, 4 * 100 + 3 * 10), fp.base.desired.w);
}

/// Paths (icons and check marks) in a window's last painted frame.
fn pathCount(win: *platform.Window) usize {
    win.paint() catch return 0;
    var n: usize = 0;
    for (win.last_frame.items) |cmd| {
        if (cmd == .fill_path or cmd == .stroke_path) n += 1;
    }
    return n;
}

const IconRows = struct {
    names: []const []const u8 = &.{ "Home", "Save", "Plain" },
    fn count(self: *IconRows) usize {
        return self.names.len;
    }
    fn text(self: *IconRows, i: usize) []const u8 {
        return self.names[i];
    }
    fn icon(_: *IconRows, i: usize) ?controls.Icon {
        return switch (i) {
            0 => controls.icons.home,
            1 => controls.icons.save,
            else => null,
        };
    }
};

test "icons in tool bars, menus, tabs and list rows" {
    var f: Fixture = .{};
    try f.init(500, 300);
    defer f.deinit();
    const icons = controls.icons;

    // An icon-only tool bar button: square, named by its tooltip.
    const save = try controls.ToolBar.iconButton(gpa, icons.save, "Save (Ctrl+S)", .none);
    const tb = try controls.ToolBar.create(gpa, .{ .children = &.{save} });
    f.ui.setRoot(tb.widget());
    f.layout();
    try expectEqual(@as(f32, 36), save.bounds.w);
    try expectEqualStrings("Save (Ctrl+S)", save.tooltip.?);
    try expectEqualStrings("Save (Ctrl+S)", save.vtable.describe(save).name);
    try expectEqual(3, pathCount(f.window())); // the save icon's three outlines

    // Tabs: the icon widens the header by its size and a gap.
    const tv = try controls.TabView.create(gpa, .{ .pages = &.{
        .{ .title = "Home", .content = (try controls.Panel.create(gpa, .{})).widget(), .icon = icons.home },
        .{ .title = "Home", .content = (try controls.Panel.create(gpa, .{})).widget() },
    } });
    f.ui.setRoot(tv.widget());
    f.layout();
    try expectEqual(f.ui.theme.icon_size + 6, tv.tabs.items[0].w - tv.tabs.items[1].w);
    try expectEqual(2, pathCount(f.window())); // home: roof and walls
    tv.setIcon(0, null);
    f.layout();
    try expectEqual(0, pathCount(f.window()));

    // List rows: an icon column; rows without an icon leave it empty.
    var rows: IconRows = .{};
    const lb = try controls.ListBox.create(gpa, .{ .source = .ofIcons(IconRows, &rows, IconRows.count, IconRows.text, IconRows.icon) });
    f.ui.setRoot(lb.widget());
    f.layout();
    try expectEqual(2 + 3, pathCount(f.window()));

    // Menus: the icon sits in the check column; a check mark replaces it while checked.
    const cm = try controls.ContextMenu.create(gpa);
    defer cm.destroy();
    _ = try cm.add(.{ .text = "Save", .icon = icons.save });
    const wrap = try cm.add(.{ .text = "Wrap", .icon = icons.save, .checkable = true, .checked = true });
    _ = try cm.add(.{ .text = "Plain" });
    const panel = try controls.Panel.create(gpa, .{});
    cm.attach(panel.widget());
    f.ui.setRoot(panel.widget());
    f.layout();
    f.clickButton(100, 120, .right);
    try expect(cm.isOpen());
    const pop = cm.controller.levels[0].popup.popupUi().?.window.?;
    try expectEqual(3 + 1, pathCount(pop));
    f.press(.escape, .{});
    wrap.checked = false;
    f.clickButton(100, 120, .right);
    const pop2 = cm.controller.levels[0].popup.popupUi().?.window.?;
    try expectEqual(3 + 3, pathCount(pop2));
    f.press(.escape, .{});
}

test "tree view: expand all, collapse all, reveal, insert, right click selects" {
    var f: Fixture = .{};
    try f.init(400, 400);
    defer f.deinit();
    var lazy: Lazy = .{};
    var count: Count = .{};
    const tv = try controls.TreeView.create(gpa, .{ .on_expand = .of(Lazy, &lazy, Lazy.onExpand), .on_select = .of(Count, &count, Count.tree) });
    f.ui.setRoot(tv.widget());
    const a = try tv.add(null, "a");
    const a1 = try tv.add(a, "a1");
    const a1x = try tv.add(a1, "a1x");
    const b = try tv.add(null, "b");
    b.lazy = true;
    try expectEqual(2, tv.visibleRows().len);

    // Everything opens, lazy nodes fill themselves, the selection stays.
    tv.select(null);
    try expectEqual(3, tv.expandAll(null, .{}));
    try expectEqual(1, lazy.filled);
    try expectEqual(6, tv.visibleRows().len); // a, a1, a1x, b, loaded 1, loaded 2
    try expect(tv.selected == null);

    // Collapse all: every node, and a hidden selection moves up to the row showing it.
    tv.select(a1x);
    const before = count.n;
    tv.collapseAll(null);
    try expectEqual(2, tv.visibleRows().len);
    try expect(!a1.expanded);
    try expect(tv.selected == a);
    try expectEqual(before + 1, count.n);

    // Limits: depth 0 opens only the starting node; max_nodes stops early.
    try expectEqual(1, tv.expandAll(a, .{ .max_depth = 0 }));
    try expect(a.expanded and !a1.expanded);
    tv.collapseAll(a);
    try expectEqual(1, tv.expandAll(null, .{ .max_nodes = 1 }));
    try expect(a.expanded and !b.expanded);
    tv.collapseAll(null);

    // Reveal opens the ancestors without selecting.
    tv.reveal(a1x);
    try expect(a.expanded and a1.expanded);
    try expect(tv.selected == a);
    try expect(tv.shownAncestor(a1x) == a1x);
    tv.collapseAll(null);
    try expect(tv.shownAncestor(a1x) == a);

    // Insert keeps a position; out-of-range appends.
    const first = try tv.insert(null, 0, "0");
    _ = try tv.insert(null, 99, "z");
    try expect(tv.childrenOf(null)[0] == first);
    try expectEqualStrings("z", tv.childrenOf(null)[3].text);

    // Numpad * opens the selected subtree.
    tv.select(a);
    f.ui.setFocus(tv.widget());
    f.press(.numpad_multiply, .{});
    try expect(a.expanded and a1.expanded);

    // A right click selects the row under the pointer.
    f.layout();
    const bounds = tv.base.absoluteBounds();
    const rh = f.ui.theme.list_row_height;
    var seen: SeenContext = .{};
    tv.on_select = .of(SeenContext, &seen, SeenContext.tree);
    f.clickButton(bounds.x + 80, bounds.y + 4 + rh * 0.5, .right); // row 0: "0"
    try expect(tv.selected == first);
    // ...and tells on_select it was a right click; a left click doesn't.
    try expectEqual(@as(?bool, true), seen.context);
    try expect(!tv.context_click);
    f.clickButton(bounds.x + 80, bounds.y + 4 + rh * 1.5, .left); // row 1: "a"
    try expectEqual(@as(?bool, false), seen.context);
}

const SeenContext = struct {
    context: ?bool = null,
    fn tree(self: *SeenContext, tv: *controls.TreeView) void {
        self.context = tv.context_click;
    }
};

test "tree view: double-click toggles branches without activating; leaves activate; Enter follows on_activate" {
    var f: Fixture = .{};
    try f.init(400, 400);
    defer f.deinit();
    var lazy: Lazy = .{};
    const Act = struct {
        branch_toggles: u32 = 0,
        leaves: u32 = 0,
        fn onActivate(self: *@This(), tv: *controls.TreeView) void {
            const n = tv.selected orelse return;
            if (n.hasChildren()) {
                tv.setExpanded(n, !n.expanded);
                self.branch_toggles += 1;
            } else {
                self.leaves += 1;
            }
        }
    };
    var act: Act = .{};
    const tv = try controls.TreeView.create(gpa, .{
        .on_expand = .of(Lazy, &lazy, Lazy.onExpand),
        .on_activate = .of(Act, &act, Act.onActivate),
    });
    f.ui.setRoot(tv.widget());
    const docs = try tv.add(null, "Documents");
    const report = try tv.add(docs, "report.txt");
    const pics = try tv.add(null, "Pictures");
    pics.lazy = true;
    f.layout();

    const bounds = tv.base.absoluteBounds();
    const rh = f.ui.theme.list_row_height;

    // Double-clicking a branch expands it once (does not also call on_activate and undo it).
    f.dblClick(bounds.x + 80, bounds.y + 4 + rh * 0.5); // row 0: Documents
    try expect(docs.expanded);
    try expectEqual(@as(u32, 0), act.branch_toggles);
    try expectEqual(@as(usize, 3), tv.visibleRows().len);

    // Double-clicking a leaf activates it.
    f.dblClick(bounds.x + 80, bounds.y + 4 + rh * 1.5); // row 1: report.txt
    try expect(tv.selected == report);
    try expectEqual(@as(u32, 1), act.leaves);

    // Double-clicking an expanded branch collapses it once.
    f.dblClick(bounds.x + 80, bounds.y + 4 + rh * 0.5); // row 0: Documents
    try expect(!docs.expanded);
    try expectEqual(@as(u32, 0), act.branch_toggles);

    // Double-clicking a lazy branch fills and expands it once.
    f.dblClick(bounds.x + 80, bounds.y + 4 + rh * 1.5); // row 1: Pictures
    try expect(pics.expanded);
    try expectEqual(@as(u32, 1), lazy.filled);
    try expectEqual(@as(u32, 0), act.branch_toggles);
    try expectEqual(@as(usize, 4), tv.visibleRows().len);

    // Enter still invokes on_activate when set (for both branches and leaves).
    tv.select(docs);
    f.ui.setFocus(tv.widget());
    f.press(.enter, .{});
    try expect(docs.expanded);
    try expectEqual(@as(u32, 1), act.branch_toggles);
    tv.select(report);
    f.press(.enter, .{});
    try expectEqual(@as(u32, 2), act.leaves);

    // When on_activate is unset, Enter toggles a branch on its own.
    tv.on_activate = .none;
    tv.select(docs);
    f.press(.enter, .{});
    try expect(!docs.expanded);
    f.press(.enter, .{});
    try expect(docs.expanded);
}

test "icon view: size, colour by tone or override, disabled, description" {
    var f: Fixture = .{};
    try f.init(200, 100);
    defer f.deinit();
    const row = try controls.Stack.create(gpa, .{ .axis = .horizontal });
    const plain = try controls.IconView.create(gpa, .{ .icon = controls.icons.warning, .description = "Warning" });
    const big = try controls.IconView.create(gpa, .{ .icon = controls.icons.info, .size = 32, .tone = .accent });
    try row.base.addChild(plain.widget());
    try row.base.addChild(big.widget());
    f.ui.setRoot(&row.base);
    f.layout();
    try expectEqual(f.ui.theme.icon_size, plain.base.bounds.w);
    try expectEqual(@as(f32, 32), big.base.bounds.w);

    const t = &f.ui.theme;
    try expect(std.meta.eql(plain.resolvedColor(t), t.text));
    try expect(std.meta.eql(big.resolvedColor(t), t.accent));
    const yellow = gfx.Color.rgb8(0xC0, 0x90, 0x00);
    plain.setColor(yellow);
    try expect(std.meta.eql(plain.resolvedColor(t), yellow));
    plain.base.setEnabled(false);
    try expect(std.meta.eql(plain.resolvedColor(t), t.text_disabled));

    // It paints paths in its colour, inside its bounds.
    plain.base.setEnabled(true);
    try f.window().paint();
    var found = false;
    for (f.window().last_frame.items) |cmd| switch (cmd) {
        .fill_path => |p| if (std.meta.eql(p.color, yellow)) {
            found = true;
            try expect(p.bounds.x >= plain.base.bounds.x - 0.01 and p.bounds.right() <= plain.base.bounds.right() + 0.01);
        },
        .stroke_path => |p| if (std.meta.eql(p.color, yellow)) {
            found = true;
        },
        else => {},
    };
    try expect(found);

    try expectEqualStrings("Warning", plain.base.vtable.describe(&plain.base).name);
    try plain.setDescription("Problem");
    try expectEqualStrings("Problem", plain.base.vtable.describe(&plain.base).name);
    try expect(!plain.base.flags.focusable and !plain.base.flags.hit_test);
}

test "window placement: given at creation, read back, set again" {
    if (platform.backend != .headless) return error.SkipZigTest;
    var p: platform.Platform = undefined;
    try p.init(gpa, std.testing.io, .{});
    defer p.deinit();
    const saved: platform.WindowPlacement = .{ .x = 40, .y = 60, .width = 900, .height = 700, .maximized = true };
    const ui = try Ui.create(gpa, &p, .{ .window = .{ .width = 300, .height = 200, .placement = saved }, .theme_mode = .light });
    defer ui.destroy();
    try expectEqual(saved, ui.window.?.placement().?);
    ui.window.?.setPlacement(.{ .x = 1, .y = 2, .width = 3, .height = 4 });
    try expect(!ui.window.?.placement().?.maximized);
}

test "menu: clear removes every item (submenus too) so a list can be rebuilt" {
    const m = try controls.Menu.create(gpa);
    defer m.destroy();
    _ = try m.add(.{ .text = "a.md", .tag = 1 });
    const sub = try m.addSubmenu("More");
    _ = try sub.add(.{ .text = "b.md" });
    try expectEqual(@as(usize, 2), m.items.items.len);
    m.clear();
    try expectEqual(@as(usize, 0), m.items.items.len);
    _ = try m.add(.{ .text = "c.md", .tag = 3 });
    try expectEqual(@as(usize, 3), m.items.items[0].tag);
}

test "menu: Up/Down wrap, empty menu doesn't panic, empty MenuBar click closes menu" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    const bar = try controls.MenuBar.create(gpa, .{});
    const file = try bar.addMenu("&File");
    _ = try file.add(.{ .text = "One" });
    _ = try file.add(.{ .text = "Two" });
    _ = try file.add(.{ .text = "Three" });
    const empty_m = try bar.addMenu("&Empty");
    _ = empty_m;
    const root = try controls.Stack.create(gpa, .{ .children = &.{bar.widget()} });
    f.ui.setRoot(root.widget());
    f.layout();

    // Open File menu with keyboard (selects item 0).
    f.press(.f, .{ .alt = true });
    try expectEqual(@as(?usize, 0), bar.open);
    const list = bar.controller.levels[0].list;
    try expectEqual(@as(?usize, 0), list.hot);

    // Down steps 0 -> 1 -> 2 -> wraps to 0.
    f.press(.down, .{});
    try expectEqual(@as(?usize, 1), list.hot);
    f.press(.down, .{});
    try expectEqual(@as(?usize, 2), list.hot);
    f.press(.down, .{});
    try expectEqual(@as(?usize, 0), list.hot);

    // Up steps 0 -> wraps to 2 -> 1 -> 0.
    f.press(.up, .{});
    try expectEqual(@as(?usize, 2), list.hot);
    f.press(.up, .{});
    try expectEqual(@as(?usize, 1), list.hot);
    f.press(.up, .{});
    try expectEqual(@as(?usize, 0), list.hot);

    // Clicking empty area of MenuBar closes the open menu.
    const bb = bar.base.absoluteBounds();
    f.click(bb.right() - 10, bb.y + bb.h / 2);
    try expect(bar.open == null and !bar.active);

    // Up/Down in an empty menu does not panic.
    f.press(.e, .{ .alt = true });
    try expectEqual(@as(?usize, 1), bar.open);
    f.press(.down, .{});
    f.press(.up, .{});
    try expect(bar.controller.levels[0].list.hot == null);
}

test "ListBox.itemAt uses window coordinates; TabView and ListBox clear hover cleanly" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    var items: [20][]const u8 = undefined;
    var bufs: [20][12]u8 = undefined;
    for (&items, &bufs, 0..) |*it, *st, i| it.* = try std.fmt.bufPrint(st, "item {d}", .{i});
    const list = try controls.ListBox.create(gpa, .{ .items = &items, .layout = .{ .height = 168 } });
    const tabs = try controls.TabView.create(gpa, .{ .pages = &.{
        .{ .title = "First", .content = list.widget() },
        .{ .title = "Second", .content = (try controls.Label.create(gpa, .{ .text = "Two" })).widget() },
    } });
    const root = try controls.Stack.create(gpa, .{
        .children = &.{tabs.widget()},
        .layout = .{ .padding = .{ .left = 40, .top = 50 } },
    });
    f.ui.setRoot(root.widget());
    f.layout();

    const lb = list.base.absoluteBounds();
    try expect(lb.x >= 40 and lb.y >= 50);
    try expectEqual(@as(?usize, 0), list.itemAt(.{ .x = lb.x + 20, .y = lb.y + 4 + 10 }));
    try expectEqual(@as(?usize, 1), list.itemAt(.{ .x = lb.x + 20, .y = lb.y + 4 + 32 + 10 }));
    try expectEqual(@as(?usize, null), list.itemAt(.{ .x = 10, .y = 10 }));

    // Moving from a tab header into the page clears TabView.hot.
    const tb = tabs.base.absoluteBounds();
    f.move(tb.x + 20, tb.y + 10);
    try expectEqual(@as(?usize, 0), tabs.hot);
    f.move(lb.x + 20, lb.y + 16);
    try expect(tabs.hot == null);
    try expectEqual(@as(?usize, 0), list.hot);

    // Moving onto the scrollbar clears ListBox.hot.
    const sb = list.vbar.base.absoluteBounds();
    f.move(sb.x + sb.w / 2, sb.y + 20);
    try expect(list.hot == null);
}

test "capture: secondary button release keeps capture; capture_lost clears drag" {
    var f: Fixture = .{};
    try f.init(400, 200);
    defer f.deinit();
    const sp = try controls.Splitter.create(gpa, .{
        .first = (try controls.Panel.create(gpa, .{})).widget(),
        .second = (try controls.Panel.create(gpa, .{})).widget(),
        .position = 150,
    });
    f.ui.setRoot(sp.widget());
    f.layout();

    const db = sp.divider.base.absoluteBounds();
    const x0 = db.x + db.w / 2;
    const y0 = db.y + db.h / 2;
    f.window().inject(.{ .pointer_down = .{ .pos = .{ .x = x0, .y = y0 }, .button = .left, .mods = .{} } });
    try expect(sp.divider.dragging);
    // Right-click while dragging does not drop capture.
    f.window().inject(.{ .pointer_down = .{ .pos = .{ .x = x0, .y = y0 }, .button = .right, .mods = .{} } });
    f.window().inject(.{ .pointer_up = .{ .pos = .{ .x = x0, .y = y0 }, .button = .right, .mods = .{} } });
    try expect(f.ui.captured == &sp.divider.base);
    // OS capture loss cancels drag cleanly.
    f.window().inject(.capture_lost);
    try expect(f.ui.captured == null);
    try expect(!sp.divider.dragging);
}

test "safety: button destroying itself on click, Ui.runPosted destroying Ui, TreeView removing on expand, stale a11y item" {
    // 1. Button on_click destroying itself inside pointer_up does not UAF in setHover.
    {
        var f: Fixture = .{};
        try f.init(300, 200);
        defer f.deinit();
        const Killer = struct {
            btn: *controls.Button = undefined,
            clicked: bool = false,
            fn onClick(self: *@This(), _: *controls.Button) void {
                self.clicked = true;
                self.btn.widget().destroy();
            }
        };
        var k: Killer = .{};
        const btn = try controls.Button.create(gpa, .{ .text = "Close", .on_click = .of(Killer, &k, Killer.onClick) });
        k.btn = btn;
        const box = try controls.Stack.create(gpa, .{ .children = &.{btn.widget()} });
        f.ui.setRoot(box.widget());
        f.clickOn(btn.widget());
        try expect(k.clicked);
        try expectEqual(@as(usize, 0), box.widget().children.items.len);
    }

    // 2. Ui.runPosted callback destroying Ui itself does not UAF on return.
    {
        if (platform.backend != .headless) return error.SkipZigTest;
        var p: platform.Platform = undefined;
        try p.init(gpa, std.testing.io, .{});
        defer p.deinit();
        const ui = try Ui.create(gpa, &p, .{ .window = .{ .width = 200, .height = 100 }, .theme_mode = .light });
        const Teardown = struct {
            ran: bool = false,
            fn run(self: *@This(), u: *Ui) void {
                self.ran = true;
                u.destroy();
            }
        };
        var td: Teardown = .{};
        ui.post(.of(Teardown, &td, Teardown.run));
        ui.runPosted();
        try expect(td.ran);
    }

    // 3. TreeView on_expand removing the expanding node does not UAF, and stale a11y item queries return null.
    {
        var f: Fixture = .{};
        try f.init(300, 200);
        defer f.deinit();
        const Dropper = struct {
            fn onExpand(_: *@This(), tv: *controls.TreeView) void {
                if (tv.expanding) |n| tv.remove(n);
            }
        };
        var drop: Dropper = .{};
        const tv = try controls.TreeView.create(gpa, .{ .on_expand = .of(Dropper, &drop, Dropper.onExpand) });
        f.ui.setRoot(tv.widget());
        const n = try tv.add(null, "gone");
        n.lazy = true;
        f.layout();
        const a11y_tree = f.ui.accessTree();
        const stale_node = f.ui.a11yNode(tv.widget(), @intFromPtr(n));
        try expect(a11y_tree.bounds(stale_node) != null);
        tv.setExpanded(n, true); // removes `n` inside on_expand
        try expectEqual(@as(usize, 0), tv.visibleRows().len);
        try expect(a11y_tree.bounds(stale_node) == null);
        try expect(a11y_tree.navigate(stale_node, .parent) == null);
    }
}

test "tree view: scroll_mode .center keeps selection centered and stays steady on click" {
    var f: Fixture = .{};
    // 328 tall - 2*4 pad_y = 320 view height (10 rows of 32 -> half = 144).
    try f.init(300, 328);
    defer f.deinit();
    const tv = try controls.TreeView.create(gpa, .{ .scroll_mode = .center });
    var nodes: [25]*controls.TreeNode = undefined;
    var buf: [16]u8 = undefined;
    for (0..25) |i| {
        nodes[i] = try tv.add(null, std.fmt.bufPrint(&buf, "Node {d}", .{i}) catch unreachable);
    }
    const child = try tv.add(nodes[10], "Child 0");
    nodes[10].expanded = true;

    // Selecting before first layout defers and centers once laid out.
    tv.select(nodes[15]);
    f.ui.setRoot(tv.widget());
    f.ui.setFocus(tv.widget());
    f.layout();
    // nodes[15] is at flat row 16 (child sits under nodes[10]); centered = 16*32 - 144 = 368.
    try expectEqual(@as(f32, 368), tv.offset);

    // Jump to top and walk down: rows 0..4 stay at 0, row 5 centers at 16.
    f.press(.home, .{});
    try expectEqual(@as(f32, 0), tv.offset);
    for (0..4) |_| f.press(.down, .{});
    try expectEqual(@as(f32, 0), tv.offset);
    f.press(.down, .{});
    try expectEqual(@as(f32, 16), tv.offset);
    f.press(.down, .{});
    try expectEqual(@as(f32, 48), tv.offset);

    // Click visible row 9 (nodes[9]) near the bottom: viewport does not jump.
    f.click(60, 4 + 9 * 32 - 48 + 16);
    try expectEqual(nodes[9], tv.selected.?);
    try expectEqual(@as(f32, 48), tv.offset);

    // Non-reversing Up walks back toward center without scrolling down, then sticks.
    for (0..3) |_| f.press(.up, .{});
    try expectEqual(nodes[6], tv.selected.?);
    try expectEqual(@as(f32, 48), tv.offset);
    f.press(.up, .{});
    try expectEqual(nodes[5], tv.selected.?);
    try expectEqual(@as(f32, 16), tv.offset);

    // Right from expanded branch steps into child (downward) and Left returns to parent (upward).
    tv.select(nodes[10]);
    try expectEqual(@as(f32, 10 * 32 - 144), tv.offset);
    f.press(.right, .{});
    try expectEqual(child, tv.selected.?);
    try expectEqual(@as(f32, 11 * 32 - 144), tv.offset);
    f.press(.left, .{});
    try expectEqual(nodes[10], tv.selected.?);
    try expectEqual(@as(f32, 10 * 32 - 144), tv.offset);

    // Switching back to .edge disables centering.
    tv.setScrollMode(.edge);
    const before = tv.offset;
    f.press(.down, .{});
    try expectEqual(before, tv.offset);
}
