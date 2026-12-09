//! Milestone 4: the standard control set in one window. A menu bar with shortcuts and
//! submenus, a tool bar with tooltips, tabs of controls (radio groups, toggle switches,
//! sliders, progress bars, number and password boxes, group boxes), a splitter with a
//! tree view, a context menu, modal dialogs, native message boxes and file pickers, and a
//! status bar.

const std = @import("std");
const lt = @import("lattice");

const App = struct {
    gpa: std.mem.Allocator,
    platform: *lt.Platform,
    ui: *lt.Ui = undefined,
    status: *lt.Label = undefined,
    status_buf: [256]u8 = undefined,
    volume: *lt.Label = undefined,
    volume_buf: [32]u8 = undefined,
    progress: *lt.ProgressBar = undefined,
    busy: *lt.ProgressBar = undefined,
    tree: *lt.TreeView = undefined,
    details: *lt.Label = undefined,
    details_buf: [256]u8 = undefined,
    status_bar: *lt.StatusBar = undefined,
    context: *lt.ContextMenu = undefined,
    name_buf: [64]u8 = undefined,

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.status_buf, fmt, args) catch return;
        self.status.setText(s) catch {};
    }

    // ------------------------------------------------------------ menu commands

    fn onNew(self: *App, _: *lt.MenuItem) void {
        self.setStatus("New document", .{});
    }
    fn onOpen(self: *App, _: *lt.MenuItem) void {
        self.openFiles();
    }
    fn onSaveAs(self: *App, _: *lt.MenuItem) void {
        self.saveFile();
    }
    fn onExit(self: *App, _: *lt.MenuItem) void {
        if (self.ui.window) |w| w.close();
    }
    fn onEdit(self: *App, item: *lt.MenuItem) void {
        self.setStatus("{s}", .{item.caption.text});
    }
    fn onTheme(self: *App, item: *lt.MenuItem) void {
        self.ui.setThemeMode(switch (item.tag) {
            0 => .system,
            1 => .light,
            else => .dark,
        });
        self.setStatus("Theme: {s}", .{item.caption.text});
    }
    fn onStatusBar(self: *App, item: *lt.MenuItem) void {
        self.status_bar.base.setVisible(item.checked);
    }
    fn onGpuReset(self: *App, _: *lt.MenuItem) void {
        // Drops every GPU resource, as a driver reset would; the next paint rebuilds them.
        self.ui.platform.deviceLost();
        self.setStatus("GPU resources dropped and rebuilt ({d} so far{s})", .{
            self.ui.platform.device_losses,
            if (self.ui.platform.software) ", now in software" else "",
        });
    }
    fn onAbout(self: *App, _: *lt.MenuItem) void {
        self.showAbout();
    }

    // ------------------------------------------------------------ dialogs

    fn openFiles(self: *App) void {
        const files = self.platform.openFiles(self.gpa, self.ui.window, .{
            .title = "Open",
            .multiple = true,
            .filters = &.{ .{ .name = "Text files", .pattern = "*.txt;*.md" }, .{ .name = "All files", .pattern = "*.*" } },
        }) catch |e| return self.setStatus("Open failed: {t}", .{e});
        const list = files orelse return self.setStatus("Open cancelled", .{});
        defer {
            for (list) |p| self.gpa.free(p);
            self.gpa.free(list);
        }
        if (list.len == 1) {
            self.setStatus("Opened {s}", .{list[0]});
        } else self.setStatus("Picked {d} files, first {s}", .{ list.len, list[0] });
    }

    fn saveFile(self: *App) void {
        const path = self.platform.saveFile(self.gpa, self.ui.window, .{
            .title = "Save as",
            .file_name = "untitled.txt",
            .default_ext = "txt",
            .filters = &.{.{ .name = "Text files", .pattern = "*.txt" }},
        }) catch |e| return self.setStatus("Save failed: {t}", .{e});
        const p = path orelse return self.setStatus("Save cancelled", .{});
        defer self.gpa.free(p);
        self.setStatus("Would save to {s}", .{p});
    }

    fn showAbout(self: *App) void {
        const body = lt.Label.create(self.gpa, .{
            .text = "lattice: a custom-drawn, retained-mode GUI library for Zig.\n\nEverything in this window is drawn by the library with Direct2D and DirectWrite; the file pickers and message boxes are the system's own.",
            .wrap = true,
        }) catch return;
        _ = lt.Dialog.show(self.gpa, self.ui, .{
            .title = "About lattice",
            .content = body.widget(),
            .buttons = &.{.{ .text = "Close", .result = lt.Dialog.ok, .default = true, .cancel = true }},
        }) catch {};
    }

    fn onMessage(self: *App, _: *lt.Button) void {
        const r = lt.Dialog.message(self.ui, .{
            .title = "lattice",
            .text = "Save changes to the document before closing?",
            .buttons = .yes_no_cancel,
            .icon = .question,
        });
        self.setStatus("Message box answer: {t}", .{r});
    }
    fn onOpenButton(self: *App, _: *lt.Button) void {
        self.openFiles();
    }
    fn onSaveButton(self: *App, _: *lt.Button) void {
        self.saveFile();
    }
    fn onFolder(self: *App, _: *lt.Button) void {
        const files = self.platform.openFiles(self.gpa, self.ui.window, .{ .title = "Pick a folder", .folders = true }) catch return;
        const list = files orelse return self.setStatus("No folder picked", .{});
        defer {
            for (list) |p| self.gpa.free(p);
            self.gpa.free(list);
        }
        self.setStatus("Folder: {s}", .{list[0]});
    }

    fn onRename(self: *App, _: *lt.Button) void {
        const name = lt.TextBox.create(self.gpa, .{ .text = "Untitled", .placeholder = "Name" }) catch return;
        const pw = lt.TextBox.create(self.gpa, .{ .password = true, .placeholder = "Password (optional)" }) catch {
            name.base.destroy();
            return;
        };
        const form = lt.Stack.create(self.gpa, .{ .spacing = 10, .children = &.{
            (lt.Label.create(self.gpa, .{ .text = "Give the document a new name.", .wrap = true }) catch return).widget(),
            name.widget(),
            pw.widget(),
        } }) catch return;
        _ = lt.Dialog.show(self.gpa, self.ui, .{
            .title = "Rename",
            .content = form.widget(),
            .buttons = &.{
                .{ .text = "&Rename", .result = lt.Dialog.ok, .default = true },
                .{ .text = "Cancel", .result = lt.Dialog.cancel, .cancel = true },
            },
            .on_result = .of(App, self, onRenamed),
        }) catch {};
    }

    fn onRenamed(self: *App, d: *lt.Dialog) void {
        if (d.result != lt.Dialog.ok) return self.setStatus("Rename cancelled", .{});
        // The form's second child is the name box.
        const name = d.content().children.items[1].as(lt.TextBox);
        const n = @min(name.text().len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], name.text()[0..n]);
        self.setStatus("Renamed to \"{s}\"", .{self.name_buf[0..n]});
    }

    // ------------------------------------------------------------ controls

    fn onSize(self: *App, r: *lt.RadioButton) void {
        self.setStatus("Size: {s}", .{r.caption.text});
    }
    fn onToggle(self: *App, t: *lt.ToggleSwitch) void {
        self.setStatus("{s}: {s}", .{ t.caption.text, if (t.on) "on" else "off" });
    }
    fn onVolume(self: *App, s: *lt.Slider) void {
        const txt = std.fmt.bufPrint(&self.volume_buf, "{d:.0}%", .{s.value}) catch return;
        self.volume.setText(txt) catch {};
        self.progress.setValue(@floatCast(s.value / 100));
    }
    fn onBusy(self: *App, c: *lt.CheckBox) void {
        self.busy.setIndeterminate(c.isChecked());
    }
    fn onDate(self: *App, p: *lt.DatePicker) void {
        var buf: [16]u8 = undefined;
        self.setStatus("Due date: {s}", .{if (p.date()) |d| d.iso(&buf) else "none"});
    }
    fn onTime(self: *App, p: *lt.TimePicker) void {
        if (p.time()) |t| self.setStatus("Start time: {d:0>2}:{d:0>2}", .{ t.hour, t.minute }) else self.setStatus("Start time: none", .{});
    }
    fn onCalendar(self: *App, c: *lt.Calendar) void {
        var buf: [16]u8 = undefined;
        self.setStatus("Calendar: {s}", .{if (c.selected) |d| d.iso(&buf) else "none"});
    }
    fn onNumber(self: *App, n: *lt.NumberBox) void {
        self.setStatus("Quantity: {d}", .{n.value});
    }
    fn onTab(self: *App, tv: *lt.TabView) void {
        self.setStatus("Tab {d}", .{tv.selected + 1});
    }
    fn onToolButton(self: *App, b: *lt.Button) void {
        self.setStatus("Tool: {s}", .{b.widget().tooltip orelse b.text()});
    }
    fn onTreeSelect(self: *App, tv: *lt.TreeView) void {
        const node = tv.selected orelse return;
        const s = std.fmt.bufPrint(&self.details_buf, "{s}\n\nDepth {d}, {d} children.", .{ node.text, node.depth(), node.children.items.len }) catch return;
        self.details.setText(s) catch {};
    }
    fn onTreeExpand(self: *App, tv: *lt.TreeView) void {
        const node = tv.expanding.?;
        if (!node.lazy or node.children.items.len > 0) return;
        // Filled on first expand: a stand-in for reading a directory.
        var buf: [32]u8 = undefined;
        for (0..200) |i| {
            const name = std.fmt.bufPrint(&buf, "item {d:0>3}.dat", .{i + 1}) catch continue;
            const item = tv.add(node, name) catch return;
            item.icon = lt.icons.page;
        }
        self.setStatus("Loaded 200 items into {s}", .{node.text});
    }
};

