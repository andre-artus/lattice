//! The UI Automation provider: COM objects that present the core's accessibility `Tree`
//! to screen readers and other UIA clients.
//!
//! One `Provider` per node handed out, each implementing every interface (UIA asks which
//! patterns apply through GetPatternProvider). Providers name their node by value and ask
//! the tree on every call, so one outliving its widget (or its window) answers
//! UIA_E_ELEMENTNOTAVAILABLE. They ask for COM threading: the UI thread is a
//! single-threaded apartment, so COM brings every call to it through the message loop
//! (without that flag UIA calls from its own threads, racing layout and painting). AddRef
//! and Release may still come from other threads, hence the atomic counts and the
//! thread-safe allocator.

const std = @import("std");
const types = @import("../../gfx/types.zig");
const a11y = @import("../a11y.zig");
const base = @import("bindings/base.zig");
const u = @import("bindings/user32.zig");
const b = @import("bindings/uia.zig");
const Window = @import("window.zig").Window;

const GUID = base.GUID;
const HRESULT = base.HRESULT;
const BOOL = base.BOOL;
const VARIANT = b.VARIANT;
const Node = a11y.Node;
const Rect = types.Rect;
const Point = types.Point;

const gpa = std.heap.smp_allocator;

/// What every provider of a window shares: the window (null once it's gone) and the tree.
/// Reference counted, since providers can outlive the window.
pub const Host = struct {
    refs: std.atomic.Value(u32) = .init(1),
    window: ?*Window,
    tree: ?a11y.Tree = null,
    /// The root's provider, kept so UIA always sees the same object for it.
    root: ?*Provider = null,

    pub fn create(window: *Window) !*Host {
        const h = try gpa.create(Host);
        h.* = .{ .window = window };
        return h;
    }

    fn retain(h: *Host) void {
        _ = h.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(h: *Host) void {
        if (h.refs.fetchSub(1, .acq_rel) == 1) gpa.destroy(h);
    }

    fn live(h: *Host) ?struct { win: *Window, tree: a11y.Tree } {
        const win = h.window orelse return null;
        const t = h.tree orelse return null;
        return .{ .win = win, .tree = t };
    }

    /// The window is going: tells UIA to let go, and cuts every provider loose.
    pub fn detach(h: *Host) void {
        if (h.window) |w| if (w.hwnd) |hwnd| {
            _ = b.UiaReturnRawElementProvider(hwnd, 0, 0, null);
        };
        h.window = null;
        h.tree = null;
        if (h.root) |r| {
            h.root = null;
            _ = r.release();
        }
        h.release();
    }

    /// Answers WM_GETOBJECT for the UIA root. Also answers the non-negative object ids that
    /// UIA puts in the WinEvents it fires for each raised event: UiaReturnRawElementProvider
    /// resolves such an id to the event's element. That is how WinEvent-driven clients
    /// (screen readers, the MSAA bridge) find it. Other ids (OBJID_CLIENT and the rest) go to
    /// DefWindowProc.
    pub fn getObject(h: *Host, hwnd: u.HWND, wp: u.WPARAM, lp: u.LPARAM) ?u.LRESULT {
        const id: i32 = @truncate(lp);
        if (id != b.UiaRootObjectId and id < 0) return null;
        const l = h.live() orelse return null;
        const r = l.tree.root() orelse return null;
        const p = Provider.create(h, r) orelse return null;
        defer _ = p.release();
        return b.UiaReturnRawElementProvider(hwnd, wp, lp, p.simplePtr());
    }

    pub fn listening(h: *Host) bool {
        return h.tree != null and b.UiaClientsAreListening() != 0;
    }

    pub fn notify(h: *Host, n: a11y.Notification) void {
        if (!h.listening()) return;
        const l = h.live() orelse return;
        switch (n) {
            .focus => |node| raise(h, node, b.event.focus_changed),
            .selected => |node| raise(h, node, b.event.element_selected),
            .menu_opened => |node| raise(h, node, b.event.menu_opened),
            .menu_closed => |node| raise(h, node, b.event.menu_closed),
            .children => |node| {
                const p = Provider.create(h, node) orelse return;
                defer _ = p.release();
                var id = runtimeId(node);
                _ = b.UiaRaiseStructureChangedEvent(p.simplePtr(), b.StructureChange_ChildrenInvalidated, &id, id.len);
            },
            .property => |pc| {
                const info = l.tree.describe(pc.node) orelse return;
                const p = Provider.create(h, pc.node) orelse return;
                defer _ = p.release();
                const id: i32 = switch (pc.change) {
                    .name => b.prop.name,
                    .value => if (info.range != null and info.value == null) b.prop.range_value_value else b.prop.value_value,
                    .toggle => b.prop.toggle_state,
                    .expand => b.prop.expand_collapse_state,
                    .selected => b.prop.selection_item_is_selected,
                    .range => b.prop.range_value_value,
                    .enabled => b.prop.is_enabled,
                };
                var new = propertyValue(p, info, id);
                defer _ = b.VariantClear(&new);
                _ = b.UiaRaiseAutomationPropertyChangedEvent(p.simplePtr(), id, .{}, new);
            },
        }
    }

    fn raise(h: *Host, node: Node, id: i32) void {
        const p = Provider.create(h, node) orelse return;
        defer _ = p.release();
        _ = b.UiaRaiseAutomationEvent(p.simplePtr(), id);
    }
};

fn runtimeId(n: Node) [4]i32 {
    return .{ b.UiaAppendRuntimeId, @bitCast(n.id), @bitCast(@as(u32, @truncate(n.item))), @bitCast(@as(u32, @truncate(n.item >> 32))) };
}

// ---------------------------------------------------------------- strings

fn bstr(s: []const u8) ?b.BSTR {
    if (s.len == 0) return null;
    const w = base.wide(gpa, s, null) catch return null;
    defer gpa.free(w);
    return b.SysAllocStringLen(w.ptr, @intCast(w.len));
}

fn bstrVariant(s: []const u8) VARIANT {
    return VARIANT.bstr(bstr(s));
}

// ---------------------------------------------------------------- the provider

const Obj = anyopaque;

const Provider = struct {
    simple: *const b.SimpleVtbl(Obj) = &simple_vtbl,
    fragment: *const b.FragmentVtbl(Obj) = &fragment_vtbl,
    froot: *const b.FragmentRootVtbl(Obj) = &froot_vtbl,
    invoke: *const b.InvokeVtbl(Obj) = &invoke_vtbl,
    toggle: *const b.ToggleVtbl(Obj) = &toggle_vtbl,
    value: *const b.ValueVtbl(Obj) = &value_vtbl,
    range: *const b.RangeValueVtbl(Obj) = &range_vtbl,
    selection: *const b.SelectionVtbl(Obj) = &selection_vtbl,
    sel_item: *const b.SelectionItemVtbl(Obj) = &sel_item_vtbl,
    expand: *const b.ExpandCollapseVtbl(Obj) = &expand_vtbl,
    grid: *const b.GridVtbl(Obj) = &grid_vtbl,
    grid_item: *const b.GridItemVtbl(Obj) = &grid_item_vtbl,
    table: *const b.TableVtbl(Obj) = &table_vtbl,
    table_item: *const b.TableItemVtbl(Obj) = &table_item_vtbl,
    scroll_item: *const b.ScrollItemVtbl(Obj) = &scroll_item_vtbl,
    advise: *const b.AdviseEventsVtbl(Obj) = &advise_vtbl,
    refs: std.atomic.Value(u32) = .init(1),
    host: *Host,
    node: Node,
    is_root: bool,

    fn create(h: *Host, node: Node) ?*Provider {
        const l = h.live() orelse return null;
        const is_root = if (l.tree.root()) |rn| rn.eql(node) else false;
        if (is_root) if (h.root) |r| {
            if (r.node.eql(node)) {
                _ = r.addRef();
                return r;
            }
            h.root = null;
            _ = r.release();
        };
        const p = gpa.create(Provider) catch return null;
        h.retain();
        p.* = .{ .host = h, .node = node, .is_root = is_root };
        if (is_root) {
            _ = p.addRef();
            h.root = p;
        }
        return p;
    }

    fn simplePtr(p: *Provider) *anyopaque {
        return @ptrCast(&p.simple);
    }

    fn addRef(p: *Provider) u32 {
        return p.refs.fetchAdd(1, .monotonic) + 1;
    }

    fn release(p: *Provider) u32 {
        const n = p.refs.fetchSub(1, .acq_rel) - 1;
        if (n == 0) {
            p.host.release();
            gpa.destroy(p);
        }
        return n;
    }

    const Live = struct { win: *Window, tree: a11y.Tree, info: a11y.Info };

    /// The window, the tree and the node's description, or null once the node is gone.
    fn live(p: *Provider) ?Live {
        const l = p.host.live() orelse return null;
        const info = l.tree.describe(p.node) orelse return null;
        return .{ .win = l.win, .tree = l.tree, .info = info };
    }

    fn query(p: *Provider, iid: *const GUID, out: *?*anyopaque) HRESULT {
        out.* = null;
        const eq = std.mem.eql;
        const bytes = std.mem.asBytes;
        const I = struct {
            fn is(a: *const GUID, comptime want: GUID) bool {
                return eq(u8, bytes(a), bytes(&want));
            }
        };
        const slot: ?*anyopaque = blk: {
            if (I.is(iid, base.IID_IUnknown) or I.is(iid, b.IID_IRawElementProviderSimple)) break :blk @ptrCast(&p.simple);
            if (I.is(iid, b.IID_IRawElementProviderFragment)) break :blk @ptrCast(&p.fragment);
            if (I.is(iid, b.IID_IRawElementProviderFragmentRoot)) break :blk if (p.is_root) @ptrCast(&p.froot) else null;
            if (I.is(iid, b.IID_IRawElementProviderAdviseEvents)) break :blk if (p.is_root) @ptrCast(&p.advise) else null;
            const info = (p.live() orelse break :blk null).info;
            if (I.is(iid, b.IID_IInvokeProvider)) break :blk if (has(p, info, b.pattern.invoke)) @ptrCast(&p.invoke) else null;
            if (I.is(iid, b.IID_IToggleProvider)) break :blk if (has(p, info, b.pattern.toggle)) @ptrCast(&p.toggle) else null;
            if (I.is(iid, b.IID_IValueProvider)) break :blk if (has(p, info, b.pattern.value)) @ptrCast(&p.value) else null;
            if (I.is(iid, b.IID_IRangeValueProvider)) break :blk if (has(p, info, b.pattern.range_value)) @ptrCast(&p.range) else null;
            if (I.is(iid, b.IID_ISelectionProvider)) break :blk if (has(p, info, b.pattern.selection)) @ptrCast(&p.selection) else null;
            if (I.is(iid, b.IID_ISelectionItemProvider)) break :blk if (has(p, info, b.pattern.selection_item)) @ptrCast(&p.sel_item) else null;
            if (I.is(iid, b.IID_IExpandCollapseProvider)) break :blk if (has(p, info, b.pattern.expand_collapse)) @ptrCast(&p.expand) else null;
            if (I.is(iid, b.IID_IGridProvider)) break :blk if (has(p, info, b.pattern.grid)) @ptrCast(&p.grid) else null;
            if (I.is(iid, b.IID_IGridItemProvider)) break :blk if (has(p, info, b.pattern.grid_item)) @ptrCast(&p.grid_item) else null;
            if (I.is(iid, b.IID_ITableProvider)) break :blk if (has(p, info, b.pattern.table)) @ptrCast(&p.table) else null;
            if (I.is(iid, b.IID_ITableItemProvider)) break :blk if (has(p, info, b.pattern.table_item)) @ptrCast(&p.table_item) else null;
            if (I.is(iid, b.IID_IScrollItemProvider)) break :blk if (has(p, info, b.pattern.scroll_item)) @ptrCast(&p.scroll_item) else null;
            break :blk null;
        };
        const s = slot orelse return base.E_NOINTERFACE;
        _ = p.addRef();
        out.* = s;
        return base.S_OK;
    }

    /// A provider for another node (the root's own provider for the root), as an
    /// interface pointer of `field`'s kind; null when there's nothing there.
    fn other(p: *Provider, node: ?Node, comptime field: []const u8) ?*anyopaque {
        const n = node orelse return null;
        const q = Provider.create(p.host, n) orelse return null;
        return @ptrCast(&@field(q, field));
    }

    fn toScreen(win: *Window, r: Rect) b.UiaRect {
        const s: f64 = win.scale();
        var origin: u.POINT = .{ .x = 0, .y = 0 };
        if (win.hwnd) |hwnd| _ = u.ClientToScreen(hwnd, &origin);
        return .{
            .left = @as(f64, @floatFromInt(origin.x)) + r.x * s,
            .top = @as(f64, @floatFromInt(origin.y)) + r.y * s,
            .width = r.w * s,
            .height = r.h * s,
        };
    }

    fn act(p: *Provider, a: a11y.Action) HRESULT {
        const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
        if (l.info.disabled and a != .scroll_into_view) return b.UIA_E_ELEMENTNOTENABLED;
        return if (l.tree.act(p.node, a)) base.S_OK else b.UIA_E_INVALIDOPERATION;
    }

    fn nodeArray(p: *Provider, nodes: []const Node, out: *?*b.SAFEARRAY) HRESULT {
        out.* = null;
        const sa = b.SafeArrayCreateVector(b.VT_UNKNOWN, 0, @intCast(nodes.len)) orelse return b.E_OUTOFMEMORY;
        for (nodes, 0..) |n, i| {
            const q = Provider.create(p.host, n) orelse continue;
            defer _ = q.release();
            const idx: i32 = @intCast(i);
            _ = b.SafeArrayPutElement(sa, &idx, q.simplePtr()); // adds its own reference
        }
        out.* = sa;
        return base.S_OK;
    }
};

fn has(p: *Provider, info: a11y.Info, id: i32) bool {
    return switch (id) {
        b.pattern.invoke => info.invokable,
        b.pattern.toggle => info.toggle != .not_applicable,
        b.pattern.value => info.value != null or info.password,
        b.pattern.range_value => info.range != null,
        b.pattern.selection => info.selection,
        b.pattern.selection_item => info.selectable,
        b.pattern.expand_collapse => info.expand != .not_applicable,
        b.pattern.grid, b.pattern.table => info.grid != null,
        b.pattern.grid_item, b.pattern.table_item => info.cell != null,
        b.pattern.scroll_item => p.node.item != 0,
        else => false,
    };
}

fn controlType(r: a11y.Role) i32 {
    return switch (r) {
        .group => b.control.group,
        .pane => b.control.pane,
        .text => b.control.text,
        .button => b.control.button,
        .checkbox => b.control.check_box,
        .radio_button => b.control.radio_button,
        .text_box => b.control.edit,
        .combo_box => b.control.combo_box,
        .list => b.control.list,
        .list_item => b.control.list_item,
        .tree => b.control.tree,
        .tree_item => b.control.tree_item,
        .tab => b.control.tab,
        .tab_item => b.control.tab_item,
        .slider => b.control.slider,
        .spinner => b.control.spinner,
        .progress_bar => b.control.progress_bar,
        .scroll_bar => b.control.scroll_bar,
        .menu => b.control.menu,
        .menu_bar => b.control.menu_bar,
        .menu_item => b.control.menu_item,
        .tool_bar => b.control.tool_bar,
        .status_bar => b.control.status_bar,
        .grid => b.control.data_grid,
        .data_item => b.control.data_item,
        .grid_cell => b.control.custom,
        .header => b.control.header,
        .column_header => b.control.header_item,
        .calendar => b.control.calendar,
        .separator => b.control.separator,
        .image => b.control.image,
        .tooltip => b.control.tool_tip,
        .dialog, .window => b.control.window,
    };
}

/// Layout containers with no name of their own: kept out of UIA's control view, so
/// readers see through them to the controls inside.
fn isLayoutOnly(info: a11y.Info) bool {
    return info.role == .group and info.name.len == 0;
}

fn propertyValue(p: *Provider, info: a11y.Info, id: i32) VARIANT {
    // The window's own provider (the HWND host) supplies the root's type, name and bounds.
    if (p.is_root) switch (id) {
        b.prop.control_type, b.prop.name, b.prop.is_control_element, b.prop.is_content_element => if (info.role == .group or info.role == .pane or info.role == .window or info.role == .dialog) return .{},
        else => {},
    };
    return switch (id) {
        b.prop.control_type => .int(controlType(info.role)),
        b.prop.localized_control_type => if (info.role == .grid_cell) bstrVariant("cell") else .{},
        b.prop.name => bstrVariant(info.name),
        b.prop.access_key => if (info.access_key != 0) blk: {
            var buf: [8]u8 = undefined;
            break :blk bstrVariant(std.fmt.bufPrint(&buf, "Alt+{c}", .{std.ascii.toUpper(info.access_key)}) catch "");
        } else .{},
        b.prop.has_keyboard_focus => .boolean(info.focused),
        b.prop.is_keyboard_focusable => .boolean(info.focusable),
        b.prop.is_enabled => .boolean(!info.disabled),
        b.prop.is_offscreen => .boolean(if (p.host.live()) |l| l.tree.bounds(p.node) == null else true),
        b.prop.is_password => .boolean(info.password),
        b.prop.is_control_element => .boolean(!isLayoutOnly(info)),
        b.prop.is_content_element => .boolean(!isLayoutOnly(info) and info.role != .scroll_bar and info.role != .separator),
        b.prop.framework_id => bstrVariant("lattice"),
        b.prop.value_value => if (info.value) |v| bstrVariant(v) else .{},
        b.prop.value_is_read_only => if (info.value != null or info.password) .boolean(info.read_only) else .{},
        b.prop.range_value_value => if (info.range) |r| .double(r.value) else .{},
        b.prop.range_value_is_read_only => if (info.range) |r| .boolean(r.read_only) else .{},
        b.prop.toggle_state => if (info.toggle != .not_applicable) .int(toggleState(info.toggle)) else .{},
        b.prop.expand_collapse_state => if (info.expand != .not_applicable) .int(expandState(info.expand)) else .{},
        b.prop.selection_item_is_selected => if (info.selectable) .boolean(info.selected) else .{},
        b.prop.position_in_set => if (info.position > 0) .int(@intCast(info.position)) else .{},
        b.prop.size_of_set => if (info.set_size > 0) .int(@intCast(info.set_size)) else .{},
        b.prop.level => if (info.level > 0) .int(@intCast(info.level)) else .{},
        else => .{},
    };
}

fn toggleState(t: a11y.Toggle) i32 {
    return switch (t) {
        .on => b.ToggleState_On,
        .mixed => b.ToggleState_Indeterminate,
        else => b.ToggleState_Off,
    };
}

fn expandState(e: a11y.Expand) i32 {
    return switch (e) {
        .expanded => b.ExpandCollapseState_Expanded,
        .leaf => b.ExpandCollapseState_LeafNode,
        else => b.ExpandCollapseState_Collapsed,
    };
}

// ---------------------------------------------------------------- vtables

fn from(comptime field: []const u8, this: *Obj) *Provider {
    const slot: *@FieldType(Provider, field) = @ptrCast(@alignCast(this));
    return @fieldParentPtr(field, slot);
}

fn unknown(comptime field: []const u8) b.Unknown(Obj) {
    return .{
        .QueryInterface = struct {
            fn f(this: *Obj, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
                return from(field, this).query(iid, out);
            }
        }.f,
        .AddRef = struct {
            fn f(this: *Obj) callconv(.winapi) u32 {
                return from(field, this).addRef();
            }
        }.f,
        .Release = struct {
            fn f(this: *Obj) callconv(.winapi) u32 {
                return from(field, this).release();
            }
        }.f,
    };
}

fn boolOut(out: *BOOL, v: bool) HRESULT {
    out.* = @intFromBool(v);
    return base.S_OK;
}

const simple_vtbl: b.SimpleVtbl(Obj) = .{
    .unk = unknown("simple"),
    .get_ProviderOptions = struct {
        fn f(_: *Obj, out: *i32) callconv(.winapi) HRESULT {
            out.* = b.ProviderOptions_ServerSideProvider | b.ProviderOptions_UseComThreading;
            return base.S_OK;
        }
    }.f,
    .GetPatternProvider = struct {
        fn f(this: *Obj, id: i32, out: *?*anyopaque) callconv(.winapi) HRESULT {
            const p = from("simple", this);
            out.* = null;
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            if (!has(p, l.info, id)) return base.S_OK;
            const slot: *anyopaque = switch (id) {
                b.pattern.invoke => @ptrCast(&p.invoke),
                b.pattern.toggle => @ptrCast(&p.toggle),
                b.pattern.value => @ptrCast(&p.value),
                b.pattern.range_value => @ptrCast(&p.range),
                b.pattern.selection => @ptrCast(&p.selection),
                b.pattern.selection_item => @ptrCast(&p.sel_item),
                b.pattern.expand_collapse => @ptrCast(&p.expand),
                b.pattern.grid => @ptrCast(&p.grid),
                b.pattern.grid_item => @ptrCast(&p.grid_item),
                b.pattern.table => @ptrCast(&p.table),
                b.pattern.table_item => @ptrCast(&p.table_item),
                b.pattern.scroll_item => @ptrCast(&p.scroll_item),
                else => return base.S_OK,
            };
            _ = p.addRef();
            out.* = slot;
            return base.S_OK;
        }
    }.f,
    .GetPropertyValue = struct {
        fn f(this: *Obj, id: i32, out: *VARIANT) callconv(.winapi) HRESULT {
            const p = from("simple", this);
            out.* = .{};
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            out.* = propertyValue(p, l.info, id);
            return base.S_OK;
        }
    }.f,
    .get_HostRawElementProvider = struct {
        fn f(this: *Obj, out: *?*anyopaque) callconv(.winapi) HRESULT {
            const p = from("simple", this);
            out.* = null;
            if (!p.is_root) return base.S_OK;
            const win = p.host.window orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            const hwnd = win.hwnd orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            return b.UiaHostProviderFromHwnd(hwnd, out);
        }
    }.f,
};

const fragment_vtbl: b.FragmentVtbl(Obj) = .{
    .unk = unknown("fragment"),
    .Navigate = struct {
        fn f(this: *Obj, dir: b.NavigateDirection, out: *?*anyopaque) callconv(.winapi) HRESULT {
            const p = from("fragment", this);
            out.* = null;
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            // The root's parent and siblings belong to the HWND host.
            if (p.is_root and dir != .first_child and dir != .last_child) return base.S_OK;
            const d: a11y.Dir = switch (dir) {
                .parent => .parent,
                .next_sibling => .next,
                .previous_sibling => .prev,
                .first_child => .first_child,
                .last_child => .last_child,
            };
            out.* = p.other(l.tree.navigate(p.node, d), "fragment");
            return base.S_OK;
        }
    }.f,
    .GetRuntimeId = struct {
        fn f(this: *Obj, out: *?*b.SAFEARRAY) callconv(.winapi) HRESULT {
            const p = from("fragment", this);
            out.* = null;
            if (p.is_root) return base.S_OK;
            _ = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            const id = runtimeId(p.node);
            const sa = b.SafeArrayCreateVector(b.VT_I4, 0, id.len) orelse return b.E_OUTOFMEMORY;
            for (id, 0..) |v, i| {
                const idx: i32 = @intCast(i);
                _ = b.SafeArrayPutElement(sa, &idx, &v);
            }
            out.* = sa;
            return base.S_OK;
        }
    }.f,
    .get_BoundingRectangle = struct {
        fn f(this: *Obj, out: *b.UiaRect) callconv(.winapi) HRESULT {
            const p = from("fragment", this);
            out.* = .{ .left = 0, .top = 0, .width = 0, .height = 0 };
            if (p.is_root) return base.S_OK;
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            if (l.tree.bounds(p.node)) |r| out.* = Provider.toScreen(l.win, r);
            return base.S_OK;
        }
    }.f,
    .GetEmbeddedFragmentRoots = struct {
        fn f(_: *Obj, out: *?*b.SAFEARRAY) callconv(.winapi) HRESULT {
            out.* = null;
            return base.S_OK;
        }
    }.f,
    .SetFocus = struct {
        fn f(this: *Obj) callconv(.winapi) HRESULT {
            return from("fragment", this).act(.focus);
        }
    }.f,
    .get_FragmentRoot = struct {
        fn f(this: *Obj, out: *?*anyopaque) callconv(.winapi) HRESULT {
            const p = from("fragment", this);
            out.* = null;
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            out.* = p.other(l.tree.root(), "froot");
            return base.S_OK;
        }
    }.f,
};

const froot_vtbl: b.FragmentRootVtbl(Obj) = .{
    .unk = unknown("froot"),
    .ElementProviderFromPoint = struct {
        fn f(this: *Obj, x: f64, y: f64, out: *?*anyopaque) callconv(.winapi) HRESULT {
            const p = from("froot", this);
            out.* = null;
            const l = p.host.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            var pt: u.POINT = .{ .x = @intFromFloat(@floor(x)), .y = @intFromFloat(@floor(y)) };
            if (l.win.hwnd) |hwnd| _ = u.ScreenToClient(hwnd, &pt);
            const s = l.win.scale();
            const local: Point = .{ .x = @as(f32, @floatFromInt(pt.x)) / s, .y = @as(f32, @floatFromInt(pt.y)) / s };
            out.* = p.other(l.tree.hit(local), "fragment");
            return base.S_OK;
        }
    }.f,
    .GetFocus = struct {
        fn f(this: *Obj, out: *?*anyopaque) callconv(.winapi) HRESULT {
            const p = from("froot", this);
            out.* = null;
            const l = p.host.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            const n = l.tree.focus() orelse return base.S_OK;
            if (l.tree.root()) |r| if (r.eql(n)) return base.S_OK;
            out.* = p.other(n, "fragment");
            return base.S_OK;
        }
    }.f,
};

const invoke_vtbl: b.InvokeVtbl(Obj) = .{
    .unk = unknown("invoke"),
    .Invoke = struct {
        fn f(this: *Obj) callconv(.winapi) HRESULT {
            return from("invoke", this).act(.invoke);
        }
    }.f,
};

const toggle_vtbl: b.ToggleVtbl(Obj) = .{
    .unk = unknown("toggle"),
    .Toggle = struct {
        fn f(this: *Obj) callconv(.winapi) HRESULT {
            return from("toggle", this).act(.toggle);
        }
    }.f,
    .get_ToggleState = struct {
        fn f(this: *Obj, out: *i32) callconv(.winapi) HRESULT {
            const l = from("toggle", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            out.* = toggleState(l.info.toggle);
            return base.S_OK;
        }
    }.f,
};

const value_vtbl: b.ValueVtbl(Obj) = .{
    .unk = unknown("value"),
    .SetValue = struct {
        fn f(this: *Obj, w: ?base.WSTR) callconv(.winapi) HRESULT {
            const p = from("value", this);
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            if (l.info.read_only) return b.UIA_E_INVALIDOPERATION;
            const s = base.narrow(gpa, if (w) |ws| std.mem.span(ws) else &.{}) catch return b.E_OUTOFMEMORY;
            defer gpa.free(s);
            return p.act(.{ .set_value = s });
        }
    }.f,
    .get_Value = struct {
        fn f(this: *Obj, out: *?b.BSTR) callconv(.winapi) HRESULT {
            out.* = null;
            const l = from("value", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            out.* = bstr(l.info.value orelse "") orelse b.SysAllocStringLen(null, 0);
            return base.S_OK;
        }
    }.f,
    .get_IsReadOnly = struct {
        fn f(this: *Obj, out: *BOOL) callconv(.winapi) HRESULT {
            const l = from("value", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            return boolOut(out, l.info.read_only);
        }
    }.f,
};

fn rangeGetter(comptime field: []const u8) *const fn (*Obj, *f64) callconv(.winapi) HRESULT {
    return struct {
        fn f(this: *Obj, out: *f64) callconv(.winapi) HRESULT {
            const l = from("range", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            const r = l.info.range orelse return b.UIA_E_INVALIDOPERATION;
            out.* = @field(r, field);
            return base.S_OK;
        }
    }.f;
}

const range_vtbl: b.RangeValueVtbl(Obj) = .{
    .unk = unknown("range"),
    .SetValue = struct {
        fn f(this: *Obj, v: f64) callconv(.winapi) HRESULT {
            const p = from("range", this);
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            const r = l.info.range orelse return b.UIA_E_INVALIDOPERATION;
            if (r.read_only) return b.UIA_E_INVALIDOPERATION;
            if (!(v >= r.min and v <= r.max)) return b.E_INVALIDARG;
            return p.act(.{ .set_range = v });
        }
    }.f,
    .get_Value = rangeGetter("value"),
    .get_IsReadOnly = struct {
        fn f(this: *Obj, out: *BOOL) callconv(.winapi) HRESULT {
            const l = from("range", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            return boolOut(out, if (l.info.range) |r| r.read_only else true);
        }
    }.f,
    .get_Maximum = rangeGetter("max"),
    .get_Minimum = rangeGetter("min"),
    .get_LargeChange = rangeGetter("large_step"),
    .get_SmallChange = rangeGetter("small_step"),
};

const selection_vtbl: b.SelectionVtbl(Obj) = .{
    .unk = unknown("selection"),
    .GetSelection = struct {
        fn f(this: *Obj, out: *?*b.SAFEARRAY) callconv(.winapi) HRESULT {
            const p = from("selection", this);
            out.* = null;
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            var buf: [256]Node = undefined;
            const n = l.tree.selection(p.node, &buf);
            return p.nodeArray(buf[0..@min(n, buf.len)], out);
        }
    }.f,
    .get_CanSelectMultiple = struct {
        fn f(this: *Obj, out: *BOOL) callconv(.winapi) HRESULT {
            const l = from("selection", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            return boolOut(out, l.info.multiple);
        }
    }.f,
    .get_IsSelectionRequired = struct {
        fn f(_: *Obj, out: *BOOL) callconv(.winapi) HRESULT {
            return boolOut(out, false);
        }
    }.f,
};

const sel_item_vtbl: b.SelectionItemVtbl(Obj) = .{
    .unk = unknown("sel_item"),
    .Select = struct {
        fn f(this: *Obj) callconv(.winapi) HRESULT {
            return from("sel_item", this).act(.select);
        }
    }.f,
    .AddToSelection = struct {
        fn f(this: *Obj) callconv(.winapi) HRESULT {
            return from("sel_item", this).act(.add_to_selection);
        }
    }.f,
    .RemoveFromSelection = struct {
        fn f(this: *Obj) callconv(.winapi) HRESULT {
            return from("sel_item", this).act(.remove_from_selection);
        }
    }.f,
    .get_IsSelected = struct {
        fn f(this: *Obj, out: *BOOL) callconv(.winapi) HRESULT {
            const l = from("sel_item", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            return boolOut(out, l.info.selected);
        }
    }.f,
    .get_SelectionContainer = struct {
        fn f(this: *Obj, out: *?*anyopaque) callconv(.winapi) HRESULT {
            const p = from("sel_item", this);
            out.* = null;
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            out.* = p.other(l.tree.container(p.node), "simple");
            return base.S_OK;
        }
    }.f,
};

const expand_vtbl: b.ExpandCollapseVtbl(Obj) = .{
    .unk = unknown("expand"),
    .Expand = struct {
        fn f(this: *Obj) callconv(.winapi) HRESULT {
            return from("expand", this).act(.expand);
        }
    }.f,
    .Collapse = struct {
        fn f(this: *Obj) callconv(.winapi) HRESULT {
            return from("expand", this).act(.collapse);
        }
    }.f,
    .get_ExpandCollapseState = struct {
        fn f(this: *Obj, out: *i32) callconv(.winapi) HRESULT {
            const l = from("expand", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            out.* = expandState(l.info.expand);
            return base.S_OK;
        }
    }.f,
};

const grid_vtbl: b.GridVtbl(Obj) = .{
    .unk = unknown("grid"),
    .GetItem = struct {
        fn f(this: *Obj, row: i32, col: i32, out: *?*anyopaque) callconv(.winapi) HRESULT {
            const p = from("grid", this);
            out.* = null;
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            const g = l.info.grid orelse return b.UIA_E_INVALIDOPERATION;
            if (row < 0 or col < 0 or row >= g.rows or col >= g.cols) return b.E_INVALIDARG;
            out.* = p.other(l.tree.cell(p.node, @intCast(row), @intCast(col)), "simple");
            return base.S_OK;
        }
    }.f,
    .get_RowCount = struct {
        fn f(this: *Obj, out: *i32) callconv(.winapi) HRESULT {
            const l = from("grid", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            out.* = if (l.info.grid) |g| @intCast(@min(g.rows, std.math.maxInt(i32))) else 0;
            return base.S_OK;
        }
    }.f,
    .get_ColumnCount = struct {
        fn f(this: *Obj, out: *i32) callconv(.winapi) HRESULT {
            const l = from("grid", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            out.* = if (l.info.grid) |g| @intCast(@min(g.cols, std.math.maxInt(i32))) else 0;
            return base.S_OK;
        }
    }.f,
};

fn cellGetter(comptime field: []const u8) *const fn (*Obj, *i32) callconv(.winapi) HRESULT {
    return struct {
        fn f(this: *Obj, out: *i32) callconv(.winapi) HRESULT {
            const l = from("grid_item", this).live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            const c = l.info.cell orelse return b.UIA_E_INVALIDOPERATION;
            out.* = @intCast(@min(@field(c, field), std.math.maxInt(i32)));
            return base.S_OK;
        }
    }.f;
}

fn one(_: *Obj, out: *i32) callconv(.winapi) HRESULT {
    out.* = 1;
    return base.S_OK;
}

const grid_item_vtbl: b.GridItemVtbl(Obj) = .{
    .unk = unknown("grid_item"),
    .get_Row = cellGetter("row"),
    .get_Column = cellGetter("col"),
    .get_RowSpan = one,
    .get_ColumnSpan = one,
    .get_ContainingGrid = struct {
        fn f(this: *Obj, out: *?*anyopaque) callconv(.winapi) HRESULT {
            const p = from("grid_item", this);
            out.* = null;
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            out.* = p.other(l.tree.container(p.node), "simple");
            return base.S_OK;
        }
    }.f,
};

fn noArray(_: *Obj, out: *?*b.SAFEARRAY) callconv(.winapi) HRESULT {
    out.* = null;
    return base.S_OK;
}

const table_vtbl: b.TableVtbl(Obj) = .{
    .unk = unknown("table"),
    .GetRowHeaders = noArray,
    .GetColumnHeaders = struct {
        fn f(this: *Obj, out: *?*b.SAFEARRAY) callconv(.winapi) HRESULT {
            const p = from("table", this);
            out.* = null;
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            const g = l.info.grid orelse return b.UIA_E_INVALIDOPERATION;
            var buf: [256]Node = undefined;
            var n: usize = 0;
            for (0..@min(g.cols, buf.len)) |c| {
                if (l.tree.columnHeader(p.node, c)) |h| {
                    buf[n] = h;
                    n += 1;
                }
            }
            return p.nodeArray(buf[0..n], out);
        }
    }.f,
    .get_RowOrColumnMajor = struct {
        fn f(_: *Obj, out: *i32) callconv(.winapi) HRESULT {
            out.* = b.RowOrColumnMajor_RowMajor;
            return base.S_OK;
        }
    }.f,
};

const table_item_vtbl: b.TableItemVtbl(Obj) = .{
    .unk = unknown("table_item"),
    .GetRowHeaderItems = noArray,
    .GetColumnHeaderItems = struct {
        fn f(this: *Obj, out: *?*b.SAFEARRAY) callconv(.winapi) HRESULT {
            const p = from("table_item", this);
            out.* = null;
            const l = p.live() orelse return b.UIA_E_ELEMENTNOTAVAILABLE;
            const c = l.info.cell orelse return b.UIA_E_INVALIDOPERATION;
            const g = l.tree.container(p.node) orelse return base.S_OK;
            const h = l.tree.columnHeader(g, c.col) orelse return base.S_OK;
            return p.nodeArray(&.{h}, out);
        }
    }.f,
};

const scroll_item_vtbl: b.ScrollItemVtbl(Obj) = .{
    .unk = unknown("scroll_item"),
    .ScrollIntoView = struct {
        fn f(this: *Obj) callconv(.winapi) HRESULT {
            return from("scroll_item", this).act(.scroll_into_view);
        }
    }.f,
};

/// The root hears when clients start and stop listening; UIA wants to tell someone.
const advise_vtbl: b.AdviseEventsVtbl(Obj) = .{
    .unk = unknown("advise"),
    .AdviseEventAdded = struct {
        fn f(_: *Obj, _: i32, _: ?*b.SAFEARRAY) callconv(.winapi) HRESULT {
            return base.S_OK;
        }
    }.f,
    .AdviseEventRemoved = struct {
        fn f(_: *Obj, _: i32, _: ?*b.SAFEARRAY) callconv(.winapi) HRESULT {
            return base.S_OK;
        }
    }.f,
};
