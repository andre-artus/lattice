//! Shell common dialogs (shobjidl.h): IFileOpenDialog, IFileSaveDialog, IShellItem.

const base = @import("base.zig");
const GUID = base.GUID;
const HRESULT = base.HRESULT;
const WSTR = base.WSTR;
const Pad = base.Pad;
const Self = base.Self;
const IUnknownVtbl = base.IUnknownVtbl;

pub const CLSID_FileOpenDialog = GUID.parse("DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7");
pub const CLSID_FileSaveDialog = GUID.parse("C0B4E2F3-BA21-4773-8DBA-335EC946EB8B");
pub const IID_IFileOpenDialog = GUID.parse("D57C7288-D4AD-4768-BE02-9D969532D960");
pub const IID_IFileSaveDialog = GUID.parse("84BCCD23-5FDE-4CDB-AEA4-AF64B83D78AB");

pub const FOS_OVERWRITEPROMPT = 0x2;
pub const FOS_PICKFOLDERS = 0x20;
pub const FOS_FORCEFILESYSTEM = 0x40;
pub const FOS_ALLOWMULTISELECT = 0x200;
pub const FOS_PATHMUSTEXIST = 0x800;
pub const FOS_FILEMUSTEXIST = 0x1000;
pub const SIGDN_FILESYSPATH: u32 = 0x80058000;
/// HRESULT_FROM_WIN32(ERROR_CANCELLED): the user closed the dialog.
pub const E_CANCELLED = base.hresult(0x800704C7);

pub const FilterSpec = extern struct { name: WSTR, spec: WSTR };

pub extern "ole32" fn CoCreateInstance(clsid: *const GUID, outer: ?*anyopaque, ctx: u32, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;
pub const CLSCTX_INPROC_SERVER = 0x1;

// Files dropped from Explorer (WM_DROPFILES).
pub const HDROP = *opaque {};
pub const DropPoint = extern struct { x: i32 = 0, y: i32 = 0 };
pub extern "shell32" fn DragAcceptFiles(hwnd: *anyopaque, accept: base.BOOL) callconv(.winapi) void;
pub extern "shell32" fn DragQueryFileW(drop: HDROP, index: u32, file: ?[*]u16, cch: u32) callconv(.winapi) u32;
pub extern "shell32" fn DragQueryPoint(drop: HDROP, pt: *DropPoint) callconv(.winapi) base.BOOL;
pub extern "shell32" fn DragFinish(drop: HDROP) callconv(.winapi) void;

/// IFileDialog, plus IFileOpenDialog's GetResults (slot 27, open dialogs only).
pub const FileDialog = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        Show: *const fn (Self, ?*anyopaque) callconv(.winapi) HRESULT, // 3 (IModalWindow)
        SetFileTypes: *const fn (Self, u32, [*]const FilterSpec) callconv(.winapi) HRESULT, // 4
        _p5: [4]Pad, // 5 SetFileTypeIndex, 6 GetFileTypeIndex, 7 Advise, 8 Unadvise
        SetOptions: *const fn (Self, u32) callconv(.winapi) HRESULT, // 9
        GetOptions: *const fn (Self, *u32) callconv(.winapi) HRESULT, // 10
        _p11: [4]Pad, // 11 SetDefaultFolder, 12 SetFolder, 13 GetFolder, 14 GetCurrentSelection
        SetFileName: *const fn (Self, WSTR) callconv(.winapi) HRESULT, // 15
        _p16: Pad, // 16 GetFileName
        SetTitle: *const fn (Self, WSTR) callconv(.winapi) HRESULT, // 17
        _p18: [2]Pad, // 18 SetOkButtonLabel, 19 SetFileNameLabel
        GetResult: *const fn (Self, *?*ShellItem) callconv(.winapi) HRESULT, // 20
        _p21: Pad, // 21 AddPlace
        SetDefaultExtension: *const fn (Self, WSTR) callconv(.winapi) HRESULT, // 22
        _p23: [4]Pad, // 23 Close, 24 SetClientGuid, 25 ClearClientData, 26 SetFilter
        GetResults: *const fn (Self, *?*ShellItemArray) callconv(.winapi) HRESULT, // 27 (IFileOpenDialog)
    },

    pub fn create(open: bool) !*FileDialog {
        var out: ?*anyopaque = null;
        const hr = CoCreateInstance(
            if (open) &CLSID_FileOpenDialog else &CLSID_FileSaveDialog,
            null,
            CLSCTX_INPROC_SERVER,
            if (open) &IID_IFileOpenDialog else &IID_IFileSaveDialog,
            &out,
        );
        if (!base.succeeded(hr)) return error.FileDialogFailed;
        return @ptrCast(@alignCast(out.?));
    }
    pub fn show(self: *FileDialog, owner: ?*anyopaque) HRESULT {
        return self.vtbl.Show(self, owner);
    }
    pub fn setFileTypes(self: *FileDialog, specs: []const FilterSpec) void {
        if (specs.len > 0) _ = self.vtbl.SetFileTypes(self, @intCast(specs.len), specs.ptr);
    }
    pub fn addOptions(self: *FileDialog, flags: u32) void {
        var o: u32 = 0;
        _ = self.vtbl.GetOptions(self, &o);
        _ = self.vtbl.SetOptions(self, o | flags);
    }
    pub fn setFileName(self: *FileDialog, s: WSTR) void {
        _ = self.vtbl.SetFileName(self, s);
    }
    pub fn setTitle(self: *FileDialog, s: WSTR) void {
        _ = self.vtbl.SetTitle(self, s);
    }
    pub fn setDefaultExtension(self: *FileDialog, s: WSTR) void {
        _ = self.vtbl.SetDefaultExtension(self, s);
    }
    pub fn result(self: *FileDialog) !*ShellItem {
        var out: ?*ShellItem = null;
        if (!base.succeeded(self.vtbl.GetResult(self, &out))) return error.FileDialogFailed;
        return out.?;
    }
    /// Open dialogs only.
    pub fn results(self: *FileDialog) !*ShellItemArray {
        var out: ?*ShellItemArray = null;
        if (!base.succeeded(self.vtbl.GetResults(self, &out))) return error.FileDialogFailed;
        return out.?;
    }
};

pub const ShellItem = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [2]Pad, // 3 BindToHandler, 4 GetParent
        GetDisplayName: *const fn (Self, u32, *?[*:0]u16) callconv(.winapi) HRESULT, // 5
    },

    /// The file system path (CoTaskMemFree it).
    pub fn path(self: *ShellItem) ![*:0]u16 {
        var out: ?[*:0]u16 = null;
        if (!base.succeeded(self.vtbl.GetDisplayName(self, SIGDN_FILESYSPATH, &out))) return error.NotAFile;
        return out.?;
    }
};

pub const ShellItemArray = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [4]Pad, // 3 BindToHandler, 4 GetPropertyStore, 5 GetPropertyDescriptionList, 6 GetAttributes
        GetCount: *const fn (Self, *u32) callconv(.winapi) HRESULT, // 7
        GetItemAt: *const fn (Self, u32, *?*ShellItem) callconv(.winapi) HRESULT, // 8
    },

    pub fn count(self: *ShellItemArray) u32 {
        var n: u32 = 0;
        _ = self.vtbl.GetCount(self, &n);
        return n;
    }
    pub fn item(self: *ShellItemArray, i: u32) !*ShellItem {
        var out: ?*ShellItem = null;
        if (!base.succeeded(self.vtbl.GetItemAt(self, i, &out))) return error.FileDialogFailed;
        return out.?;
    }
};