fn label(gpa: std.mem.Allocator, text: []const u8) !*lt.Widget {
    return (try lt.Label.create(gpa, .{ .text = text })).widget();
}

fn heading(gpa: std.mem.Allocator, text: []const u8) !*lt.Widget {
    return (try lt.Label.create(gpa, .{ .text = text, .variant = .subtitle })).widget();
}

fn buildMenus(gpa: std.mem.Allocator, app: *App) !*lt.MenuBar {
    const bar = try lt.MenuBar.create(gpa, .{});
    errdefer bar.base.destroy();
    const file = try bar.addMenu("&File");
    _ = try file.add(.{ .text = "&New", .shortcut = "Ctrl+N", .icon = lt.icons.new, .on_click = .of(App, app, App.onNew) });
    _ = try file.add(.{ .text = "&Open...", .shortcut = "Ctrl+O", .icon = lt.icons.open, .on_click = .of(App, app, App.onOpen) });
    _ = try file.add(.{ .text = "Save &As...", .shortcut = "Ctrl+Shift+S", .icon = lt.icons.save, .on_click = .of(App, app, App.onSaveAs) });
    try file.addSeparator();
    const recent = try file.addSubmenu("&Recent");
    _ = try recent.add(.{ .text = "&1 notes.md", .on_click = .of(App, app, App.onEdit) });
    _ = try recent.add(.{ .text = "&2 report.txt", .on_click = .of(App, app, App.onEdit) });
    _ = try recent.add(.{ .text = "&3 todo.txt", .enabled = false });
    try file.addSeparator();
    _ = try file.add(.{ .text = "E&xit", .shortcut = "Alt+F4", .on_click = .of(App, app, App.onExit) });

    const edit = try bar.addMenu("&Edit");
    _ = try edit.add(.{ .text = "&Undo", .shortcut = "Ctrl+Z", .icon = lt.icons.undo, .enabled = false });
    try edit.addSeparator();
    _ = try edit.add(.{ .text = "Cu&t", .shortcut = "Ctrl+X", .icon = lt.icons.cut, .on_click = .of(App, app, App.onEdit) });
    _ = try edit.add(.{ .text = "&Copy", .shortcut = "Ctrl+C", .icon = lt.icons.copy, .on_click = .of(App, app, App.onEdit) });
    _ = try edit.add(.{ .text = "&Paste", .shortcut = "Ctrl+V", .icon = lt.icons.paste, .on_click = .of(App, app, App.onEdit) });

    const view = try bar.addMenu("&View");
    const theme = try view.addSubmenu("&Theme");
    _ = try theme.add(.{ .text = "&System", .tag = 0, .on_click = .of(App, app, App.onTheme) });
    _ = try theme.add(.{ .text = "&Light", .tag = 1, .on_click = .of(App, app, App.onTheme) });
    _ = try theme.add(.{ .text = "&Dark", .tag = 2, .on_click = .of(App, app, App.onTheme) });
    _ = try view.add(.{ .text = "&Status bar", .checkable = true, .checked = true, .on_click = .of(App, app, App.onStatusBar) });
    try view.addSeparator();
    _ = try view.add(.{ .text = "Simulate &GPU reset", .on_click = .of(App, app, App.onGpuReset) });

    const help = try bar.addMenu("&Help");
    _ = try help.add(.{ .text = "&About lattice", .shortcut = "F1", .icon = lt.icons.info, .on_click = .of(App, app, App.onAbout) });
    return bar;
}

