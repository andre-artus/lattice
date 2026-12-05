# Icons

lattice draws its icons itself, from small SVG files, with the same path drawing every
backend has. So icons work wherever lattice runs, take the colour of the control's state,
and can show less detail when they are small. This page covers what exists now, how to make
your own icons, and the ideas for a fuller icon system later.

## What exists now

- An `lt.Icon` is SVG text: `lt.Icon.fromSvg(@embedFile("icons/sync.svg"))`. The text must
  outlive every window that draws it, so embed it or keep it in static memory. Each `Ui`
  parses an icon the first time it draws it and keeps the result.
- `lt.icons` has 43 built-in icons:
  - **Navigation:** up, down, back, forward, home, refresh, search, filter.
  - **Files:** folder, folder_open, page, new, open, save, picture.
  - **Editing:** cut, copy, paste, undo, redo, delete, edit.
  - **Basic actions:** add, remove, clear, close, check.
  - **Messages:** help, info, warning, error.
  - **View:** zoom_in, zoom_out, fit, settings, more, menu, star, sidebar.
  - **Trees and outlines:** expand_all, collapse_all, contents (an outline), history (recent items).

  They live in `src/controls/icons/`.
- Controls that take icons:

  | Control | How |
  |---|---|
  | `Button` | `.icon`: before the text, or alone as a square button (give it a tooltip, which is also its accessible name) |
  | `ToolBar` | `ToolBar.iconButton(gpa, icon, "Save (Ctrl+S)", cb)`: a square button whose text is its tooltip and accessible name |
  | `TextBox` | `.icon` before the text; `.clearable` adds a × button |
  | `TreeNode` | `icon`, and `icon_open` shown while expanded |
  | Menu items | `.icon` in the check column (a check mark replaces it while checked) |
  | `TabView` | `Page.icon`, or `setIcon(i, icon)` |
  | `ListBox` | `Source.ofIcons(T, ctx, count, text, icon)` gives every row an icon column |
  | `IconView` | a plain icon on its own: `.icon`, `.size` (default `icon_size`), `.tone` (`text`, `muted`, `accent`) or `.color`, and a `.description` for screen readers |

- `Theme.icon_size` (16 DIPs) is the size controls draw icons at.

```zig
const tb = try lt.ToolBar.create(gpa, .{ .children = &.{
    try lt.ToolBar.iconButton(gpa, lt.icons.save, "Save (Ctrl+S)", .of(App, app, App.onSave)),
} });
_ = try file.add(.{ .text = "&Save", .shortcut = "Ctrl+S", .icon = lt.icons.save, .on_click = cb });
// A warning bar's mark: a plain icon in a colour of the app's choosing.
const mark = try lt.IconView.create(gpa, .{ .icon = lt.icons.warning, .color = warn_color, .description = "Warning" });
```

### States

Icons are drawn in one colour, the colour the control uses for its text in its current
state:
- normal, or muted for secondary icons such as a text box's;
- disabled;
- on the accent colour for accent buttons;
- selected, for tabs.

Hovered and pressed states change the background behind the icon, as they do for text.
Because `fill` and `stroke` mean "the current colour" whatever they say, the same file
follows every state and both themes. Opacity still applies, so an icon can have a lighter
second tone, and that tone dims along with the rest when disabled.

## Making an icon

Draw on a 16 × 16 grid (`viewBox="0 0 16 16"`) with 1-unit strokes, round caps and joins,
and put line centres on half units (`x="2.5"`). At 16 DIPs and 100% each unit is one pixel,
so those lines land exactly on pixels and stay sharp. Icon origins are snapped to whole
pixels when drawn. For example:

```svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="none"
     stroke="currentColor" stroke-linecap="round" stroke-linejoin="round">
  <path d="M8 13.5v-11M3.5 7L8 2.5 12.5 7"/>
</svg>
```

The supported SVG subset (`gfx.Vector`) is:

- **Elements:**
  - `svg` with `viewBox`, or `width` and `height`.
  - `g`, `path` (every path command, absolute and relative, arcs included), `line`,
    `polyline`, `polygon`, `rect` (with `rx`/`ry`), `circle` and `ellipse`.
- **Paint:** `fill` and `stroke` are either `none` or the current colour. Also
  `stroke-width`, `stroke-linecap`, `stroke-linejoin`, `opacity`, `fill-opacity`,
  `stroke-opacity`, `display: none` and `visibility`.
  - These work as attributes or in `style="…"`, and are inherited from groups and from
    the `svg` element.
