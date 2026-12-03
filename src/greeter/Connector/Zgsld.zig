const std = @import("std");
const ipc = @import("ipc");
const cbor = ipc.cbor;
const Connector = @import("../Connector.zig");
const ProcessContext = @import("common").ProcessContext;
const common = @import("common");

const Zgsld = @This();

interface: Connector = .{ .connectFn = connectInterface },

process: ProcessContext,
initialized: bool = false,

read_buf: [4096]u8 = undefined,
write_buf: [4096]u8 = undefined,
client: ipc.StreamConnection = undefined,

pub fn init(process: ProcessContext) Zgsld {
    return .{ .process = process };
}

pub fn deinit(self: *Zgsld) void {
    if (self.initialized) self.client.interface.close(self.process.io);
    self.initialized = false;
}

/// The connection borrows this connector's storage until deinit; keep it at a stable address.
pub fn connect(self: *Zgsld) !*ipc.Connection {
    if (!self.initialized) {
        const socket = self.process.environ_map.get("ZGSLD_SOCK") orelse
            return error.MissingZgsldSock;
        const fd = try std.fmt.parseInt(std.posix.fd_t, socket, 10);
        const file: std.Io.File = .{
            .handle = fd,
            .flags = .{ .nonblocking = false },
        };
        errdefer file.close(self.process.io);
        try common.setCloseOnExec(fd);

        self.client.initSocket(self.process.io, file, &self.read_buf, &self.write_buf, .{
            .capabilities = .{},
        });
        const max_capabilities_bytes = 128;
        var record_buf: [max_capabilities_bytes]u8 = undefined;
        const bytes = try cbor.readRecord(self.client.transport.reader, &record_buf);
        self.client.interface.capabilities = try cbor.decode(ipc.Capabilities, bytes, null);
        self.initialized = true;
    }

    return &self.client.interface;
}

fn connectInterface(interface: *Connector, _: std.Io) !*ipc.Connection {
    const self: *Zgsld = @fieldParentPtr("interface", interface);
    return self.connect();
}
