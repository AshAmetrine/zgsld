const std = @import("std");
const build_options = @import("build_options");
const Auth = @import("auth");
const Runtime = @import("runtime/Runtime.zig");
const autologin = @import("runtime/autologin.zig");
const greeter = @import("runtime/greeter.zig");
const login = @import("runtime/login.zig");
const signals = @import("runtime/signals.zig");
const Connection = @import("Connection.zig");
const WorkerConfig = @import("WorkerConfig.zig");

const log = std.log.scoped(.zgsld_worker);

pub const Options = struct {
    worker_fd: std.posix.fd_t,
};

pub fn parseEnv(environ_map: *const std.process.Environ.Map) !?Options {
    const raw = environ_map.get("ZGSLD_WORKER_FD") orelse return null;
    const fd = std.fmt.parseInt(std.posix.fd_t, raw, 10) catch return error.InvalidWorkerFd;
    if (fd < 3) return error.InvalidWorkerFd;
    return .{ .worker_fd = fd };
}

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    opts: Options,
    auth: ?*Auth,
) !void {
    if (auth) |backend| {
        return runWithAuth(gpa, io, environ_map, opts, backend);
    }
    if (comptime build_options.native_auth) {
        const NativeAuth = @import("../../Auth/Native.zig").Backend;
        var backend = NativeAuth.init(gpa, .{ .environ = environ_map });
        defer backend.deinit();
        return runWithAuth(gpa, io, environ_map, opts, backend.auth());
    }
    return error.MissingAuthBackend;
}

fn runWithAuth(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    opts: Options,
    auth: *Auth,
) !void {
    signals.installHandlers();
    runWorker(gpa, io, environ_map, opts, auth) catch |err| {
        if (err == error.Shutdown or signals.shutdownRequested()) return;
        return err;
    };
}

fn runWorker(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    opts: Options,
    auth: *Auth,
) !void {
    var worker_conn = try Connection.init(io, .{
        .handle = opts.worker_fd,
        .flags = .{ .nonblocking = false },
    });
    defer worker_conn.deinit();
    var worker_config = try WorkerConfig.receive(gpa, io, opts.worker_fd, signals.shutdownRequested);
    defer worker_config.deinit(io);
    const value = &worker_config.value;
    const service_name = value.service_name;
    const runtime: Runtime = .{
        .allocator = gpa,
        .io = io,
        .worker_conn = &worker_conn,
        .env_map = environ_map,
        .auth = auth,
        .session_wrapper = value.session_wrapper,
        .logout_command = value.logout_command,
        .vt = value.vt,
        .greeter_vt = value.greeter_vt,
        .x11 = if (build_options.x11_support) value.x11.? else {},
    };
    switch (value.session) {
        .greeter => try greeter.run(&runtime, &worker_config),
        .user => {
            // Login owns and closes its IPC file from this point onward.
            const file = worker_config.takeUserFile();
            try login.run(&runtime, .{ .service_name = service_name, .ipc_socket = file });
        },
        .autologin => |settings| try autologin.run(&runtime, .{
            .service_name = service_name,
            .user = settings.username,
            .info = .{
                .session_type = settings.session_type,
                .command = settings.command,
            },
        }),
    }
}