fn buildToolBar(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    const ic = lt.icons;
    const cb: lt.Callback(*lt.Button) = .of(App, app, App.onToolButton);
    const disabled = try lt.ToolBar.iconButton(gpa, ic.undo, "Undo (Ctrl+Z)", cb);
    disabled.setEnabled(false);
    const tb = try lt.ToolBar.create(gpa, .{ .children = &.{
        try lt.ToolBar.iconButton(gpa, ic.new, "New document (Ctrl+N)", cb),
        try lt.ToolBar.iconButton(gpa, ic.open, "Open a file (Ctrl+O)", cb),
        try lt.ToolBar.iconButton(gpa, ic.save, "Save the document", cb),
        try lt.ToolBar.separator(gpa),
        disabled,
        try lt.ToolBar.iconButton(gpa, ic.cut, "Cut the selection (Ctrl+X)", cb),
        try lt.ToolBar.iconButton(gpa, ic.copy, "Copy the selection (Ctrl+C)", cb),
        try lt.ToolBar.iconButton(gpa, ic.paste, "Paste from the clipboard (Ctrl+V)", cb),
        try lt.ToolBar.separator(gpa),
        try lt.ToolBar.iconButton(gpa, ic.settings, "Settings", cb),
        try lt.ToolBar.iconButton(gpa, ic.help, "About lattice (F1)", cb),
        try lt.ToolBar.separator(gpa),
        try lt.ToolBar.button(gpa, "Text button", cb),
    } });
    return tb.widget();
}

