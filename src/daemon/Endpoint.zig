const std = @import("std");
const ipc = @import("ipc");
const Endpoint = @This();

pub const Zgsld = @import("Endpoint/Zgsld.zig");

vtable: *const VTable,
mutex: std.Io.Mutex = .init,
state: enum { idle, ready, interrupted } = .idle,
active: ?*ipc.Connection = null,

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
    connect: *const fn (*Endpoint, std.Io) anyerror!?*ipc.Connection,
    /// Unblocks connect without freeing listener resources or touching the client.
    /// Runs concurrently with connect, at most once per prepared attempt.
    /// Must not wait for I/O or reenter endpoint lifecycle methods.
    interruptConnect: ?*const fn (*Endpoint, std.Io) void = null,
    close: *const fn (*Endpoint, std.Io) void,
};

/// Prepares a launch without waiting for the greeter. On failure, invokes backend
/// cleanup for recorded resources. Local resources remain the backend's responsibility.
/// Returned metadata is borrowed until close. Must not overlap other endpoint operations.
pub fn prepare(self: *Endpoint, io: std.Io) !Launch {
    std.debug.assert(self.state == .idle);
    errdefer self.vtable.close(self, io);
    const launch = try self.vtable.prepare(self, io);
    self.state = .ready;
    return launch;
}

/// Retires the previous client and accepts another. Stop and join its I/O first.
/// Returned connection storage is borrowed until the next connect or endpoint close.
/// The backend may reuse its previous client storage when its callback begins.
/// Null means no more clients are available.
/// Close daemon copies of the greeter's inherited files before waiting for it.
pub fn connect(self: *Endpoint, io: std.Io) !?*ipc.Connection {
    {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        std.debug.assert(self.state != .idle);
        if (self.state == .interrupted) return error.EndOfStream;
        // Detach under the lock so interruption cannot reach storage being reused.
        if (self.active) |connection| connection.close(io);
        self.active = null;
    }
    const result = self.vtable.connect(self, io);
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const connection = result catch |err| {
        if (self.state == .interrupted) return error.EndOfStream;
        return err;
    };
    if (self.state == .interrupted) {
        // Acceptance may succeed concurrently with listener interruption.
        if (connection) |client| client.close(io);
        return error.EndOfStream;
    }
    self.active = connection;
    return connection;
}

/// Unblocks acceptance and active-client I/O without freeing resources.
/// Safe before connect and concurrently with client I/O or endpoint close.
/// Repeated calls and calls outside a prepared attempt are ignored.
pub fn interrupt(self: *Endpoint, io: std.Io) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.state != .ready) return;
    self.state = .interrupted;
    if (self.active) |connection| connection.interrupt(io);
    if (self.vtable.interruptConnect) |interrupt_connect| interrupt_connect(self, io);
}

/// Closes the active client before releasing listener and launch resources, once.
/// Stop and join connect and all client I/O first. Keep storage alive until all
/// interruption callers have finished. Backend callbacks must not reenter lifecycle methods.
pub fn close(self: *Endpoint, io: std.Io) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.state == .idle) return;
    if (self.active) |connection| connection.close(io);
    self.active = null;
    self.state = .idle;
    self.vtable.close(self, io);
}
