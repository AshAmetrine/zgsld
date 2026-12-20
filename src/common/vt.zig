const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");

pub const platform = switch (builtin.os.tag) {
    .linux => @import("vt/linux.zig"),
    .freebsd => @import("vt/freebsd.zig"),
    else => @compileError("Unsupported platform"),
};

const log = std.log.scoped(.zgsld);
extern "c" fn getsid(pid: std.posix.pid_t) std.posix.pid_t;
extern "c" fn ttyname_r(fd: std.posix.fd_t, buf: [*]u8, buflen: usize) c_int;

// std.c.ioctl definition expects request to be c_int
// but for glibc/BSD, it should be c_ulong, so we use c.ioctl instead

pub fn parseVtNumber(value: []const u8) !u8 {
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidTty;
    }
    const number = std.fmt.parseUnsigned(u8, value, 10) catch return error.InvalidTty;
    if (number == 0) return error.InvalidTty;
    return number;
}

pub const Vt = union(enum) {
    unmanaged,
    current,
    number: u8,

    pub fn parse(raw: ?[]const u8) !Vt {
        const trimmed = std.mem.trim(u8, raw orelse "", " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "current")) return .current;
        if (std.mem.eql(u8, trimmed, "unmanaged")) return .unmanaged;

        const number = try std.fmt.parseUnsigned(u8, trimmed, 10);
        if (number == 0) return error.InvalidTty;
        return .{ .number = number };
    }

    pub fn ttyNumber(self: Vt, io: std.Io) ?u8 {
        switch (self) {
            .number => |vt_num| return vt_num,
            .current => if (queryCurrentTtyNumber(io)) |vt_num| return vt_num else |_| {},
            .unmanaged => {},
        }
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const tty_path = getInheritedTtyDevicePath(&path_buf) catch return null;
        return platform.parseTtyNumberFromPath(tty_path) catch null;
    }

    pub fn activate(self: Vt, io: std.Io) !void {
        const vt_num = switch (self) {
            .number => |vt_num| vt_num,
            .unmanaged, .current => return,
        };
        try platform.activate(io, vt_num);
    }

    pub const queryActiveTtyNumber = platform.queryActiveTtyNumber;

    /// Finds a free VT at or above the minimum without reserving it.
    /// Uses the allocator for temporary storage on FreeBSD.
    /// Returns error.NoAvailableVt if the kernel reports no free VTs, or
    /// error.VtAvailabilityUnknown if no suitable VT can be identified.
    pub fn queryFreeTtyNumber(
        allocator: std.mem.Allocator,
        io: std.Io,
        options: struct { minimum: u8 = 1 },
    ) !u8 {
        return platform.queryFreeTtyNumber(allocator, io, options.minimum);
    }

    pub fn waitActive(self: Vt, io: std.Io) !void {
        const number = switch (self) {
            .number => |number| number,
            .unmanaged, .current => return,
        };
        if (number == 0) return error.InvalidTty;
        const tty_file = try self.openDevice(io, .read_write);
        defer tty_file.close(io);
        try waitForActiveVt(tty_file.handle, number);
    }

    fn open(self: Vt, io: std.Io, mode: std.Io.Dir.OpenFileOptions.Mode) !std.Io.File {
        return switch (self) {
            .unmanaged, .current => openControllingTty(io, mode),
            .number => self.openDevice(io, mode),
        };
    }

    pub fn openDevice(self: Vt, io: std.Io, mode: std.Io.Dir.OpenFileOptions.Mode) !std.Io.File {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const tty_path = try self.resolveTtyDevicePath(io, &path_buf);
        return std.Io.Dir.openFileAbsolute(io, tty_path, .{ .mode = mode });
    }

    pub fn resolveTtyDevicePath(
        self: Vt,
        io: std.Io,
        buf: *[std.Io.Dir.max_path_bytes]u8,
    ) ![:0]const u8 {
        const number: ?u8 = switch (self) {
            .number => |number| number,
            .current => queryCurrentTtyNumber(io) catch |err| current: {
                log.warn("Failed to resolve current tty number: {s}", .{@errorName(err)});
                break :current null;
            },
            .unmanaged => null,
        };
        if (number) |vt_num| {
            if (platform.getTtyDevicePath(buf, vt_num)) |tty_path| {
                return tty_path;
            } else |err| {
                log.warn("Failed to resolve tty device path for VT {d}: {s}", .{
                    vt_num, @errorName(err),
                });
            }
        }

        if (getInheritedTtyDevicePath(buf)) |tty_path| {
            return tty_path;
        } else |err| {
            log.warn("Failed to resolve inherited tty device path: {s}", .{@errorName(err)});
        }

        return error.InvalidTtyPath;
    }

    pub fn normalize(self: Vt, io: std.Io) !void {
        if (self != .unmanaged) try self.setTextMode(io);
        self.resetTermios(io);
    }

    pub fn openSessionTty(self: Vt, io: std.Io) !std.Io.File {
        var tty_file = try self.openDevice(io, .read_write);
        errdefer if (tty_file.handle > 2) tty_file.close(io);

        if (!controllingTtyIsCurrentSession(tty_file.handle)) {
            try becomeSessionLeader();
            try attachControllingTty(tty_file.handle);
        }
        return tty_file;
    }

    pub fn watchInput(self: Vt, io: std.Io) !InputWatcher {
        return InputWatcher.init(self, io);
    }

    fn setTextMode(self: Vt, io: std.Io) !void {
        if (comptime builtin.os.tag != .linux) return;

        var tty_file = try self.open(io, .read_write);
        defer if (tty_file.handle > 2) tty_file.close(io);
        try platform.setTextMode(tty_file.handle);
    }

    fn resetTermios(self: Vt, io: std.Io) void {
        var tty_file = self.open(io, .read_write) catch return;
        defer if (tty_file.handle > 2) tty_file.close(io);

        var termios = tcgetattr(tty_file.handle) catch return;
        termios.c_lflag |= c.ISIG | c.ICANON | c.ECHO | c.ECHONL;
        tcsetattr(tty_file.handle, termios) catch {};
    }

    const InputWatcher = struct {
        file: std.Io.File,
        original: c.struct_termios,

        fn init(target_vt: Vt, io: std.Io) !InputWatcher {
            var tty_file = try target_vt.open(io, .read_write);
            errdefer tty_file.close(io);

            const original = try tcgetattr(tty_file.handle);
            var raw = original;
            raw.c_lflag &= ~@as(c.tcflag_t, c.ICANON | c.ECHO | c.ECHONL | c.ISIG);
            raw.c_cc[c.VMIN] = 0;
            raw.c_cc[c.VTIME] = 0;
            try tcsetattr(tty_file.handle, raw);

            return .{
                .file = tty_file,
                .original = original,
            };
        }

        pub fn deinit(self: *InputWatcher, io: std.Io) void {
            tcsetattr(self.file.handle, self.original) catch {};
            self.file.close(io);
        }

        pub fn waitForInput(self: *InputWatcher, timeout_ms: u64) !bool {
            var poll_fds = [1]std.posix.pollfd{.{
                .fd = self.file.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const timeout = std.math.lossyCast(i32, timeout_ms);
            const ready = try std.posix.poll(&poll_fds, timeout);
            return ready != 0 and (poll_fds[0].revents & std.posix.POLL.IN) != 0;
        }
    };
};

pub fn waitForActiveVt(tty_fd: std.posix.fd_t, vt_num: u8) !void {
    const wait_status = c.ioctl(tty_fd, c.VT_WAITACTIVE, @as(c_int, vt_num));
    if (wait_status != 0) return error.FailedToWaitForActiveTty;
}

// https://codeberg.org/ziglang/zig/issues/37228
fn tcgetattr(fd: std.posix.fd_t) std.posix.TermiosGetError!c.struct_termios {
    var termios = std.mem.zeroes(c.struct_termios);
    while (true) {
        switch (std.posix.errno(c.tcgetattr(fd, &termios))) {
            .SUCCESS => return termios,
            .INTR => continue,
            .BADF => unreachable,
            .NOTTY => return error.NotATerminal,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn tcsetattr(fd: std.posix.fd_t, termios: c.struct_termios) std.posix.TermiosSetError!void {
    while (true) {
        switch (std.posix.errno(c.tcsetattr(fd, c.TCSAFLUSH, &termios))) {
            .SUCCESS => return,
            .INTR => continue,
            .BADF, .INVAL => unreachable,
            .NOTTY => return error.NotATerminal,
            .IO => return error.ProcessOrphaned,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn getInheritedTtyDevicePath(buf: *[std.Io.Dir.max_path_bytes]u8) ![:0]const u8 {
    const inherited_fds = [_]std.posix.fd_t{
        std.posix.STDIN_FILENO,
        std.posix.STDOUT_FILENO,
        std.posix.STDERR_FILENO,
    };

    for (inherited_fds) |fd| {
        const tty_path = ttyPathFromFd(fd, buf) catch continue;
        if (std.mem.eql(u8, tty_path, "/dev/tty")) continue;
        return tty_path;
    }

    return error.NoInheritedTty;
}

fn ttyPathFromFd(fd: std.posix.fd_t, buf: *[std.Io.Dir.max_path_bytes]u8) ![:0]const u8 {
    const rc = ttyname_r(fd, @ptrCast(buf), buf.len);
    if (rc != 0) return std.posix.unexpectedErrno(@fromBackingInt(@intCast(rc)));

    const tty_path = std.mem.sliceTo(buf, 0);
    return buf[0..tty_path.len :0];
}

fn queryCurrentTtyNumber(io: std.Io) !u8 {
    var tty_file = try openControllingTty(io, .read_only);
    defer if (tty_file.handle > 2) tty_file.close(io);

    return platform.queryCurrentTtyNumber(tty_file.handle);
}

fn openControllingTty(io: std.Io, mode: std.Io.Dir.OpenFileOptions.Mode) !std.Io.File {
    return std.Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = mode });
}

fn controllingTtyIsCurrentSession(fd: std.posix.fd_t) bool {
    var tty_sid: std.posix.pid_t = undefined;
    if (c.ioctl(fd, c.TIOCGSID, &tty_sid) != 0) return false;

    const current_sid = getsid(0);
    return current_sid >= 0 and current_sid == tty_sid;
}

fn becomeSessionLeader() !void {
    switch (std.c.errno(std.c.setsid())) {
        .SUCCESS, .PERM => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn attachControllingTty(fd: std.posix.fd_t) !void {
    if (controllingTtyIsCurrentSession(fd)) return;

    const status = c.ioctl(fd, c.TIOCSCTTY, @as(c_int, 0));
    if (status != 0 and !controllingTtyIsCurrentSession(fd)) {
        return error.FailedToSetControllingTty;
    }
}

test "Vt.parse accepts valid strings" {
    const num_vt = try Vt.parse("7");
    try std.testing.expect(num_vt == .number);
    try std.testing.expectEqual(7, num_vt.number);

    const current = try Vt.parse("current");
    try std.testing.expect(current == .current);

    const unmanaged = try Vt.parse("unmanaged");
    try std.testing.expect(unmanaged == .unmanaged);
}

test "Vt.parse rejects invalid numbers" {
    try std.testing.expectError(error.InvalidTty, Vt.parse("0"));
    try std.testing.expectError(error.InvalidCharacter, Vt.parse("-1"));
    try std.testing.expectError(error.Overflow, Vt.parse("256"));
    try std.testing.expectError(error.InvalidCharacter, Vt.parse("abc"));
}
