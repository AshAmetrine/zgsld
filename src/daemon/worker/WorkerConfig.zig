const std = @import("std");
const zbor = @import("zbor");
const common = @import("common");
const Config = common.Config;
const ipc = @import("ipc");
const Login = @import("login");
const build_options = @import("build_options");
const Endpoint = @import("../Endpoint.zig");
const Resolved = @import("../session.zig").Resolved;
const WorkerConfig = @This();

service_name: [:0]const u8,
session_wrapper: Config.SessionConfig.Wrapper = .none,
logout_command: ?[:0]const u8 = null,
vt: Config.Vt,
greeter_vt: ?u8 = null,
x11: ?Config.X11Config = null,
session: Session,

pub const Session = union(enum(u8)) {
    user: struct {
        socket: std.Io.File,
        autologin: ?Login.Autologin,
    },
    greeter: struct {
        username: [:0]const u8,
        info: ipc.SessionInfo,
        launch: Endpoint.Launch,
    },
    autologin: Autologin,

    pub fn inheritedFiles(self: *const Session) []const std.Io.File {
        return switch (self.*) {
            .user => |*settings| (&settings.socket)[0..1],
            .greeter => |settings| settings.launch.inherit_files,
            .autologin => &.{},
        };
    }
};

pub const Autologin = struct {
    username: [:0]const u8,
    session: Resolved,
    authenticate: bool,
};

pub fn init(config: Config, worker_session: Session) WorkerConfig {
    const session_class = std.meta.activeTag(worker_session);
    const greeter_vt = if (build_options.x11_support and
        session_class != .greeter and config.greeter.session_type != .x11 and
        config.vt == .number and config.x11.vt != null and config.x11.vt != config.vt.number)
        config.vt.number
    else
        null;
    return .{
        .service_name = switch (session_class) {
            .greeter => config.greeter.service_name orelse config.session.service_name,
            .autologin => config.autologin.service_name,
            .user => config.session.service_name,
        },
        .session_wrapper = if (session_class == .greeter) .none else config.session.wrapper,
        .vt = config.vt,
        .greeter_vt = greeter_vt,
        .logout_command = if (session_class == .greeter) null else config.session.logout_command,
        .x11 = if (build_options.x11_support) config.x11 else null,
        .session = worker_session,
    };
}

pub fn validate(self: *const WorkerConfig, worker_fd: std.posix.fd_t) !void {
    if (self.session == .greeter and self.session_wrapper != .none) return error.InvalidStartup;
    try self.session_wrapper.validate();
    if (self.logout_command) |command| {
        if (std.mem.findScalar(u8, command, 0) != null) return error.InvalidStartup;
        if (self.session == .greeter) return error.InvalidStartup;
    }
    if (self.service_name.len == 0 or
        std.mem.findScalar(u8, self.service_name, 0) != null)
    {
        return error.InvalidStartup;
    }
    const vt = self.vt;
    if (vt == .number and vt.number == 0) return error.InvalidTty;
    if (self.greeter_vt) |number| {
        if (number == 0) return error.InvalidTty;
        if (!build_options.x11_support or self.session == .greeter) return error.InvalidStartup;
    }
    if (build_options.x11_support) {
        const x11 = self.x11 orelse return error.InvalidStartup;
        try ipc.SessionInfo.validateArgv(x11.command);
        if (x11.vt) |number| {
            if (number == 0) return error.InvalidTty;
        }
        if (x11.startup_timeout_seconds == 0) return error.InvalidX11StartupTimeout;
    } else if (self.x11 != null) return error.InvalidStartup;
    switch (self.session) {
        .user => {},
        .greeter => |settings| {
            if (settings.username.len == 0 or std.mem.findScalar(u8, settings.username, 0) != null) {
                return error.InvalidStartup;
            }
            try settings.info.validate(build_options.x11_support);
            for (settings.launch.environment) |variable| {
                if (!std.process.Environ.Map.validateKeyForPut(variable.name) or
                    std.mem.findScalar(u8, variable.value, 0) != null)
                {
                    return error.InvalidGreeterEnvironment;
                }
            }
        },
        .autologin => |settings| {
            if (settings.username.len == 0) return error.NullAutologinUser;
            if (std.mem.findScalar(u8, settings.username, 0) != null) return error.InvalidStartup;
            try settings.session.validate();
        },
    }

    const files = self.session.inheritedFiles();
    for (files, 0..) |file, i| {
        if (file.handle < 3 or file.handle == worker_fd) return error.InvalidStartupFile;
        for (files[0..i]) |previous| {
            if (file.handle == previous.handle) return error.DuplicateStartupFile;
        }
    }
}

