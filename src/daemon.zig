const std = @import("std");
pub const ipc = @import("ipc");
pub const preview = @import("preview");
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

const SpawnedWorkers = struct {
    session: *Shutdown.Worker,
    greeter: *Shutdown.Worker,
    session_file: std.Io.File,
};

pub const RunOptions = struct {
    /// Borrowed for the duration of run. The endpoint must remain at a stable address.
    endpoint: ?*Endpoint = null,
    config: Config,
};

/// Handles child processes started by the daemon to run greeters and user sessions
/// Call this before anything else in `main`.
/// Continue normal startup if it returns false. Otherwise, return from `main`.
pub fn runWorkerIfRequested(process: ProcessContext) !bool {
    const opts = try worker.runtime.parseEnv(process.environ_map) orelse return false;
    try worker.runtime.run(process.gpa, process.io, process.environ_map, opts);
    return true;
}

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
            shutdown.setEndpoint(endpoint);
            defer shutdown.setEndpoint(null);

            const spawned = try spawnWorkers(process, exe_path, opts.config, shutdown, launch);
            defer spawned.session_file.close(process.io);
            errdefer shutdown.stop(spawned.session);
            defer shutdown.stop(spawned.greeter);

            var connection = try endpoint.connect(process.io);
            try relay.run(
                process.io,
                &connection,
                endpoint,
                spawned.session_file,
                shutdown,
                spawned.greeter,
                spawned.session,
            );
            try shutdown.waitChecked(spawned.greeter);
            break :blk spawned.session;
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

fn spawnWorkers(
    process: ProcessContext,
    exe_path: []const u8,
    config: Config,
    shutdown: *Shutdown,
    launch: Endpoint.Launch,
) !SpawnedWorkers {
    const session_socks = try SocketPair.init();
    errdefer session_socks.parent.close(process.io);
    const session_proc = try spawnWorker(process, exe_path, config, shutdown, .{
        .session_class = .user,
        .ipc_socks = session_socks,
    });
    errdefer shutdown.stop(session_proc);

    const greeter_proc = try spawnWorker(process, exe_path, config, shutdown, .{
        .session_class = .greeter,
        .greeter_launch = launch,
    });
    return .{
        .session = session_proc,
        .greeter = greeter_proc,
        .session_file = session_socks.parent,
    };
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
