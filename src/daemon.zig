const std = @import("std");
pub const ipc = @import("ipc");
pub const preview = @import("preview");
pub const Auth = @import("auth");
pub const Worker = @import("common").Worker;
pub const Endpoint = @import("daemon/Endpoint.zig");
pub const ProcessContext = @import("common").ProcessContext;
const SocketPair = @import("common").SocketPair;
const worker = @import("daemon/worker.zig");
const WorkerConfig = @import("daemon/worker/WorkerConfig.zig");
const Shutdown = @import("daemon/Shutdown.zig");
const relay = @import("daemon/relay.zig");
const log = std.log.scoped(.zgsld);
pub const Config = @import("common").Config;
const build_options = @import("build_options");

pub const RunOptions = struct {
    /// Borrowed for the duration of run. The endpoint must remain at a stable address.
    endpoint: ?*Endpoint = null,
    config: Config,
};

/// Handles child processes started by the daemon to run greeters and user sessions
/// Call this before anything else in `main`.
/// Continue normal startup if it returns false. Otherwise, return from `main`.
pub fn runWorkerIfRequested(process: ProcessContext) !bool {
    return runWorkerWithCallback(process, null);
}

pub const WorkerCallback = *const fn (Worker) anyerror!void;

pub fn runWorkerWithCallback(process: ProcessContext, callback: ?WorkerCallback) !bool {
    const opts = try worker.runtime.parseEnv(process.environ_map) orelse return false;
    var execution: WorkerExecution = .{ .process = process, .opts = opts };
    const requested: Worker = .{
        .process = process,
        .context = &execution,
        .runFn = WorkerExecution.run,
    };
    if (callback) |run_worker| {
        try run_worker(requested);
        if (!execution.started) return error.WorkerNotRun;
    } else {
        try requested.run(.{});
    }
    return true;
}

const WorkerExecution = struct {
    process: ProcessContext,
    opts: worker.runtime.Options,
    started: bool = false,

    fn run(ctx: *anyopaque, auth: ?*Auth) !void {
        const self: *WorkerExecution = @ptrCast(@alignCast(ctx));
        if (self.started) return error.WorkerAlreadyRun;
        self.started = true;
        try worker.runtime.run(
            self.process.gpa,
            self.process.io,
            self.process.environ_map,
            self.opts,
            auth,
        );
    }
};

pub fn run(process: ProcessContext, opts: RunOptions) !void {
    var exe_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe_path_len = try std.process.executablePath(process.io, &exe_path_buf);
    const exe_path = exe_path_buf[0..exe_path_len];

    if (build_options.x11_support and opts.config.x11.startup_timeout_seconds == 0) {
        return error.InvalidX11StartupTimeout;
    }

    var shutdown = try Shutdown.init(process.io);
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
    if (!build_options.x11_support and opts.config.greeter.session_type == .x11) {
        log.err("Greeter X11 session type requested, but zgsld was built without X11 support", .{});
        return error.X11UnsupportedBuild;
    }

    if (!userExists(opts.config.greeter.user)) {
        log.err("Greeter user not found: {s}", .{opts.config.greeter.user});
        return error.GreeterUserNotFound;
    }

    try opts.config.vt.normalize(process.io);

    if (shouldRunAutologin(opts.config)) {
        defer opts.config.vt.normalize(process.io) catch {};
        if (Shutdown.shutdownRequested()) return;
        try runAutologin(process, exe_path, opts.config, shutdown);
        if (Shutdown.shutdownRequested()) return;
    }

    var default_endpoint = Endpoint.Zgsld.init(.{});
    defer default_endpoint.deinit(process.io);
    const endpoint = opts.endpoint orelse &default_endpoint.interface;

    while (true) {
        defer opts.config.vt.normalize(process.io) catch {};
        if (Shutdown.shutdownRequested()) return;

        const session_worker = blk: {
            const launch = try endpoint.prepare(process.io);
            defer endpoint.close(process.io);
            const greeter_worker = try spawnWorker(process, exe_path, opts.config, shutdown, .{
                .session_class = .greeter,
                .greeter_launch = launch,
            });
            defer shutdown.stop(greeter_worker);
            shutdown.setEndpoint(endpoint, greeter_worker);
            defer shutdown.setEndpoint(null, null);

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
                    .{},
                );
                defer worker_connection.interface.close(process.io);
                const session = try spawnWorker(process, exe_path, opts.config, shutdown, .{
                    .session_class = .user,
                    .ipc_socks = session_socks,
                });
                errdefer shutdown.stop(session);

                switch (try relay.run(
                    process.io,
                    connection,
                    &worker_connection.interface,
                    shutdown,
                    greeter_worker,
                )) {
                    .disconnected => shutdown.stop(session),
                    .session_started => break :blk session,
                }
            }
        };
        defer shutdown.stop(session_worker);
        shutdown.waitChecked(session_worker) catch |err| switch (err) {
            error.WorkerError => {
                if (Shutdown.shutdownRequested()) return;
                log.err("Session worker failed; returning to greeter", .{});
            },
            else => return err,
        };
    }
}

