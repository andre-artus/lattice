//! lattice_svg: SVG for lattice apps, drawn by qwire. Windows only (Direct2D).
//!
//! - `ThumbnailLoader`: thumbnails rendered on worker threads, progressive (draft, then
//!   final), cached by size and theme. Feed a `TileView` from it.
//! - `SvgView`: one SVG as vectors, with fit, zoom and pan.
//!
//! Build lattice with `-Dsvg` (the default when building lattice itself) to get it.

pub const qwire = @import("qwire_svg");
pub const ThumbnailLoader = @import("thumbnails.zig").ThumbnailLoader;
pub const ThumbnailOptions = @import("thumbnails.zig").Options;
pub const Thumb = @import("thumbnails.zig").Thumb;
pub const ThumbState = @import("thumbnails.zig").State;
pub const Priority = @import("thumbnails.zig").Priority;
pub const SvgView = @import("view.zig").SvgView;

test {
    _ = @import("sync.zig");
    _ = @import("tests.zig");
}
