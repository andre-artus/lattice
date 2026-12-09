//! Widget tests on the headless backend: layout, pointer and keyboard routing, focus,
//! access keys. Headless text is 0.5 em per character and 1.25 em per line, so body text
//! (14 DIPs) is 7 DIPs per character and 17.5 DIPs tall.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const platform = @import("../platform/root.zig");
const core = @import("../core/root.zig");
const controls = @import("root.zig");
const Ui = core.Ui;
const Widget = core.Widget;
const Label = controls.Label;
const Button = controls.Button;
const CheckBox = controls.CheckBox;
const Stack = controls.Stack;
const Grid = controls.Grid;

const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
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
    fn down(self: *Fixture, x: f32, y: f32) void {
        self.move(x, y);
        self.window().inject(.{ .pointer_down = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = .{} } });
    }
    fn up(self: *Fixture, x: f32, y: f32) void {
        self.window().inject(.{ .pointer_up = .{ .pos = .{ .x = x, .y = y }, .button = .left, .mods = .{} } });
    }
    fn click(self: *Fixture, x: f32, y: f32) void {
        self.down(x, y);
        self.up(x, y);
    }
    fn press(self: *Fixture, key: platform.Key, mods: platform.Mods) void {
        self.window().inject(.{ .key_down = .{ .key = key, .mods = mods } });
        self.window().inject(.{ .key_up = .{ .key = key, .mods = mods } });
    }
};

const Counter = struct {
    clicks: u32 = 0,
    changes: u32 = 0,
    fn onClick(self: *Counter, _: *Button) void {
        self.clicks += 1;
    }
    fn onChange(self: *Counter, _: *CheckBox) void {
        self.changes += 1;
    }
};

test "stack layout: padding, spacing, margins, alignment" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    const a = try Label.create(gpa, .{ .text = "abc" });
    const b = try Label.create(gpa, .{ .text = "hello", .layout = .{ .margin = .{ .top = 2 } } });
    const ok = try Button.create(gpa, .{ .text = "OK" });
    const stack = try Stack.create(gpa, .{
        .spacing = 4,
        .layout = .{ .padding = .all(10) },
        .children = &.{ a.widget(), b.widget(), ok.widget() },
    });
    f.ui.setRoot(stack.widget());
    f.ui.layoutIfNeeded();

    try expectEqual(core.widget.Widget, @TypeOf(stack.base));
    try expectEqual(gfxRect(0, 0, 400, 300), stack.base.bounds);
    try expectEqual(gfxRect(10, 10, 380, 17.5), a.base.bounds);
    try expectEqual(gfxRect(10, 33.5, 380, 17.5), b.base.bounds);
    try expectEqual(gfxRect(10, 55, 72, 32), ok.base.bounds);
}

test "grid layout: fixed, auto and star tracks" {
    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();
    const name = try Label.create(gpa, .{ .text = "abcd", .layout = .{ .col = 1 } });
    const fill = try Button.create(gpa, .{ .text = "x", .layout = .{ .row = 1, .col = 2 } });
    const grid = try Grid.create(gpa, .{
        .columns = &.{ .{ .fixed = 100 }, .auto, .fill },
        .rows = &.{ .auto, .fill },
        .column_spacing = 10,
        .children = &.{ name.widget(), fill.widget() },
    });
    f.ui.setRoot(grid.widget());
    f.ui.layoutIfNeeded();

    try expectEqual(gfxRect(110, 0, 28, 17.5), name.base.bounds);
    // The button keeps its start alignment inside the star cell.
    try expectEqual(@as(f32, 148), fill.base.bounds.x);
    try expectEqual(@as(f32, 17.5), fill.base.bounds.y);
    fill.base.layout.align_x = .stretch;
    fill.base.layout.align_y = .stretch;
    fill.base.invalidateLayout();
    f.ui.layoutIfNeeded();
    try expectEqual(gfxRect(148, 17.5, 252, 282.5), fill.base.bounds);
}

