//! The standard controls.

pub const Label = @import("label.zig").Label;
pub const Button = @import("button.zig").Button;
pub const CheckBox = @import("checkbox.zig").CheckBox;
pub const CheckState = @import("checkbox.zig").CheckState;
pub const Panel = @import("panel.zig").Panel;
pub const Stack = @import("stack.zig").Stack;
pub const FlowPanel = @import("flowpanel.zig").FlowPanel;
const tileview = @import("tileview.zig");
pub const TileView = tileview.TileView;
pub const Tile = tileview.Tile;
pub const TileSource = tileview.Source;
pub const TileRange = tileview.Range;
pub const Axis = @import("stack.zig").Axis;
pub const Grid = @import("grid.zig").Grid;
pub const Track = @import("grid.zig").Track;
pub const TextBox = @import("textbox.zig").TextBox;
pub const TextEdit = @import("text_edit.zig").TextEdit;
pub const ScrollBar = @import("scrollbar.zig").ScrollBar;
pub const ScrollMode = @import("scrollbar.zig").ScrollMode;
pub const ScrollView = @import("scrollview.zig").ScrollView;
pub const ListBox = @import("listbox.zig").ListBox;
pub const ListSource = @import("listbox.zig").Source;
pub const StringList = @import("listbox.zig").StringList;
pub const ComboBox = @import("combobox.zig").ComboBox;
pub const RadioButton = @import("radio.zig").RadioButton;
pub const ToggleSwitch = @import("toggle.zig").ToggleSwitch;
pub const Slider = @import("slider.zig").Slider;
pub const ProgressBar = @import("progress.zig").ProgressBar;
pub const GroupBox = @import("groupbox.zig").GroupBox;
pub const NumberBox = @import("numberbox.zig").NumberBox;
pub const Calendar = @import("datepicker.zig").Calendar;
pub const DatePicker = @import("datepicker.zig").DatePicker;
pub const TimePicker = @import("timepicker.zig").TimePicker;
pub const TabView = @import("tabview.zig").TabView;
pub const Splitter = @import("splitter.zig").Splitter;
pub const TreeView = @import("treeview.zig").TreeView;
pub const icon = @import("icon.zig");
pub const Icon = icon.Icon;
pub const icons = icon.icons;
pub const IconView = @import("iconview.zig").IconView;
pub const TreeNode = @import("treeview.zig").TreeNode;
pub const menu = @import("menu.zig");
pub const Menu = menu.Menu;
pub const MenuItem = menu.MenuItem;
pub const MenuBar = menu.MenuBar;
pub const ContextMenu = menu.ContextMenu;
pub const Shortcut = menu.Shortcut;
pub const ToolBar = @import("bars.zig").ToolBar;
pub const StatusBar = @import("bars.zig").StatusBar;
pub const Dialog = @import("dialog.zig").Dialog;
pub const DialogButton = @import("dialog.zig").DialogButton;
pub const datagrid = @import("datagrid/root.zig");
pub const DataGrid = datagrid.DataGrid;
pub const Column = datagrid.Column;
pub const CellPos = datagrid.CellPos;
pub const DataSource = datagrid.DataSource;
pub const CellValue = datagrid.CellValue;
pub const SortKey = datagrid.SortKey;
pub const SortDirection = datagrid.SortDirection;

test {
    _ = @import("grid.zig");
    _ = @import("scrollbar.zig");
    _ = @import("text_edit.zig");
    _ = @import("menu.zig");
    _ = datagrid;
    // The widget tests drive windows by hand, which only the headless backend allows.
    if (@import("../platform/root.zig").backend == .headless) {
        _ = @import("tests.zig");
        _ = @import("tests_input.zig");
        _ = @import("tests_m4.zig");
        _ = @import("tests_grid.zig");
        _ = @import("tests_grid_edit.zig");
        _ = @import("tests_hardening.zig");
        _ = @import("tests_pickers.zig");
        _ = @import("tests_grid_dates.zig");
        _ = @import("tests_a11y.zig");
        _ = @import("tests_tiles.zig");
        _ = @import("tests_app.zig");
    }
}
