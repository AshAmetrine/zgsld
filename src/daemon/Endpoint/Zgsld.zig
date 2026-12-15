const std = @import("std");
const build_options = @import("build_options");
const ipc = @import("ipc");
const cbor = ipc.cbor;
const SocketPair = @import("common").SocketPair;
const Endpoint = @import("../Endpoint.zig");
const Zgsld = @This();

interface: Endpoint = .{ .vtable = &.{
    .prepare = prepare,
    .connect = connect,
    .close = close,
} },
connection: ipc.StreamConnection = undefined,
capabilities: ipc.Capabilities,
sockets: ?SocketPair = null,
read_buf: [4096]u8 = undefined,
write_buf: [4096]u8 = undefined,
fd_buf: [16]u8 = undefined,
environment: [1]Endpoint.EnvironmentVariable = undefined,
files: [1]std.Io.File = undefined,

pub const Options = struct {
    /// Capabilities advertised to the greeter. The daemon enforces its own policy.
    capabilities: ipc.Capabilities = .{
        .autologin = true,
        .desktop_sessions = true,
        .custom_sessions = .{ .x11 = build_options.x11_support },
    },
};

pub fn init(opts: Options) Zgsld {
    return .{ .capabilities = opts.capabilities };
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
    });
    errdefer self.connection.interface.close(io);
    const writer = self.connection.transport.writer;
    const max_capabilities_bytes = 128;
    var buffer: [max_capabilities_bytes]u8 = undefined;
    try cbor.writeRecord(writer, self.capabilities, &buffer);
    try writer.flush();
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
