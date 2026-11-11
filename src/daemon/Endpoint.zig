const std = @import("std");
const ipc = @import("ipc");
const Endpoint = @This();

pub const Zgsld = @import("Endpoint/Zgsld.zig");

vtable: *const VTable,

pub const EnvironmentVariable = struct {
    name: []const u8,
    value: []const u8,
};

pub const Launch = struct {
    environment: []const EnvironmentVariable = &.{},
    inherit_files: []const std.Io.File = &.{},
};

pub const VTable = struct {
    prepare: *const fn (*Endpoint, std.Io) anyerror!Launch,
    connect: *const fn (*Endpoint, std.Io) anyerror!ipc.Connection,
    interrupt: *const fn (*Endpoint, std.Io) void,
    close: *const fn (*Endpoint, std.Io) void,
};

/// Prepares a launch without waiting for the greeter. On failure, release partial resources.
/// Returned metadata is borrowed until close. Reset per-connection codec state here.
pub fn prepare(self: *Endpoint, io: std.Io) !Launch {
    return self.vtable.prepare(self, io);
}

/// Called after spawning the greeter. Streams and codec are borrowed until close.
/// The reader buffer must be writable; the relay clears consumed bytes.
/// Stream and codec implementations must support concurrent reading and writing.
/// Close any daemon copies of the greeter's inherited files before waiting for it.
pub fn connect(self: *Endpoint, io: std.Io) !ipc.Connection {
    return self.vtable.connect(self, io);
}

/// Unblocks connect, reads, and writes without freeing resources. Must be thread-safe,
/// idempotent, and safe before connect. Must not wait for pending I/O to finish
/// or call daemon lifecycle operations.
pub fn interrupt(self: *Endpoint, io: std.Io) void {
    self.vtable.interrupt(self, io);
}

/// Releases a prepared attempt after all I/O and interruption callbacks have finished.
pub fn close(self: *Endpoint, io: std.Io) void {
    self.vtable.close(self, io);
}
