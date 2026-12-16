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
const ProcessContext = @import("common").ProcessContext;

const log = std.log.scoped(.zgsld_worker);

pub fn parseWorkerFd(environ_map: *const std.process.Environ.Map) !?std.posix.fd_t {
    const raw = environ_map.get("ZGSLD_WORKER_FD") orelse return null;
    const fd = std.fmt.parseInt(std.posix.fd_t, raw, 10) catch return error.InvalidWorkerFd;
    if (fd < 3) return error.InvalidWorkerFd;
    return fd;
}

pub fn run(process: ProcessContext, worker_fd: std.posix.fd_t, auth: ?*Auth) !void {
    if (auth) |backend| {
        return runWithAuth(process, worker_fd, backend);
    }
    if (comptime build_options.native_auth) {
        const NativeAuth = @import("../../Auth/Native.zig").Backend;
        var backend = NativeAuth.init(process.gpa, .{ .environ = process.environ_map });
        defer backend.deinit();
        return runWithAuth(process, worker_fd, backend.auth());
    }
    return error.MissingAuthBackend;
}

fn runWithAuth(process: ProcessContext, worker_fd: std.posix.fd_t, auth: *Auth) !void {
    signals.installHandlers();
    runWorker(process, worker_fd, auth) catch |err| {
        if (err == error.Shutdown or signals.shutdownRequested()) return;
        return err;
    };
}

fn runWorker(process: ProcessContext, worker_fd: std.posix.fd_t, auth: *Auth) !void {
    var worker_conn = try Connection.init(process.io, .{
        .handle = worker_fd,
        .flags = .{ .nonblocking = false },
    });
    defer worker_conn.deinit();
    var worker_config = try WorkerConfig.receive(
        process.gpa,
        process.io,
        worker_fd,
        signals.shutdownRequested,
    );
    defer worker_config.deinit(process.io);
    const value = &worker_config.value;
    const service_name = value.service_name;
    const runtime: Runtime = .{
        .allocator = process.gpa,
        .io = process.io,
        .worker_conn = &worker_conn,
        .env_map = process.environ_map,
        .auth = auth,
        .session_wrapper = value.session_wrapper,
        .logout_command = value.logout_command,
        .vt = value.vt,
        .greeter_vt = value.greeter_vt,
        .x11 = if (build_options.x11_support) value.x11.? else {},
    };
    switch (value.session) {
        .greeter => try greeter.run(&runtime, &worker_config),
        .user => |settings| {
            // Login owns and closes its IPC file from this point onward.
            const file = worker_config.takeUserFile();
            try login.run(&runtime, .{
                .service_name = service_name,
                .ipc_socket = file,
                .autologin = settings.autologin,
            });
        },
        .autologin => |settings| try autologin.run(&runtime, service_name, settings),
    }
}
