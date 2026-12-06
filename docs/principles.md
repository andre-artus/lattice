# lattice principles: custom-drawn, app in charge, never hide a problem

`lattice` is a retained-mode GUI library for Zig, Windows 10+ first, with its controls drawn by
lattice itself (Direct2D and DirectWrite) instead of by Win32 common controls. Its optional
`lattice_svg` module shows SVG files with [qwire](../../qwire). This page states the design
principles that govern lattice. The [guide](guide.md) says how to use it, and
[limitations.md](limitations.md) says what it doesn't do yet.

## 1. Pure Zig, no dependencies, platform behind a contract

- **No C/C++ dependencies and no `libc`.** lattice is built on Zig's standard library and
  hand-written bindings to Windows system DLLs. Only `lattice_svg` depends on anything else,
  and that is qwire, which follows the same rule.
- **Everything platform-specific lives in `platform/`.** Each backend provides the same API,
  checked at compile time (`platform/contract.zig`), so macOS and Linux backends can be added
  without touching controls or apps.
- **A headless backend exists for tests.** It has a recording canvas and fixed-metric text, so
  layout, input routing and control logic are tested without a display. Each new platform
  feature gets a headless stub, and a test where practical.

## 2. Behave like a Windows app

- Per-monitor DPI, a title bar that follows the OS light or dark setting, and a theme with light
  and dark presets that follow Windows unless the app chooses.
- Standard keyboard behaviour: Tab order, access keys (`&Save`, underlined while Alt is held),
  menu accelerators, IME text inline at the caret, and the clipboard.
- Every widget describes itself for accessibility (role, name, state), served through UI
  Automation, so screen readers and automation tools can use lattice apps.
- Icons are thin-line drawings in the style of Windows' own, but they are small SVG files
  that lattice draws itself, not a system font, so they work on every backend (see
  [icons.md](icons.md)).

## 3. The app decides; controls provide

- **A control doesn't choose its own keyboard commands; the app does.** A control owns the
  navigation that belongs to its model (arrows, Home/End and Page Up/Down in a list or tree,
  editing keys in a TextBox) and direct pointer gestures on its own surface (wheel zoom and
  drag pan in `SvgView`). Commands such as fit, zoom, refresh or "go to the filter" are public
  methods, and the app binds keys to them through menu shortcuts or a control's `.keys`
  option.
- **Input nothing used goes back to the app.** Key handling runs from the focused widget to menu
  accelerators to access keys, and what is left reaches `Ui.on_unhandled_input`, so an app can
  add keys without subclassing controls.
- **Callbacks, not inheritance.** Controls report through typed `Callback`s (`on_click`,
  `on_select`, `on_load`, ...). Apps compose controls; they don't override them.

## 4. Clear ownership, cheap repaint

- A container owns its children; destroying a widget destroys its subtree. Each control's
  options say what it copies and what it borrows (`setPlaceholder` borrows, `setTheme` copies),
  and creation functions free what they were given if they fail.
- Retained text layouts are cached, and callers drop them when the text changes. Lists and tile
  views read their items on demand from the app's data (`Source.of`) instead of copying them.
- Slow work (decoding thumbnails, loading an SVG, listing a folder, watching a directory) runs
  on background `std.Io` tasks (`io.concurrent`). Results come back to the UI thread through
  `Platform.postToUi`. A newer request supersedes an older one, and destroying a control
  cancels and awaits its tasks.

## 5. Never hide a problem from the app

- qwire draws what it can of a faulty file and reports every problem as a diagnostic, with its
  kind, location, cause and the fallback taken (see qwire's principles). A lattice control
  that wraps qwire **keeps those diagnostics and hands them to the app**: `SvgView` has
  `diagnostics()` and `on_diagnostics`, and a failed load keeps its error (`failure_error`)
  alongside a readable reason.
- lattice doesn't decide how problems are shown. The app does, and should always show them.
  vecta's warning bar, which can be copied to the clipboard, is the model.
- Failures that controls show themselves (a thumbnail that couldn't be drawn, a picture that
  couldn't be loaded) are shown visibly and say why, never as an empty space.

## 6. Documented and tested as it grows

- Every public feature is described in the [guide](guide.md). Anything not done yet, or done only
  partly, is listed in [limitations.md](limitations.md). The API reference is generated with
  `zig build docs`.
- `zig build test` covers layout, input, accessibility, controls and the SVG module (the latter
  with real files rendered on WARP). Examples in `examples/` build with the library, so they
  can't fall out of date unnoticed.
