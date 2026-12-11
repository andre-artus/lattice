# lattice

A custom-drawn, retained-mode GUI library for Zig (0.17.1), Windows 10+ first, designed so
macOS and Linux backends can be added later. No dependencies.

**Documentation:** [docs/guide.md](docs/guide.md) is the usage guide (app structure,
ownership, layout, callbacks, every control), and
[docs/limitations.md](docs/limitations.md) lists what lattice doesn't do yet.
[docs/principles.md](docs/principles.md) states the design rules lattice follows.
[docs/icons.md](docs/icons.md) covers icons: making your own, states, sizes, and plans.
`zig build docs` generates the API reference into `zig-out/docs`; serve it with
`python -m http.server -d zig-out/docs` and open http://localhost:8000.

## Status

Milestones 1 to 8: the platform layer, the widget layer, text input and lists, the rest of
the standard control set, the DataGrid, hardening, and a UI Automation provider; plus date
and time pickers.

- `platform/win32`: a window class, per-monitor-v2 DPI, a dark title bar that follows the OS
  setting, and the message loop. Drawing is Direct2D 1.1 on a DXGI flip-model swap chain,
  with device-loss recovery. Mouse input includes capture, leave tracking and double clicks;
  keyboard input covers keys, modifiers and UTF-16-correct text.
- `platform/headless`: a recording canvas and fixed-metric text, so logic can be tested
  without a display.
- `gfx`: the platform-free geometry, colours, paths and text styles. The canvas covers
  rects, rounded rects, ellipses, lines, paths and clips, plus save/restore and translate.
  Text layouts support measuring, wrapping, alignment, ellipsis trimming, hit-testing,
  caret rects and selection rects, all addressed by UTF-8 byte offsets.
- `platform/contract.zig`: a compile-time check that every backend provides the same API.
- `core`: the widget tree (controls embed a `Widget` and use a vtable) and two-pass
  layout with margin, padding, fixed/min/max sizes and alignment. Events tunnel from the
  root, reach the target, then bubble back up. The `Ui` also handles hover, pointer
  capture, keyboard focus, Tab order and access keys (`&Save`, underlined while Alt is
  held). A typed `Theme` has light and dark presets that follow the OS, and every widget
  describes itself for accessibility (role, name, toggle state).
- `controls`: Label, Button (standard or accent), CheckBox (two- or three-state), Panel
  (card), Stack, and Grid (fixed, auto and star tracks, with spans).
- Milestone 3:
  - `TextBox`, single- or multi-line. Mouse and keyboard selection (words with Ctrl or a
    double click), clipboard, undo and redo grouped by word, and a length limit. Input
    method (IME) text is drawn inline at the caret, with the candidate window beside it.
    Cursor movement treats combining marks, emoji sequences and flags as one character.
  - `ScrollView`, with slim overlay scroll bars. Focusing a widget scrolls it into view.
  - `ListBox`: virtualized (only visible rows are drawn), single or multiple selection,
    type-ahead. Items come from owned strings or any `ListSource`.
  - `ComboBox`, drop-down or editable. Its list opens in a popup window that can extend
    past the window edge, and closes on a click or scroll elsewhere, or when the window
    loses focus.
  - Platform additions: clipboard, timers, IME, and popup windows (owned, never
    activated, placed on the right monitor).

- Milestone 4:
  - `RadioButton` (grouped by parent and `group`; arrow keys move, only the checked one
    is a Tab stop), `ToggleSwitch`, `Slider`, `ProgressBar` (determinate or animated
    indeterminate), `GroupBox`.
  - `NumberBox` (step buttons, Up/Down and Page Up/Down, parse and clamp on Enter or focus
    loss), and password fields (`TextBox` with `.password = true`: dots, no copy, no IME).
  - `TabView` (click, arrows, Ctrl+Tab, Alt+access key), `Splitter` (drag the divider;
    fixed or proportional), `TreeView` (virtualized, lazy children, keyboard walk,
    type-ahead).
  - Menus: `MenuBar` (Alt or F10 moves to the bar, Alt+letter opens a menu, shortcuts like
    "Ctrl+S" work anywhere in the window), `ContextMenu` (right click, Shift+F10, the menu
    key), nested submenus, check marks, disabled items. Each menu is a popup window; a
    chosen item runs after the menus close (`Ui.post`).
  - `ToolBar` (subtle buttons, separators) and `StatusBar`.
  - Tooltips: `widget.setTooltip("...")`; shown after a rest in a click-through popup.
  - `Dialog`: modal, owner disabled, Enter/Escape, content readable in `on_result`, frees
    itself. `Dialog.message` and `Platform.openFiles`/`saveFile` use the system's message
    box and file pickers.
  - Core: keyboard grab, accelerator and menu-key hooks, posted callbacks, dialog windows.

