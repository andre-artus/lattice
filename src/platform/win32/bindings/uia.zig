//! UI Automation provider interfaces (UIAutomationCore.h), the ids they use, and the
//! OLE automation types (VARIANT, BSTR, SAFEARRAY) they pass around. lattice implements
//! these interfaces rather than calling them, so every vtable is complete.

const base = @import("base.zig");
const u = @import("user32.zig");

const GUID = base.GUID;
const HRESULT = base.HRESULT;
const BOOL = base.BOOL;
const Self = base.Self;
const WSTR = base.WSTR;

pub const BSTR = [*:0]u16;
pub const SAFEARRAY = opaque {};

// ---------------------------------------------------------------- VARIANT

pub const VT_EMPTY: u16 = 0;
pub const VT_I4: u16 = 3;
pub const VT_R8: u16 = 5;
pub const VT_BSTR: u16 = 8;
pub const VT_BOOL: u16 = 11;
pub const VT_UNKNOWN: u16 = 13;
pub const VT_ARRAY: u16 = 0x2000;
pub const VARIANT_TRUE: i16 = -1;
pub const VARIANT_FALSE: i16 = 0;

/// 24 bytes on 64-bit Windows: the type, three reserved words, and a 16-byte union.
pub const VARIANT = extern struct {
    vt: u16 = VT_EMPTY,
    r1: u16 = 0,
    r2: u16 = 0,
    r3: u16 = 0,
    data: extern union {
        lVal: i32,
        boolVal: i16,
        dblVal: f64,
        bstrVal: ?BSTR,
        punkVal: ?*anyopaque,
        parray: ?*SAFEARRAY,
        record: [2]usize,
    } = .{ .record = .{ 0, 0 } },

    pub fn int(v: i32) VARIANT {
        return .{ .vt = VT_I4, .data = .{ .lVal = v } };
    }
    pub fn boolean(v: bool) VARIANT {
        return .{ .vt = VT_BOOL, .data = .{ .boolVal = if (v) VARIANT_TRUE else VARIANT_FALSE } };
    }
    pub fn double(v: f64) VARIANT {
        return .{ .vt = VT_R8, .data = .{ .dblVal = v } };
    }
    /// Takes ownership of `s` (null: empty).
    pub fn bstr(s: ?BSTR) VARIANT {
        return if (s) |p| .{ .vt = VT_BSTR, .data = .{ .bstrVal = p } } else .{};
    }
};

pub extern "oleaut32" fn SysAllocStringLen(?[*]const u16, len: u32) callconv(.winapi) ?BSTR;
pub extern "oleaut32" fn SysFreeString(?BSTR) callconv(.winapi) void;
pub extern "oleaut32" fn SafeArrayCreateVector(vt: u16, lbound: i32, count: u32) callconv(.winapi) ?*SAFEARRAY;
pub extern "oleaut32" fn SafeArrayPutElement(*SAFEARRAY, index: *const i32, value: *const anyopaque) callconv(.winapi) HRESULT;
pub extern "oleaut32" fn SafeArrayDestroy(*SAFEARRAY) callconv(.winapi) HRESULT;
pub extern "oleaut32" fn VariantClear(*VARIANT) callconv(.winapi) HRESULT;

// ---------------------------------------------------------------- UIA core API

pub const UiaRect = extern struct { left: f64, top: f64, width: f64, height: f64 };

pub const UiaAppendRuntimeId = 3;
pub const UiaRootObjectId: i32 = -25;
pub const UIA_E_ELEMENTNOTENABLED = base.hresult(0x80040200);
pub const UIA_E_ELEMENTNOTAVAILABLE = base.hresult(0x80040201);
pub const UIA_E_INVALIDOPERATION = base.hresult(0x80131509);
pub const E_INVALIDARG = base.hresult(0x80070057);
pub const E_OUTOFMEMORY = base.hresult(0x8007000E);
pub const E_POINTER = base.hresult(0x80004003);

// 0x1 is ProviderOptions_ClientSideProvider: with it UIA still answers tree and
// pattern calls, but never routes raised events to IUIAutomation handlers.
pub const ProviderOptions_ServerSideProvider = 0x2;
pub const ProviderOptions_UseComThreading = 0x20;

