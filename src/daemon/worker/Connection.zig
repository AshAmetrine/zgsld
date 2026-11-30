const std = @import("std");
const SocketPair = @import("common").SocketPair;
const common = @import("common");
const Connection = @This();

io: std.Io,
file: std.Io.File,

pub const ShutdownPolicy = enum(u8) {
    /// Stop independently of worker responsiveness.
    terminate,
    /// Keep available until the worker explicitly stops this resource.
    retain,
    /// Allow this work to finish without a shutdown timeout.
    wait,
};
pub const SignalScope = enum(u8) { process, group };
pub const Message = enum(u8) { register, exited, stop, accepted, stopping, cleanup };
pub const Packet = struct {
    message: Message,
    pid: std.posix.pid_t = 0,
    policy: ShutdownPolicy = .terminate,
    scope: SignalScope = .process,
};
const packet_size = 3 + @sizeOf(std.posix.pid_t);

pub fn init(io: std.Io, file: std.Io.File) !Connection {
    try common.setCloseOnExec(file.handle);
    return .{ .io = io, .file = file };
}

pub fn deinit(self: *Connection) void {
    self.file.close(self.io);
    self.* = undefined;
}

pub fn send(fd: std.posix.fd_t, packet: Packet) !void {
    var bytes: [packet_size]u8 = undefined;
    bytes[0] = @backingInt(packet.message);
    bytes[1] = @backingInt(packet.policy);
    bytes[2] = @backingInt(packet.scope);
    std.mem.writeInt(std.posix.pid_t, bytes[3..], packet.pid, .little);
    var remaining: []const u8 = &bytes;
    errdefer if (remaining.len != bytes.len) {
        // A later record must never complete this partial record.
        _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
    };
    while (remaining.len != 0) {
        const rc = std.c.send(
            fd,
            remaining.ptr,
            remaining.len,
            std.c.MSG.NOSIGNAL | std.c.MSG.DONTWAIT,
        );
        if (rc > 0) {
            remaining = remaining[@intCast(rc)..];
            continue;
        }
        if (rc < 0 and std.c.errno(rc) == .INTR) continue;
        return error.ControlSendFailed;
    }
}

pub const Reader = struct {
    bytes: [packet_size]u8 = undefined,
    len: usize = 0,

    pub fn receive(self: *Reader, fd: std.posix.fd_t, nonblocking: bool) !?Packet {
        const flags: c_int = if (nonblocking) std.c.MSG.DONTWAIT else 0;
        while (self.len < self.bytes.len) {
            const remaining = self.bytes[self.len..];
            const rc = std.c.recv(fd, remaining.ptr, remaining.len, flags);
            if (rc > 0) {
                self.len += @intCast(rc);
                continue;
            }
            if (rc == 0) break;
            switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => return error.WouldBlock,
                .CONNRESET => break,
                else => return error.ControlReceiveFailed,
            }
        }
        defer self.len = 0;
        if (self.len == 0) return null;
        if (self.len != self.bytes.len) return error.InvalidControlMessage;
        const message = std.enums.fromInt(Message, self.bytes[0]) orelse
            return error.InvalidControlMessage;
        const policy = std.enums.fromInt(ShutdownPolicy, self.bytes[1]) orelse
            return error.InvalidControlMessage;
        const scope = std.enums.fromInt(SignalScope, self.bytes[2]) orelse
            return error.InvalidControlMessage;
        const pid = std.mem.readInt(std.posix.pid_t, self.bytes[3..], .little);
        const valid_pid = if (message == .cleanup) pid == 0 else pid > 0;
        if (!valid_pid) return error.InvalidControlMessage;
        return .{ .message = message, .pid = pid, .policy = policy, .scope = scope };
    }
};