fn buildBasics(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    const sizes = try lt.GroupBox.create(gpa, .{ .text = "&Size", .content = (try lt.Stack.create(gpa, .{ .spacing = 0, .children = &.{
        (try lt.RadioButton.create(gpa, .{ .text = "S&mall", .on_change = .of(App, app, App.onSize) })).widget(),
        (try lt.RadioButton.create(gpa, .{ .text = "M&edium", .checked = true, .on_change = .of(App, app, App.onSize) })).widget(),
        (try lt.RadioButton.create(gpa, .{ .text = "&Large", .on_change = .of(App, app, App.onSize) })).widget(),
        (try lt.RadioButton.create(gpa, .{ .text = "Huge (sold out)", .enabled = false })).widget(),
    } })).widget() });

    const switches = try lt.GroupBox.create(gpa, .{ .text = "Connections", .content = (try lt.Stack.create(gpa, .{ .spacing = 8, .children = &.{
        (try lt.ToggleSwitch.create(gpa, .{ .text = "&Wi-Fi", .on = true, .on_change = .of(App, app, App.onToggle) })).widget(),
        (try lt.ToggleSwitch.create(gpa, .{ .text = "&Bluetooth", .on_change = .of(App, app, App.onToggle) })).widget(),
        (try lt.ToggleSwitch.create(gpa, .{ .text = "Airplane mode", .enabled = false })).widget(),
    } })).widget() });

    app.volume = try lt.Label.create(gpa, .{ .text = "40%", .variant = .muted, .align_x = .trailing });
    app.progress = try lt.ProgressBar.create(gpa, .{ .value = 0.4 });
    app.busy = try lt.ProgressBar.create(gpa, .{ .indeterminate = true });
    const volume = try lt.Slider.create(gpa, .{ .min = 0, .max = 100, .value = 40, .step = 1, .on_change = .of(App, app, App.onVolume) });
    try volume.base.setTooltip("Drag, click the track, or use the arrow keys");
    const levels = try lt.GroupBox.create(gpa, .{ .text = "Levels", .content = (try lt.Stack.create(gpa, .{ .spacing = 8, .children = &.{
        (try lt.Grid.create(gpa, .{ .columns = &.{ .fill, .{ .fixed = 40 } }, .column_spacing = 12, .children = &.{
            volume.widget(),
            blk: {
                app.volume.base.layout.col = 1;
                app.volume.base.layout.align_y = .center;
                break :blk app.volume.widget();
            },
        } })).widget(),
        try label(gpa, "Follows the slider:"),
        app.progress.widget(),
        (try lt.CheckBox.create(gpa, .{ .text = "Bus&y (indeterminate)", .state = .checked, .on_change = .of(App, app, App.onBusy) })).widget(),
        app.busy.widget(),
    } })).widget() });

    const fields = try lt.GroupBox.create(gpa, .{ .text = "Fields", .content = (try lt.Stack.create(gpa, .{ .spacing = 6, .children = &.{
        try label(gpa, "Quantity (0 to 99, Up/Down step)"),
        (try lt.NumberBox.create(gpa, .{ .value = 3, .min = 0, .max = 99, .on_change = .of(App, app, App.onNumber), .layout = .{ .width = 160, .align_x = .start } })).widget(),
        try label(gpa, "Price"),
        (try lt.NumberBox.create(gpa, .{ .value = 9.99, .min = 0, .step = 0.5, .decimals = 2, .layout = .{ .width = 160, .align_x = .start } })).widget(),
        try label(gpa, "Password"),
        (try lt.TextBox.create(gpa, .{ .password = true, .placeholder = "Not shown, not copied" })).widget(),
    } })).widget() });

    const dates = try lt.GroupBox.create(gpa, .{ .text = "Date and time", .content = (try lt.Stack.create(gpa, .{ .spacing = 6, .children = &.{
        try label(gpa, "Due date (type, Up/Down on year/month/day, or Alt+Down)"),
        (try lt.DatePicker.create(gpa, .{ .on_change = .of(App, app, App.onDate) })).widget(),
        try label(gpa, "Start time (type, Up/Down on hour/min, or Alt+Down)"),
        (try lt.TimePicker.create(gpa, .{ .on_change = .of(App, app, App.onTime) })).widget(),
    } })).widget() });
    const calendar = try lt.GroupBox.create(gpa, .{ .text = "Calendar", .content = (try lt.Calendar.create(gpa, .{ .on_pick = .of(App, app, App.onCalendar) })).widget() });

    const grid = try lt.Grid.create(gpa, .{
        .columns = &.{ .{ .star = 1 }, .{ .star = 1 } },
        .rows = &.{ .auto, .auto, .auto },
        .column_spacing = 16,
        .row_spacing = 16,
        .layout = .{ .padding = .all(4) },
        .children = &.{
            sizes.widget(),
            blk: {
                switches.base.layout.col = 1;
                break :blk switches.widget();
            },
            blk: {
                levels.base.layout.row = 1;
                break :blk levels.widget();
            },
            blk: {
                fields.base.layout.row = 1;
                fields.base.layout.col = 1;
                break :blk fields.widget();
            },
            blk: {
                dates.base.layout.row = 2;
                break :blk dates.widget();
            },
            blk: {
                calendar.base.layout.row = 2;
                calendar.base.layout.col = 1;
                break :blk calendar.widget();
            },
        },
    });
    return (try lt.ScrollView.create(gpa, .{ .content = grid.widget() })).widget();
}