pub const NavigateDirection = enum(i32) { parent = 0, next_sibling = 1, previous_sibling = 2, first_child = 3, last_child = 4 };
pub const StructureChange_ChildrenInvalidated: i32 = 2;
pub const ToggleState_Off: i32 = 0;
pub const ToggleState_On: i32 = 1;
pub const ToggleState_Indeterminate: i32 = 2;
pub const ExpandCollapseState_Collapsed: i32 = 0;
pub const ExpandCollapseState_Expanded: i32 = 1;
pub const ExpandCollapseState_PartiallyExpanded: i32 = 2;
pub const ExpandCollapseState_LeafNode: i32 = 3;
pub const RowOrColumnMajor_RowMajor: i32 = 0;

pub extern "uiautomationcore" fn UiaReturnRawElementProvider(u.HWND, u.WPARAM, u.LPARAM, ?*anyopaque) callconv(.winapi) u.LRESULT;
pub extern "uiautomationcore" fn UiaHostProviderFromHwnd(u.HWND, *?*anyopaque) callconv(.winapi) HRESULT;
pub extern "uiautomationcore" fn UiaRaiseAutomationEvent(*anyopaque, id: i32) callconv(.winapi) HRESULT;
pub extern "uiautomationcore" fn UiaRaiseAutomationPropertyChangedEvent(*anyopaque, id: i32, old: VARIANT, new: VARIANT) callconv(.winapi) HRESULT;
pub extern "uiautomationcore" fn UiaRaiseStructureChangedEvent(*anyopaque, change: i32, runtime_id: ?[*]i32, len: i32) callconv(.winapi) HRESULT;
pub extern "uiautomationcore" fn UiaClientsAreListening() callconv(.winapi) BOOL;
pub extern "uiautomationcore" fn UiaDisconnectProvider(*anyopaque) callconv(.winapi) HRESULT;

// ---------------------------------------------------------------- ids

pub const pattern = struct {
    pub const invoke = 10000;
    pub const selection = 10001;
    pub const value = 10002;
    pub const range_value = 10003;
    pub const expand_collapse = 10005;
    pub const grid = 10006;
    pub const grid_item = 10007;
    pub const selection_item = 10010;
    pub const table = 10012;
    pub const table_item = 10013;
    pub const toggle = 10015;
    pub const scroll_item = 10017;
};

pub const event = struct {
    pub const structure_changed = 20002;
    pub const menu_opened = 20003;
    pub const focus_changed = 20005;
    pub const menu_closed = 20007;
    pub const element_selected = 20012;
};

pub const prop = struct {
    pub const runtime_id = 30000;
    pub const bounding_rectangle = 30001;
    pub const process_id = 30002;
    pub const control_type = 30003;
    pub const localized_control_type = 30004;
    pub const name = 30005;
    pub const access_key = 30007;
    pub const has_keyboard_focus = 30008;
    pub const is_keyboard_focusable = 30009;
    pub const is_enabled = 30010;
    pub const automation_id = 30011;
    pub const class_name = 30012;
    pub const is_control_element = 30016;
    pub const is_content_element = 30017;
    pub const is_password = 30019;
    pub const native_window_handle = 30020;
    pub const is_offscreen = 30022;
    pub const framework_id = 30024;
    pub const value_value = 30045;
    pub const value_is_read_only = 30046;
    pub const range_value_value = 30047;
    pub const range_value_is_read_only = 30048;
    pub const expand_collapse_state = 30070;
    pub const selection_item_is_selected = 30079;
    pub const toggle_state = 30086;
    pub const position_in_set = 30152;
    pub const size_of_set = 30153;
    pub const level = 30154;
};

pub const control = struct {
    pub const button = 50000;
    pub const calendar = 50001;
    pub const check_box = 50002;
    pub const combo_box = 50003;
    pub const edit = 50004;
    pub const list_item = 50007;
    pub const list = 50008;
    pub const menu = 50009;
    pub const menu_bar = 50010;
    pub const menu_item = 50011;
    pub const progress_bar = 50012;
    pub const radio_button = 50013;
    pub const scroll_bar = 50014;
    pub const slider = 50015;
    pub const spinner = 50016;
    pub const status_bar = 50017;
    pub const tab = 50018;
    pub const tab_item = 50019;
    pub const text = 50020;
    pub const tool_bar = 50021;
    pub const tool_tip = 50022;
    pub const tree = 50023;
    pub const tree_item = 50024;
    pub const custom = 50025;
    pub const group = 50026;
    pub const data_grid = 50028;
    pub const data_item = 50029;
    pub const window = 50032;
    pub const pane = 50033;
    pub const header = 50034;
    pub const header_item = 50035;
    pub const separator = 50038;
    pub const image = 50006;
};

