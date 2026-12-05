//! Drawing: platform-free types plus the active backend's canvas and text.

const types = @import("types.zig");
const platform = @import("../platform/root.zig");

pub const Point = types.Point;
pub const Size = types.Size;
pub const Rect = types.Rect;
pub const Insets = types.Insets;
pub const Color = types.Color;
pub const Stroke = types.Stroke;
pub const LineCap = types.LineCap;
pub const LineJoin = types.LineJoin;
pub const FontWeight = types.FontWeight;
pub const TextStyle = types.TextStyle;
pub const TextAlign = types.TextAlign;
pub const VerticalAlign = types.VerticalAlign;
pub const TextOptions = types.TextOptions;
pub const TextHit = types.TextHit;
pub const NativeCanvas = types.NativeCanvas;
pub const Path = @import("path.zig").Path;
pub const Vector = @import("vector.zig").Vector;
const image = @import("image.zig");
pub const Image = image.Image;
pub const Fit = image.Fit;
pub const DrawImageOptions = image.DrawImageOptions;
pub const imagePlacement = image.placement;

pub const Canvas = platform.Canvas;
pub const TextSystem = platform.TextSystem;
pub const TextLayout = platform.TextLayout;

test {
    _ = types;
    _ = @import("path.zig");
    _ = @import("vector.zig");
    _ = image;
}
