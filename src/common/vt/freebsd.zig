const std = @import("std");
const c = @import("c");

pub fn openVtControlDevice(io: std.Io) !std.Io.File {
    return std.Io.Dir.openFileAbsolute(io, "/dev/console", .{ .mode = .read_write });
}

pub fn getTtyDevicePath(buf: *[std.Io.Dir.max_path_bytes]u8, target_vt: u8) ![:0]const u8 {
    if (target_vt == 0) return error.InvalidTty;

    return std.mem.printSentinel(buf, "/dev/ttyv{x}", .{target_vt - 1}, 0);
}

pub fn activate(io: std.Io, vt_num: u8) !void {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tty_path = try getTtyDevicePath(&path_buf, vt_num);
    // FreeBSD requires the target VT to remain open while switching to it.
    var tty_file = try std.Io.Dir.openFileAbsolute(io, tty_path, .{ .mode = .read_write });
    defer tty_file.close(io);

    const active = queryActiveTtyNumber(tty_file.handle) catch null;
    if (active == vt_num) return;

    var mode = std.mem.zeroes(c.struct_vt_mode);
    mode.mode = c.VT_AUTO;
    const mode_status = c.ioctl(tty_file.handle, c.VT_SETMODE, &mode);
    if (mode_status != 0) return error.FailedToSetTtyMode;

    const status = c.ioctl(tty_file.handle, c.VT_ACTIVATE, @as(c_int, vt_num));
    if (status != 0) return error.FailedToActivateTty;

    try waitActive(tty_file.handle, vt_num);
}

pub fn waitActive(tty_fd: std.posix.fd_t, vt_num: u8) !void {
    const wait_status = c.ioctl(tty_fd, c.VT_WAITACTIVE, @as(c_int, vt_num));
    if (wait_status != 0) return error.FailedToWaitForActiveTty;
}

pub fn queryCurrentTtyNumber(tty_fd: std.posix.fd_t) !u8 {
    var tty_index: c_int = 0;
    const status = c.ioctl(tty_fd, c.VT_GETINDEX, &tty_index);
    if (status != 0) return error.FailedToGetTtyIndex;

    // VT_GETINDEX is already one-based, unlike /dev/ttyv names.
    const number = std.math.cast(u8, tty_index) orelse return error.InvalidTty;
    if (number == 0) return error.InvalidTty;
    return number;
}

pub fn queryActiveTtyNumber(tty_fd: std.posix.fd_t) !u8 {
    var active: c_int = 0;
    if (c.ioctl(tty_fd, c.VT_GETACTIVE, &active) != 0) return error.FailedToGetActiveTty;
    return std.math.cast(u8, active) orelse error.InvalidTty;
}

pub fn queryFreeTtyNumber(allocator: std.mem.Allocator, io: std.Io, minimum: u8) !u8 {
    const console = try openVtControlDevice(io);
    defer console.close(io);

    var number: c_int = undefined;
    switch (std.posix.errno(c.ioctl(console.handle, c.VT_OPENQRY, &number))) {
        .SUCCESS => {},
        .INVAL => return error.NoAvailableVt,
        // /dev/console can be backed by a serial TTY.
        .NOTTY => return findFreeTtyNumber(allocator, minimum),
        else => return error.FailedToQueryFreeTty,
    }
    if (number == 0) return error.InvalidTty;
    const first = std.math.cast(u8, number) orelse return error.InvalidTty;
    if (first >= minimum) return first;

    return findFreeTtyNumber(allocator, minimum);
}

fn findFreeTtyNumber(allocator: std.mem.Allocator, minimum: u8) !u8 {
    var tty_records = try queryTtyRecords(allocator);
    defer tty_records.deinit(allocator);

    var selected: ?u8 = null;
    for (tty_records.items) |record| {
        if (record.xt_size != @sizeOf(c.struct_xtty)) return error.VtAvailabilityUnknown;
        if (record.xt_flags & (c.TF_OPENED | c.TF_GONE | c.TF_OPENCLOSE) != 0) continue;

        var name: [c.SPECNAMELEN + 1]u8 = undefined;
        const device_name = queryDeviceName(record.xt_dev, &name) orelse continue;
        const number = parseTtyNumberFromName(device_name) catch continue;
        if (number < minimum) continue;
        selected = if (selected) |previous| @min(previous, number) else number;
    }
    return selected orelse error.VtAvailabilityUnknown;
}

fn queryTtyRecords(allocator: std.mem.Allocator) !std.ArrayList(c.struct_xtty) {
    const record_size = @sizeOf(c.struct_xtty);
    var tty_records: std.ArrayList(c.struct_xtty) = .empty;
    errdefer tty_records.deinit(allocator);

    for (0..2) |_| {
        var len: usize = 0;
        if (std.c.sysctlbyname("kern.ttys", null, &len, null, 0) != 0)
            return error.FailedToQueryFreeTty;
        if (len == 0) return error.VtAvailabilityUnknown;

        const count = @divCeil(len, record_size);
        try tty_records.ensureTotalCapacityPrecise(allocator, count);
        const buffer = std.mem.sliceAsBytes(tty_records.unusedCapacitySlice()[0..count]);

        switch (std.posix.errno(std.c.sysctlbyname("kern.ttys", buffer.ptr, &len, null, 0))) {
            .SUCCESS => {},
            .NOMEM => continue,
            else => return error.FailedToQueryFreeTty,
        }
        if (len > buffer.len or len % record_size != 0)
            return error.VtAvailabilityUnknown;

        tty_records.items.len = len / record_size;
        return tty_records;
    }
    return error.FailedToQueryFreeTty;
}

fn queryDeviceName(device: std.c.dev_t, buffer: []u8) ?[]const u8 {
    var dev = device;
    var len = buffer.len;
    if (std.c.sysctlbyname("kern.devname", buffer.ptr, &len, &dev, @sizeOf(std.c.dev_t)) != 0)
        return null;
    return std.mem.sliceTo(buffer[0..len], 0);
}

pub fn parseTtyNumberFromPath(tty_path: []const u8) !u8 {
    const name = std.mem.cutPrefix(u8, tty_path, "/dev/") orelse
        return error.InvalidTtyPath;
    return parseTtyNumberFromName(name);
}

fn parseTtyNumberFromName(name: []const u8) !u8 {
    const suffix = std.mem.cutPrefix(u8, name, "ttyv") orelse
        return error.InvalidTtyPath;
    if (suffix.len == 0) return error.InvalidTtyPath;

    const tty_index = try std.fmt.parseInt(u8, suffix, 16);
    return std.math.add(u8, tty_index, 1) catch error.InvalidTty;
}