// ---------------------------------------------------------------- interfaces

/// The IUnknown slots that start every vtable.
pub fn Unknown(comptime T: type) type {
    return extern struct {
        QueryInterface: *const fn (*T, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: *const fn (*T) callconv(.winapi) u32,
        Release: *const fn (*T) callconv(.winapi) u32,
    };
}

pub const IID_IRawElementProviderSimple = GUID.parse("d6dd68d1-86fd-4332-8666-9abedea2d24c");
pub const IID_IRawElementProviderFragment = GUID.parse("f7063da8-8359-439c-9297-bbc5299a7d87");
pub const IID_IRawElementProviderFragmentRoot = GUID.parse("620ce2a5-ab8f-40a9-86cb-de3c75599b58");
pub const IID_IInvokeProvider = GUID.parse("54fcb24b-e18e-47a2-b4d3-eccbe77599a2");
pub const IID_IToggleProvider = GUID.parse("56d00bd0-c4f4-433c-a836-1a52a57e0892");
pub const IID_IValueProvider = GUID.parse("c7935180-6fb3-4201-b174-7df73adbf64a");
pub const IID_IRangeValueProvider = GUID.parse("36dc7aef-33e6-4691-afe1-2be7274b3d33");
pub const IID_ISelectionProvider = GUID.parse("fb8b03af-3bdf-48d4-bd36-1a65793be168");
pub const IID_ISelectionItemProvider = GUID.parse("2acad808-b2d4-452d-a407-91ff1ad167b2");
pub const IID_IExpandCollapseProvider = GUID.parse("d847d3a5-cab0-4a98-8c32-ecb45c59ad24");
pub const IID_IGridProvider = GUID.parse("b17d6187-0907-464b-a168-0ef17a1572b1");
pub const IID_IGridItemProvider = GUID.parse("d02541f1-fb81-4d64-ae32-f520f8a6dbd1");
pub const IID_ITableProvider = GUID.parse("9c860395-97b3-490a-b52a-858cc22af166");
pub const IID_ITableItemProvider = GUID.parse("b9734fa6-771f-4d78-9c90-2517999349cd");
pub const IID_IScrollItemProvider = GUID.parse("2360c714-4bf1-4b26-ba65-9b21316127eb");
pub const IID_IRawElementProviderAdviseEvents = GUID.parse("a407b27b-0f6d-4427-9292-473c7bf93258");

/// Each interface below is laid out as its vtable over an implementing type `T` (a pointer
/// to the interface's slot in the object); `T` recovers the object.
pub fn SimpleVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        get_ProviderOptions: *const fn (*T, *i32) callconv(.winapi) HRESULT,
        GetPatternProvider: *const fn (*T, i32, *?*anyopaque) callconv(.winapi) HRESULT,
        GetPropertyValue: *const fn (*T, i32, *VARIANT) callconv(.winapi) HRESULT,
        get_HostRawElementProvider: *const fn (*T, *?*anyopaque) callconv(.winapi) HRESULT,
    };
}

pub fn FragmentVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        Navigate: *const fn (*T, NavigateDirection, *?*anyopaque) callconv(.winapi) HRESULT,
        GetRuntimeId: *const fn (*T, *?*SAFEARRAY) callconv(.winapi) HRESULT,
        get_BoundingRectangle: *const fn (*T, *UiaRect) callconv(.winapi) HRESULT,
        GetEmbeddedFragmentRoots: *const fn (*T, *?*SAFEARRAY) callconv(.winapi) HRESULT,
        SetFocus: *const fn (*T) callconv(.winapi) HRESULT,
        get_FragmentRoot: *const fn (*T, *?*anyopaque) callconv(.winapi) HRESULT,
    };
}

pub fn FragmentRootVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        ElementProviderFromPoint: *const fn (*T, f64, f64, *?*anyopaque) callconv(.winapi) HRESULT,
        GetFocus: *const fn (*T, *?*anyopaque) callconv(.winapi) HRESULT,
    };
}

pub fn InvokeVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        Invoke: *const fn (*T) callconv(.winapi) HRESULT,
    };
}

