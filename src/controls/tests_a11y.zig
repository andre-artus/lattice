//! Headless tests for the accessibility tree: what assistive technology sees (roles,
//! names, values, the order of nodes), what it can do (invoke, toggle, set values, select)
//! and what it's told (focus and property changes), for widgets and for the items lists,
//! tabs, trees and the grid draw themselves.

const std = @import("std");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const controls = @import("root.zig");
const dg = controls.datagrid;
const Ui = core.Ui;
const a11y = core.a11y;
const Node = a11y.Node;

const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expect = std.testing.expect;

const Fixture = struct {
    platform: platform.Platform = undefined,
    ui: *Ui = undefined,
    count: u32 = 0,

    fn init(self: *Fixture) !void {
        if (platform.backend != .headless) return error.SkipZigTest;
        try self.platform.init(gpa, std.testing.io, .{});
        errdefer self.platform.deinit();
        self.ui = try Ui.create(gpa, &self.platform, .{ .window = .{ .width = 600, .height = 400 }, .theme_mode = .light });
    }
    fn deinit(self: *Fixture) void {
        self.ui.destroy();
        self.platform.deinit();
    }
    fn setRoot(self: *Fixture, w: *core.Widget) void {
        self.ui.setRoot(w);
        self.ui.layoutIfNeeded();
    }
    fn tree(self: *Fixture) a11y.Tree {
        return self.window().access_tree.?;
    }
    fn window(self: *Fixture) *platform.Window {
        return self.ui.window.?;
    }
    fn node(self: *Fixture, w: *core.Widget) Node {
        return self.ui.a11yNode(w, 0);
    }
    fn info(self: *Fixture, n: Node) a11y.Info {
        return self.tree().describe(n).?;
    }
    fn nav(self: *Fixture, n: Node, d: a11y.Dir) Node {
        return self.tree().navigate(n, d).?;
    }
    fn bumpCheck(self: *Fixture, _: *controls.CheckBox) void {
        self.count += 1;
    }
    fn bumpButton(self: *Fixture, _: *controls.Button) void {
        self.count += 1;
    }
    fn bumpList(self: *Fixture, _: *controls.ListBox) void {
        self.count += 1;
    }
    /// The notifications so far, then forgets them.
    fn takeLog(self: *Fixture) []a11y.Notification {
        const items = self.window().a11y_log.items;
        self.window().a11y_log.items.len = 0;
        return items;
    }
};

fn hasFocus(log: []const a11y.Notification, n: Node) bool {
    for (log) |e| if (e == .focus and e.focus.eql(n)) return true;
    return false;
}

fn hasChange(log: []const a11y.Notification, n: Node, c: a11y.Change) bool {
    for (log) |e| if (e == .property and e.property.node.eql(n) and e.property.change == c) return true;
    return false;
}

test "the tree follows the widgets, in order, skipping hidden ones" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const label = try controls.Label.create(gpa, .{ .text = "Name" });
    const box = try controls.TextBox.create(gpa, .{ .text = "Ada" });
    const check = try controls.CheckBox.create(gpa, .{ .text = "&Agree" });
    const ok = try controls.Button.create(gpa, .{ .text = "OK" });
    const stack = try controls.Stack.create(gpa, .{ .children = &.{ label.widget(), box.widget(), check.widget(), ok.widget() } });
    f.setRoot(stack.widget());
    try box.base.setAccessibleName("Your name");

    const t = f.tree();
    const root = t.root().?;
    try expect(root.eql(f.node(stack.widget())));
    try expectEqual(a11y.Role.group, f.info(root).role);
    try expectEqual(@as(?Node, null), t.navigate(root, .parent));

    const first = f.nav(root, .first_child);
    try expectEqual(a11y.Role.text, f.info(first).role);
    try expectEqualStrings("Name", f.info(first).name);

    const edit = f.nav(first, .next);
    const ei = f.info(edit);
    try expectEqual(a11y.Role.text_box, ei.role);
    try expectEqualStrings("Your name", ei.name);
    try expectEqualStrings("Ada", ei.value.?);
    try expect(ei.focusable);
    try expect(f.nav(edit, .parent).eql(root));

    const cb = f.nav(edit, .next);
    try expectEqualStrings("Agree", f.info(cb).name);
    try expectEqual(@as(u8, 'a'), f.info(cb).access_key);
    try expectEqual(a11y.Toggle.off, f.info(cb).toggle);

    const last = f.nav(root, .last_child);
    try expect(last.eql(f.node(ok.widget())));
    try expect(f.info(last).invokable);
    try expect(f.nav(last, .prev).eql(cb));
    try expectEqual(@as(?Node, null), t.navigate(last, .next));

    // Hidden widgets aren't there.
    check.base.setVisible(false);
    try expect(f.nav(edit, .next).eql(last));
    try expect(!t.exists(cb));

    // Bounds are in window coordinates; the hit test finds the widget.
    const r = t.bounds(last).?;
    try expectEqual(ok.base.absoluteBounds(), r);
    try expect(t.hit(r.center()).?.eql(last));
}

