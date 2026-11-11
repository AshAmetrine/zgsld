const std = @import("std");
const ipc = @import("ipc");
const SocketPair = @import("common").SocketPair;
const Endpoint = @import("../Endpoint.zig");
const Zgsld = @This();

interface: Endpoint = .{ .vtable = &.{
    .prepare = prepare,
    .connect = connect,
    .interrupt = interrupt,
    .close = close,
} },
codec: *ipc.Codec,
sockets: ?SocketPair = null,
child_open: bool = false,
read_buf: [ipc.event_buf_size]u8 = undefined,
write_buf: [ipc.event_buf_size]u8 = undefined,
reader: std.Io.File.Reader = undefined,
writer: std.Io.File.Writer = undefined,
fd_buf: [16]u8 = undefined,
environment: [1]Endpoint.EnvironmentVariable = undefined,
files: [1]std.Io.File = undefined,

pub const Options = struct {
    codec: *ipc.Codec = ipc.Codec.binary,
};

pub fn init(opts: Options) Zgsld {
    return .{ .codec = opts.codec };
}

pub fn deinit(self: *Zgsld, io: std.Io) void {
    close(&self.interface, io);
}

fn prepare(interface: *Endpoint, io: std.Io) !Endpoint.Launch {
    const self: *Zgsld = @fieldParentPtr("interface", interface);
    std.debug.assert(self.sockets == null);
    const sockets = try SocketPair.init();
    errdefer sockets.parent.close(io);
    errdefer sockets.child.close(io);
    self.environment[0] = .{
        .name = "ZGSLD_SOCK",
        .value = try std.fmt.bufPrint(&self.fd_buf, "{d}", .{sockets.child.handle}),
    };
    self.files[0] = sockets.child;
    self.reader = sockets.parent.reader(io, &self.read_buf);
    self.writer = sockets.parent.writer(io, &self.write_buf);
    self.child_open = true;
    self.sockets = sockets;
    return .{ .environment = &self.environment, .inherit_files = &self.files };
}

fn connect(interface: *Endpoint, io: std.Io) !ipc.Connection {
    const self: *Zgsld = @fieldParentPtr("interface", interface);
    if (self.child_open) {
        self.sockets.?.child.close(io);
        self.child_open = false;
    }
    return ipc.Connection.init(.{
        .reader = &self.reader.interface,
        .writer = &self.writer.interface,
    }, .{ .codec = self.codec });
}

fn interrupt(interface: *Endpoint, _: std.Io) void {
    const self: *Zgsld = @fieldParentPtr("interface", interface);
    if (self.sockets) |sockets| _ = std.c.shutdown(sockets.parent.handle, 2);
}

fn close(interface: *Endpoint, io: std.Io) void {
    const self: *Zgsld = @fieldParentPtr("interface", interface);
    if (self.sockets) |sockets| {
        if (self.child_open) sockets.child.close(io);
        sockets.parent.close(io);
        self.sockets = null;
        self.child_open = false;
    }
    std.crypto.secureZero(u8, &self.read_buf);
    std.crypto.secureZero(u8, &self.write_buf);
}
