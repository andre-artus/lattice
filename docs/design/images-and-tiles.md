# Design: images, galleries and the qwire bridge

Status: built, 2026-12-04. Everything in [Order of work](#order-of-work) has landed;
where the result differs from the plan, the sections below say so.

Done so far:

- `FlowPanel` (`src/controls/flowpanel.zig`).
- `gfx.Image`, `Canvas.drawImage` and `platform.postToUi` (`src/gfx/image.zig`, both
  backends). Differences from the sketch below are noted there.
- `TileView` (`src/controls/tileview.zig`) and `examples/tiles.zig`, which drives it from a
  worker thread the way `ThumbnailLoader` does.
- The native drawing hook (`Canvas.native`), the `lattice_svg` module (`src/svg/`) with
  `ThumbnailLoader` and `SvgView`, and `examples/svg_gallery.zig`.
- All the qwire changes listed below (qwire commits `5044ede`..`a64cd9c`). Where the
  result differs from the original plan, the list says so.

## Goals

- Show thousands of SVG thumbnails in a scrolling gallery that stays smooth.
- Show one SVG large, sharp at any zoom and DPI.
- Lay out galleries and other collections that reflow as the window resizes.
- Keep lattice's core dependency-free and portable. SVG rendering comes from
  [qwire](../../../qwire), through an optional module.

## Pieces and where they live

| Piece | Lives in | Depends on |
|---|---|---|
| `FlowPanel` (wrapping container) | lattice core | nothing |
| `gfx.Image`, `Canvas.drawImage` | lattice core, every backend | nothing |
| `platform.postToUi` (thread-safe) | lattice core, every backend | nothing |
| Native drawing hook (`Canvas.native`) | lattice win32 backend | nothing |
| `TileView` (virtualized tiles) | lattice core | `gfx.Image` |
| `lattice_svg`: `SvgView`, `ThumbnailLoader` | lattice repo, optional module | qwire (lazy dependency) |
| Size probe, fit helper, render cost limits, quality, buffer reuse | qwire | nothing new |

Apps that never import `lattice_svg` never fetch or build qwire. The module is declared
with a lazy dependency in `build.zig.zon` and created only when it is requested.

## lattice core

### gfx.Image

```zig
pub const Image = struct {
    width: u32, // pixels
    height: u32,
    /// Premultiplied BGRA, rows of `width * 4` bytes: qwire's pixel format, so no conversion.
    pixels: []u8, // owned
    refs: u32 = 1,
    /// Backend cache handle (a GPU bitmap on win32), the device generation it was made
    /// on, and how to free it; managed by the backend.
    native: ?*anyopaque = null,
    native_generation: u32 = 0,
    native_release: ?*const fn (*anyopaque) void = null,
    ...
    pub fn create(gpa, width, height, pixels) !*Image   // copies
    pub fn adopt(gpa, width, height, owned_pixels) !*Image
    pub fn filled(gpa, width, height, bgra) !*Image     // placeholders, tests
    pub fn retain(self) *Image
    pub fn release(self)                                // the last one frees the GPU copy too
    pub fn dropNative(self)                             // free the GPU copy early
};
```

`canvas.drawImage(img, dst: Rect, .{ .fit = .stretch | .contain | .cover | .center,
.opacity = 1, .smooth = true })`. `gfx.imagePlacement` computes the destination and
source rectangles for a fit, so every backend crops and letterboxes alike. The win32 backend uploads to an `ID2D1Bitmap1` the first
time an image is drawn, and keeps it with the image. After a device loss, each image is
uploaded again on its next draw: the image remembers the device generation its copy was
made on, and a copy from an older one is released then. The headless backend records the draw command, so
tests can check which image went where.

Images are reference-counted (`retain`/`release`), so the thumbnail cache, a TileView
source and a paint in progress can all hold one safely. They are created and destroyed
on the UI thread. Worker threads produce plain pixel buffers, and the UI thread makes the
`Image`.

### postToUi

`platform.postToUi(task)` (a `platform.Task`: context pointer plus function) may be
called from any thread. Tasks run on the UI thread during the next turn of the message
loop, in posting order. On win32 it is a locked queue plus
`PostMessage` to a hidden message-only window (one message per batch, not per task), so
it works even when no lattice window is open. The headless backend runs the queue in
`platform.run()`, or when tests call `platform.runPostedTasks()`.

### Native drawing hook

`canvas.native()` returns `?gfx.NativeCanvas { api = .d2d, context /* ID2D1DeviceContext */,
transform, scale }` on win32, with the current clips already pushed, and null on the
headless backend. It is part of the backend contract, so portable code compiles everywhere
and checks for null. It gives SVG vector playback (`SvgView`) a real Direct2D context,
without lattice knowing about qwire. qwire takes its Direct2D factory from the context,
so its geometries match lattice's device.

### FlowPanel

Children go left to right and wrap when a row is full.

| Option | Meaning |
|---|---|
| `spacing`, `row_spacing` | gaps between items and between rows |
| `item_width`, `item_height` | optional uniform size; otherwise each child's measured size |
| `justify` | `.start`, `.center`, `.end`, `.stretch` (grow items to fill each row), `.space_between` |
| `align_items` | items shorter than their row: `.start`, `.center`, `.end`, `.stretch` |

Measure lays out rows at the available width, so the panel's height depends on its width,
which is what a ScrollView needs. With an infinite width it is a single row. Hidden
children take no space. It is meant for tens to a few hundred items. Beyond that, use
`TileView`.

### TileView

A virtualized grid of tiles. It stores no data.

```zig
const Source = struct {
    count: fn (ctx) usize,
    /// Caption (borrowed), image (null while loading: a placeholder is drawn), whether
    /// loading failed (a "broken" mark), and the picture's aspect if known early (the
    /// placeholder takes that shape).
    tile: fn (ctx, i: usize) Tile,
    /// Optional: the tiles on screen and the prefetch range around them (both half-open
    /// `Range`s), called after layout and scrolling when either changes.
    visible: ?fn (ctx, on_screen: Range, prefetch: Range) void,
};
```

- The column count is `max(1, floor((width + spacing) / (min_tile + spacing)))`. Tiles
  stretch to fill the row, up to `max_tile`, and a tile's height comes from its width and
  `aspect` (default 1:1), plus a caption line if it has one.
- Selection works like ListBox: single or multiple, with Ctrl- and Shift-click.
  Keyboard: arrows in both directions, Page Up/Down, Home/End, Enter calls
  `on_activate`.
- When the width changes the column count, the tile at the top stays at the top (the
  pixel offset would land somewhere unrelated).
- `itemsChanged()` means the count changed. `tileChanged(i)` means a tile's image is
  ready, and redraws only that tile if it is visible.
- For screen readers it is a list whose items are named by their captions (UIA grid
  pattern later). Type-ahead on captions is not done yet.
- Later: a "justified" mode, with rows of equal height and widths following each image's
  aspect ratio. It needs the size probe, so it waits for that.

## lattice_svg (the bridge)

### SvgView

Shows one SVG as vectors through the native hook: `Drawing.draw` runs in `paint`. It has
fit modes, zoom (wheel, around the pointer) and pan (drag), and rebuilds without re-parsing
when the theme changes. Its keyboard commands (fit, zoom in, zoom out) have no keys
unless the app binds them in `Options.keys`: a control doesn't decide what a key means in
an app. `setTheme` replaces the UI's theme with a host one (copied), and `setBackground`
paints behind the picture.

As built: `load` reads, parses and builds on a background `std.Io` task (`io.concurrent`,
returning a `std.Io.Future(void)` awaited when its result is applied). A newer load sets
the older one's cancel flag, so its build stops early and its result is dropped; destroying
the view cancels and awaits running tasks (`future.cancel(io)`), since they share its qwire
context. The old picture stays up meanwhile (or "Loading…" if there is none); showing the
thumbnail in the meantime is a possible refinement. Parse and build diagnostics are kept and
surfaced via `diagnostics()` and `on_diagnostics`.

### ThumbnailLoader

```
request(key, pixel_w, pixel_h, theme, priority) ─┐
                                                 ▼
              priority queue (visible > prefetch; stale requests dropped)
                                                 ▼
  N workers (cores − 1), each with its own qwire warp.Renderer; one shared svg.Context
                                                 ▼
          probe → parse → build → render(draft) → postToUi → render(final) → postToUi
                                                 ▼
             UI thread: make gfx.Image, put in LRU cache (byte budget), tileChanged(i)
```

As built: the probe posts the aspect ratio as soon as it has read the root tag. The
loader's API is `request(path, w, h, priority, user)`, `get`, `retarget` (marks every
pending request unwanted until requested again, and starts a cache epoch), `setTheme` and
`on_ready(user)`. Workers run in a `std.Io.Group` (`group.concurrent`), wait on a
`std.Io.Condition` guarded by `std.Io.Mutex`, and pick the most urgent job each time;
`destroy()` cancels and awaits the group cleanly. Results go back through a mailbox object
that outlives the loader if a drain task is still queued when it is destroyed.