test "actions: invoke, toggle, set a value, focus" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const box = try controls.TextBox.create(gpa, .{});
    const ro = try controls.TextBox.create(gpa, .{ .text = "fixed", .read_only = true });
    const check = try controls.CheckBox.create(gpa, .{ .text = "Agree", .on_change = .of(Fixture, &f, Fixture.bumpCheck) });
    const ok = try controls.Button.create(gpa, .{ .text = "OK", .on_click = .of(Fixture, &f, Fixture.bumpButton) });
    const slider = try controls.Slider.create(gpa, .{ .min = 0, .max = 10, .value = 2 });
    const stack = try controls.Stack.create(gpa, .{ .children = &.{ box.widget(), ro.widget(), check.widget(), ok.widget(), slider.widget() } });
    f.setRoot(stack.widget());
    const t = f.tree();

    try expect(t.act(f.node(ok.widget()), .invoke));
    try expectEqual(@as(u32, 1), f.count);
    try expect(t.act(f.node(check.widget()), .toggle));
    try expectEqual(@as(u32, 2), f.count);
    try expectEqual(a11y.Toggle.on, f.info(f.node(check.widget())).toggle);
    // Neither moved the focus.
    try expectEqual(@as(?*core.Widget, null), f.ui.focused);

    try expect(t.act(f.node(box.widget()), .{ .set_value = "typed" }));
    try expectEqualStrings("typed", box.text());
    try expect(!t.act(f.node(ro.widget()), .{ .set_value = "nope" }));
    try expectEqualStrings("fixed", ro.text());
    try expect(f.info(f.node(ro.widget())).read_only);

    const si = f.info(f.node(slider.widget()));
    try expectEqual(@as(f64, 2), si.range.?.value);
    try expectEqual(@as(f64, 10), si.range.?.max);
    try expect(t.act(f.node(slider.widget()), .{ .set_range = 7 }));
    try expectEqual(@as(f64, 7), slider.value);

    try expect(t.act(f.node(box.widget()), .focus));
    try expectEqual(box.widget(), f.ui.focused.?);
    try expect(t.focus().?.eql(f.node(box.widget())));
    try expect(f.info(f.node(box.widget())).focused);

    // Disabled widgets refuse.
    ok.base.setEnabled(false);
    try expect(!t.act(f.node(ok.widget()), .invoke));
    try expect(f.info(f.node(ok.widget())).disabled);
}

test "focus and property changes are reported while a client listens" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const box = try controls.TextBox.create(gpa, .{});
    const check = try controls.CheckBox.create(gpa, .{ .text = "Agree" });
    const stack = try controls.Stack.create(gpa, .{ .children = &.{ box.widget(), check.widget() } });
    f.setRoot(stack.widget());

    // Nobody listening: nothing is sent.
    f.ui.setFocus(box.widget());
    try expectEqual(@as(usize, 0), f.takeLog().len);

    f.window().a11y_listening = true;
    f.ui.setFocus(check.widget());
    try expect(hasFocus(f.takeLog(), f.node(check.widget())));
    check.setChecked(true);
    try expect(hasChange(f.takeLog(), f.node(check.widget()), .toggle));
    try box.setText("x");
    try expect(hasChange(f.takeLog(), f.node(box.widget()), .value));
}

test "a node outlives its widget harmlessly" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const ok = try controls.Button.create(gpa, .{ .text = "OK" });
    const stack = try controls.Stack.create(gpa, .{ .children = &.{ok.widget()} });
    f.setRoot(stack.widget());
    const n = f.node(ok.widget());
    try expect(f.tree().exists(n));
    ok.base.destroy();
    try expect(!f.tree().exists(n));
    try expectEqual(@as(?a11y.Info, null), f.tree().describe(n));
    try expect(!f.tree().act(n, .invoke));
    try expectEqual(@as(?Node, null), f.tree().navigate(n, .parent));
    // A new widget gets a new id.
    const other = try controls.Button.create(gpa, .{ .text = "Other" });
    try stack.base.addChild(other.widget());
    try expect(f.node(other.widget()).id != n.id);
}

