//! Configuration and IO helpers shared by greeter and daemon implementations.
const std = @import("std");
pub const Config = @import("common/Config.zig");
pub const SocketPair = @import("common/SocketPair.zig");
pub const ProcessContext = @import("common/ProcessContext.zig");
pub const Worker = @import("common/Worker.zig");
pub const desktop = @import("common/desktop.zig");
pub const vt = @import("common/vt.zig");

test {
    _ = Config.Vt;
    _ = desktop;
}

pub fn setCloseOnExec(fd: std.posix.fd_t) !void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFD, @as(c_int, 0));
    if (flags < 0) return std.posix.unexpectedErrno(std.c.errno(flags));

    const rc = std.c.fcntl(fd, std.posix.F.SETFD, flags | std.posix.FD_CLOEXEC);
    if (rc < 0) return std.posix.unexpectedErrno(std.c.errno(rc));
}
