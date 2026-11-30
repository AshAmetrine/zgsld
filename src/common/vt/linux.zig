const std = @import("std");
const c = @import("c");

pub fn openVtControlDevice(io: std.Io) !std.Io.File {
    return std.Io.Dir.openFileAbsolute(io, "/dev/tty0", .{ .mode = .read_write });
}

pub fn activate(io: std.Io, vt_num: u8) !void {
    var console = try openVtControlDevice(io);
    defer console.close(io);

    const active = queryActiveTtyNumber(console.handle) catch null;
    if (active == vt_num) return;

    var setactivate = std.mem.zeroes(c.struct_vt_setactivate);
    setactivate.console = vt_num;
    setactivate.mode.mode = c.VT_AUTO;
    const status = c.ioctl(console.handle, c.VT_SETACTIVATE, &setactivate);
    if (status != 0) return error.FailedToActivateTty;

    try waitActive(console.handle, vt_num);
}

pub fn waitActive(tty_fd: std.posix.fd_t, vt_num: u8) !void {
    const wait_status = c.ioctl(tty_fd, c.VT_WAITACTIVE, @as(c_int, vt_num));
    if (wait_status != 0) return error.FailedToWaitForActiveTty;
}

pub fn queryCurrentTtyNumber(tty_fd: std.posix.fd_t) !u8 {
    var device: c_uint = undefined;
    if (c.ioctl(tty_fd, c.TIOCGDEV, &device) != 0) return error.FailedToGetTtyDevice;

    const number = c.minor(device);
    if (c.major(device) != c.TTY_MAJOR or number == 0 or number > c.MAX_NR_CONSOLES) {
        return error.InvalidTty;
    }
    return @intCast(number);
}

pub fn queryActiveTtyNumber(tty_fd: std.posix.fd_t) !u8 {
    var state = std.mem.zeroes(c.struct_vt_stat);
    const status = c.ioctl(tty_fd, c.VT_GETSTATE, &state);
    if (status != 0) return error.FailedToGetTtyState;

    return std.math.cast(u8, state.v_active) orelse error.InvalidTty;
}

pub fn parseTtyNumberFromPath(tty_path: []const u8) !u8 {
    const suffix = std.mem.cutPrefix(u8, tty_path, "/dev/tty") orelse
        return error.InvalidTtyPath;
    if (suffix.len == 0) return error.InvalidTtyPath;

    const tty_number = try std.fmt.parseInt(u8, suffix, 10);
    if (tty_number == 0) return error.InvalidTty;
    return tty_number;
}

pub fn getTtyDevicePath(buf: *[std.Io.Dir.max_path_bytes]u8, target_vt: u8) ![:0]const u8 {
    if (target_vt == 0) return error.InvalidTty;
    return std.mem.printSentinel(buf, "/dev/tty{d}", .{target_vt}, 0);
}

pub fn setTextMode(fd: std.posix.fd_t) !void {
    const status = c.ioctl(fd, c.KDSETMODE, @as(c_int, c.KD_TEXT));
    if (status != 0) return error.FailedToSetTextMode;
}
