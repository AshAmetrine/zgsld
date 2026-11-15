const std = @import("std");
const ipc = @import("ipc");
const SocketPair = @import("common").SocketPair;
const preview = @import("preview");
const Self = @This();

client: Endpoint,
server: Endpoint,
io: std.Io,
thread: ?std.Thread,
result: anyerror!void,

const Endpoint = struct {
    read_buf: [4096]u8 = undefined,
    write_buf: [4096]u8 = undefined,
    socket: ipc.StreamConnection,

    fn init(self: *Endpoint, io: std.Io, file: std.Io.File, codec: *ipc.Codec) void {
        self.socket.initSocket(io, file, &self.read_buf, &self.write_buf, .{ .codec = codec });
    }
};

pub fn init(
    self: *Self,
    allocator: std.mem.Allocator,
    io: std.Io,
    codecs: ?preview.Codecs,
    opts: preview.Options,
) !void {
    const fds = try SocketPair.init();
    errdefer fds.parent.close(io);
    errdefer fds.child.close(io);

    const selected = codecs orelse preview.Codecs{
        .greeter = &ipc.cbor.interface,
        .daemon = &ipc.cbor.interface,
    };
    self.client.init(io, fds.child, selected.greeter);
    self.server.init(io, fds.parent, selected.daemon);
    self.io = io;
    self.result = {};
    self.thread = try std.Thread.spawn(.{}, ipcThreadMain, .{ self, allocator, opts });
}

pub fn closeAndJoin(self: *Self) !void {
    const thread = self.thread orelse return;
    self.thread = null;

    self.shutdownSockets();
    thread.join();
    self.client.socket.interface.close(self.io);
    self.server.socket.interface.close(self.io);
    return self.result;
}

pub fn deinit(self: *Self) void {
    self.closeAndJoin() catch {};
}

fn ipcThreadMain(self: *Self, allocator: std.mem.Allocator, opts: preview.Options) void {
    defer self.shutdownSockets();
    self.result = preview.run(allocator, self.io, &self.server.socket.interface, opts);
}

fn shutdownSockets(self: *Self) void {
    // Wake either endpoint before joining; storage and files remain alive until then.
    self.client.socket.interface.interrupt(self.io);
    self.server.socket.interface.interrupt(self.io);
}
