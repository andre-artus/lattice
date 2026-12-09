# lattice usage guide

lattice is a custom-drawn, retained-mode GUI library for Zig 0.17. You build a tree of
widgets once, keep pointers to the ones you need, and change them when your app's state
changes; lattice redraws only what changed. This guide walks through how an app is put
together. For every declaration, run `zig build docs` and open the generated reference
(see [API reference](#api-reference)).

Contents:

1. [Setup](#1-setup)
2. [A first app](#2-a-first-app)
3. [How an app is put together](#3-how-an-app-is-put-together)
4. [Widgets and ownership](#4-widgets-and-ownership)
5. [Layout](#5-layout)
6. [Callbacks and app state](#6-callbacks-and-app-state)
7. [Changing the UI at runtime](#7-changing-the-ui-at-runtime)
8. [Keyboard: focus, access keys and shortcuts](#8-keyboard-focus-access-keys-and-shortcuts)
9. [Text input](#9-text-input)
10. [Lists and combo boxes](#10-lists-and-combo-boxes)
11. [Menus, tool bars, context menus and tooltips](#11-menus-tool-bars-context-menus-and-tooltips)
12. [Dialogs and file pickers](#12-dialogs-and-file-pickers)
13. [DataGrid](#13-datagrid)
14. [Themes](#14-themes)
15. [Accessibility](#15-accessibility)
16. [Testing with the headless backend](#16-testing-with-the-headless-backend)
17. [Control reference](#17-control-reference)
18. [Limits](#18-limits)

---

## 1. Setup

Add lattice as a dependency in `build.zig.zon`. Then import its module in `build.zig`:

```zig
const lattice = b.dependency("lattice", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("lattice", lattice.module("lattice"));

if (target.result.os.tag == .windows) {
    exe.win32_manifest = b.path("res/app.manifest"); // copy lattice's res/app.manifest
    exe.subsystem = .windows; // no console window
}
```

The manifest turns on per-monitor DPI awareness and common controls v6. Without it,
Windows scales the window as a bitmap, which makes it blurry, and the native file
dialogs look dated.

The backend is picked at compile time: win32 on Windows, and headless everywhere else
for now. Use `-Dbackend=headless` to force the headless backend, which has no windows
and is meant for tests.

lattice's own build steps:

| Command | What it does |
|---|---|
| `zig build` | builds the library and every example into `zig-out/bin` |
| `zig build run-counter` | runs an example (`counter`, `hello`, `widgets`, `inputs`, `gallery`, `grid_million`, `tiles`, `svg_gallery`) |
| `zig build test` | headless unit tests (Debug and ReleaseSafe), plus the win32 backend's own tests on Windows |
| `zig build docs` | writes the API reference to `zig-out/docs` |
| `zig build bench` | grid sorting, grouping and painting timings (ReleaseFast) |

## 2. A first app

[`examples/counter.zig`](../examples/counter.zig) is a complete program. It has a title
label, a text box with a label, and two buttons.

```zig
const std = @import("std");
const lt = @import("lattice");

const App = struct {
    ui: *lt.Ui = undefined,
    count: i64 = 0,
    total: *lt.Label = undefined,
    name: *lt.TextBox = undefined,
    buf: [96]u8 = undefined,

    fn refresh(self: *App) void {
        const who = self.name.text();
        const s = std.fmt.bufPrint(&self.buf, "{s}: {d}", .{ if (who.len == 0) "Count" else who, self.count }) catch return;
        self.total.setText(s) catch {}; // setText copies, so a stack buffer is fine
    }
    fn onAdd(self: *App, _: *lt.Button) void {
        self.count += 1;
        self.refresh();
    }
    fn onReset(self: *App, _: *lt.Button) void {
        self.count = 0;
        self.refresh();
    }
    fn onName(self: *App, _: *lt.TextBox) void {
        self.refresh();
    }
};

fn build(gpa: std.mem.Allocator, app: *App) !*lt.Widget {
    app.total = try lt.Label.create(gpa, .{ .text = "Count: 0", .variant = .title });
    app.name = try lt.TextBox.create(gpa, .{ .placeholder = "Name", .on_change = .of(App, app, App.onName) });

    const name_label = try lt.Label.create(gpa, .{
        .text = "&Name:",
        .target = app.name.widget(), // Alt+N focuses the text box
        .layout = .{ .align_y = .center },
    });

    const root = try lt.Stack.create(gpa, .{
        .spacing = 12,
        .layout = .{ .padding = .all(24) },
        .children = &.{
            app.total.widget(),
            (try lt.Stack.create(gpa, .{ .axis = .horizontal, .spacing = 8, .children = &.{
                name_label.widget(),
                app.name.widget(),
            } })).widget(),
            (try lt.Stack.create(gpa, .{ .axis = .horizontal, .spacing = 8, .children = &.{
                (try lt.Button.create(gpa, .{ .text = "&Add", .variant = .accent, .on_click = .of(App, app, App.onAdd) })).widget(),
                (try lt.Button.create(gpa, .{ .text = "&Reset", .on_click = .of(App, app, App.onReset) })).widget(),
            } })).widget(),
        },
    });
    return root.widget();
}

pub fn main(init: std.process.Init) !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var platform: lt.Platform = undefined;
    try platform.init(gpa, init.io, .{});
    defer platform.deinit();

    var app: App = .{};
    app.ui = try lt.Ui.create(gpa, &platform, .{ .window = .{ .title = "Counter", .width = 360, .height = 220 } });
    defer app.ui.destroy();

    app.ui.setRoot(try build(gpa, &app));
    app.ui.show();
    platform.run(); // returns when the last window closes
}
```

Run it with `zig build run-counter`. Tab moves the focus between the controls. Hold Alt
to see the access keys, then press Alt+A to add, Alt+R to reset, or Alt+N to jump to the
name box.

## 3. How an app is put together

An app has three objects, which are created in this order and torn down in reverse:

1. **`lt.Platform`** is the backend: the event loop, the native services (clipboard,
   dialogs, locale, the clock) and the GPU device. Make one per process, and set it up
   in place with `init(gpa, init.io, opts)`, because it must not move. Its `std.Io`
   instance backs `postToUi`, `watchDirectory`, and internal synchronization.
2. **`lt.Ui`** is one top-level window with its widget tree, focus, theme and timers.
   `Ui.create(gpa, &platform, opts)` opens it hidden, and `ui.show()` shows it. A second
   window is another `Ui` on the same platform. `ui.destroy()` frees the window and the
   whole tree.
3. **The widget tree** is set with `ui.setRoot(widget)`. The Ui then owns the tree.
   Calling `setRoot` again destroys the old root.

`Ui.Options`:

```zig
.{
    .window = .{
        .title = "My app",
        .width = 800, .height = 600,          // client size, in DIPs
        .min_width = 400, .min_height = 300,
        .resizable = true,
        .icon = 1,                           // icon resource id from the app's .rc
    },
    .theme_mode = .system,                   // .system, .light or .dark
}
```

**Window icon.** `.icon` names an icon resource compiled into the exe, for example
`1 ICON "app.ico"` in a `.rc` file added with `exe.addWin32ResourceFile`. lattice loads it
at the window's DPI for the title bar, the taskbar and Alt+Tab. Without it the window
shows the default icon.

**Dropped files.** With `.accept_files = true` in the window options, files dropped from
Explorer arrive at `ui.on_files_dropped`, with full UTF-8 paths and the drop position in
DIPs. The paths live only during the call, so copy what you keep. `ui.hitTest(drop.pos)`
tells you which widget they landed on.

```zig
app.ui.on_files_dropped = .of(App, &app, App.onDrop);

fn onDrop(self: *App, drop: lt.FileDrop) void {
    for (drop.paths) |p| self.open(p);
}
```

**Light and dark.** `ui.on_theme_changed` runs when the theme switches between light and
dark, whether Windows changed or the app called `setThemeMode`; `ui.theme` is already the
new one. Widgets repaint by themselves. The hook is for colours the app chooses itself,
such as a viewer's stylesheet or its thumbnails.

`platform.run()` blocks until the last window closes or `platform.quit()` is called.
To close a window from code, call `ui.window.?.close()`. `ui.on_close_requested` runs
first when the user closes the window (set the `*bool` it gets to keep the window open,
for example to ask about unsaved work); it is also the place to save settings such as
the window size. `ui.on_closed` runs once the window is gone.

**Remembering where the window was.** `ui.window.?.placement()` returns an
`lt.WindowPlacement`: the restored frame (the size and place it goes back to from
maximized), in screen pixels, and `maximized`. Save its fields in `on_close_requested`.
At the next start, pass the saved value as `.window = .{ .placement = saved }`. The
window opens there, kept on a monitor that still exists and no bigger than its work area,
and maximizes when it is shown. `setPlacement` moves a window that is already open.

**Units.** All sizes and positions are DIPs (device-independent pixels, 1/96 inch) as
`f32`. lattice scales them to each monitor's DPI and redraws when the window moves to a
monitor with a different DPI.

**Strings** are UTF-8 everywhere in the API.

## 4. Widgets and ownership

Every control is a struct with a `create(gpa, options)` function that returns a heap
pointer, for example `*lt.Button`. The tree is made of `*lt.Widget`, the header that
every control embeds. `button.widget()` gets the header from the control, and
`w.as(lt.Button)` goes the other way. `as` does not check the type, so use it only on a
widget you know is a Button.

The ownership rules:

- **A container owns its children.** That includes `.children` passed to `create` and
  anything added later with `addChild` or `insertChild`. Destroying a container destroys
  its subtree.
- **If a container's `create` fails, it destroys the children it was given.** So a
  nested `try X.create(...)` expression never leaks. It also means you must not destroy
  those children yourself after an error.
- **`parent.removeChild(w)` detaches `w`.** The caller then owns it, and must add it
  somewhere else or call `w.destroy()`.
- **`w.destroy()`** detaches `w` from its parent (if it has one) and frees it and its
  subtree.
- **Strings are copied** when you pass them to an option or a setter, unless the
  reference says otherwise. Slices you pass may live on the stack.
- **Keep typed pointers to the widgets you change later** (`app.total`, `app.name` in
  the counter). They stay valid until the widget is destroyed.

Methods every widget has:

| Method | Effect |
|---|---|
| `setVisible(bool)` | hides the widget; hidden widgets take no space in their container |
| `setEnabled(bool)` | greys the widget out and skips it in the Tab order |
| `setTooltip(text)` | shows a tooltip on hover (copied) |
| `setAccessibleName(text)` | the name screen readers use when the widget has no caption |
| `bringIntoView()` | scrolls enclosing ScrollViews until the widget is visible |
| `addChild`, `insertChild`, `removeChild`, `destroy` | change the tree (containers) |

## 5. Layout

Layout runs in two passes, measure then arrange. It runs again by itself whenever a
widget's size could have changed: new text, a hidden child, a resized window, a DPI
change.

Every control's options include `layout: lt.Layout`:

| Field | Meaning |
|---|---|
| `margin`, `padding` | `lt.gfx.Insets`, e.g. `.all(8)` or `.{ .left = 4, .top = 2 }`. Margin is outside the widget, padding is between its edge and its content |
| `width`, `height` | fixed size (`?f32`; null means measured) |
| `min_width`, `max_width`, `min_height`, `max_height` | bounds on the measured or stretched size |
| `align_x`, `align_y` | `.start`, `.center`, `.end` or `.stretch` within the space the container gives. Most widgets default to `.stretch`; buttons, check boxes, radio buttons, toggles, combo boxes and pickers default to `.start`, so they keep their natural size |
| `row`, `col`, `row_span`, `col_span` | the cell in a `Grid` (ignored by other containers) |

### Containers

**`Stack`** places its children in a row or column:

```zig
try lt.Stack.create(gpa, .{ .axis = .horizontal, .spacing = 8, .children = &.{ a, b, c } })
```

**`Grid`** places them in rows and columns. Each track is `.fixed(px)`, `.auto` (sized
to its content), `.star(weight)` (a share of what is left over) or `.fill`, which is
the same as `.star(1)`:

```zig
try lt.Grid.create(gpa, .{
    .columns = &.{ .auto, .fill },            // labels on the left, fields fill the rest
    .rows = &.{ .auto, .auto, .fill },
    .column_spacing = 12,
    .row_spacing = 8,
    .children = &.{
        (try lt.Label.create(gpa, .{ .text = "&Name:", .layout = .{ .row = 0, .col = 0 } })).widget(),
        (try lt.TextBox.create(gpa, .{ .layout = .{ .row = 0, .col = 1 } })).widget(),
        // ...
    },
})
```

**`FlowPanel`** places children left to right and wraps them onto new rows as the width
runs out, so it reflows when the window resizes. It suits chips, palettes and small
galleries:

```zig
try lt.FlowPanel.create(gpa, .{
    .spacing = 8,
    .item_width = 160,           // optional: uniform cells
    .justify = .stretch,         // .start, .center, .end, .stretch or .space_between
    .children = thumbnails,
})
```

Put it in a `ScrollView` for long collections. Its height follows the width it's given.
For hundreds of pictures or more, use `TileView` ([section 10](#10-lists-and-combo-boxes)).

Other containers:

- **`Panel`** is a plain background, or a raised card with `.variant = .card`.
- **`ScrollView`** (`.content = w`) scrolls a single child.
- **`GroupBox`** is a captioned frame.
- **`Splitter`** is two panes with a draggable bar. Hide a pane (`setVisible(false)`) and the other takes all the space, with no bar: a sidebar toggle.
- **`TabView`** holds pages.
- **`StatusBar`** and **`ToolBar`** are horizontal bars.

A typical window is a `Grid` with `.rows = &.{ .auto, .fill, .auto }`: a menu bar or
header, the content, then a status bar.

## 6. Callbacks and app state

Controls report changes through typed callbacks, `lt.Callback(Arg)`, where `Arg` is a
pointer to the control that fired. There are three ways to make one:

```zig
.on_click = .of(App, app, App.onSave),      // fn (self: *App, b: *lt.Button) void
.on_click = .fromFn(quit),                  // fn (b: *lt.Button) void, with no context
.on_click = .none,                          // the default
```

The usual pattern is a single `App` struct that holds the app's state and pointers to
the widgets it updates, with handler methods on it. This is what every example does.
The `App` must outlive the window, so declare it in `main` or allocate it on the heap.

Handlers run on the UI thread, inside event dispatch. They may change any widget,
including the one that fired. **To destroy the widget that fired, its container, the
root, or the window itself, do it from `ui.post`**, which runs once the current event
has finished:

```zig
fn onClose(self: *App, _: *lt.Button) void {
    self.ui.post(.of(App, self, App.closeNow)); // fn (*App, *lt.Ui) void
}
```

Timers: `ui.startTimer(widget, ms)` returns an id and `ui.stopTimer(id)` stops it. Each
tick is sent to that widget as a `.timer` event. Controls use timers for their own
animations, such as the caret blink and indeterminate progress, so apps mostly need
them in custom controls.

## 7. Changing the UI at runtime

- **Setters** change a widget in place, and it redraws and re-lays out on its own:
  `label.setText`, `progress.setValue`, `textbox.setText`, `listbox.setItems`,
  `combo.setSelected`, `w.setVisible`, `w.setEnabled`.
- **Adding and removing:** `container.addChild(w)`, `insertChild(i, w)`,
  `removeChild(w)`, `w.destroy()`. Add or remove whole pages of UI this way, or keep
  them in the tree and toggle `setVisible`.
- **Replacing everything:** `ui.setRoot(new_root)` destroys the old tree.
- **Focus:** `ui.setFocus(w)` moves the keyboard focus. Pass null to clear it.

None of these calls paint right away. lattice collects the changes and paints once, on
the next frame.

### Watching a folder

`platform.watchDirectory(path, .{ .subtree = false, .debounce_ms = 150 }, task)` runs
`task` on the UI thread whenever files or folders in `path` are added, removed, renamed or
written. A burst of changes, such as an editor saving through a temporary file, arrives
as one call once things have been quiet for `debounce_ms`. The call doesn't say what
changed, so look again at what you show. `watch.destroy()` stops it, and no task runs
after that, even one already queued.

```zig
app.watch = try platform.watchDirectory(folder, .{}, .of(App, &app, App.folderChanged));
defer app.watch.destroy();
```

### Work on other threads

Widgets belong to the UI thread (the one that runs `platform.run()`). Spawn background
work with `init.io.concurrent` (avoid `io.async` for blocking work, as it may run inline
on the UI thread) and hand results back with `platform.postToUi(task)`, which may be
called from any thread. The task runs on the UI thread during the next turn of the
message loop, in the order tasks were posted, even when no window is open:

```zig
fn worker(app: *App) void {
    app.result = computeSlowly(); // touch no widgets here
    app.ui.platform.postToUi(.of(App, app, App.onDone)) catch {}; // fn (*App) void
}
fn onDone(self: *App) void {
    self.status.setText("Done"); // on the UI thread again
}
```

`postToUi` fails only when the system's message queue is full. `ui.post` is different:
it defers work on the UI thread itself and must not be called from other threads.

### Images

`lt.Image` holds pixels to draw: premultiplied BGRA, the format of Direct2D and of
qwire's renderer, so neither converts. Images are reference-counted (`retain`,
`release`) and belong to the UI thread; a worker produces a plain pixel buffer and the
UI thread wraps it with `Image.create` (copies) or `Image.adopt` (takes ownership).

A custom control draws one in `paint`:

```zig
ctx.canvas.drawImage(self.image, w.contentRect(), .{ .fit = .contain }); // or .stretch, .cover, .center
```

The win32 backend copies the image to the GPU on its first draw and keeps the copy with
the image; after a device loss it is copied again on the next draw. `dropNative` frees
the GPU copy early, for images that scrolled far out of view. There is no image control
yet (see [limitations](limitations.md)).

## 8. Keyboard: focus, access keys and shortcuts

- **Tab and Shift+Tab** move between focusable controls in tree order. Disabled and
  hidden widgets are skipped.
- **Access keys:** an `&` in a caption marks the next letter (`"&Save"`), and `&&`
  gives a literal ampersand. Alt+letter activates the control from anywhere in the
  window. The underlines appear while Alt is held. Labels pass their access key on to
  `.target`, the control they describe, which is how a text box gets one (see the
  counter).
- **Menu shortcuts:** `.shortcut = "Ctrl+S"` on a menu item is shown in the menu and is
  also a real key binding, active anywhere in a window that has a `MenuBar`.
- **Buttons** respond to Space and Enter while they have focus. In a `Dialog`, Enter
  presses the `.default` button and Esc the `.cancel` button.
- **App bindings:** a key press or mouse button that no widget, menu shortcut, access
  key or Tab used goes to `ui.on_unhandled_input`. That is where an app's own keys go,
  such as arrows that step through files while a viewer has focus, or the mouse's back
  and forward buttons. `in.within(widget)` says whether focus (for keys) or the pointer
  (for buttons) was inside `widget`:

  ```zig
  app.ui.on_unhandled_input = .of(App, &app, App.onInput);

  fn onInput(self: *App, in: lt.Ui.UnhandledInput) void {
      switch (in.input) {
          .key_down => |k| if (in.within(self.viewer.widget()) and k.key == .right) self.next(),
          .pointer_down => |b| if (b.button == .forward) self.next(),
      }
  }
  ```
- **Inside controls:**
  - Arrow keys, Home/End and PgUp/PgDn work in lists, trees, sliders and the grid.
  - F4 or Alt+Down opens a combo box, a date picker or a time picker.
  - F2 or typing edits a grid cell.

## 9. Text input

`TextBox` covers single-line, multi-line and password input:

```zig
try lt.TextBox.create(gpa, .{
    .text = "initial",
    .placeholder = "Search",       // shown while empty
    .multiline = false,            // true: Enter inserts a newline
    .wrap = true,                  // multi-line: wrap long lines
    .rows = 4,                     // multi-line: preferred height in lines
    .password = false,             // shows bullets; copy and cut are disabled
    .read_only = false,
    .max_length = null,            // in code points; null = unlimited
    .on_change = .of(App, app, App.onEdit),    // every edit
    .on_submit = .of(App, app, App.onEnter),   // Enter (single-line)
    .on_blur = .of(App, app, App.onLeave),     // focus left
})
```

`text()` returns the current UTF-8 text. The slice stays valid until the next edit.
Other methods: `setText`, `setPlaceholder`, `setReadOnly`, `selectAll`,
`select(start, end)`, `copy`, `cut`, `paste`, `undo` and `redo`.

Built in, with nothing to set up:

- the clipboard;
- undo and redo (Ctrl+Z, Ctrl+Y);
- word movement (Ctrl+arrows);
- mouse and keyboard selection;
- IME composition, with the candidate window placed at the caret.

There is no built-in context menu. Attach a `ContextMenu` whose items call `cut`, `copy`
and `paste` if you want one.

Numbers, dates and times have their own controls:

- `NumberBox` (`value`, `min`, `max`, `step`, `decimals`) has spin buttons, and steps
  with the arrow keys and, while focused, the mouse wheel.
- `DatePicker` and `TimePicker` drop down a calendar or a time list. They read
  `date()` or `time()` and format values with the system locale.
- `Calendar` is the calendar on its own.

## 10. Lists and combo boxes

`ListBox` is virtualized: it builds rows only for what is on screen, so a million items
cost nothing extra. Give it items in one of two ways:

```zig
// 1. A slice of strings, which the list copies:
.items = &.{ "Red", "Green", "Blue" },

// 2. Your own data, read on demand (nothing is copied):
.source = lt.ListSource.of(Songs, &app.songs, Songs.count, Songs.title),
// with fn count(*Songs) usize and fn title(*Songs, i: usize) []const u8
```

When a source's item count changes, call `list.itemsChanged()`. `StringList` is a ready
source with owned strings: `append`, `clear`, then `.source = list.source()`.

Other ListBox settings:

- **Options:** `multiple` (Ctrl- and Shift-click), `selected`, `visible_rows` (preferred
  height), `scroll_mode` (`.edge` default, or `.center` to keep the current row near the
  vertical middle while navigating), `on_select`, and `on_activate` (Enter or a double click).
- **Methods:** `selectedIndex`, `isSelected(i)`, `setSelectedIndex`, `ensureVisible`,
  `setScrollMode`, and `itemAt(point)` (the row under a point, for a right-click menu).

`ComboBox` drops down a list below a field:

```zig
try lt.ComboBox.create(gpa, .{
    .items = &.{ "Small", "Medium", "Large" },
    .selected = 1,
    .editable = false,      // true: the field is a text box, and the list offers suggestions
    .placeholder = "Size",
    .on_change = .of(App, app, App.onSize),
})
```

Read the choice with `selectedIndex()`, `selectedText()` or `text()` (editable). Change
it with `setSelected` and `setItems`. `scroll_mode` (or `setScrollMode`) controls how the
open drop-down list follows keyboard navigation (`.edge` or `.center`).

`TreeView` also works on demand. `tree.add(parent, text)` returns a node, and
`setExpanded` opens it. A node marked `lazy` calls `on_expand` the first time it opens,
so the app can add its children then.

- **Building:** `add` appends, `insert(parent, index, text)` puts a node at a position (to
  keep a sorted tree sorted as items appear), `remove`, `clearChildren` and `clear` take
  nodes away, and `setText` and `setIcon` change one. `childrenOf(parent)` lists a level.
  `tag` is the node's slot for the app's own id.
- **Expand and collapse all:** `expandAll(node, limit)` opens a node and everything under it
  (null: the whole tree), filling lazy nodes through `on_expand` as it goes.
  `ExpandLimit{ .max_depth, .max_nodes }` bounds it, for trees that load from disk.
  `collapseAll(node)` closes a subtree, or the whole tree. A selection that it hides moves
  up to the row still showing it, and `on_select` fires. Numpad `*` expands the selected
  subtree.
- **Showing a node:** `select(node)` opens its ancestors, selects it and scrolls to it,
  without calling `on_select`. `reveal(node)` does the same without selecting.
  `shownAncestor(node)` is the row that shows a node: the node itself, or its topmost
  collapsed ancestor. Use it to highlight something that may be inside a collapsed branch
  without opening the branch. `scroll_mode` (or `setScrollMode`) picks `.edge` or
  `.center` vertical scrolling.
- **Expanding and activating:** clicking a chevron or double-clicking a branch row toggles
  it without calling `on_activate`. Double-clicking a leaf calls `on_activate`. `Enter`
  calls `on_activate` when set, or toggles a branch when `on_activate` is unset.
- **Context menus:** a right click selects the row under the pointer first. A
  `ContextMenu` attached to the tree then acts on `tree.selected`. `on_select` runs for
  that selection too, with `tree.context_click` set: an app that opens what's selected
  (a file list) should skip that while the menu decides.

### Picture galleries: TileView

`TileView` is a virtualized grid of picture tiles, each an image with an optional caption.
It keeps no data: a source gives it the count and, for each tile it is about to draw, the
caption and image (null while loading: a placeholder is drawn). An optional third
function hears which tiles are on screen, and a wider prefetch range around them:

```zig
.source = lt.TileSource.of(Photos, &app.photos, Photos.count, Photos.tile, Photos.visible),
// fn count(*Photos) usize
// fn tile(*Photos, i: usize) lt.Tile   // .{ .caption, .image, .failed, .aspect }
// fn visible(*Photos, on_screen: lt.TileRange, prefetch: lt.TileRange) void
```

The usual pattern: in `visible`, queue the missing pictures of the prefetch range for a
worker thread and release pictures far outside it. The worker renders pixels and hands
them back with `platform.postToUi`; the UI thread wraps them in an `lt.Image` and calls
`view.tileChanged(i)`, which redraws only if tile `i` is on screen. Call
`view.itemsChanged()` when the count changes. [`examples/tiles.zig`](../examples/tiles.zig)
does this for 10,000 tiles.

- **Layout:** as many columns of at least `min_tile` DIPs as fit; tiles then stretch to
  fill the row, up to `max_tile`. A tile's picture area is `width / aspect` tall, plus a
  caption line when `captions` is on. `fit` (default `.contain`) places each picture. When
  the width changes, the tile at the top stays at the top.
- **Selection** works like ListBox (`multiple`, `selected`, `on_select`, `on_activate`),
  and the arrow keys move in both directions.
- **Methods:** `selectedIndex`, `isSelected(i)`, `setSelectedIndex`, `ensureVisible`,
  `setScrollMode`, `setTileSize`, `visibleRange`, `tileRect` (and `scroll_mode` in
  `Options`).

### SVG: thumbnails and SvgView

The optional `lattice_svg` module draws SVG with [qwire](../../qwire) (Windows only). Ask
for it with the build option `.svg = true` (see the README) and import `lattice_svg`.

**`ThumbnailLoader`** renders thumbnails on background `std.Io` workers (`std.Io.Group.concurrent`) and caches them as `lt.Image`s,
so it can feed a `TileView` directly:

```zig
const loader = try lsvg.ThumbnailLoader.create(gpa, &platform, init.io, .{
    .on_ready = .of(App, app, App.onReady), // fn (*App, user: usize) void → tiles.tileChanged(user)
});
defer loader.destroy();

// In the TileView source:
fn tile(self: *App, i: usize) lt.Tile {
    const t = self.loader.request(self.paths[i], 256, 256, .visible, i); // cheap when cached
    return .{ .caption = name(i), .image = t.image, .failed = t.state == .failed, .aspect = t.aspect };
}
fn visible(self: *App, on_screen: lt.TileRange, prefetch: lt.TileRange) void {
    self.loader.retarget(); // what isn't requested again below is dropped
    for (on_screen.first..on_screen.end) |i| _ = self.loader.request(self.paths[i], 256, 256, .visible, i);
    for (prefetch.first..prefetch.end) |i| _ = self.loader.request(self.paths[i], 256, 256, .prefetch, i);
}
```

- A thumbnail fits inside the requested pixel size, keeping its aspect ratio. Include
  the DPI scale in the size, and round it (to multiples of 32, say) so small resizes
  reuse the cache.
- The aspect ratio arrives first (read from the file's root tag), so placeholders take
  the right shape. Drawings that are costly to render (filters, blends, big blurs) come
  back as a quick draft first, then sharp. Visible requests go first.
- Failures (unreadable file, not SVG, too slow to render) come back as `.failed` with a
  short reason in `failure`.
- `setTheme` builds for the light or dark scheme from then on; `budget_bytes` caps the
  cache. `io` must be usable from other threads, as `std.process.Init.io` is.
- Parsed files are cached too (`documents`, `document_budget_bytes`), so a theme switch
  or a new size only builds and renders again. When a file changes on disk, call
  `loader.forgetFile(path)`.

**`SvgView`** shows one SVG as vectors, sharp at any zoom. `view.load(io, path)` reads,
parses and builds the file on a background `std.Io` task (`io.concurrent`): the current picture stays until the new
one is ready, a newer `load` supersedes one still running, and `on_load` reports the
outcome (`pictureSize()`, or `failure` with the reason). `view.setBytes(markup)` shows
markup at once. It fits the picture (`fit`, default `.contain`); the wheel zooms
around the pointer, dragging pans, and a double click fits again.

The view binds no keys of its own: which key fits or zooms is the app's choice. Give them
in `.keys` (active while the view has focus), or call `resetView()`, `zoomIn()` and
`zoomOut()` from menu commands:

```zig
.keys = .{
    .fit = lt.Shortcut.parse("Ctrl+0"),
    .zoom_in = lt.Shortcut.parse("Ctrl+Plus"),  // the main keyboard's + key or the keypad's
    .zoom_out = lt.Shortcut.parse("Ctrl+Minus"),
},
```

It follows the app's light or dark theme. `view.setTheme(theme)` builds with a host theme
instead, such as a folder stylesheet's variables and text colour from
`qwire.HostStyle`; the view keeps its own copy, and null goes back to following the app.
`view.setBackground(color)` paints a colour behind the picture. While there is no
picture the view shows `.placeholder`; `view.setPlaceholder(text)` changes it, for
example to "Select a file" once a folder is open. Several views can share
one `qwire.Context` (`.context`).

qwire draws what it can of a faulty file and reports each problem: malformed XML (drawn
up to that point), unsupported features, missing references, font substitutions. The
view keeps those reports for the picture it shows and never drops them:
`view.diagnostics()` lists them (`len()`, `at(i)`: kind, line and column, message,
fallback taken; parse reports first, then the latest build's), and `on_diagnostics`
runs whenever they change: after a load, a failure, a rebuild for a new theme, or a
clear. A failed load also keeps `failure_error`, and `failure` puts it in words
(`describeError`). Show them to the user, as vecta's warning bar does:

```zig
const d = view.diagnostics();
for (0..d.len()) |i| {
    const x = d.at(i);
    std.debug.print("{d}:{d} {s}: {s}\n", .{ x.location.line, x.location.column, x.kind.label(), x.message });
}
```

[`examples/svg_gallery.zig`](../examples/svg_gallery.zig) puts both together: a folder's
thumbnails on the left, the selected file on the right.

For other libraries that draw with Direct2D, `canvas.native()` returns the device
context and the current transform inside `paint` (null on the headless backend).

## 11. Menus, tool bars, context menus and tooltips

```zig
const bar = try lt.MenuBar.create(gpa, .{ .layout = .{ .row = 0 } });
const file = try bar.addMenu("&File");
_ = try file.add(.{ .text = "&New", .shortcut = "Ctrl+N", .on_click = .of(App, app, App.onNew) });
_ = try file.add(.{ .text = "&Word wrap", .checkable = true, .checked = true, .on_click = .of(App, app, App.onWrap) });
try file.addSeparator();
const recent = try file.addSubmenu("&Recent");
_ = try recent.add(.{ .text = "notes.txt", .tag = 1, .on_click = .of(App, app, App.onRecent) });
```

`add` returns the `*MenuItem`. Keep it if you want to change `enabled` or `checked`
later. To rebuild a list such as recent files, call `clear()` on its menu (while it is
closed) and add the items again. The handler receives the item, so a single handler can serve several items by
reading `item.tag`.

The other pieces:

- **Tool bars:** `lt.ToolBar.iconButton(gpa, lt.icons.save, "Save (Ctrl+S)", cb)` (a
  square icon button; the text is its tooltip and accessible name),
  `lt.ToolBar.button(gpa, "Save", cb)` and `lt.ToolBar.separator(gpa)` make the children
  of a `ToolBar`.
- **Context menus:** `const cm = try lt.ContextMenu.create(gpa)`, then `cm.add(...)` and
  `cm.attach(widget)`. A right click or the Menu key opens it. The app owns it and calls
  `cm.destroy()` after the widgets that use it.
- **Tooltips:** `w.setTooltip("Saves the file (Ctrl+S)")`.
- **Icons:** small SVG drawings that lattice draws itself, in the colour of the
  control's state; `lt.icons` has 43 built-in ones, and `lt.Icon.fromSvg(@embedFile(…))`
  makes your own. See [icons.md](icons.md) for the SVG subset, states and sizes.
  - `Button.Options.icon` draws an icon before the text. With no text, it makes a square
    icon button; give that a tooltip, which also becomes its accessible name.
  - `TextBox.Options.icon` puts an icon before the text, and `.clearable` adds a × button
    that empties the field (as `tb.clear()` does: undoably, running `on_change`).
  - A `TreeNode` has `icon` and `icon_open` (shown while expanded).
  - Menu items (`.icon`), tabs (`Page.icon`) and list rows (`ListBox.Source.ofIcons`)
    take icons too.

  ```zig
  const up = try lt.Button.create(gpa, .{ .icon = lt.icons.up, .variant = .subtle, .on_click = cb });
  try up.widget().setTooltip("Up one level (Alt+Up)");
  const filter = try lt.TextBox.create(gpa, .{ .placeholder = "Filter", .icon = lt.icons.filter, .clearable = true });
  node.icon = lt.icons.folder;
  node.icon_open = lt.icons.folder_open;
  ```

Menus, drop-downs and tooltips are separate top-level windows, so they can extend past
the edge of the main window.

## 12. Dialogs and file pickers

Message boxes use the system's own dialog:

```zig
const r = lt.Dialog.message(app.ui, .{
    .title = "Unsaved changes",
    .text = "Save before closing?",
    .buttons = .yes_no_cancel,
    .icon = .question,
});
```

A custom dialog takes any widget as its content and frees itself after it closes. Read
its content in `on_result`:

```zig
_ = try lt.Dialog.show(gpa, app.ui, .{
    .title = "Rename",
    .content = (try lt.TextBox.create(gpa, .{ .text = "old name" })).widget(), // owned by the dialog
    .buttons = &.{
        .{ .text = "Rename", .result = lt.Dialog.ok, .default = true },
        .{ .text = "Cancel", .result = lt.Dialog.cancel, .cancel = true },
    },
    .on_result = .of(App, app, App.onRename),
});

fn onRename(self: *App, d: *lt.Dialog) void {
    if (d.result != lt.Dialog.ok) return;
    const name = d.content().as(lt.TextBox).text();
    // ...
}
```

File pickers are the native ones. The caller frees what they return:

```zig
if (try platform.openFiles(gpa, app.ui.window, .{
    .title = "Open",
    .filters = &.{ .{ .name = "Text files", .pattern = "*.txt;*.md" } },
    .multiple = true,
})) |paths| {
    defer { for (paths) |p| gpa.free(p); gpa.free(paths); }
    // ...
}
// platform.saveFile(gpa, window, .{ .file_name = "notes.txt", .default_ext = "txt" }) returns ?[]u8
```

## 13. DataGrid

The grid stores no data. You give it a source: any struct with these methods.

```zig
const People = struct {
    pub fn rowCount(self: *People) usize { ... }
    /// `field` is the column's `.field`. Text may point into `scratch`, or into your data.
    pub fn cell(self: *People, row: usize, field: usize, scratch: []u8) lt.CellValue { ... }
    /// Optional: makes cells editable. Return false to reject a value.
    pub fn setCell(self: *People, row: usize, field: usize, value: lt.CellValue) bool { ... }
};
```

`CellValue` is one of `.none`, `.text`, `.int`, `.float`, `.boolean`, `.date` and
`.time`. The type decides how a cell is drawn, sorted and edited: numbers are
right-aligned, booleans are check boxes, and dates use the locale's format.

```zig
app.grid = try lt.DataGrid.create(gpa, .{
    .source = .of(People, &app.people),
    .columns = &.{
        .{ .title = "#", .field = 0, .width = 90, .format = .{ .grouping = true }, .editor = .none },
        .{ .title = "City", .field = 2, .width = 140, .editor = .choice, .choices = &cities },
        .{ .title = "Joined", .field = 3, .width = 140, .editor = .date },
        .{ .title = "Balance", .field = 6, .width = 130, .format = .{ .decimals = 2, .grouping = true } },
    },
    .frozen_cols = 1,
    .on_cells_changed = .of(App, app, App.onEdited),
});
```

What the grid does without any code from the app:

- virtual scrolling (millions of rows);
- sorting by clicking a header, with Shift-click for several keys;
- resizing columns by dragging or double-clicking an edge, which autofits;
- reordering columns by dragging;
- multi-cell selection;
- editing with F2, Enter or typing;
- Ctrl+C copies TSV and Ctrl+V pastes;
- frozen rows and columns.

From code:

| Call | Effect |
|---|---|
| `dataChanged()` | rows were added, removed or reordered: re-reads the count and re-sorts |
| `valuesChanged()` | values changed but rows didn't move: only redraws |
| `sortBy(field, dir)`, `setSort`, `clearSort`, `sortKeys` | sorting |
| `setGroupBy(field)`, `setAllGroupsExpanded` | groups rows by a field's value |
| `setFrozen(rows, cols)` | changes the frozen panes |
| `currentCell`, `setCurrent`, `selectAll`, `isSelected` | the current cell and selection |
| `addColumn`, `removeColumn`, `moveColumn`, `setColumnWidth`, `autofit` | columns |
| `scrollToRow`, `scrollToColumn`, `setScrollMode` | scrolling (`scroll_mode`: `.edge` or `.center`) |

[`examples/grid_million.zig`](../examples/grid_million.zig) shows all of this on up to
five million generated rows.

## 14. Themes

`theme_mode` in `Ui.Options`, or `ui.setThemeMode(mode)` later, picks `.system`,
`.light` or `.dark`. With `.system`, the window follows the Windows app theme as it
changes, including the title bar. `ui.theme` holds the resolved colors, metrics and
fonts that controls draw with. Read it when your own drawing should match, for example
`ui.theme.is_dark`.

Some controls take their own colors or styles: `Label.color`, `Label.style`,
`Label.variant` (body, body_strong, caption, subtitle, title, muted) and `Button.variant` (standard, accent,
subtle). They can change later: `label.setColor(c)`, `panel.setBackground(c)` and
`panel.setBorder(c)`, with null going back to the theme's colour.

Custom themes are not supported yet. Lattice replaces `ui.theme` with the light or dark
preset whenever the mode or the system theme changes, so edits to it don't last.

## 15. Accessibility

On Windows, lattice is a UI Automation provider. Narrator, NVDA and Windows' Inspect
tool see every control with its role, name, value and state. They also see patterns
(toggle, value, range, selection, expand, scroll, grid) and events (focus changes, value
and toggle changes).

What the app needs to do:

- **Give every control a name.** Captioned controls (buttons, check boxes, group boxes,
  tabs) use their text. A text box, combo box or slider takes its name from a label
  whose `.target` points to it, or from `w.setAccessibleName("Search")`.
- **Keep everything reachable by keyboard.** Every control lattice ships works without
  a mouse. Access keys make forms much faster to use.

## 16. Testing with the headless backend

The headless backend has no windows and no GPU. Text uses fixed metrics, and drawing
records commands instead of painting. That makes layout, input, focus and control logic
testable with `zig build test`:

```zig
test "Add increments the count" {
    if (lt.platform.backend != .headless) return error.SkipZigTest;
    var platform: lt.Platform = undefined;
    try platform.init(std.testing.allocator, std.testing.io, .{});
    defer platform.deinit();
    const ui = try lt.Ui.create(std.testing.allocator, &platform, .{
        .window = .{ .width = 400, .height = 300 },
        .theme_mode = .light,
    });
    defer ui.destroy();
    // ... setRoot, then drive it:
    const win = ui.window.?;
    win.inject(.{ .pointer_down = .{ .pos = .{ .x = 30, .y = 80 }, .button = .left, .mods = .{} } });
    win.inject(.{ .pointer_up = .{ .pos = .{ .x = 30, .y = 80 }, .button = .left, .mods = .{} } });
    win.inject(.{ .key_down = .{ .key = .tab, .mods = .{} } });
}
```

Build your test step against a lattice module made with `-Dbackend=headless`, or pass
that option to the dependency. `src/controls/tests.zig` has many more examples
(clicking, typing, menus and dialogs).

## 17. Control reference

| Control | What it is | Seen in |
|---|---|---|
| `Label` | text, optionally wrapped or ellipsized; its `&` access key focuses `.target` | every example |
| `Button` | push button: standard, accent or subtle | counter, widgets |
| `CheckBox` | two or three states | widgets |
| `RadioButton` | one choice from a group (same `group` number under the same parent) | gallery |
| `ToggleSwitch` | on/off switch | gallery |
| `TextBox` | single-line, multi-line or password text | counter, inputs |
| `NumberBox` | number with spin buttons | gallery |
| `Slider` | value on a track | gallery |
| `ProgressBar` | determinate or indeterminate progress | gallery |
| `ComboBox` | drop-down list, or editable with suggestions | inputs |
| `ListBox` | virtualized list, single or multiple selection | inputs |
| `TreeView` | virtualized tree with lazy children | gallery |
| `IconView` | a plain icon (status marks, empty states, legends) | — |
| `DatePicker`, `TimePicker`, `Calendar` | dates and times in the system locale | gallery |
| `TabView` | pages with tabs | gallery |
| `GroupBox`, `Panel` | captioned frame; background or card | gallery, widgets |
| `Stack`, `Grid` | layout containers | every example |
| `FlowPanel` | wrapping rows that reflow with the width | (tests) |
| `TileView` | virtualized grid of picture tiles with captions | tiles, svg_gallery |
| `SvgView` (lattice_svg) | one SVG as vectors, with zoom and pan | svg_gallery |
| `ScrollView` | scrolls one child | inputs, gallery |
| `Splitter` | two panes with a draggable bar | gallery |
| `MenuBar`, `ContextMenu` | menus with shortcuts, check items and submenus | gallery |
| `ToolBar`, `StatusBar` | horizontal bars | gallery |
| `Dialog` | modal dialog with custom content; system message boxes | gallery |
| `DataGrid` | virtualized data grid | grid_million |

## 18. Limits

What lattice does not do yet, with workarounds, is listed in
[limitations.md](limitations.md). In short:

- Windows is the only real backend.
- There are no custom themes; icons are one-colour SVG drawings; images come from pixels
  or SVG only.
- Files can be dropped on a window, but there is no dragging between controls, and
  TextBox has no built-in context menu.
- Widgets belong to the UI thread; other threads use `postToUi`.
- There is no guide yet for writing your own controls.

## API reference

`zig build docs` writes the reference to `zig-out/docs`. Browsers won't load the page
from `file://`, so serve the folder:

```sh
python -m http.server -d zig-out/docs 8000
```

Then open http://localhost:8000. Every public declaration is listed by module (`Ui`,
`Widget`, `controls`, `gfx`, `platform`), with its doc comments and source.