fn buildTree(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    app.tree = try lt.TreeView.create(gpa, .{
        .on_select = .of(App, app, App.onTreeSelect),
        .on_expand = .of(App, app, App.onTreeExpand),
    });
    const tv = app.tree;
    const src = try tv.add(null, "src");
    const core = try tv.add(src, "core");
    for ([_][]const u8{ "ui.zig", "widget.zig", "popup.zig", "theme.zig" }) |n| _ = try tv.add(core, n);
    const ctl = try tv.add(src, "controls");
    for ([_][]const u8{ "button.zig", "menu.zig", "treeview.zig", "dialog.zig" }) |n| _ = try tv.add(ctl, n);
    const plat = try tv.add(src, "platform");
    _ = try tv.add(try tv.add(plat, "win32"), "window.zig");
    _ = try tv.add(try tv.add(plat, "headless"), "root.zig");
    const big = try tv.add(null, "Large folder (loads on expand)");
    big.lazy = true;
    _ = try tv.add(null, "README.md");
    tv.setExpanded(src, true);
    // Folder icons on nodes with children (open while expanded), a page on the rest.
    const S = struct {
        fn set(n: *lt.TreeNode) void {
            if (n.children.items.len > 0 or n.lazy) {
                n.icon = lt.icons.folder;
                n.icon_open = lt.icons.folder_open;
            } else n.icon = lt.icons.page;
            for (n.children.items) |c| set(c);
        }
    };
    for (tv.roots.items) |r| S.set(r);

    app.details = try lt.Label.create(gpa, .{ .text = "Select a node.", .wrap = true });
    const right = try lt.Panel.create(gpa, .{ .variant = .card, .layout = .{ .padding = .all(16) }, .children = &.{(try lt.Stack.create(gpa, .{ .spacing = 8, .children = &.{
        try heading(gpa, "Details"),
        app.details.widget(),
        (try lt.Label.create(gpa, .{ .text = "Drag the divider. Right-click here for a context menu.", .variant = .muted, .wrap = true })).widget(),
    } })).widget()} });
    app.context.attach(right.widget());
    const sp = try lt.Splitter.create(gpa, .{ .first = tv.widget(), .second = right.widget(), .position = 280, .min_first = 160, .min_second = 200 });
    return sp.widget();
}

