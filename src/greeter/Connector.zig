const std = @import("std");
const ipc = @import("ipc");
const Connector = @This();

pub const Zgsld = @import("Connector/Zgsld.zig");

connect: *const fn (*Connector, std.Io) anyerror!*ipc.Connection,