- The **key** is the path plus pixel size plus theme. Pixel size includes the DPI scale,
  so a DPI change makes new keys and old entries age out of the LRU.
- **Cancelling:** when a request leaves the prefetch range, its atomic cancel flag is set.
  qwire checks it while building (`BuildOptions.cancel`), and the loader checks it between
  stages and before starting a job.
- **Theme change:** the parsed `Document` per path is cached (an LRU limited by count
  and by source bytes, shared by the workers: building only reads a document, so several
  can build from one at once), so a theme switch, or a new thumbnail size after a resize
  or DPI change, builds and renders without reading or parsing. Each job carries the
  theme it was queued with, so its result always matches its key. Thumbnails for the old
  theme stay cached until evicted, so switching back is instant. `forgetFile(path)`
  drops a changed file's document and thumbnails.
- **Eviction:** least recently used first, never an image requested since the last
  `retarget` (so what is on screen stays) or one still being rendered.
- **Failures** (parse errors, limits hit, time budget used up) give a "broken image"
  tile with the reason, never a stuck placeholder.

### Progressive rendering

A thumbnail can arrive in up to three stages. Each stage replaces the previous one in
the same tile.

| Stage | When | What |
|---|---|---|
| 0. Placeholder | at once | Tile background. With the size probe, at the right aspect ratio, so nothing jumps later. |
| 1. Draft | only if the drawing is costly (see below) | `quality = .draft` at half the tile's pixel size, scaled up when drawn. Filters, masks and blurs are skipped or cut down. |
| 2. Final | always | `quality = .normal` at the tile's pixel size. |

