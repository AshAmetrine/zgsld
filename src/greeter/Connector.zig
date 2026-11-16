const std = @import("std");
const ipc = @import("ipc");
const Connector = @This();

pub const Zgsld = @import("Connector/Zgsld.zig");
pub const Preview = @import("Connector/Preview.zig");

connectFn: *const fn (*Connector, std.Io) anyerror!*ipc.Connection,

/// Establishes a connection or returns an error.
pub fn connect(self: *Connector, io: std.Io) !*ipc.Connection {
    return self.connectFn(self, io);
}
