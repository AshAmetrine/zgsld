const std = @import("std");
const SocketPair = @import("common").SocketPair;
const fd_utils = @import("common").fd;
const Connection = @This();

io: std.Io,
file: std.Io.File,

pub const Role = enum(u8) { session, x11 };
pub const Message = enum(u8) { register, exited, stop, accepted, stopping };
pub const Packet = struct { message: Message, role: Role, pid: std.posix.pid_t = 0 };
const packet_size = 2 + @sizeOf(std.posix.pid_t);

pub fn init(io: std.Io, file: std.Io.File) !Connection {
    try fd_utils.setCloseOnExec(file.handle);
    return .{ .io = io, .file = file };
}

pub fn deinit(self: *Connection) void {
    self.file.close(self.io);
    self.* = undefined;
}

pub fn send(fd: std.posix.fd_t, packet: Packet) !void {
    var bytes: [packet_size]u8 = undefined;
    bytes[0] = @backingInt(packet.message);
    bytes[1] = @backingInt(packet.role);
    std.mem.writeInt(std.posix.pid_t, bytes[2..], packet.pid, .little);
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
        const role = std.enums.fromInt(Role, self.bytes[1]) orelse
            return error.InvalidControlMessage;
        const pid = std.mem.readInt(std.posix.pid_t, self.bytes[2..], .little);
        const valid_pid = if (message == .register) pid > 0 else pid == 0;
        if (!valid_pid) return error.InvalidControlMessage;
        return .{ .message = message, .role = role, .pid = pid };
    }
};

// Hold the child before exec until the manager knows its PID. If the worker
// exits before registration, closing the gate makes the child exit as well.
pub fn fork(self: *Connection, role: Role) !std.posix.pid_t {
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
        return 0;
    }
    defer gate.parent.close(self.io);
    defer gate.child.close(self.io);
    errdefer {
        _ = std.c.kill(pid, .KILL);
        var child = childFromPid(pid);
        self.wait(&child, role) catch {};
    }
    try send(self.file.handle, .{ .message = .register, .role = role, .pid = pid });
    var reader: Reader = .{};
    const reply = try reader.receive(self.file.handle, false) orelse return error.Shutdown;
    if (reply.role != role) return error.InvalidControlMessage;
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
    return pid;
}

pub fn wait(self: *Connection, child: *std.process.Child, role: Role) !void {
    const pid = child.id orelse return;
    var fds = [_]std.c.pollfd{
        .{ .fd = self.file.handle, .events = 0, .revents = 0 },
    };
    while (true) {
        const rc = std.c.waitpid(pid, null, std.posix.W.NOHANG);
        if (rc == pid) {
            child.id = null;
            try self.exited(role);
            return;
        }
        if (rc < 0) {
            if (std.c.errno(rc) == .INTR) continue;
            return std.posix.unexpectedErrno(std.c.errno(rc));
        }

        // A dead manager cannot stop children for us. Do not consume protocol replies.
        const ready = std.c.poll(&fds, fds.len, 100);
        if (ready < 0) {
            if (std.c.errno(ready) == .INTR) continue;
            return std.posix.unexpectedErrno(std.c.errno(ready));
        }
        if (fds[0].revents & (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL) != 0) {
            _ = std.c.kill(pid, .KILL);
            _ = try child.wait(self.io);
            return error.Shutdown;
        }
    }
}

pub fn exited(self: *Connection, role: Role) !void {
    try send(self.file.handle, .{ .message = .exited, .role = role });
}

pub fn stop(self: *Connection, child: *std.process.Child, role: Role) void {
    if (child.id == null) return;
    send(self.file.handle, .{ .message = .stop, .role = role }) catch {
        _ = std.c.kill(child.id.?, .KILL);
    };
    self.wait(child, role) catch {};
}

pub fn childFromPid(pid: std.posix.pid_t) std.process.Child {
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
}
