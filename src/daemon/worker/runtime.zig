const std = @import("std");
const build_options = @import("build_options");
const locale = @import("runtime/locale.zig");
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
) !void {
    signals.installHandlers();
    runWorker(gpa, io, environ_map, opts) catch |err| {
        if (err == error.Shutdown or signals.shutdownRequested()) return;
        return err;
    };
}

fn runWorker(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    opts: Options,
) !void {
    if (std.c.setlocale(locale.all, "") == null) {
        log.warn("Failed to initialize locale", .{});
    }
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
        .vt = value.vt,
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
                .command = .{ .session_cmd = settings.command, .source_profile = true },
            },
        }),
    }
}
