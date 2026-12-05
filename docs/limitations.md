# Known limitations

This page lists what lattice does not do yet. Each item says what is missing, how to work
around it today, and where the work would go. The [usage guide](guide.md) links here
instead of repeating the list.

## Platforms

**Windows only.** Windows 10 and later are the only real backend. The headless backend
compiles and runs anywhere, but it is for tests and opens no windows. macOS (Cocoa and
CoreText) and Linux (Wayland) backends are planned. A new backend implements the
declarations that `src/platform/contract.zig` checks at compile time.

**Accessibility is Windows only** for the same reason. The platform-free part (every
widget's role, name, value, state and actions) is already in place, so a new backend only
has to map it onto its own accessibility API (NSAccessibility, AT-SPI).

## Appearance

**No custom themes.** `ui.theme` is replaced with the light or dark preset whenever the
theme mode or the system theme changes, so edits to it don't last. You can still:

- pick `.light`, `.dark` or `.system` with `ui.setThemeMode`;
- set per-control colors and styles (`Label.color`, `Label.style`, `Panel.background`,
  `Panel.border`) and choose variants (`Button.variant`, `Label.variant`).

Supporting custom themes means letting the app supply its own light and dark `Theme`
values, which the Ui would then switch between.

**One-colour icons only, and no PNG or JPEG loading.** Icons (`lt.icons`, `lt.Icon`) are
small SVG drawings in a subset lattice draws itself, in one colour: no gradients,
transforms, text or several colours, and no ICO, ICNS or bitmap icons
([icons.md](icons.md) covers the subset and the ideas for later). `TileView` shows
galleries, `SvgView` (in the optional `lattice_svg` module) shows one SVG, and a custom
control can draw pixels with `Canvas.drawImage`, but there is no control for a bitmap image
file: pixels have to come from the app, or from SVG through `lattice_svg`.

**SVG is Windows only.** `lattice_svg` draws with qwire, which uses Direct2D and
DirectWrite. Other backends would need another SVG renderer behind the same API. Until
qwire is published, lattice finds it as a path dependency (`../qwire`, next to lattice).

## Input

**No drag and drop between controls.** Files dropped from Explorer or another app reach
`Ui.on_files_dropped` (with `accept_files` in the window options), but nothing can be
dragged out of a window or from one control to another. The only dragging is inside
controls: moving a splitter, resizing and reordering grid columns, selecting text. The
drop uses `WM_DROPFILES`, so there is no drag-over feedback; that would need an
`IDropTarget`.

**TextBox has no built-in right-click menu.** Copy, cut, paste and undo work from the
keyboard and from code. To get a menu, attach a `ContextMenu` whose items call the text
box's `cut`, `copy`, `paste` and `selectAll`:

```zig
const cm = try lt.ContextMenu.create(gpa);
_ = try cm.add(.{ .text = "Cu&t", .shortcut = "Ctrl+X", .on_click = .of(App, app, App.onCut) });
_ = try cm.add(.{ .text = "&Copy", .shortcut = "Ctrl+C", .on_click = .of(App, app, App.onCopy) });
_ = try cm.add(.{ .text = "&Paste", .shortcut = "Ctrl+V", .on_click = .of(App, app, App.onPaste) });
cm.attach(text_box.widget()); // the app destroys cm after the text box
```

## Programming model

**Widgets are single-threaded.** Create and change widgets only on the thread that runs
`platform.run()`. Other threads hand work to it with `platform.postToUi`, which is
thread-safe. `ui.post` defers work on the UI thread itself and is not.

**No guide to writing your own controls.** A custom control embeds a `Widget` and
implements a `core.VTable` (including destroy, measure, arrange, paint, event, describe
and act). It works, and every built-in control is written this way, but the only
documentation is the code. Good places to start:

- `src/controls/label.zig`, the simplest control (measure, paint, access key, describe);
- `src/controls/button.zig`, which adds input, focus and an accessibility action;
- `src/controls/progress.zig`, which adds a timer.

## Fixed

These used to be limitations:

- `ToggleSwitch` now copies its `on_text` and `off_text`. It used to keep a reference
  to them, so they had to outlive the switch.
- `NumberBox` and `Slider` now respond to the mouse wheel while they have keyboard
  focus. When they don't have focus, the wheel still scrolls the page around them.
- Other threads can now post work to the UI thread (`platform.postToUi`), and custom
  controls can draw images (`lt.Image`, `Canvas.drawImage`).
- `ListBox` used to jump back to its current item whenever the window was laid out
  again (for example when a label's text changed), undoing the user's scrolling. It now
  scrolls an item into view only when asked to.