- Milestone 5, `DataGrid` stage A:
  - The grid stores no data: a `DataSource` gives the row count and each cell's value
    (`CellValue`: text, int, float, bool or empty) by source row and field. Columns map a
    title, width, min/max, alignment and `Format` (decimals, thousands separators,
    yes/no text, or a custom formatter) onto a field.
  - Virtualized: only the visible cells are read and laid out, and their text layouts are
    cached between frames, so 5 million rows scroll like 50. Vertical offsets are f64.
  - Sorting: click a header (ascending, descending, unsorted); Shift+click adds columns
    (numbered indicators). The `View` sorts a u32 permutation against values read once per
    sort; text compares without case first, ties keep source order. The current cell stays
    on its row.
  - Columns: drag a header edge to resize, double-click it to fit, drag a header to move
    the column (drop line shown).
  - A current cell (arrows, Home/End, Page Up/Down, Ctrl+Home/End, Ctrl+arrows), Enter or
    double-click to activate; wheel and Shift+wheel scrolling.

- Milestone 6, `DataGrid` stage B:
  - Selection: rectangles in view coordinates. Click, Shift+click, drag, Ctrl+click to add
    a rectangle, Shift+arrows, Ctrl+A, Escape back to one cell.
  - Clipboard: Ctrl+C copies the selection as tab-separated text (quoted where needed, as
    spreadsheets do); Ctrl+V pastes a block from the top-left cell, or fills the whole
    selection with a single value. Values that don't fit a cell are skipped.
  - Editing, when the source has `setCell`: F2, Enter, a double click or typing opens a
    text editor over the cell; Enter commits and moves down, Tab right, a click elsewhere
    commits, Escape cancels; invalid numbers keep the editor open. Booleans draw as check
    boxes (Space or a click toggles). Columns with `choices` pick from a drop-down list.
  - Frozen panes: `frozen_rows` and `frozen_cols` stay put while the rest scrolls (four
    panes, each clipped and offset on its own).
  - Grouping: `setGroupBy(field)` makes collapsible groups under header rows (chevron
    click, double-click, Enter/Space, Left/Right). Collapsed groups are remembered across
    re-sorts; the group field leads the sort and follows its own sort direction.
  - `ComboBox` gained `on_blur`.

- Milestone 7, hardening:
  - Device loss: a lost or removed GPU (or a failed target recreation) drops every D2D and
    DXGI resource and rebuilds it at the next paint. After three losses the backend
    switches to WARP (software) for good. The gallery's View menu has "Simulate GPU reset".
  - High DPI: scroll offsets (grid, list, tree, scroll view) snap to whole device pixels
    through `Ui.snap`, so text and grid lines stay crisp at 125% or 175%. The grid snaps
    them again after a DPI change. Popups take the DPI of the monitor they open on. A window
    that would come out bigger than its monitor (created at a high scale, or moved to one)
    is shrunk to the work area and moved onto it, and grows back when it returns. Checked
    on screen between a 100% and a 150% monitor.
  - Popups draw their own shade inside their right and bottom edges (`Theme.popup_shadow`)
    instead of using `CS_DROPSHADOW`. That avoids a system `SysShadow` window per popup,
    which tools like `taskkill` can mistake for the app's window and which kernel exploits
    have abused.
  - Dark mode: following the system setting at run time is covered by tests, as are
    explicit modes overriding it.
  - Performance: the `View` packs dense ranks of the sort keys into one u64 per row and
    radix-sorts them. Where the keys don't fit, it compares a 64-bit prefix first and reads
    the full values only on ties. Large sorts and groupings show the wait cursor.
    `zig build bench` (ReleaseFast) times them:

    | 1M rows                       | before | after  |
    |-------------------------------|--------|--------|
    | sort by int                   | 388 ms | 61 ms  |
    | sort by text                  | 1.52 s | 241 ms |
    | sort by bool, then int        | 761 ms | 101 ms |
    | group by city (8 groups)      | 695 ms | 94 ms  |

    A 1920×1080 grid frame costs about 0.1–1 ms of the grid's own work (headless canvas).
  - Tests: a 3000-step randomized stress run over the grid (clicks, drags, keys, typing,
    wheel, grouping, freezing, data, sort, size, scale and theme changes, checking
    invariants), plus awkward sizes and a check of the fast sort paths against a plain
    comparison sort.

