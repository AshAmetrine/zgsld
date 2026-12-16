const std = @import("std");
const builtin = @import("builtin");
pub const ipc = @import("ipc");
pub const Auth = @import("auth");
pub const Worker = @import("common").Worker;
pub const Endpoint = @import("daemon/Endpoint.zig");
pub const UnixListener = @import("daemon/UnixListener.zig");
pub const ProcessContext = @import("common").ProcessContext;
const SocketPair = @import("common").SocketPair;
const worker = @import("daemon/worker.zig");
const WorkerConfig = @import("daemon/worker/WorkerConfig.zig");
const Shutdown = @import("daemon/Shutdown.zig");
const relay = @import("daemon/relay.zig");
const autologin = @import("daemon/autologin.zig");
const session = @import("daemon/session.zig");
const log = std.log.scoped(.zgsld);
pub const Config = @import("common").Config;
const build_options = @import("build_options");

test {
    _ = session;
}

pub const RunOptions = struct {
    /// Borrowed for the duration of run. The endpoint must remain at a stable address.
    endpoint: ?*Endpoint = null,
    config: Config,
};

pub const DispatchOptions = struct {
    daemon: *const fn (std.process.Init) anyerror!void,
    greeter: ?*const fn (std.process.Init) anyerror!void = null,
    worker: ?*const fn (std.process.Init, Worker) anyerror!void = null,
};

/// Dispatches workers first, then the supplied greeter for an inherited socket,
/// or the daemon. Without a greeter callback, normal startup always enters the daemon.
pub fn dispatch(init: std.process.Init, opts: DispatchOptions) !void {
    if (try worker.runtime.parseWorkerFd(init.environ_map)) |worker_fd| {
        const run_worker = opts.worker orelse
            return worker.runtime.run(.fromInit(&init), worker_fd, null);
        var execution: WorkerExecution = .{
            .process = .fromInit(&init),
            .worker_fd = worker_fd,
        };
        const requested: Worker = .{
            .context = &execution,
            .runFn = WorkerExecution.run,
        };
        try run_worker(init, requested);
        if (!execution.started) return error.WorkerNotRun;
        return;
    }
    if (opts.greeter) |run_greeter| {
        if (init.environ_map.contains("ZGSLD_SOCK")) return run_greeter(init);
    }
    return opts.daemon(init);
}

const WorkerExecution = struct {
    process: ProcessContext,
    worker_fd: std.posix.fd_t,
    started: bool = false,

    fn run(ctx: *anyopaque, auth: ?*Auth) !void {
        const self: *WorkerExecution = @ptrCast(@alignCast(ctx));
        if (self.started) return error.WorkerAlreadyRun;
        self.started = true;
        try worker.runtime.run(self.process, self.worker_fd, auth);
    }
};

pub fn run(process: ProcessContext, opts: RunOptions) !void {
    try opts.config.session.validate();

    var exe_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe_path_len = try std.process.executablePath(process.io, &exe_path_buf);
    const exe_path = exe_path_buf[0..exe_path_len];

    if (build_options.x11_support and opts.config.x11.startup_timeout_seconds == 0) {
        return error.InvalidX11StartupTimeout;
    }
    if (!build_options.x11_support and opts.config.greeter.session_type == .x11) {
        log.err("Greeter X11 session type requested, but zgsld was built without X11 support", .{});
        return error.X11UnsupportedBuild;
    }
    if (!userExists(opts.config.greeter.user)) {
        log.err("Greeter user not found: {s}", .{opts.config.greeter.user});
        return error.GreeterUserNotFound;
    }

    // Wait before catching SIGTERM so it can stop the daemon during the ioctl.
    if (!opts.config.switch_vt) try opts.config.vt.waitActive(process.io);

    var shutdown = try Shutdown.init(process.gpa, process.io);
    defer shutdown.deinit();
    try shutdown.start();

    runSessions(process, opts, exe_path, &shutdown) catch |err| {
        if (Shutdown.shutdownRequested()) return;
        return err;
    };
}

