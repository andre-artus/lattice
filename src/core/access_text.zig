//! Captions with access keys: "&Save" displays "Save" with S as the Alt+key; "&&" is a
//! literal ampersand.

const std = @import("std");

pub const AccessText = struct {
    /// The display text (ampersands removed). Owned.
    text: []u8,
    /// The access key, lowercased ASCII, or 0.
    key: u8 = 0,
    /// Byte offset of the access key's character in `text`.
    key_index: ?usize = null,

    pub fn parse(gpa: std.mem.Allocator, src: []const u8) !AccessText {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.ensureTotalCapacity(gpa, src.len);
        var key: u8 = 0;
        var key_index: ?usize = null;
        var i: usize = 0;
        while (i < src.len) : (i += 1) {
            if (src[i] == '&' and i + 1 < src.len) {
                i += 1;
                if (src[i] != '&' and key_index == null) {
                    key_index = out.items.len;
                    if (std.ascii.isAlphanumeric(src[i])) key = std.ascii.toLower(src[i]);
                }
            }
            out.appendAssumeCapacity(src[i]);
        }
        return .{ .text = try out.toOwnedSlice(gpa), .key = key, .key_index = key_index };
    }

    pub fn deinit(self: *AccessText, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        self.* = undefined;
    }

    /// Replaces the caption.
    pub fn set(self: *AccessText, gpa: std.mem.Allocator, src: []const u8) !void {
        const next = try parse(gpa, src);
        gpa.free(self.text);
        self.* = next;
    }

    /// The byte length of the access key's character (for underlining).
    pub fn keyLen(self: *const AccessText) usize {
        const i = self.key_index orelse return 0;
        if (i >= self.text.len) return 0;
        return std.unicode.utf8ByteSequenceLength(self.text[i]) catch 1;
    }
};

test "parse access keys" {
    const gpa = std.testing.allocator;
    var a = try AccessText.parse(gpa, "&Save && close");
    defer a.deinit(gpa);
    try std.testing.expectEqualStrings("Save & close", a.text);
    try std.testing.expectEqual('s', a.key);
    try std.testing.expectEqual(0, a.key_index.?);

    var b = try AccessText.parse(gpa, "Three-&State");
    defer b.deinit(gpa);
    try std.testing.expectEqualStrings("Three-State", b.text);
    try std.testing.expectEqual('s', b.key);
    try std.testing.expectEqual(6, b.key_index.?);

    var c = try AccessText.parse(gpa, "plain&");
    defer c.deinit(gpa);
    try std.testing.expectEqualStrings("plain&", c.text);
    try std.testing.expectEqual(0, c.key);
}
