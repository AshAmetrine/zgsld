const std = @import("std");
const ipc = @import("../ipc.zig");
const StreamConnection = @This();

interface: ipc.Connection,
transport: ipc.Transport,
codec: *ipc.Codec,
callbacks: Callbacks,
write_mutex: std.Io.Mutex = .init,
socket: struct {
    file: std.Io.File,
    reader: std.Io.File.Reader,
    writer: std.Io.File.Writer,
} = undefined,

pub const Callbacks = struct {
    interrupt: *const fn (*StreamConnection, std.Io) void,
    close: *const fn (*StreamConnection, std.Io) void,
};

pub const Options = struct {
    capabilities: ipc.Capabilities,
    codec: *ipc.Codec = &ipc.cbor.interface,
    callbacks: Callbacks,
};

const vtable: ipc.Connection.VTable = .{
    .readEvent = readEvent,
    .writeEvent = writeEvent,
    .interrupt = interrupt,
    .close = close,
};

/// Borrows the reader, writer, and codec until close.
pub fn init(transport: ipc.Transport, opts: Options) StreamConnection {
    return .{
        .interface = .{ .vtable = &vtable, .capabilities = opts.capabilities },
        .transport = transport,
        .codec = opts.codec,
        .callbacks = opts.callbacks,
    };
}

/// Takes ownership of file and borrows the buffers and codec until close.
/// Keep self at a stable address until close.
pub fn initSocket(
    self: *StreamConnection,
    io: std.Io,
    file: std.Io.File,
    read_buf: []u8,
    write_buf: []u8,
    opts: struct {
        capabilities: ipc.Capabilities,
        codec: *ipc.Codec = &ipc.cbor.interface,
    },
) void {
    self.* = .{
        .interface = .{ .vtable = &vtable, .capabilities = opts.capabilities },
        .transport = undefined,
        .codec = opts.codec,
        .callbacks = .{ .interrupt = interruptSocket, .close = closeSocket },
        .socket = .{
            .file = file,
            .reader = file.reader(io, read_buf),
            .writer = file.writer(io, write_buf),
        },
    };
    self.transport = .{
        .reader = &self.socket.reader.interface,
        .writer = &self.socket.writer.interface,
    };
}

fn interruptSocket(self: *StreamConnection, _: std.Io) void {
    _ = std.posix.system.shutdown(self.socket.file.handle, std.posix.SHUT.RDWR);
}

fn closeSocket(self: *StreamConnection, io: std.Io) void {
    self.socket.file.close(io);
}

fn readEvent(interface: *ipc.Connection, io: std.Io, allocator: std.mem.Allocator) !ipc.Event {
    const self: *StreamConnection = @fieldParentPtr("interface", interface);
    defer {
        // Preserve unread input for the next event.
        const reader = self.transport.reader;
        std.crypto.secureZero(u8, reader.buffer[0..reader.seek]);
        std.crypto.secureZero(u8, reader.buffer[reader.end..]);
    }
    var replies = ReplyWriter{ .connection = self, .io = io };
    defer replies.unlock();
    errdefer replies.discard();
    const event = try self.codec.readEvent(self.transport.reader, &replies.writer, allocator);
    try replies.writer.flush();
    return event;
}

fn writeEvent(interface: *ipc.Connection, io: std.Io, event: *const ipc.Event) !void {
    const self: *StreamConnection = @fieldParentPtr("interface", interface);
    self.write_mutex.lockUncancelable(io);
    defer self.write_mutex.unlock(io);
    const writer = self.transport.writer;
    defer std.crypto.secureZero(u8, writer.buffer[writer.end..]);
    self.codec.writeEvent(writer, event) catch |err| {
        if (err != error.EventTooLarge) writer.end = 0;
        return err;
    };
    errdefer writer.end = 0;
    try writer.flush();
}

fn interrupt(interface: *ipc.Connection, io: std.Io) void {
    const self: *StreamConnection = @fieldParentPtr("interface", interface);
    self.callbacks.interrupt(self, io);
}

fn close(interface: *ipc.Connection, io: std.Io) void {
    const self: *StreamConnection = @fieldParentPtr("interface", interface);
    std.crypto.secureZero(u8, self.transport.reader.buffer);
    std.crypto.secureZero(u8, self.transport.writer.buffer);
    self.callbacks.close(self, io);
}

// Acquire the write lock on the first reply write and release it after flushing.
const ReplyWriter = struct {
    writer: std.Io.Writer = .{
        .vtable = &.{ .drain = drain, .flush = flush },
        .buffer = &.{},
    },
    connection: *StreamConnection,
    io: std.Io,
    locked: bool = false,

    fn unlock(self: *ReplyWriter) void {
        if (!self.locked) return;
        const writer = self.connection.transport.writer;
        std.crypto.secureZero(u8, writer.buffer[writer.end..]);
        self.locked = false;
        self.connection.write_mutex.unlock(self.io);
    }

    fn discard(self: *ReplyWriter) void {
        if (!self.locked) return;
        // Drop pending output so unlock wipes it before another writer can use
        // the buffer.
        self.connection.transport.writer.end = 0;
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) !usize {
        const self: *ReplyWriter = @fieldParentPtr("writer", writer);
        if (!self.locked) {
            self.connection.write_mutex.lockUncancelable(self.io);
            self.locked = true;
        }
        return self.connection.transport.writer.writeSplat(data, splat);
    }

    fn flush(writer: *std.Io.Writer) !void {
        const self: *ReplyWriter = @fieldParentPtr("writer", writer);
        if (!self.locked) return;
        defer self.unlock();
        errdefer self.discard();
        try self.connection.transport.writer.flush();
    }
};