pub fn ToggleVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        Toggle: *const fn (*T) callconv(.winapi) HRESULT,
        get_ToggleState: *const fn (*T, *i32) callconv(.winapi) HRESULT,
    };
}

pub fn ValueVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        SetValue: *const fn (*T, ?WSTR) callconv(.winapi) HRESULT,
        get_Value: *const fn (*T, *?BSTR) callconv(.winapi) HRESULT,
        get_IsReadOnly: *const fn (*T, *BOOL) callconv(.winapi) HRESULT,
    };
}

pub fn RangeValueVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        SetValue: *const fn (*T, f64) callconv(.winapi) HRESULT,
        get_Value: *const fn (*T, *f64) callconv(.winapi) HRESULT,
        get_IsReadOnly: *const fn (*T, *BOOL) callconv(.winapi) HRESULT,
        get_Maximum: *const fn (*T, *f64) callconv(.winapi) HRESULT,
        get_Minimum: *const fn (*T, *f64) callconv(.winapi) HRESULT,
        get_LargeChange: *const fn (*T, *f64) callconv(.winapi) HRESULT,
        get_SmallChange: *const fn (*T, *f64) callconv(.winapi) HRESULT,
    };
}

pub fn SelectionVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        GetSelection: *const fn (*T, *?*SAFEARRAY) callconv(.winapi) HRESULT,
        get_CanSelectMultiple: *const fn (*T, *BOOL) callconv(.winapi) HRESULT,
        get_IsSelectionRequired: *const fn (*T, *BOOL) callconv(.winapi) HRESULT,
    };
}

pub fn SelectionItemVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        Select: *const fn (*T) callconv(.winapi) HRESULT,
        AddToSelection: *const fn (*T) callconv(.winapi) HRESULT,
        RemoveFromSelection: *const fn (*T) callconv(.winapi) HRESULT,
        get_IsSelected: *const fn (*T, *BOOL) callconv(.winapi) HRESULT,
        get_SelectionContainer: *const fn (*T, *?*anyopaque) callconv(.winapi) HRESULT,
    };
}

pub fn ExpandCollapseVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        Expand: *const fn (*T) callconv(.winapi) HRESULT,
        Collapse: *const fn (*T) callconv(.winapi) HRESULT,
        get_ExpandCollapseState: *const fn (*T, *i32) callconv(.winapi) HRESULT,
    };
}

pub fn GridVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        GetItem: *const fn (*T, i32, i32, *?*anyopaque) callconv(.winapi) HRESULT,
        get_RowCount: *const fn (*T, *i32) callconv(.winapi) HRESULT,
        get_ColumnCount: *const fn (*T, *i32) callconv(.winapi) HRESULT,
    };
}

pub fn GridItemVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        get_Row: *const fn (*T, *i32) callconv(.winapi) HRESULT,
        get_Column: *const fn (*T, *i32) callconv(.winapi) HRESULT,
        get_RowSpan: *const fn (*T, *i32) callconv(.winapi) HRESULT,
        get_ColumnSpan: *const fn (*T, *i32) callconv(.winapi) HRESULT,
        get_ContainingGrid: *const fn (*T, *?*anyopaque) callconv(.winapi) HRESULT,
    };
}

pub fn TableVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        GetRowHeaders: *const fn (*T, *?*SAFEARRAY) callconv(.winapi) HRESULT,
        GetColumnHeaders: *const fn (*T, *?*SAFEARRAY) callconv(.winapi) HRESULT,
        get_RowOrColumnMajor: *const fn (*T, *i32) callconv(.winapi) HRESULT,
    };
}

pub fn TableItemVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        GetRowHeaderItems: *const fn (*T, *?*SAFEARRAY) callconv(.winapi) HRESULT,
        GetColumnHeaderItems: *const fn (*T, *?*SAFEARRAY) callconv(.winapi) HRESULT,
    };
}

pub fn ScrollItemVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        ScrollIntoView: *const fn (*T) callconv(.winapi) HRESULT,
    };
}

pub fn AdviseEventsVtbl(comptime T: type) type {
    return extern struct {
        unk: Unknown(T),
        AdviseEventAdded: *const fn (*T, event: i32, props: ?*SAFEARRAY) callconv(.winapi) HRESULT,
        AdviseEventRemoved: *const fn (*T, event: i32, props: ?*SAFEARRAY) callconv(.winapi) HRESULT,
    };
}

pub const WM_GETOBJECT = 0x003D;
