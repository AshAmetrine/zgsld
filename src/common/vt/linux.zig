const std = @import("std");
const c = @import("c");
const vt = @import("../vt.zig");
const linux = std.os.linux;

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
    const status = linux.ioctl(console.handle, c.VT_SETACTIVATE, @intFromPtr(&setactivate));
    if (status != 0) return error.FailedToActivateTty;

    try vt.waitForActiveVt(console.handle, vt_num);
}

pub fn queryCurrentTtyNumber(tty_fd: std.posix.fd_t) !u8 {
    var device: c_uint = undefined;
    if (linux.ioctl(tty_fd, linux.T.IOCGDEV, @intFromPtr(&device)) != 0)
        return error.FailedToGetTtyDevice;

    const number = c.minor(device);
    if (c.major(device) != c.TTY_MAJOR or number == 0 or number > c.MAX_NR_CONSOLES) {
        return error.InvalidTty;
    }
    return @intCast(number);
}

pub fn queryActiveTtyNumber(tty_fd: std.posix.fd_t) !u8 {
    const state = try queryTtyState(tty_fd);
    return std.math.cast(u8, state.v_active) orelse error.InvalidTty;
}

pub fn readActiveTtyNumber(io: std.Io) !u8 {
    var buf: [16]u8 = undefined;
    const value = try std.Io.Dir.cwd().readFile(io, "/sys/class/tty/tty0/active", &buf);
    return parseActiveTtyNumber(value);
}

fn parseActiveTtyNumber(value: []const u8) !u8 {
    const suffix = std.mem.cutPrefix(u8, value, "tty") orelse return error.InvalidTty;
    return vt.parseVtNumber(std.mem.trimEnd(u8, suffix, "\n"));
}

pub fn queryFreeTtyNumber(_: std.mem.Allocator, io: std.Io, minimum: u8) !u8 {
    const console = try openVtControlDevice(io);
    defer console.close(io);

    var number: c_int = undefined;
    if (linux.ioctl(console.handle, c.VT_OPENQRY, @intFromPtr(&number)) != 0)
        return error.FailedToQueryFreeTty;
    if (number == -1) return error.NoAvailableVt;
    if (number == 0) return error.InvalidTty;
    const first = std.math.cast(u8, number) orelse return error.InvalidTty;
    if (first >= minimum) return first;

    return queryFreeTtyFromState(console.handle, minimum);
}

fn queryFreeTtyFromState(tty_fd: std.posix.fd_t, minimum: u8) !u8 {
    // VT_GETSTATE covers VTs 1 through 15. Bit zero represents /dev/tty0.
    if (minimum > 15) return error.VtAvailabilityUnknown;
    const state = try queryTtyState(tty_fd);
    var number = minimum;
    while (number <= 15) : (number += 1) {
        const bit = @as(u16, 1) << @intCast(number);
        if (state.v_state & bit == 0) return number;
    }
    return error.VtAvailabilityUnknown;
}

fn queryTtyState(tty_fd: std.posix.fd_t) !c.struct_vt_stat {
    var state = std.mem.zeroes(c.struct_vt_stat);
    const status = linux.ioctl(tty_fd, c.VT_GETSTATE, @intFromPtr(&state));
    if (status != 0) return error.FailedToGetTtyState;
    return state;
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
    const status = linux.ioctl(fd, c.KDSETMODE, c.KD_TEXT);
    if (status != 0) return error.FailedToSetTextMode;
}