const WorkerOptions = struct {
    session_class: WorkerConfig.Session.Class,
    ipc_socks: ?SocketPair = null,
    greeter_launch: ?Endpoint.Launch = null,
};

fn spawnWorker(
    process: ProcessContext,
    exe_path: []const u8,
    config: Config,
    shutdown: *Shutdown,
    opts: WorkerOptions,
) !*Shutdown.Worker {
    defer if (opts.ipc_socks) |socks| socks.child.close(process.io);
    const worker_config = try WorkerConfig.init(
        config,
        opts.session_class,
        if (opts.ipc_socks) |socks| socks.child else null,
        opts.greeter_launch,
    );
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
            if (opts.ipc_socks) |socks| socks.parent else null,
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

fn runAutologin(
    process: ProcessContext,
    exe_path: []const u8,
    config: Config,
    shutdown: *Shutdown,
) !void {
    const autologin = config.autologin;

    if (autologin.timeout_seconds != 0) {
        try config.vt.activate(process.io);
        var watcher = config.vt.watchInput(process.io) catch |err| {
            if (Shutdown.shutdownRequested()) return;
            log.warn("Failed to watch for autologin interruption: {s}", .{@errorName(err)});
            return;
        };
        defer watcher.deinit(process.io);

        const interrupted = waitAutologinCountdown(
            process.io,
            &watcher,
            autologin.timeout_seconds,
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

    if (Shutdown.shutdownRequested()) return;

    log.debug("Spawning Autologin worker...", .{});
    const autologin_proc = try spawnWorker(process, exe_path, config, shutdown, .{
        .session_class = .autologin,
    });
    defer shutdown.stop(autologin_proc);

    shutdown.waitChecked(autologin_proc) catch |err| {
        if (Shutdown.shutdownRequested()) return;
        log.warn("Autologin failed: {s}", .{@errorName(err)});
    };
}

fn waitAutologinCountdown(io: std.Io, watcher: *Config.Vt.InputWatcher, timeout_seconds: u64) !bool {
    defer clearAutologinCountdown(io, &watcher.file);

    var remaining = timeout_seconds;
    while (remaining > 0) : (remaining -= 1) {
        writeAutologinCountdown(io, &watcher.file, remaining);
        const interrupted = try watcher.waitForInput(std.time.ms_per_s);
        if (Shutdown.shutdownRequested() or interrupted) return true;
    }
    return false;
}

fn writeAutologinCountdown(io: std.Io, tty_file: *std.Io.File, remaining_seconds: u64) void {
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

fn shouldRunAutologin(config: Config) bool {
    const autologin = config.autologin;
    const autologin_user = autologin.user orelse return false;
    if (autologin_user.len == 0) return false;

    if (!build_options.x11_support and autologin.session_type == .x11) {
        log.warn("Autologin X11 session type requested, but zgsld was built without X11 support; starting greeter instead", .{});
        return false;
    }

    if (!userExists(autologin_user)) {
        log.warn("Autologin user not found: {s}; starting greeter instead", .{autologin_user});
        return false;
    }

    const autologin_cmd = autologin.command orelse {
        log.warn("Autologin command is unset; starting greeter instead", .{});
        return false;
    };
    if (autologin_cmd.len == 0) {
        log.warn("Autologin command is empty; starting greeter instead", .{});
        return false;
    }

    return true;
}

fn userExists(user: [:0]const u8) bool {
    return std.c.getpwnam(user) != null;
}