pub const Received = struct {
    value: WorkerConfig = undefined,
    arena: std.heap.ArenaAllocator,
    files_owned: bool = false,

    pub fn takeUserFile(self: *Received) std.Io.File {
        std.debug.assert(self.files_owned);
        const file = self.value.session.user.socket;
        self.files_owned = false;
        return file;
    }

    pub fn takeGreeterLaunch(self: *Received) Endpoint.Launch {
        std.debug.assert(self.files_owned);
        const launch = self.value.session.greeter.launch;
        self.files_owned = false;
        return launch;
    }

    pub fn closeFiles(self: *Received, io: std.Io) void {
        if (!self.files_owned) return;
        self.files_owned = false;
        std.Io.File.closeMany(io, self.value.session.inheritedFiles());
    }

    pub fn deinit(self: *Received, io: std.Io) void {
        self.closeFiles(io);
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Cancelled = *const fn () bool;

pub fn send(
    self: *const WorkerConfig,
    allocator: std.mem.Allocator,
    fd: std.posix.fd_t,
    cancelled: Cancelled,
) !void {
    try self.validate(fd);
    var encoded = std.Io.Writer.Allocating.init(allocator);
    defer {
        std.crypto.secureZero(u8, encoded.written());
        encoded.deinit();
    }
    try zbor.stringify(self.*, .{}, &encoded.writer);
    const len = std.math.cast(u32, encoded.written().len) orelse return error.InvalidStartup;
    var header: [@sizeOf(u32)]u8 = undefined;
    std.mem.writeInt(u32, &header, len, .little);
    try sendAll(fd, &header, cancelled);
    try sendAll(fd, encoded.written(), cancelled);
}

pub fn receive(
    allocator: std.mem.Allocator,
    io: std.Io,
    fd: std.posix.fd_t,
    cancelled: Cancelled,
) !Received {
    var result: Received = .{ .arena = .init(allocator) };
    errdefer result.deinit(io);
    var encoded = std.Io.Writer.Allocating.init(allocator);
    defer {
        std.crypto.secureZero(u8, encoded.written());
        encoded.deinit();
    }
    var header: [@sizeOf(u32)]u8 = undefined;
    var pos: usize = 0;
    while (pos < header.len) {
        pos += try receiveSome(fd, header[pos..], cancelled);
    }
    const len = std.mem.readInt(u32, &header, .little);
    if (len == 0) return error.InvalidStartup;
    // Grow with the received bytes and leave any following record on the socket.
    while (encoded.written().len < len) {
        const remaining = len - encoded.written().len;
        try encoded.ensureUnusedCapacity(@min(remaining, 4096));
        const buffer = encoded.writer.unusedCapacitySlice();
        const count = try receiveSome(fd, buffer[0..@min(buffer.len, remaining)], cancelled);
        encoded.writer.advance(count);
    }
    result.value = try ipc.cbor.decode(WorkerConfig, encoded.written(), result.arena.allocator());
    try result.value.validate(fd);
    for (result.value.session.inheritedFiles()) |file| {
        try common.setCloseOnExec(file.handle);
    }
    result.files_owned = true;
    return result;
}

fn waitReady(fd: std.posix.fd_t, events: c_short, cancelled: Cancelled) !void {
    var fds = [_]std.c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    while (true) {
        if (cancelled()) return error.Shutdown;
        const rc = std.c.poll(&fds, fds.len, 100);
        if (rc > 0) return;
        if (rc < 0 and std.c.errno(rc) != .INTR) return error.StartupTransferFailed;
    }
}

fn sendAll(fd: std.posix.fd_t, bytes: []const u8, cancelled: Cancelled) !void {
    var remaining = bytes;
    while (remaining.len != 0) {
        if (cancelled()) return error.Shutdown;
        const flags = std.c.MSG.NOSIGNAL | std.c.MSG.DONTWAIT;
        const rc = std.c.send(fd, remaining.ptr, remaining.len, flags);
        if (rc > 0) {
            remaining = remaining[@intCast(rc)..];
            continue;
        }
        if (rc == 0) return error.StartupTransferFailed;
        switch (std.c.errno(rc)) {
            .INTR => continue,
            .AGAIN => try waitReady(fd, std.c.POLL.OUT, cancelled),
            else => return error.StartupTransferFailed,
        }
    }
}

fn receiveSome(fd: std.posix.fd_t, bytes: []u8, cancelled: Cancelled) !usize {
    while (true) {
        if (cancelled()) return error.Shutdown;
        const rc = std.c.recv(fd, bytes.ptr, bytes.len, std.c.MSG.DONTWAIT);
        if (rc == 0) return error.EndOfStream;
        if (rc > 0) return @intCast(rc);
        switch (std.c.errno(rc)) {
            .INTR => continue,
            .AGAIN => try waitReady(fd, std.c.POLL.IN, cancelled),
            else => return error.StartupTransferFailed,
        }
    }
}