- Milestone 8, accessibility (UI Automation):
  - The model: a widget describes itself (role, name, value, toggle, expand and range
    state, enabled, selected) and handles actions (invoke, toggle, set value, select,
    expand, focus, scroll into view). Widgets that draw their own items expose them as
    nodes of their own: list and combo rows, tree items, tabs, menu items, and grid cells
    with their column headers. A node is a value (`{ widget id, item }`); a stale one
    reports "element not available" instead of crashing. `widget.setAccessibleName`
    names a control that has no text of its own.
  - `platform/win32/uia.zig` maps that onto UI Automation as a server-side provider
    behind `WM_GETOBJECT`: control types and properties, navigation, hit-testing, focus,
    and the Invoke, Toggle, Value, RangeValue, Selection, SelectionItem, ExpandCollapse,
    Grid, GridItem, Table, TableItem and ScrollItem patterns. Events (focus, selection,
    menus opened and closed, structure and property changes) are raised only while a
    client listens.
  - Events reach both kinds of client. `IUIAutomation` handlers (Narrator, Inspect-style
    tools) get them from UIA directly; this needs `ProviderOptions_ServerSideProvider`
    (0x2). With 0x1, which is `ClientSideProvider`, UIA still serves the tree and the
    patterns but never routes events to handlers. WinEvent-driven clients (the MSAA
    bridge) get a WinEvent whose non-negative object id the window resolves through
    `UiaReturnRawElementProvider`.
  - Checked with Narrator on the gallery: it announces focus moves ("Bluetooth, check
    box, checked, Alt+B"; "Basics, tab item, 1 of 3, selected"), toggle changes
    ("unchecked", "checked") and slider steps ("41", "42").
  - Tests drive the tree through the headless backend: roles and names, item navigation,
    actions, grid cells, and notifications.
  - Gaps: no TextPattern (text boxes expose Value only), the NumberBox step buttons are
    not invokable on their own, calendar days are not separate items, and controls
    without text need `setAccessibleName`.

- Date and time:
  - `datetime`: `Date` (days-since-epoch arithmetic, month steps that clamp the day, ISO
    text) and `Time`; formatting and parsing in a `Locale` (date order, separator, 12- or
    24-hour clock, first day of the week). On Windows the locale comes from the user's
    regional settings. Parsing takes ISO, the locale's order, month names, two-digit years
    and partial dates ("5/9" fills in the year).
  - `Calendar`: a month grid. Arrows, Page Up/Down (Ctrl: a year), Home/End, Enter; clicks,
    the wheel, a min/max range, today ringed.
  - `DatePicker`: a text field plus a calendar drop-down (the button, Alt+Down or F4).
    Typed dates commit on Enter or leaving the field; invalid text puts the old date back,
    empty text clears it. Down/Up step a day while closed.
  - `TimePicker`: an editable drop-down of times every `step` minutes that also takes any
    typed time ("930", "2:30 pm"). The list opens at the nearest time; Down/Up step along it.
  - Grid cells: `CellValue` has `.date` and `.time`, shown in the user's format (or the
    column's `Format.locale`), sorted after numbers and before text, copied as shown and read
    back on paste. They edit with a `DatePicker` or `TimePicker` over the cell (Alt+Down for
    the calendar or the list; a pick commits); `.auto` chooses them by value, and columns
    whose cells may be empty say `.editor = .date` or `.time`. `Column.time_step` sets the
    list's spacing.

- Images, galleries and SVG (see [docs/design/images-and-tiles.md](docs/design/images-and-tiles.md)):
  - `gfx.Image`, `Canvas.drawImage`, and thread-safe `Platform.postToUi` for results from
    worker threads.
  - `FlowPanel`, a wrapping container, and `TileView`, a virtualized grid of picture tiles
    (captions, selection, keyboard walk, tile size).
  - The optional `lattice_svg` module, drawn by qwire: `ThumbnailLoader` (thumbnails on
    background `std.Io` workers, cached across themes and sizes) and `SvgView` (one SVG as
    vectors, loaded via `io.concurrent`, zoom and pan, a host theme and background, and
    qwire's diagnostics kept for the app).
- App services:
  - A window icon from the exe's resources, and files dropped from Explorer
    (`Ui.on_files_dropped`).
  - `Platform.watchDirectory`: a folder (or tree) changed, debounced, on the UI thread.
  - `Ui.on_unhandled_input` for keys and mouse buttons no widget used, and
    `Ui.on_theme_changed` when light and dark switch.
  - Icons (see [docs/icons.md](docs/icons.md)): small SVG drawings lattice draws itself
    on any backend, in the colour of the control's state, with less detail at small sizes
    through CSS media queries. 37 built-in (`lt.icons`), or your own with
    `lt.Icon.fromSvg`. Buttons (icon-only too), tool bars, text boxes (leading icon, clear
    button), tree nodes, menu items, tabs and list rows take them.

## Building

Prerequisites:
- [Zig 0.17.1](https://ziglang.org/download/) (Windows 10+ for the Win32 backend; `-Dbackend=headless` works without a GUI)
- Optional sibling repository (lazy path dependency in `build.zig.zon`, only required for `lattice_svg` / `svg_gallery`):
  - [qwire](https://github.com/andre-artus/qwire) (`../qwire`)

```powershell
git clone https://github.com/andre-artus/lattice.git
# Optional, only if building lattice_svg / run-svg_gallery:
git clone https://github.com/andre-artus/qwire.git
cd lattice

zig build
zig build test
```

## Use

```
zig build test          # headless (Debug and ReleaseSafe) + win32 tests
zig build run-counter   # the smallest complete app (walked through in docs/guide.md)
zig build run-hello     # milestone 1: raw window, canvas and text
zig build run-widgets   # milestone 2: controls, layout, focus, themes
zig build run-inputs    # milestone 3: text boxes, combo boxes, lists, scrolling
zig build run-gallery   # milestone 4: every standard control, menus, dialogs
zig build run-grid_million  # milestones 5-6: DataGrid over a million rows, editable
zig build run-tiles     # TileView: 10,000 tiles rendered on a worker thread
zig build run-svg_gallery -- FOLDER  # lattice_svg: SVG thumbnails and a zoomable SVG view
zig build run-ledger_inspector -- [DB]  # SQLite ledger: DataGrid + inspector (default ledger.db)
zig build run-ledger_tree -- [DB]       # SQLite ledger: tree navigation layout
zig build gen-ledger -- 100k            # write ledger-100k.db, a large ledger for the above
zig build bench         # milestone 7: grid sort, group and paint timings (ReleaseFast)
zig build docs          # API reference into zig-out/docs
zig build -Dbackend=headless
```

### Large ledger data sets

The SQLite ledger examples seed a small sample (about 50 transactions) into `ledger.db`. To
check scrolling, filtering, sorting and grouping at scale, generate a bigger database and
pass its path to an example (or open it with File › Open Database):

```powershell
zig build gen-ledger -- 100k                      # writes ledger-100k.db in the current folder
zig build gen-ledger -- 1m --seed 7 --out big.db  # k and m suffixes; any row count works
zig build run-ledger_inspector -- ledger-100k.db
zig build run-ledger_tree -- big.db
```

The rows look like the sample data: the same accounts, categories and budgets, with varied
payees (chains get store numbers), notes, amounts, times and cleared flags, in date order
ending 2026-12-09. They span about 25 rows a day (90 days to 20 years; `--days N` to
choose). The same row count, seed and span always give the same data. The output file is
replaced if it exists. The generator always builds ReleaseFast and writes 1M rows (about
110 MB) in a few seconds; `zig-out/bin/ledger_gen.exe --help` lists the options.

The examples load every matching row into memory on open and on each filter change, so at
100k rows and up a Debug build is slow to start; use `-Doptimize=ReleaseFast` to judge
responsiveness.

As a dependency:

```zig
const lattice = b.dependency("lattice", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("lattice", lattice.module("lattice"));
// Windows: exe.subsystem = .windows; embed a per-monitor-v2 manifest (see res/app.manifest).

// Optional SVG support (thumbnails, SvgView), drawn by qwire; only then is qwire fetched:
const lattice = b.dependency("lattice", .{ .target = target, .optimize = optimize, .svg = true });
exe.root_module.addImport("lattice_svg", lattice.module("lattice_svg"));
```

## Layout

```
src/root.zig                 public API
src/datetime.zig             Date, Time, Locale; formatting and parsing
src/gfx/                     types.zig, path.zig, root.zig
src/platform/                root.zig (backend switch), event.zig, contract.zig, a11y.zig
src/platform/win32/          root.zig (Platform), window.zig, canvas.zig, text.zig, keys.zig,
                             uia.zig (UI Automation provider)
src/platform/win32/bindings/ hand-written Win32/COM bindings (vtable slots noted)
src/platform/headless/       test backend
src/core/                    widget.zig, ui.zig, event.zig, theme.zig, a11y.zig, a11y_tree.zig, ...
src/controls/                label, button, checkbox, panel, stack, grid, textbox (+ text_edit),
                             scrollbar, scrollview, listbox, combobox, datepicker, timepicker,
                             ...; tests*.zig
src/svg/                     lattice_svg (optional, needs qwire): thumbnails.zig
                             (ThumbnailLoader), view.zig (SvgView), tests.zig
src/controls/datagrid/       source.zig (DataSource, formatting, parsing), view.zig (sorting,
                             grouping), selection.zig, tsv.zig, grid.zig
examples/counter.zig, hello.zig, widgets.zig, inputs.zig, gallery.zig, grid_million.zig, tiles.zig,
                             svg_gallery.zig
examples/ledger/            SQLite store and shared UI for ledger_inspector.zig, ledger_tree.zig;
                             ledger_gen.zig writes large ledgers (zig build gen-ledger)
bench/bench.zig             timings for the grid's sort, group and paint (zig build bench)
```