test "grid skips column pass for fixed/star tracks under finite width" {
    const Probe = struct {
        base: core.Widget,
        measures: usize = 0,
        want: gfx.Size,
        const vt: core.VTable = .{ .destroy = destroy, .measure = measure };
        fn create(want: gfx.Size, layout: core.Layout) !*@This() {
            const s = try gpa.create(@This());
            s.* = .{ .base = .init(&vt, gpa, layout), .want = want };
            return s;
        }
        fn destroy(w: *core.Widget) void {
            gpa.destroy(w.as(@This()));
        }
        fn measure(w: *core.Widget, _: *core.Ui, _: gfx.Size) gfx.Size {
            const s = w.as(@This());
            s.measures += 1;
            return s.want;
        }
    };

    var f: Fixture = .{};
    try f.init(400, 300);
    defer f.deinit();

    const fixed_p = try Probe.create(.{ .w = 40, .h = 20 }, .{ .col = 0 });
    const auto_p = try Probe.create(.{ .w = 60, .h = 20 }, .{ .col = 1 });
    const star_p = try Probe.create(.{ .w = 80, .h = 20 }, .{ .col = 2 });
    const grid = try Grid.create(gpa, .{
        .columns = &.{ .{ .fixed = 100 }, .auto, .fill },
        .rows = &.{.auto},
        .children = &.{ &fixed_p.base, &auto_p.base, &star_p.base },
    });
    f.ui.setRoot(grid.widget());
    f.ui.layoutIfNeeded();

    // Finite width: only the .auto child is measured in pass 1; fixed and star run once.
    try expectEqual(@as(usize, 1), fixed_p.measures);
    try expectEqual(@as(usize, 2), auto_p.measures);
    try expectEqual(@as(usize, 1), star_p.measures);
    try expectEqual(gfxRect(0, 0, 100, 20), fixed_p.base.bounds);
    try expectEqual(gfxRect(100, 0, 60, 20), auto_p.base.bounds);
    try expectEqual(gfxRect(160, 0, 240, 20), star_p.base.bounds);

    // Unbounded width: .star is measured in pass 1 too so proportional sizing works.
    fixed_p.measures = 0;
    auto_p.measures = 0;
    star_p.measures = 0;
    const inf = std.math.inf(f32);
    const sz = grid.widget().measure(f.ui, .{ .w = inf, .h = inf });
    try expectEqual(@as(f32, 240), sz.w); // 100 fixed + 60 auto + 80 star content
    try expectEqual(@as(usize, 1), fixed_p.measures);
    try expectEqual(@as(usize, 2), auto_p.measures);
    try expectEqual(@as(usize, 2), star_p.measures);
}

test "pointer: click inside fires, release outside doesn't" {
    var f: Fixture = .{};
    try f.init(300, 200);
    defer f.deinit();
    var n: Counter = .{};
    const b = try Button.create(gpa, .{ .text = "Go", .on_click = .of(Counter, &n, Counter.onClick) });
    f.ui.setRoot(b.widget()); // at 0,0, 72 x 32
    f.click(10, 10);
    try expectEqual(1, n.clicks);
    try expect(b.base.flags.focused); // clicking focuses
    try expect(!f.ui.focus_visible); // ...without a focus ring

    f.down(10, 10);
    try expect(b.base.flags.pressed);
    try expect(f.ui.captured == &b.base);
    f.move(200, 150); // dragged off: still captured
    try expect(!b.base.flags.hovered);
    f.up(200, 150);
    try expectEqual(1, n.clicks);
    try expect(!b.base.flags.pressed);
    try expect(f.ui.captured == null);
}

test "pointer: captured moves defer layout until paint" {
    var f: Fixture = .{};
    try f.init(300, 100);
    defer f.deinit();
    const State = struct {
        lbl: *Label,
        buf: [16]u8 = undefined,
        fn onChange(self: *@This(), s: *controls.Slider) void {
            const t = std.fmt.bufPrint(&self.buf, "{d:.0}%", .{s.value}) catch return;
            self.lbl.setText(t) catch {};
        }
    };
    const lbl = try Label.create(gpa, .{ .text = "0%" });
    var st: State = .{ .lbl = lbl };
    const sl = try controls.Slider.create(gpa, .{
        .min = 0,
        .max = 100,
        .value = 0,
        .step = 1,
        .on_change = .of(State, &st, State.onChange),
        .layout = .{ .width = 220 },
    });
    const row = try Stack.create(gpa, .{ .axis = .horizontal, .children = &.{ sl.widget(), lbl.widget() } });
    f.ui.setRoot(row.widget());
    f.ui.layoutIfNeeded();

    const b = sl.base.absoluteBounds();
    const y = b.y + b.h / 2;
    f.down(b.x + 10, y);
    try expect(f.ui.captured == sl.widget());
    // Moving across the slider dirties layout via lbl.setText, but captured pointer_move
    // must NOT run layoutIfNeeded synchronously (needs_layout stays true until paint).
    for (1..10) |i| {
        const x = b.x + 10 + @as(f32, @floatFromInt(i)) * 20;
        f.window().inject(.{ .pointer_move = .{ .pos = .{ .x = x, .y = y }, .mods = .{}, .buttons = .{ .left = true } } });
        try expect(f.ui.needs_layout);
    }
    try f.window().paint();
    try expect(!f.ui.needs_layout);
    f.up(b.x + 190, y);
}

