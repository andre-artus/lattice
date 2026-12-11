//! What every backend must provide. Checked at compile time, so a port that misses a
//! declaration fails to build instead of failing at run time.

const std = @import("std");

const required = .{
    .{ "Platform", .{ "init", "deinit", "run", "quit", "isDarkMode", "InitOptions", "clipboardText", "setClipboardText", "caretBlinkMs", "deviceLost", "locale", "now", "messageBox", "openFiles", "saveFile", "postToUi", "runPostedTasks", "watchDirectory" } },
    .{ "DirWatch", .{"destroy"} },
    .{ "Window", .{
        "create",        "destroy",             "close",            "show",        "hide",
        "isVisible",     "invalidate",          "setTitle",         "scale",       "clientSize",
        "setCursor",     "isDark",              "Options",          "Kind",        "startTimer",
        "stopTimer",     "showPopup",           "setImeEnabled",    "setImeCaret", "finishIme",
        "setEnabled",    "isEnabled",           "activate",         "placement",   "setPlacement",
        "setAccessible", "accessibleListening", "notifyAccessible",
    } },
    .{ "Canvas", .{
        "clear",         "save",            "restore",     "translate",     "pushClip",
        "popClip",       "snap",            "pixel",       "fillRect",      "strokeRect",
        "fillRoundRect", "strokeRoundRect", "fillEllipse", "strokeEllipse", "drawLine",
        "fillPath",      "strokePath",      "drawText",    "drawImage",     "native",
    } },
    .{ "TextSystem", .{ "init", "deinit" } },
    .{ "TextLayout", .{ "init", "deinit", "size", "bounds", "baseline", "lineCount", "setMaxWidth", "hitTest", "caretRect", "selectionRects" } },
    .{ "Event", .{} },
    .{ "Handler", .{ "of", "call" } },
};

/// Fields the layers above read directly.
const required_fields = .{
    .{ "Platform", .{ "text", "io" } },
};

pub fn check(comptime Backend: type) void {
    comptime {
        for (required_fields) |entry| {
            const T = @field(Backend, entry[0]);
            for (entry[1]) |field| {
                if (!@hasField(T, field))
                    @compileError(@typeName(Backend) ++ "." ++ entry[0] ++ " is missing field `" ++ field ++ "`");
            }
        }
        for (required) |entry| {
            const type_name = entry[0];
            if (!@hasDecl(Backend, type_name))
                @compileError(@typeName(Backend) ++ " is missing `" ++ type_name ++ "`");
            const T = @field(Backend, type_name);
            for (entry[1]) |decl| {
                if (!@hasDecl(T, decl))
                    @compileError(@typeName(Backend) ++ "." ++ type_name ++ " is missing `" ++ decl ++ "`");
            }
        }
    }
}