fn buildDialogs(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    const row = struct {
        fn make(g: std.mem.Allocator, text: []const u8, hint: []const u8, cb: lt.Callback(*lt.Button)) !*lt.Widget {
            const b = try lt.Button.create(g, .{ .text = text, .on_click = cb, .layout = .{ .min_width = 180 } });
            return (try lt.Stack.create(g, .{ .axis = .horizontal, .spacing = 16, .children = &.{
                b.widget(),
                (try lt.Label.create(g, .{ .text = hint, .variant = .muted, .layout = .{ .align_y = .center } })).widget(),
            } })).widget();
        }
    }.make;
    const s = try lt.Stack.create(gpa, .{ .spacing = 12, .layout = .{ .padding = .all(4) }, .children = &.{
        try heading(gpa, "Dialogs"),
        try row(gpa, "&Custom dialog...", "A lattice dialog with a form; Enter and Escape work.", .of(App, app, App.onRename)),
        try row(gpa, "&Message box...", "The system's message box.", .of(App, app, App.onMessage)),
        try row(gpa, "&Open files...", "The system's open dialog (multiple selection).", .of(App, app, App.onOpenButton)),
        try row(gpa, "&Save as...", "The system's save dialog (asks before overwriting).", .of(App, app, App.onSaveButton)),
        try row(gpa, "Pick a &folder...", "The open dialog in folder mode.", .of(App, app, App.onFolder)),
    } });
    return s.widget();
}

