//! lattice: a custom-drawn, retained-mode GUI library.
//!
//! Layers, bottom-up:
//!   platform  windows, input events, the backend's Canvas and text (win32, headless, ...)
//!   gfx       platform-free geometry, colours, paths, text styles
//!   core      widget tree, layout, events, focus, theme
//!   controls  the standard set (labels, buttons, text boxes, lists, menus, dialogs, ...),
//!             layout containers (Stack, Grid, Panel, ScrollView, Splitter) and DataGrid
//!
//! Start with docs/guide.md; examples/counter.zig is the smallest complete app.

const std = @import("std");

pub const gfx = @import("gfx/root.zig");
pub const platform = @import("platform/root.zig");
pub const core = @import("core/root.zig");
pub const controls = @import("controls/root.zig");
pub const datetime = @import("datetime.zig");
pub const Date = datetime.Date;
pub const Time = datetime.Time;

pub const Ui = core.Ui;
pub const Widget = core.Widget;
pub const Layout = core.Layout;
pub const Align = core.Align;
pub const Theme = core.Theme;
pub const ThemeMode = core.ThemeMode;
pub const Callback = core.Callback;

pub const Label = controls.Label;
pub const Button = controls.Button;
pub const CheckBox = controls.CheckBox;
pub const CheckState = controls.CheckState;
pub const Panel = controls.Panel;
pub const Stack = controls.Stack;
pub const FlowPanel = controls.FlowPanel;
pub const TileView = controls.TileView;
pub const Tile = controls.Tile;
pub const TileSource = controls.TileSource;
pub const TileRange = controls.TileRange;
pub const Grid = controls.Grid;
pub const Track = controls.Track;
pub const TextBox = controls.TextBox;
pub const ScrollBar = controls.ScrollBar;
pub const ScrollMode = controls.ScrollMode;
pub const ScrollView = controls.ScrollView;
pub const ListBox = controls.ListBox;
pub const ListSource = controls.ListSource;
pub const StringList = controls.StringList;
pub const ComboBox = controls.ComboBox;
pub const RadioButton = controls.RadioButton;
pub const ToggleSwitch = controls.ToggleSwitch;
pub const Slider = controls.Slider;
pub const ProgressBar = controls.ProgressBar;
pub const GroupBox = controls.GroupBox;
pub const NumberBox = controls.NumberBox;
pub const Calendar = controls.Calendar;
pub const DatePicker = controls.DatePicker;
pub const TimePicker = controls.TimePicker;
pub const TabView = controls.TabView;
pub const Splitter = controls.Splitter;
pub const TreeView = controls.TreeView;
pub const Icon = controls.Icon;
pub const icons = controls.icons;
pub const IconView = controls.IconView;
pub const TreeNode = controls.TreeNode;
pub const Menu = controls.Menu;
pub const MenuItem = controls.MenuItem;
pub const MenuBar = controls.MenuBar;
pub const ContextMenu = controls.ContextMenu;
pub const ToolBar = controls.ToolBar;
pub const StatusBar = controls.StatusBar;
pub const Dialog = controls.Dialog;
pub const DialogButton = controls.DialogButton;
pub const DataGrid = controls.DataGrid;
pub const Column = controls.Column;
pub const CellPos = controls.CellPos;
pub const DataSource = controls.DataSource;
pub const CellValue = controls.CellValue;
pub const SortKey = controls.SortKey;
pub const SortDirection = controls.SortDirection;
pub const MessageOptions = platform.MessageOptions;
pub const MessageResult = platform.MessageResult;
pub const FileDialogOptions = platform.FileDialogOptions;
pub const FileFilter = platform.FileFilter;
pub const FileDrop = platform.FileDrop;
pub const Shortcut = controls.Shortcut;
pub const DirWatch = platform.DirWatch;
pub const DirWatchOptions = platform.DirWatchOptions;
pub const Popup = core.Popup;

pub const Platform = platform.Platform;
pub const Window = platform.Window;
pub const WindowPlacement = platform.WindowPlacement;
pub const Event = platform.Event;
pub const Handler = platform.Handler;
pub const Key = platform.Key;
pub const Mods = platform.Mods;
pub const MouseButton = platform.MouseButton;
pub const Cursor = platform.Cursor;
pub const Task = platform.Task;

pub const Canvas = gfx.Canvas;
pub const TextLayout = gfx.TextLayout;
pub const Point = gfx.Point;
pub const Size = gfx.Size;
pub const Rect = gfx.Rect;
pub const Insets = gfx.Insets;
pub const Color = gfx.Color;
pub const Path = gfx.Path;
pub const TextStyle = gfx.TextStyle;
pub const TextOptions = gfx.TextOptions;
pub const Image = gfx.Image;
pub const NativeCanvas = gfx.NativeCanvas;
pub const Fit = gfx.Fit;
pub const DrawImageOptions = gfx.DrawImageOptions;

test {
    _ = gfx;
    _ = platform;
    _ = core;
    _ = controls;
}