fn runSessions(
    process: ProcessContext,
    opts: RunOptions,
    exe_path: []const u8,
    shutdown: *Shutdown,
) !void {
    if (opts.config.switch_vt) try opts.config.vt.activate(process.io);
    try opts.config.vt.normalize(process.io);

    if (Shutdown.shutdownRequested()) return;
    var autologin_arena: std.heap.ArenaAllocator = .init(process.gpa);
    defer autologin_arena.deinit();
    var autologin_session = try resolveAutologin(process, opts.config, autologin_arena.allocator());
    if (opts.config.autologin.mode == .daemon) {
        if (autologin_session) |settings| {
            try runAutologin(process, exe_path, opts.config, shutdown, &autologin_arena, settings);
        }
        autologin_session = null;
    }
    if (autologin_session == null) {
        _ = autologin_arena.reset(.free_all);
    }
    if (Shutdown.shutdownRequested()) return;

    const greeter = opts.config.greeter;
    try ipc.SessionInfo.validateArgv(greeter.command);
    const wrapped_argv = if (greeter.wrapper.len != 0)
        try std.mem.concat(process.gpa, []const u8, &.{ greeter.wrapper, greeter.command })
    else
        null;
    defer if (wrapped_argv) |argv| process.gpa.free(argv);
    const greeter_argv = wrapped_argv orelse greeter.command;

    var default_endpoint = Endpoint.Zgsld.init(.{});
    defer default_endpoint.deinit(process.io);
    const endpoint = opts.endpoint orelse &default_endpoint.interface;

    while (true) {
        defer opts.config.vt.normalize(process.io) catch {};
        if (Shutdown.shutdownRequested()) return;

        const session_worker: ?*Shutdown.Worker = blk: {
            const launch = try endpoint.prepare(process.io);
            defer endpoint.close(process.io);
            const greeter_worker = try spawnWorker(
                process,
                exe_path,
                opts.config,
                shutdown,
                .{ .greeter = .{ .launch = launch, .argv = greeter_argv } },
            );
            defer shutdown.stop(greeter_worker);
            shutdown.setEndpoint(.{ .interface = endpoint, .worker = greeter_worker });
            defer shutdown.setEndpoint(null);

            while (true) {
                if (Shutdown.shutdownRequested()) return;
                const connection = try endpoint.connect(process.io) orelse
                    return error.GreeterError;

                const session_socks = try SocketPair.init();
                var read_buf: [4096]u8 = undefined;
                var write_buf: [4096]u8 = undefined;
                var worker_connection: ipc.StreamConnection = undefined;
                worker_connection.initSocket(
                    process.io,
                    session_socks.parent,
                    &read_buf,
                    &write_buf,
                    .{ .capabilities = .{} },
                );
                defer worker_connection.interface.close(process.io);
                const user_worker = try spawnWorker(
                    process,
                    exe_path,
                    opts.config,
                    shutdown,
                    .{ .user = session_socks },
                );
                errdefer shutdown.stop(user_worker);

                switch (try relay.run(
                    process.io,
                    process.gpa,
                    opts.config.session,
                    connection,
                    &worker_connection.interface,
                    shutdown,
                    greeter_worker,
                    if (autologin_session) |settings| .{
                        .user = settings.username,
                        .timeout_seconds = opts.config.autologin.timeout_seconds,
                    } else null,
                    autologin_arena.allocator(),
                )) {
                    .disconnected => shutdown.stop(user_worker),
                    .session_started => break :blk user_worker,
                    .autologin => |override| {
                        if (override) |resolved| autologin_session.?.session = resolved;
                        shutdown.stop(user_worker);
                        shutdown.requestStop(greeter_worker, 5);
                        shutdown.waitChecked(greeter_worker) catch |err| switch (err) {
                            error.WorkerError => {},
                            else => return err,
                        };
                        break :blk null;
                    },
                }
            }
        };
        defer autologin_session = null;
        const user_worker = session_worker orelse {
            if (Shutdown.shutdownRequested()) return;
            runAutologinWorker(
                process,
                exe_path,
                opts.config,
                shutdown,
                &autologin_arena,
                autologin_session.?,
            ) catch |err| {
                log.warn("Could not start autologin: {s}; starting greeter", .{@errorName(err)});
            };
            continue;
        };
        _ = autologin_arena.reset(.free_all);
        defer shutdown.stop(user_worker);
        shutdown.waitChecked(user_worker) catch |err| switch (err) {
            error.WorkerError => {
                if (Shutdown.shutdownRequested()) return;
                log.err("Session worker failed; returning to greeter", .{});
            },
            else => return err,
        };
    }
}

const WorkerOptions = union(enum) {
    user: SocketPair,
    greeter: struct {
        launch: Endpoint.Launch,
        argv: []const []const u8,
    },
    autologin: WorkerConfig.Autologin,
};

