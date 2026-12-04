//! The look of every control: one typed struct with light and dark presets (Fluent-like
//! values). Controls read colours and metrics from the Ui's current theme.

const gfx = @import("../gfx/root.zig");
const Color = gfx.Color;
const TextStyle = gfx.TextStyle;

pub const Theme = struct {
    is_dark: bool,

    // ------------------------------------------------------------ surfaces and text
    window_bg: Color,
    /// Cards and panels on top of the window background.
    surface: Color,
    surface_border: Color,
    divider: Color,
    text: Color,
    text_muted: Color,
    text_disabled: Color,

    // ------------------------------------------------------------ accent (primary buttons, checked boxes)
    accent: Color,
    accent_hover: Color,
    accent_pressed: Color,
    accent_disabled: Color,
    on_accent: Color,
    on_accent_disabled: Color,

    // ------------------------------------------------------------ standard controls
    control_bg: Color,
    control_bg_hover: Color,
    control_bg_pressed: Color,
    control_bg_disabled: Color,
    control_border: Color,
    /// Unchecked check boxes, radio rings, slider tracks.
    control_border_strong: Color,
    control_text_pressed: Color,
    focus_ring: Color,

    // ------------------------------------------------------------ text fields, lists, popups
    /// A text field's background while it has focus.
    field_bg_focused: Color,
    /// Selected text (drawn under the glyphs).
    selection: Color,
    selection_inactive: Color,
    /// List rows and other borderless items: hover, press, selected fills.
    subtle_hover: Color,
    subtle_pressed: Color,
    subtle_selected: Color,
    scrollbar_thumb: Color,
    popup_bg: Color,
    popup_border: Color,
    /// Drawn just inside a popup's right and bottom edges, so it stands off the window
    /// below without a system drop shadow (see `Ui.paint`).
    popup_shadow: Color,

    // ------------------------------------------------------------ metrics (DIPs)
    radius: f32 = 4,
    card_radius: f32 = 8,
    control_height: f32 = 32,
    control_padding_x: f32 = 12,
    check_size: f32 = 20,
    focus_ring_width: f32 = 2,
    spacing: f32 = 8,
    list_row_height: f32 = 32,
    scrollbar_size: f32 = 12,

    // ------------------------------------------------------------ type ramp
    caption: TextStyle = .{ .size = 12 },
    body: TextStyle = .{ .size = 14 },
    body_strong: TextStyle = .{ .size = 14, .weight = .semibold },
    subtitle: TextStyle = .{ .size = 20, .weight = .semibold },
    title: TextStyle = .{ .size = 28, .weight = .semibold },
    /// The icon font (controls' `icon` glyphs); the size is the controls' default.
    icon: TextStyle = .{ .family = "Segoe MDL2 Assets", .size = 16 },

    pub const light: Theme = .{
        .is_dark = false,
        .window_bg = .hex(0xF3F3F3),
        .surface = .hex(0xFBFBFB),
        .surface_border = .hex(0xE5E5E5),
        .divider = .hex(0xE5E5E5),
        .text = .hex(0x1B1B1B),
        .text_muted = .hex(0x5D5D5D),
        .text_disabled = .hex(0xA0A0A0),
        .accent = .hex(0x005FB8),
        .accent_hover = .hex(0x196EBF),
        .accent_pressed = .hex(0x327EC5),
        .accent_disabled = .hex(0xC5C5C5),
        .on_accent = .hex(0xFFFFFF),
        .on_accent_disabled = .hex(0xFFFFFF),
        .control_bg = .hex(0xFDFDFD),
        .control_bg_hover = .hex(0xF6F6F6),
        .control_bg_pressed = .hex(0xF2F2F2),
        .control_bg_disabled = .hex(0xF5F5F5),
        .control_border = .hex(0xD9D9D9),
        .control_border_strong = .hex(0x8A8A8A),
        .control_text_pressed = .hex(0x5D5D5D),
        .focus_ring = .hex(0x1B1B1B),
        .field_bg_focused = .hex(0xFFFFFF),
        .selection = .hexa(0x005FB859),
        .selection_inactive = .hexa(0x00000021),
        .subtle_hover = .hexa(0x0000000A),
        .subtle_pressed = .hexa(0x00000006),
        .subtle_selected = .hexa(0x00000010),
        .scrollbar_thumb = .hex(0x8A8A8A),
        .popup_bg = .hex(0xF9F9F9),
        .popup_border = .hex(0xD4D4D4),
        .popup_shadow = .hexa(0x0000001C),
    };

    pub const dark: Theme = .{
        .is_dark = true,
        .window_bg = .hex(0x202020),
        .surface = .hex(0x2B2B2B),
        .surface_border = .hex(0x1D1D1D),
        .divider = .hex(0x3A3A3A),
        .text = .hex(0xFFFFFF),
        .text_muted = .hex(0xC5C5C5),
        .text_disabled = .hex(0x787878),
        .accent = .hex(0x4CC2FF),
        .accent_hover = .hex(0x47B1E8),
        .accent_pressed = .hex(0x42A1D2),
        .accent_disabled = .hex(0x434343),
        .on_accent = .hex(0x000000),
        .on_accent_disabled = .hex(0xA7A7A7),
        .control_bg = .hex(0x2D2D2D),
        .control_bg_hover = .hex(0x323232),
        .control_bg_pressed = .hex(0x272727),
        .control_bg_disabled = .hex(0x2A2A2A),
        .control_border = .hex(0x3D3D3D),
        .control_border_strong = .hex(0x9A9A9A),
        .control_text_pressed = .hex(0xC5C5C5),
        .focus_ring = .hex(0xFFFFFF),
        .field_bg_focused = .hex(0x1F1F1F),
        .selection = .hexa(0x4CC2FF59),
        .selection_inactive = .hexa(0xFFFFFF21),
        .subtle_hover = .hexa(0xFFFFFF0F),
        .subtle_pressed = .hexa(0xFFFFFF0A),
        .subtle_selected = .hexa(0xFFFFFF15),
        .scrollbar_thumb = .hex(0x9F9F9F),
        .popup_bg = .hex(0x2C2C2C),
        .popup_border = .hex(0x454545),
        .popup_shadow = .hexa(0x00000059),
    };
};
