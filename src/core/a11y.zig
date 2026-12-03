//! What each widget tells assistive technology. A UI Automation provider (milestone 8+)
//! maps these onto UIA control types and patterns; the widget API won't need to change.

pub const Role = enum {
    group,
    pane,
    text,
    button,
    checkbox,
    radio_button,
    text_box,
    combo_box,
    list,
    list_item,
    tree,
    tree_item,
    tab,
    tab_item,
    slider,
    progress_bar,
    scroll_bar,
    menu,
    menu_item,
    tool_bar,
    status_bar,
    grid,
    grid_row,
    grid_cell,
    column_header,
    separator,
    tooltip,
    dialog,
    window,
};

pub const Toggle = enum { not_applicable, off, on, mixed };

pub const Info = struct {
    role: Role = .group,
    /// The accessible name (a label's text, a button's caption). Borrowed.
    name: []const u8 = "",
    /// Current value for value-bearing controls (text boxes, sliders). Borrowed.
    value: ?[]const u8 = null,
    toggle: Toggle = .not_applicable,
    /// The access key (Alt+key), lowercase, or 0.
    access_key: u8 = 0,
    // Filled in by the Ui from the widget's flags:
    disabled: bool = false,
    focused: bool = false,
    focusable: bool = false,
};