Scheduling: every visible tile gets its draft before any visible tile gets its final, and
visible finals come before prefetch work. A screen of costly SVGs then fills with rough
previews almost at once and sharpens tile by tile. Cheap drawings, which have no filters
and few paths, skip the draft. For those, rendering twice costs more than it saves.

## qwire changes

These are done, in qwire's own repository. Each is useful to any host, not only lattice.

1. **Size probe:** `svg.probeSize(bytes) ?Probe { width, height, view_box, default_size }`.
   It reads only up to the root `<svg>` start tag, skipping the BOM, the XML declaration,
   comments, processing instructions and a DOCTYPE. It returns null when unsure
   (truncated, UTF-16, an entity in a size). A test checks it against
   `Document.intrinsicSize`.
2. **Fit helper:** `svg.fitTransform(src_w, src_h, dst, .contain | .cover | .stretch |
   .center) Matrix`. A Drawing is already in viewport units with the viewBox applied, so
   this maps `drawing.width` × `drawing.height` onto the target.
3. **Quality:** `quality = .draft` in `DrawOptions` (for `Drawing.drawWith` and
   `Renderer.renderInto`) and in `svg.RenderOptions`. Draft draws filtered content
   without the filter and blend modes as normal. Masks are kept: they hide content, so
   dropping them would show the wrong picture. Draft rendered all 537 filter, mask and
   blend files of the resvg suite.
4. **Cost estimate:** `Drawing.cost() Cost` counts paths, glyphs, images, filters (total
   area, largest blur radius), masks and blends. It is computed on demand from the
   top-level commands, which is cheap. `Cost.draftWorthwhile(scale)` holds the default
   rule for whether a draft pass pays off.
5. **Render limits:** `DrawLimits { max_filter_area_px, max_blur_radius_px, deadline_ns }`.
   An over-limit filter is drawn as in draft and reported (kind `.limit`). Past the
   deadline, drawing stops with `error.DeadlineExceeded`. The deadline is checked between
   commands with QueryPerformanceCounter, so one costly command can overrun it.
6. **Buffer reuse:** `Renderer.renderInto(drawing, out, stride, w, h, transform, .{
   .background, .draw })` keeps its bitmaps while the size repeats. `render` wraps it.

Normal-quality output is byte-identical before and after these changes, on the same 537
files. The CLI has `--draft` for looking at draft renders.

Later, if profiling shows a need: rendering many thumbnails into one atlas per
`BeginDraw`, and sharing the DirectWrite factory with lattice (`Context.Options.dwrite`
already takes one, so lattice only has to expose its own).

## Order of work

1. lattice core: `FlowPanel`, `gfx.Image` + `drawImage`, `postToUi` (all done).
2. lattice core: `TileView`, tested with generated images in headless tests (done).
3. qwire: size probe, fit helper, quality, cost, render limits, `renderInto` (done).
4. lattice: native drawing hook; `lattice_svg` with `ThumbnailLoader` and `SvgView`; a
   gallery example that opens a folder of SVGs (done).

## Open questions

- Whether the thumbnail cache should also persist to disk (for example in
  `%LOCALAPPDATA%`, keyed by path, modification time and size). Not needed for a first
  version.
- Whether the draft stage should be drawn blurred on purpose, so it is plainly a
  preview, or drawn as it is.
- How many workers to use when the app does other background work. For now the number
  can be set, defaulting to cores − 1.