fn spawnWorker(
    process: ProcessContext,
    exe_path: []const u8,
    config: Config,
    shutdown: *Shutdown,
    opts: WorkerOptions,
) !*Shutdown.Worker {
    defer if (opts == .user) opts.user.child.close(process.io);
    const worker_config: WorkerConfig = .init(config, switch (opts) {
        .user => |socks| .{ .user = socks.child },
        .greeter => |greeter| .{ .greeter = .{
            .username = config.greeter.user,
            .info = .{
                .session_type = config.greeter.session_type,
                .argv = greeter.argv,
            },
            .launch = greeter.launch,
        } },
        .autologin => |settings| .{ .autologin = settings },
    });
    const spawned = blk: {
        const sockets = try SocketPair.init();
        defer sockets.child.close(process.io);
        errdefer sockets.parent.close(process.io);
        var proc = try worker.process.spawn(.{
            .allocator = process.gpa,
            .io = process.io,
            .env_map = process.environ_map,
            .worker_path = exe_path,
            .worker_config = &worker_config,
            .worker_file = sockets.child,
        });
        errdefer {
            std.posix.kill(proc.id.?, .KILL) catch {};
            _ = proc.wait(process.io) catch {};
        }
        break :blk try shutdown.addWorker(
            proc,
            sockets.parent,
            if (opts == .user) opts.user.parent else null,
        );
    };
    errdefer shutdown.stop(spawned);
    worker_config.send(process.gpa, spawned.socket, Shutdown.shutdownRequested) catch |err| {
        // Release a worker waiting for an incomplete startup before reaping it.
        _ = std.c.shutdown(spawned.socket, std.c.SHUT.WR);
        return err;
    };
    return spawned;
}

fn resolveAutologin(
    process: ProcessContext,
    config: Config,
    arena: std.mem.Allocator,
) !?WorkerConfig.Autologin {
    const username = config.autologin.user orelse return null;
    if (username.len == 0) return null;
    if (!userExists(username)) {
        log.warn("Autologin user not found: {s}; starting greeter", .{username});
        return null;
    }
    const target = config.autologin.session orelse {
        log.warn("Autologin session is unset; starting greeter", .{});
        return null;
    };

    const resolved = session.resolve(
        process.gpa,
        arena,
        process.io,
        config.session.session_dirs,
        target,
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            if (Shutdown.shutdownRequested()) return null;
            log.warn("Could not resolve autologin session: {s}; starting greeter", .{
                @errorName(err),
            });
            return null;
        },
    };

    return .{
        .username = username,
        .session = resolved,
        .authenticate = config.autologin.authenticate,
    };
}

fn runAutologin(
    process: ProcessContext,
    exe_path: []const u8,
    config: Config,
    shutdown: *Shutdown,
    arena: *std.heap.ArenaAllocator,
    autologin_session: WorkerConfig.Autologin,
) !void {
    if (!autologin.createMarker(process.io)) return;
    defer config.vt.normalize(process.io) catch {};

    if (config.autologin.timeout_seconds != 0) {
        const interrupted = waitAutologinCountdown(
            process.io,
            config.vt,
            config.autologin.timeout_seconds,
        ) catch |err| {
            if (Shutdown.shutdownRequested()) return;
            log.warn("Failed to watch for autologin interruption: {s}", .{@errorName(err)});
            return;
        };
        if (Shutdown.shutdownRequested()) return;
        if (interrupted) {
            log.debug("Autologin interrupted; starting greeter", .{});
            return;
        }
    }

    try runAutologinWorker(process, exe_path, config, shutdown, arena, autologin_session);
}

fn runAutologinWorker(
    process: ProcessContext,
    exe_path: []const u8,
    config: Config,
    shutdown: *Shutdown,
    arena: *std.heap.ArenaAllocator,
    autologin_session: WorkerConfig.Autologin,
) !void {
    const autologin_proc = blk: {
        defer _ = arena.reset(.free_all);
        if (Shutdown.shutdownRequested()) return;
        log.debug("Spawning Autologin worker...", .{});
        break :blk try spawnWorker(
            process,
            exe_path,
            config,
            shutdown,
            .{ .autologin = autologin_session },
        );
    };
    defer shutdown.stop(autologin_proc);

    shutdown.waitChecked(autologin_proc) catch |err| {
        if (Shutdown.shutdownRequested()) return;
        log.warn("Autologin failed: {s}", .{@errorName(err)});
    };
}

fn waitAutologinCountdown(io: std.Io, vt: Config.Vt, timeout_seconds: u16) !bool {
    var watcher = try vt.watchInput(io);
    defer watcher.deinit(io);
    defer clearAutologinCountdown(io, &watcher.file);

    var remaining = timeout_seconds;
    while (remaining > 0) : (remaining -= 1) {
        writeAutologinCountdown(io, &watcher.file, remaining);
        const interrupted = try watcher.waitForInput(std.time.ms_per_s);
        if (Shutdown.shutdownRequested() or interrupted) return true;
    }
    return false;
}

fn writeAutologinCountdown(io: std.Io, tty_file: *std.Io.File, remaining_seconds: u16) void {
    var buf: [128]u8 = undefined;
    const msg = std.mem.print(
        &buf,
        "\rLaunching session in {d}... (Press any key to interrupt)\x1b[K",
        .{remaining_seconds},
    ) catch return;
    tty_file.writeStreamingAll(io, msg) catch return;
}

fn clearAutologinCountdown(io: std.Io, tty_file: *std.Io.File) void {
    tty_file.writeStreamingAll(io, "\r\x1b[K") catch return;
}

fn userExists(user: [:0]const u8) bool {
    return std.c.getpwnam(user) != null;
}