test "hover enters and leaves along the chain" {
    var f: Fixture = .{};
    try f.init(300, 200);
    defer f.deinit();
    const b = try Button.create(gpa, .{ .text = "Go" });
    const stack = try Stack.create(gpa, .{ .children = &.{b.widget()} });
    f.ui.setRoot(stack.widget());
    f.move(5, 5);
    try expect(b.base.flags.hovered and stack.base.flags.hovered);
    f.move(250, 150);
    try expect(!b.base.flags.hovered and stack.base.flags.hovered);
    f.window().inject(.pointer_leave);
    try expect(!stack.base.flags.hovered);
    try expect(f.ui.hovered == null);
}

test "keyboard: Tab order, Space, Enter, Shift+Tab" {
    var f: Fixture = .{};
    try f.init(300, 200);
    defer f.deinit();
    var n: Counter = .{};
    const one = try Button.create(gpa, .{ .text = "One", .on_click = .of(Counter, &n, Counter.onClick) });
    const two = try Button.create(gpa, .{ .text = "Two", .on_click = .of(Counter, &n, Counter.onClick) });
    const cb = try CheckBox.create(gpa, .{ .text = "Check", .on_change = .of(Counter, &n, Counter.onChange) });
    const hidden = try Button.create(gpa, .{ .text = "Hidden" });
    hidden.base.flags.visible = false;
    const stack = try Stack.create(gpa, .{ .children = &.{ one.widget(), hidden.widget(), two.widget(), cb.widget() } });
    f.ui.setRoot(stack.widget());

    f.press(.tab, .{});
    try expect(f.ui.focused == &one.base);
    try expect(f.ui.focus_visible);
    f.press(.space, .{});
    try expectEqual(1, n.clicks);
    f.press(.tab, .{});
    try expect(f.ui.focused == &two.base); // the hidden button is skipped
    f.press(.enter, .{});
    try expectEqual(2, n.clicks);
    f.press(.tab, .{});
    try expect(f.ui.focused == &cb.base);
    f.press(.enter, .{}); // Enter doesn't toggle a check box
    try expectEqual(0, n.changes);
    f.press(.space, .{});
    try expectEqual(1, n.changes);
    try expect(cb.isChecked());
    f.press(.tab, .{});
    try expect(f.ui.focused == &one.base); // wraps
    f.press(.tab, .{ .shift = true });
    try expect(f.ui.focused == &cb.base);
}

test "access keys activate buttons and focus a label's target" {
    var f: Fixture = .{};
    try f.init(300, 200);
    defer f.deinit();
    var n: Counter = .{};
    const save = try Button.create(gpa, .{ .text = "&Save", .on_click = .of(Counter, &n, Counter.onClick) });
    const cb = try CheckBox.create(gpa, .{ .text = "Enabled", .on_change = .of(Counter, &n, Counter.onChange) });
    const lbl = try Label.create(gpa, .{ .text = "&Name", .target = cb.widget() });
    const stack = try Stack.create(gpa, .{ .children = &.{ save.widget(), lbl.widget(), cb.widget() } });
    f.ui.setRoot(stack.widget());

    f.window().inject(.{ .key_down = .{ .key = .alt, .mods = .{ .alt = true } } });
    try expect(f.ui.show_access_keys);
    f.press(.s, .{ .alt = true });
    try expectEqual(1, n.clicks);
    try expect(f.ui.focused == &save.base);
    f.press(.n, .{ .alt = true });
    try expect(f.ui.focused == &cb.base);
    try expectEqual(0, n.changes);
    f.press(.q, .{ .alt = true }); // nothing has q
    try expect(f.ui.focused == &cb.base);
}

