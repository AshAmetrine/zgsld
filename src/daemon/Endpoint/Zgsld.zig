const std = @import("std");
const ipc = @import("ipc");
const SocketPair = @import("common").SocketPair;
const Endpoint = @import("../Endpoint.zig");
const Zgsld = @This();

interface: Endpoint = .{ .vtable = &.{
    .prepare = prepare,
    .connect = connect,
    .close = close,
} },
connection: ipc.StreamConnection = undefined,
codec: *ipc.Codec,
sockets: ?SocketPair = null,
read_buf: [4096]u8 = undefined,
write_buf: [4096]u8 = undefined,
fd_buf: [16]u8 = undefined,
environment: [1]Endpoint.EnvironmentVariable = undefined,
files: [1]std.Io.File = undefined,

pub const Options = struct {
    codec: *ipc.Codec = &ipc.cbor.interface,
};

pub fn init(opts: Options) Zgsld {
    return .{ .codec = opts.codec };
}

pub fn deinit(self: *Zgsld, io: std.Io) void {
    self.interface.close(io);
}

fn prepare(interface: *Endpoint, _: std.Io) !Endpoint.Launch {
    const self: *Zgsld = @fieldParentPtr("interface", interface);
    std.debug.assert(self.sockets == null);
    self.sockets = try SocketPair.init();
    const sockets = self.sockets.?;
    self.environment[0] = .{
        .name = "ZGSLD_SOCK",
        .value = try std.mem.print(&self.fd_buf, "{d}", .{sockets.child.handle}),
    };
    self.files[0] = sockets.child;
    return .{ .environment = &self.environment, .inherit_files = &self.files };
}

fn connect(interface: *Endpoint, io: std.Io) !?*ipc.Connection {
    const self: *Zgsld = @fieldParentPtr("interface", interface);
    const sockets = self.sockets orelse return null;
    self.sockets = null;
    sockets.child.close(io);
    self.connection.initSocket(io, sockets.parent, &self.read_buf, &self.write_buf, .{
        .capabilities = .{},
        .codec = self.codec,
    });
    return &self.connection.interface;
}

fn close(interface: *Endpoint, io: std.Io) void {
    const self: *Zgsld = @fieldParentPtr("interface", interface);
    if (self.sockets) |sockets| {
        sockets.parent.close(io);
        sockets.child.close(io);
        self.sockets = null;
    }
}