test "list items: names, selection, focus, hits" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const list = try controls.ListBox.create(gpa, .{ .items = &.{ "Apple", "Banana", "Cherry" }, .on_select = .of(Fixture, &f, Fixture.bumpList) });
    f.setRoot(list.widget());
    const t = f.tree();
    const ln = f.node(list.widget());
    try expect(f.info(ln).selection);

    const first = f.nav(ln, .first_child);
    try expectEqual(@as(u64, 1), first.item);
    const fi = f.info(first);
    try expectEqual(a11y.Role.list_item, fi.role);
    try expectEqualStrings("Apple", fi.name);
    try expectEqual(@as(usize, 1), fi.position);
    try expectEqual(@as(usize, 3), fi.set_size);
    try expect(f.nav(first, .parent).eql(ln));
    const second = f.nav(first, .next);
    try expectEqualStrings("Banana", f.info(second).name);
    try expect(f.nav(f.nav(second, .next), .prev).eql(second));

    try expect(t.act(second, .select));
    try expectEqual(@as(?usize, 1), list.selectedIndex());
    try expectEqual(@as(u32, 1), f.count);
    try expect(f.info(second).selected);
    var sel: [4]Node = undefined;
    try expectEqual(@as(usize, 1), t.selection(ln, &sel));
    try expect(sel[0].eql(second));
    try expect(t.container(second).?.eql(ln));

    // Focus on the list is focus on its current item, and moving it is reported.
    f.window().a11y_listening = true;
    f.ui.setFocus(list.widget());
    try expect(t.focus().?.eql(second));
    _ = f.takeLog();
    f.window().inject(.{ .key_down = .{ .key = .down, .mods = .{} } });
    const third: Node = .{ .id = ln.id, .item = 3 };
    try expect(hasFocus(f.takeLog(), third));
    try expect(f.info(third).focused);

    const r = t.bounds(first).?;
    try expect(t.hit(r.center()).?.eql(first));
}

test "tree items nest, expand and collapse" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const tv = try controls.TreeView.create(gpa, .{});
    const fruit = try tv.add(null, "Fruit");
    _ = try tv.add(fruit, "Apple");
    const pear = try tv.add(fruit, "Pear");
    _ = try tv.add(null, "Vegetables");
    f.setRoot(tv.widget());
    const t = f.tree();
    const root = f.node(tv.widget());

    const top = f.nav(root, .first_child);
    const ti = f.info(top);
    try expectEqual(a11y.Role.tree_item, ti.role);
    try expectEqualStrings("Fruit", ti.name);
    try expectEqual(a11y.Expand.collapsed, ti.expand);
    try expectEqual(@as(usize, 1), ti.level);
    try expectEqual(@as(?Node, null), t.navigate(top, .first_child));
    try expectEqualStrings("Vegetables", f.info(f.nav(top, .next)).name);

    try expect(t.act(top, .expand));
    try expect(fruit.expanded);
    try expectEqual(a11y.Expand.expanded, f.info(top).expand);
    const child = f.nav(top, .first_child);
    try expectEqualStrings("Apple", f.info(child).name);
    try expectEqual(@as(usize, 2), f.info(child).level);
    try expectEqual(a11y.Expand.leaf, f.info(child).expand);
    try expect(f.nav(child, .parent).eql(top));
    const pn = f.nav(top, .last_child);
    try expectEqual(@as(u64, @intFromPtr(pear)), pn.item);

    try expect(t.act(pn, .select));
    try expectEqual(pear, tv.selected.?);
    try expect(t.act(top, .collapse));
    // Collapsing hid Pear: its node is gone and the selection moved up.
    try expect(!t.exists(pn));
    try expectEqual(fruit, tv.selected.?);
}

test "tabs are items, followed by the shown page" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const one = try controls.Label.create(gpa, .{ .text = "Page one" });
    const two = try controls.Label.create(gpa, .{ .text = "Page two" });
    const tabs = try controls.TabView.create(gpa, .{ .pages = &.{ .{ .title = "&General", .content = one.widget() }, .{ .title = "Advanced", .content = two.widget() } } });
    f.setRoot(tabs.widget());
    const t = f.tree();
    const root = f.node(tabs.widget());

    const general = f.nav(root, .first_child);
    try expectEqual(a11y.Role.tab_item, f.info(general).role);
    try expectEqualStrings("General", f.info(general).name);
    try expect(f.info(general).selected);
    const advanced = f.nav(general, .next);
    try expect(f.nav(advanced, .next).eql(f.node(one.widget())));
    try expect(f.nav(root, .last_child).eql(f.node(one.widget())));
    try expect(f.nav(f.node(one.widget()), .prev).eql(advanced));

    try expect(t.act(advanced, .select));
    try expectEqual(@as(usize, 1), tabs.selected);
    try expect(f.nav(advanced, .next).eql(f.node(two.widget())));
}

const Table = struct {
    names: [5][]const u8 = .{ "Ada", "Grace", "Alan", "Edsger", "Barbara" },
    ages: [5]i64 = .{ 36, 85, 41, 72, 60 },
    pub fn rowCount(_: *Table) usize {
        return 5;
    }
    pub fn cell(self: *Table, row: usize, field: usize, _: []u8) dg.CellValue {
        return if (field == 0) .{ .text = self.names[row] } else .{ .int = self.ages[row] };
    }
    pub fn setCell(self: *Table, row: usize, field: usize, v: dg.CellValue) bool {
        if (field != 1 or v != .int) return false;
        self.ages[row] = v.int;
        return true;
    }
};

