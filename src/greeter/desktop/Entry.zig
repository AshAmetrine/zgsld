const std = @import("std");
const parser = @import("parser.zig");

const Entry = @This();

pub const DesktopNames = struct {
    /// Colon-separated names suitable for setting XDG_CURRENT_DESKTOP.
    value: []const u8,

    const Iterator = std.mem.TokenIterator(u8, .scalar);

    pub fn iterator(self: DesktopNames) Iterator {
        return std.mem.tokenizeScalar(u8, self.value, ':');
    }
};

name: []const u8,
argv: []const []const u8,
comment: ?[]const u8 = null,
icon: ?[]const u8 = null,
desktop_names: ?DesktopNames = null,
try_exec: ?[]const u8 = null,
no_display: bool = false,
hidden: bool = false,

pub fn parse(allocator: std.mem.Allocator, reader: *std.Io.Reader) !Entry {
    return parser.parse(allocator, reader);
}

pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
    allocator.free(self.name);
    if (self.comment) |comment| allocator.free(comment);
    if (self.icon) |icon| allocator.free(icon);
    if (self.try_exec) |try_exec| allocator.free(try_exec);
    for (self.argv) |arg| allocator.free(arg);
    allocator.free(self.argv);
    if (self.desktop_names) |desktop_names| allocator.free(desktop_names.value);
    self.* = undefined;
}