test "check box states and disabled controls" {
    var f: Fixture = .{};
    try f.init(300, 200);
    defer f.deinit();
    var n: Counter = .{};
    const cb = try CheckBox.create(gpa, .{ .text = "Tri", .three_state = true, .on_change = .of(Counter, &n, Counter.onChange) });
    const off = try Button.create(gpa, .{ .text = "Off", .enabled = false, .on_click = .of(Counter, &n, Counter.onClick) });
    const stack = try Stack.create(gpa, .{ .children = &.{ cb.widget(), off.widget() } });
    f.ui.setRoot(stack.widget());

    cb.toggle();
    try expectEqual(controls.CheckState.checked, cb.state);
    cb.toggle();
    try expectEqual(controls.CheckState.indeterminate, cb.state);
    cb.toggle();
    try expectEqual(controls.CheckState.unchecked, cb.state);
    try expectEqual(3, n.changes);
    cb.setChecked(true); // programmatic: no callback
    try expectEqual(3, n.changes);

    const info = cb.base.describe();
    try expectEqual(core.a11y.Role.checkbox, info.role);
    try expectEqual(core.a11y.Toggle.on, info.toggle);
    try expect(info.focusable and !info.disabled);

    const r = off.base.absoluteBounds();
    f.click(r.x + 5, r.y + 5);
    try expectEqual(0, n.clicks);
    try expect(off.base.describe().disabled);
    f.press(.tab, .{});
    f.press(.tab, .{});
    try expect(f.ui.focused == &cb.base); // the disabled button is no Tab stop
}

test "removing the focused widget clears focus; painting draws captions" {
    var f: Fixture = .{};
    try f.init(300, 200);
    defer f.deinit();
    const keep = try Button.create(gpa, .{ .text = "Keep" });
    const gone = try Button.create(gpa, .{ .text = "Gone" });
    const stack = try Stack.create(gpa, .{ .children = &.{ keep.widget(), gone.widget() } });
    f.ui.setRoot(stack.widget());
    f.ui.setFocus(gone.widget());
    gone.base.destroy();
    try expect(f.ui.focused == null);
    try expectEqual(1, stack.base.children.items.len);

    f.platform.run(); // headless: paints windows that need it
    var found = false;
    for (f.window().last_frame.items) |cmd| {
        if (cmd == .text and std.mem.eql(u8, cmd.text.text, "Keep")) found = true;
    }
    try expect(found);
}

fn gfxRect(x: f32, y: f32, w: f32, h: f32) @import("../gfx/root.zig").Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

test "events tunnel from the root, reach the target, then bubble until handled" {
    var f: Fixture = .{};
    try f.init(300, 200);
    defer f.deinit();

    const Probe = struct {
        base: Widget,
        tag: u8,
        log: *std.ArrayList(u8),
        handle_bubble: bool = false,
        const vt: core.VTable = .{ .destroy = destroyProbe, .event = onEvent };
        fn destroyProbe(w: *Widget) void {
            w.gpa.destroy(w.as(@This()));
        }
        fn onEvent(w: *Widget, ctx: *core.EventContext, e: core.Event) void {
            const self = w.as(@This());
            if (e != .key_down) return;
            const phase: u8 = switch (ctx.phase) {
                .tunnel => 't',
                .target => '*',
                .bubble => 'b',
            };
            self.log.appendSlice(gpa, &.{ self.tag, phase }) catch {};
            if (ctx.phase == .bubble and self.handle_bubble) ctx.handle();
        }
        fn make(tag: u8, log: *std.ArrayList(u8)) !*@This() {
            const p = try gpa.create(@This());
            p.* = .{ .base = .init(&vt, gpa, .{}), .tag = tag, .log = log };
            return p;
        }
    };
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(gpa);
    const outer = try Probe.make('A', &log);
    const middle = try Probe.make('B', &log);
    const inner = try Probe.make('C', &log);
    inner.base.flags.focusable = true;
    middle.handle_bubble = true;
    try middle.base.addChild(&inner.base);
    try outer.base.addChild(&middle.base);
    f.ui.setRoot(&outer.base);
    f.ui.setFocus(&inner.base);

    f.window().inject(.{ .key_down = .{ .key = .x, .mods = .{} } });
    // A never sees the bubble: B handled it.
    try std.testing.expectEqualStrings("AtBtC*Bb", log.items);
}