test "the grid: header, rows and cells, with grid and table patterns" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var table: Table = .{};
    const grid = try dg.DataGrid.create(gpa, .{
        .source = .of(Table, &table),
        .columns = &.{
            .{ .title = "Name", .field = 0, .width = 150, .editor = .none },
            .{ .title = "Age", .field = 1, .width = 100 },
        },
    });
    f.setRoot(grid.widget());
    const t = f.tree();
    const g = f.node(grid.widget());
    const gi = f.info(g);
    try expectEqual(a11y.Role.grid, gi.role);
    try expectEqual(@as(usize, 5), gi.grid.?.rows);
    try expectEqual(@as(usize, 2), gi.grid.?.cols);

    const header = f.nav(g, .first_child);
    try expectEqual(a11y.Role.header, f.info(header).role);
    const name_h = f.nav(header, .first_child);
    try expectEqualStrings("Name", f.info(name_h).name);
    try expectEqualStrings("Age", f.info(f.nav(name_h, .next)).name);
    try expect(t.columnHeader(g, 1).?.eql(f.nav(name_h, .next)));

    const row0 = f.nav(header, .next);
    try expectEqual(a11y.Role.data_item, f.info(row0).role);
    try expectEqualStrings("Ada", f.info(row0).name);
    const c00 = f.nav(row0, .first_child);
    const ci = f.info(c00);
    try expectEqual(a11y.Role.grid_cell, ci.role);
    try expectEqualStrings("Ada", ci.value.?);
    try expect(ci.read_only);
    try expectEqual(@as(usize, 0), ci.cell.?.row);
    try expect(t.container(c00).?.eql(g));
    try expect(f.nav(c00, .parent).eql(row0));

    const c31 = t.cell(g, 3, 1).?;
    try expectEqualStrings("72", f.info(c31).value.?);
    try expect(!f.info(c31).read_only);
    try expect(t.act(c31, .{ .set_value = "73" }));
    try expectEqual(@as(i64, 73), table.ages[3]);
    try expect(!t.act(c00, .{ .set_value = "Bob" }));

    // The current cell is the focused node; moving it is reported.
    f.window().a11y_listening = true;
    f.ui.setFocus(grid.widget());
    try expect(t.act(c31, .select));
    try expect(t.focus().?.eql(c31));
    f.window().inject(.{ .key_down = .{ .key = .up, .mods = .{} } });
    try expect(hasFocus(f.takeLog(), t.cell(g, 2, 1).?));
    var sel: [4]Node = undefined;
    try expectEqual(@as(usize, 1), t.selection(g, &sel));
    try expect(sel[0].eql(t.cell(g, 2, 1).?));

    // Hit test and bounds agree.
    const r = t.bounds(c00).?;
    try expect(t.hit(r.center()).?.eql(c00));
    const hr = t.bounds(name_h).?;
    try expect(t.hit(hr.center()).?.eql(name_h));

    // Invoking a column header sorts by it.
    try expect(t.act(f.nav(name_h, .next), .invoke));
    try expectEqualStrings("36", f.info(t.cell(g, 0, 1).?).value.?);
}

test "menu bar items open their menus" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const bar = try controls.MenuBar.create(gpa, .{});
    const file = try bar.addMenu("&File");
    _ = try file.add(.{ .text = "&Open", .shortcut = "Ctrl+O" });
    _ = try bar.addMenu("&Edit");
    const stack = try controls.Stack.create(gpa, .{ .children = &.{bar.widget()} });
    f.setRoot(stack.widget());
    const t = f.tree();
    const bn = f.node(bar.widget());
    try expectEqual(a11y.Role.menu_bar, f.info(bn).role);
    const fm = f.nav(bn, .first_child);
    try expectEqualStrings("File", f.info(fm).name);
    try expectEqual(a11y.Expand.collapsed, f.info(fm).expand);
    try expect(t.act(fm, .expand));
    try expectEqual(a11y.Expand.expanded, f.info(fm).expand);

    // The open menu lives in its own popup window, with its own tree.
    const list = bar.controller.list(0).?;
    const pui = list.base.ui.?;
    const pt = pui.accessTree();
    const mn = pui.a11yNode(&list.base, 0);
    const open = pt.navigate(mn, .first_child).?;
    const oi = pt.describe(open).?;
    try expectEqual(a11y.Role.menu_item, oi.role);
    try expectEqualStrings("Open", oi.name);
    try expect(oi.invokable);
    try expect(oi.focused); // opened from the keyboard: the first item is highlighted
}