- **Classes:** `class` attributes, and a `<style>` block of `.class { … }` rules. A rule
  can set `display`, `stroke-width` and `opacity`, and can sit inside a size query (next
  section).
- **Skipped:**
  - Transforms, gradients, patterns, masks and clip paths.
  - Text, `<defs>`, `<use>` and `<symbol>`.
  - CSS selectors other than single classes.
  - Several colours: every colour becomes the current colour.

  Fills use the non-zero rule, so cut a hole by drawing it in the opposite direction.
  Tools that export icons usually emit only the supported parts, but turn transforms
  into plain coordinates when exporting.

A file that isn't SVG, or has no `viewBox` and no size, draws nothing. It logs one warning.

### Sizes: showing less detail when small

Shrinking a drawing made for one size rarely looks good at a much smaller one: thin
details turn to blur. An icon can react to the size it is drawn at with standard CSS media
queries in its `<style>`. `width` is the drawn width in physical pixels (DIP size × display
scale):

```svg
<style>
  @media (max-width: 20px) { .detail { display: none } .outline { stroke-width: 1.25 } }
</style>
<path class="outline" d="…"/>
<path class="detail" d="…"/>
```

The built-in folder, settings and delete icons drop a detail line below 20 pixels. Queries
can use `min-width`, `max-width`, and both joined with `and`. A query lattice doesn't
understand never matches. Browsers and design tools read the same file the same way, so an
icon can be checked anywhere.

## Later: a fuller icon system

Not built yet. These are notes for when lattice needs more than one-colour SVG icons.

### Files that hold several sizes

- **ICO (Windows):**
  - One file holds the same icon at several sizes, typically 16, 20, 24, 32, 40, 48, 64
    and 256 pixels. Each is a BMP-style bitmap with a transparency mask, or a PNG (usual
    for 256).
  - Windows picks the size that fits.
  - On Windows, WIC's ICO decoder reads every size in the file (qwire already decodes
    images through WIC). A reader in Zig is also small: a directory of entries, then
    BMP or PNG data.
- **ICNS (macOS):**
  - Entries are tagged by type and size: 16 to 1024 pixels, including @2x versions.
  - Modern files store PNG, and some JPEG 2000. Older files also use a run-length
    encoded format for the small sizes, with a separate mask.
  - WIC doesn't read ICNS on Windows 10. The PNG and run-length entries are easy to read
    ourselves; JPEG 2000 is not worth supporting.
- **Several PNGs** (`save-16.png`, `save-24.png`, …) are a simple alternative, but they
  need a PNG decoder. Zig's standard library has the inflate decompression PNG uses.

To choose a size, take the one whose pixel size matches the drawn pixel size exactly.
Otherwise shrink the next larger one with good filtering. Avoid enlarging a smaller one.
Cache the result per pixel size.

### Vector formats

- **SVG:** the common ground. Fluent's icons and Apple's SF Symbols are both made from SVG.
  Full SVG goes through `lattice_svg`/qwire today (Windows only).
- **Icon fonts** (TTF/OTF, colour fonts with COLR): what lattice used before. They
  depend on a font being installed, and there is no portable font across platforms.
- **TinyVG:** a compact binary vector format with a text form, made in the Zig community.
- **IconVG** (from Google) and **HVIF** (Haiku's icon format): compact binary formats
  made for icons. Both have *levels of detail*: parts of the drawing appear only within a
  range of sizes.
- **Android VectorDrawable** and **PDF** (Xcode asset catalogs): scaled without any
  per-size handling.

### Ways to look good at every size

1. **A drawing per size:** design each size on its own grid. Fluent ships 16, 20, 24, 28,
   32 and 48 versions of each icon. This is the vector version of what ICO does.
2. **Levels of detail in one drawing:** parts appear or disappear by size. HVIF and IconVG
   build this into the format; lattice does it with SVG media queries.
3. **Grid fitting:** snap coordinates to the pixel grid at draw time, as font hinting
   does. lattice does the simple part: whole-pixel origins plus drawings on half-pixel
   lines.

### Open questions for that design

- An `Icon` that is a set of variants, each one either a bitmap at one size or a vector
  designed for a range of sizes, with one rule for picking among them.
- Colour icons (app and file icons) next to one-colour UI icons. For example, keep the
  original colours unless a part is marked as the current colour.
- Per-state variants (a filled icon when selected) in addition to state colours. One way
  is `:hover`/`:disabled`-like classes the control sets.
- Loading at run time from files (themes, plug-ins), next to embedding.
- Rendering to a cached bitmap per pixel size, if drawing paths each frame ever shows up
  in profiles.