fn build(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    app.status = try lt.Label.create(gpa, .{ .text = "Ready. Press Alt or F10 for the menu, F1 for About.", .variant = .muted, .ellipsis = true });
    app.status_bar = try lt.StatusBar.create(gpa, .{ .children = &.{
        app.status.widget(),
        (try lt.Label.create(gpa, .{ .text = "lattice milestone 7", .variant = .muted })).widget(),
    } });
    app.status_bar.base.layout.row = 3;

    const tabs = try lt.TabView.create(gpa, .{
        .pages = &.{
            .{ .title = "&Basics", .content = try buildBasics(gpa, app), .icon = lt.icons.home },
            .{ .title = "&Tree", .content = try buildTree(gpa, app), .icon = lt.icons.folder },
            .{ .title = "&Dialogs", .content = try buildDialogs(gpa, app), .icon = lt.icons.info },
        },
        .on_change = .of(App, app, App.onTab),
        .layout = .{ .row = 2, .padding = .{ .left = 16, .right = 16, .top = 8, .bottom = 16 } },
    });

    const menus = try buildMenus(gpa, app);
    const tools = try buildToolBar(gpa, app);
    tools.layout.row = 1;

    const root = try lt.Grid.create(gpa, .{
        .rows = &.{ .auto, .auto, .fill, .auto },
        .children = &.{ menus.widget(), tools, tabs.widget(), app.status_bar.widget() },
    });
    return root.widget();
}

pub fn main(init: std.process.Init) !void {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var platform: lt.Platform = undefined;
    try platform.init(gpa, init.io, .{});
    defer platform.deinit();

    var app: App = .{ .gpa = gpa, .platform = &platform };
    app.context = try lt.ContextMenu.create(gpa);
    defer app.context.destroy();
    _ = try app.context.add(.{ .text = "Cu&t", .shortcut = "Ctrl+X", .icon = lt.icons.cut, .on_click = .of(App, &app, App.onEdit) });
    _ = try app.context.add(.{ .text = "&Copy", .shortcut = "Ctrl+C", .icon = lt.icons.copy, .on_click = .of(App, &app, App.onEdit) });
    _ = try app.context.add(.{ .text = "&Paste", .shortcut = "Ctrl+V", .icon = lt.icons.paste, .on_click = .of(App, &app, App.onEdit) });
    try app.context.addSeparator();
    const more = try app.context.addSubmenu("&More");
    _ = try more.add(.{ .text = "&Rename...", .icon = lt.icons.edit, .on_click = .of(App, &app, App.onEdit) });
    _ = try more.add(.{ .text = "&Properties", .on_click = .of(App, &app, App.onEdit) });

    app.ui = try lt.Ui.create(gpa, &platform, .{ .window = .{
        .title = "lattice · gallery",
        .width = 980,
        .height = 720,
        .min_width = 640,
        .min_height = 480,
    } });
    defer app.ui.destroy();

    app.ui.setRoot(try build(gpa, &app));
    app.ui.show();
    platform.run();
}
