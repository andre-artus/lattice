//! The accessibility model shared by the core and every backend. The core describes its
//! widget tree through `Tree`; a backend maps it onto the platform's API (UI Automation on
//! Windows) and the core tells it about changes with `Notification`s.
//!
//! Nodes are named by `Node` values, never pointers, so a screen reader holding on to a
//! node whose widget is gone gets "not available" instead of a dangling pointer.

const types = @import("../gfx/types.zig");
const Rect = types.Rect;
const Point = types.Point;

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
    spinner,
    progress_bar,
    scroll_bar,
    menu,
    menu_bar,
    menu_item,
    tool_bar,
    status_bar,
    grid,
    /// A row of a grid.
    data_item,
    grid_cell,
    header,
    column_header,
    calendar,
    separator,
    /// A picture (SvgView); its name describes it.
    image,
    tooltip,
    dialog,
    window,
};

pub const Toggle = enum { not_applicable, off, on, mixed };

pub const Expand = enum { not_applicable, collapsed, expanded, leaf };

pub const Range = struct {
    min: f64,
    max: f64,
    value: f64,
    small_step: f64 = 1,
    large_step: f64 = 10,
    read_only: bool = false,
};

pub const Info = struct {
    role: Role = .group,
    /// The accessible name (a label's text, a button's caption). Borrowed.
    name: []const u8 = "",
    /// Current value for value-bearing controls (text boxes, combo boxes). Borrowed.
    value: ?[]const u8 = null,
    /// The value can't be set (by typing or by assistive technology).
    read_only: bool = false,
    /// Characters are hidden (password boxes); `value` should be null.
    password: bool = false,
    toggle: Toggle = .not_applicable,
    expand: Expand = .not_applicable,
    range: ?Range = null,
    /// Pressing it does something (buttons, menu items).
    invokable: bool = false,
    /// It's an item that can be selected (list and tab items, radio buttons).
    selectable: bool = false,
    selected: bool = false,
    /// It holds selectable items; `multiple` when more than one can be selected.
    selection: bool = false,
    multiple: bool = false,
    /// A grid's size, or a cell's place in one (0-based).
    grid: ?struct { rows: usize, cols: usize } = null,
    cell: ?struct { row: usize, col: usize } = null,
    /// Place among its siblings (1-based) and their number, and depth in a tree (1-based);
    /// 0: not given.
    position: usize = 0,
    set_size: usize = 0,
    level: usize = 0,
    /// The access key (Alt+key), lowercase, or 0.
    access_key: u8 = 0,
    /// Scrolled out of view.
    offscreen: bool = false,
    // Filled in by the Ui from the widget's flags:
    disabled: bool = false,
    focused: bool = false,
    focusable: bool = false,
};

/// A widget (`id`), or one of the items it draws itself (`item` != 0: list items, grid
/// cells, menu items), whose numbering is the widget's business.
pub const Node = struct {
    id: u32,
    item: u64 = 0,

    pub fn eql(a: Node, b: Node) bool {
        return a.id == b.id and a.item == b.item;
    }
};

pub const Dir = enum { parent, next, prev, first_child, last_child };

/// What assistive technology asks a node to do.
pub const Action = union(enum) {
    invoke,
    toggle,
    set_value: []const u8,
    set_range: f64,
    select,
    add_to_selection,
    remove_from_selection,
    expand,
    collapse,
    focus,
    scroll_into_view,
};

pub const Change = enum { name, value, toggle, expand, selected, range, enabled };

pub const Notification = union(enum) {
    /// Keyboard focus moved to this node.
    focus: Node,
    property: struct { node: Node, change: Change },
    /// The node's children changed.
    children: Node,
    /// This item became the selected one.
    selected: Node,
    menu_opened: Node,
    menu_closed: Node,
};

/// The core's view of its widget tree, as a backend sees it. Rects and points are in the
/// window's client coordinates (DIPs). Strings in an `Info` are only valid until the next
/// call.
pub const Tree = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        root: *const fn (*anyopaque) ?Node,
        exists: *const fn (*anyopaque, Node) bool,
        navigate: *const fn (*anyopaque, Node, Dir) ?Node,
        describe: *const fn (*anyopaque, Node) ?Info,
        bounds: *const fn (*anyopaque, Node) ?Rect,
        hit: *const fn (*anyopaque, Point) ?Node,
        /// The node with keyboard focus (null: none, or not in this window).
        focus: *const fn (*anyopaque) ?Node,
        act: *const fn (*anyopaque, Node, Action) bool,
        /// A grid's cell, or a column's header.
        cell: *const fn (*anyopaque, Node, usize, usize) ?Node,
        column_header: *const fn (*anyopaque, Node, usize) ?Node,
        /// The selected items of a container; returns how many there are (only the first
        /// `out.len` are written).
        selection: *const fn (*anyopaque, Node, out: []Node) usize,
        /// The node holding an item: its list, tab view or grid.
        container: *const fn (*anyopaque, Node) ?Node,
    };

    pub fn root(t: Tree) ?Node {
        return t.vtable.root(t.ctx);
    }
    pub fn exists(t: Tree, n: Node) bool {
        return t.vtable.exists(t.ctx, n);
    }
    pub fn navigate(t: Tree, n: Node, d: Dir) ?Node {
        return t.vtable.navigate(t.ctx, n, d);
    }
    pub fn describe(t: Tree, n: Node) ?Info {
        return t.vtable.describe(t.ctx, n);
    }
    pub fn bounds(t: Tree, n: Node) ?Rect {
        return t.vtable.bounds(t.ctx, n);
    }
    pub fn hit(t: Tree, p: Point) ?Node {
        return t.vtable.hit(t.ctx, p);
    }
    pub fn focus(t: Tree) ?Node {
        return t.vtable.focus(t.ctx);
    }
    pub fn act(t: Tree, n: Node, a: Action) bool {
        return t.vtable.act(t.ctx, n, a);
    }
    pub fn cell(t: Tree, grid: Node, row: usize, col: usize) ?Node {
        return t.vtable.cell(t.ctx, grid, row, col);
    }
    pub fn columnHeader(t: Tree, grid: Node, col: usize) ?Node {
        return t.vtable.column_header(t.ctx, grid, col);
    }
    pub fn selection(t: Tree, n: Node, out: []Node) usize {
        return t.vtable.selection(t.ctx, n, out);
    }
    pub fn container(t: Tree, n: Node) ?Node {
        return t.vtable.container(t.ctx, n);
    }
};
