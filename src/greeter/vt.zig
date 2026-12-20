const std = @import("std");
const builtin = @import("builtin");
const vt = @import("common").vt;

/// Returns the greeter's VT number, falling back to XDG_VTNR for pseudoterminals.
pub fn current(
    tty_fd: std.posix.fd_t,
    environ_map: *const std.process.Environ.Map,
) !u8 {
    return vt.platform.queryCurrentTtyNumber(tty_fd) catch |err| {
        const value = environ_map.get("XDG_VTNR") orelse return err;
        return vt.parseVtNumber(value);
    };
}

/// Returns the foreground VT number, falling back to sysfs on Linux.
pub fn active(io: std.Io, tty_fd: std.posix.fd_t) !u8 {
    const number = vt.platform.queryActiveTtyNumber(tty_fd) catch |err| {
        if (builtin.os.tag != .linux) return err;
        return vt.platform.readActiveTtyNumber(io);
    };
    if (number == 0) return error.InvalidTty;
    return number;
}