// Hold the child before exec until the manager knows its PID. If the worker
// exits before registration, closing the gate makes the child exit as well.
// Returns null in the child and the registered handle in the parent.
pub fn fork(self: *Connection, policy: ShutdownPolicy, scope: SignalScope) !?std.process.Child {
    const gate = try SocketPair.init();
    const pid = std.c.fork();
    if (pid < 0) {
        const err = std.posix.unexpectedErrno(std.c.errno(pid));
        gate.parent.close(self.io);
        gate.child.close(self.io);
        return err;
    }
    if (pid == 0) {
        _ = std.c.close(gate.parent.handle);
        _ = std.c.close(self.file.handle);
        var ready: [1]u8 = undefined;
        while (true) {
            const rc = std.c.read(gate.child.handle, &ready, 1);
            if (rc < 0 and std.c.errno(rc) == .INTR) continue;
            if (rc != 1) std.c._exit(1);
            break;
        }
        _ = std.c.close(gate.child.handle);
        return null;
    }
    gate.child.close(self.io);
    defer gate.parent.close(self.io);
    var child: std.process.Child = .{
        .id = pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
    errdefer {
        _ = std.c.kill(pid, .KILL);
        _ = self.wait(&child, scope) catch {};
    }
    try send(self.file.handle, .{
        .message = .register,
        .pid = pid,
        .policy = policy,
        .scope = scope,
    });
    var reader: Reader = .{};
    const reply = try reader.receive(self.file.handle, false) orelse return error.Shutdown;
    if (reply.pid != pid) return error.InvalidControlMessage;
    switch (reply.message) {
        .accepted => {},
        .stopping => return error.Shutdown,
        else => return error.InvalidControlMessage,
    }
    while (true) {
        const rc = std.c.send(gate.parent.handle, &[_]u8{1}, 1, std.c.MSG.NOSIGNAL);
        if (rc < 0 and std.c.errno(rc) == .INTR) continue;
        if (rc != 1) return error.ChildSetupFailed;
        break;
    }
    return child;
}

pub fn poll(self: *Connection, child: *std.process.Child) !?std.process.Child.Term {
    const pid = child.id orelse return .{ .exited = 0 };
    var status: c_int = undefined;
    const rc = while (true) {
        const result = std.c.waitpid(pid, &status, std.posix.W.NOHANG);
        switch (std.c.errno(result)) {
            .SUCCESS => break result,
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    };
    if (rc == 0) return null;
    std.debug.assert(rc == pid);

    const term = std.Io.Threaded.statusToTerm(@bitCast(status));
    // waitpid can report a stop for a traced child even without WUNTRACED.
    if (term == .stopped) return null;
    child.id = null;
    try send(self.file.handle, .{ .message = .exited, .pid = pid });
    return term;
}

// Do not consume registration replies while waiting for child state changes.
pub fn waitForChange(self: *Connection) !void {
    var fds = [_]std.c.pollfd{
        .{ .fd = self.file.handle, .events = 0, .revents = 0 },
    };
    const ready = std.c.poll(&fds, fds.len, 100);
    if (ready < 0) {
        if (std.c.errno(ready) == .INTR) return;
        return std.posix.unexpectedErrno(std.c.errno(ready));
    }
    if (fds[0].revents & (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL) != 0) {
        return error.Shutdown;
    }
}

pub fn wait(
    self: *Connection,
    child: *std.process.Child,
    scope: SignalScope,
) !std.process.Child.Term {
    while (true) {
        if (try self.poll(child)) |term| return term;
        self.waitForChange() catch |err| {
            // A dead manager cannot stop children for us.
            if (child.id) |pid| signal(pid, scope, .KILL);
            _ = try child.wait(self.io);
            return err;
        };
    }
}

pub fn beginCleanup(self: *Connection) !void {
    try send(self.file.handle, .{ .message = .cleanup });
}

pub fn stop(self: *Connection, child: *std.process.Child, scope: SignalScope) void {
    const pid = child.id orelse return;
    send(self.file.handle, .{ .message = .stop, .pid = pid }) catch {
        signal(pid, scope, .KILL);
    };
    _ = self.wait(child, scope) catch {};
}

pub fn signal(pid: std.posix.pid_t, scope: SignalScope, sig: std.posix.SIG) void {
    if (scope == .group) std.posix.kill(-pid, sig) catch {};
    std.posix.kill(pid, sig) catch {};
}
