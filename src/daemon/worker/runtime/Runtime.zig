const std = @import("std");
const ipc = @import("ipc");
const tty = @import("tty.zig");
const env_mod = @import("env.zig");
const build_options = @import("build_options");
const XServer = if (build_options.x11_support) @import("XServer.zig");
const utils = @import("user.zig");
const signals = @import("signals.zig");
const Auth = @import("auth");
const UserInfo = utils.UserInfo;
const Config = @import("common").Config;
const Vt = Config.Vt;
const Connection = @import("../Connection.zig");
const Endpoint = @import("../../Endpoint.zig");

const X11Options = if (build_options.x11_support) Config.X11Config else void;
const SessionClass = enum { user, greeter };
const log = std.log.scoped(.zgsld_worker);
const Runtime = @This();

allocator: std.mem.Allocator,
io: std.Io,
worker_conn: *Connection,
env_map: *const std.process.Environ.Map,
auth: *Auth,
session_wrapper: ?Config.SessionConfig.Wrapper,
logout_command: ?[:0]const u8 = null,
vt: Vt,
greeter_vt: ?u8 = null,
x11: X11Options,

pub fn resolveSessionVt(self: *const Runtime, session_type: ipc.SessionType) Vt {
    if (build_options.x11_support and session_type == .x11) {
        if (self.x11.vt) |number| return .{ .number = number };
    }
    return self.vt;
}

pub const AuthOptions = struct {
    username: [:0]const u8,
    service_name: [:0]const u8,
    locale: ?[:0]const u8 = null,
    vt: Vt,
};

pub fn beginAuth(self: *const Runtime, opts: AuthOptions) !void {
    var tty_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tty_path = try opts.vt.resolveTtyDevicePath(self.io, &tty_buf);
    try self.auth.begin(.{
        .username = opts.username,
        .service_name = opts.service_name,
        .tty = tty_path,
        .locale = opts.locale,
    });
}

fn openAuthSession(
    self: *const Runtime,
    vt: Vt,
    env: ?*const std.process.Environ.Map,
    class: SessionClass,
) !Auth.SessionInfo {
    var tty_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tty_path = try vt.resolveTtyDevicePath(self.io, &tty_buf);
    const number = vt.ttyNumber(self.io);
    const seat = if (vt != .unmanaged or number != null)
        self.env_map.get("XDG_SEAT") orelse "seat0"
    else
        null;
    const desktop_keys = [_][]const u8{
        "XDG_CURRENT_DESKTOP", "XDG_SESSION_DESKTOP", "XDG_SESSION_TYPE",
    };
    var env_buf: [desktop_keys.len + 3]Auth.EnvVar = undefined;
    var variables: std.ArrayList(Auth.EnvVar) = .initBuffer(&env_buf);
    variables.appendAssumeCapacity(.{ .name = "XDG_SESSION_CLASS", .value = @tagName(class) });
    if (env) |environment| {
        for (desktop_keys) |key| {
            if (environment.get(key)) |value| {
                variables.appendAssumeCapacity(.{ .name = key, .value = value });
            }
        }
    }
    var number_buf: [3]u8 = undefined;
    if (number) |value| {
        variables.appendAssumeCapacity(.{
            .name = "XDG_VTNR",
            .value = try std.mem.print(&number_buf, "{d}", .{value}),
        });
    }
    if (seat) |value| {
        variables.appendAssumeCapacity(.{ .name = "XDG_SEAT", .value = value });
    }
    var session = try self.auth.openSession(.{
        .tty = tty_path,
        .env = variables.items,
    });
    if (class == .user and seat == null) {
        _ = session.env.swapRemove("XDG_SEAT");
        _ = session.env.swapRemove("XDG_VTNR");
    }
    return session;
}

const Argv = [*:null]const ?[*:0]const u8;

pub const SessionOptions = struct {
    session_type: ipc.SessionType,
    argv: Argv,
    class: SessionClass = .user,
    env_map: ?*const std.process.Environ.Map = null,
    /// Environment strings are borrowed; file handles are consumed on entry.
    launch: Endpoint.Launch = .{},
};

pub fn runSession(self: *const Runtime, opts: SessionOptions) !void {
    var inherited_files = opts.launch.inherit_files;
    defer std.Io.File.closeMany(self.io, inherited_files);
    if (!build_options.x11_support and opts.session_type == .x11) {
        return error.X11UnsupportedBuild;
    }
    const vt = self.resolveSessionVt(opts.session_type);
    const tty_file = try vt.openSessionTty(self.io);
    defer if (tty_file.handle > 2) tty_file.close(self.io);

    var authenticated = try self.openAuthSession(vt, opts.env_map, opts.class);
    defer authenticated.env.deinit();
    const envmap = &authenticated.env;
    try env_mod.applyTermEnv(envmap, self.env_map);
    const user_info = try env_mod.applyUserEnv(authenticated.username, envmap);
    for (opts.launch.environment) |variable| {
        try envmap.put(variable.name, variable.value);
    }
    // Worker dispatch metadata must not reach greeters, sessions, or the X server.
    _ = envmap.swapRemove("ZGSLD_WORKER_FD");

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const groups = try utils.getGroups(allocator, user_info);

    // Clear the terminal before starting a greeter/user session.
    tty_file.writeStreamingAll(self.io, "\x1b[2J\x1b[H") catch {};

    var xserver: if (build_options.x11_support) ?XServer else void =
        if (build_options.x11_support and opts.session_type == .x11)
            try XServer.spawn(self.allocator, .{
                .io = self.io,
                .worker_conn = self.worker_conn,
                .command = self.x11.command,
                .startup_timeout_seconds = self.x11.startup_timeout_seconds,
                .envmap = envmap,
                .vt = vt,
                .user = user_info,
                .groups = groups,
            })
        else if (build_options.x11_support)
            null
        else {};
    defer if (build_options.x11_support) cleanup: {
        const server = if (xserver) |*server| server else break :cleanup;
        // Let Xorg restore the foreground VT before checking it.
        server.deinit(self.io);
        if (signals.shutdownRequested() or vt != .number) break :cleanup;
        const number = self.greeter_vt orelse break :cleanup;
        const active = Vt.queryActiveTtyNumber(tty_file.handle) catch |err| {
            log.warn("Could not query the active VT: {s}", .{@errorName(err)});
            break :cleanup;
        };
        if (active != vt.number) break :cleanup;

        const greeter_vt: Vt = .{ .number = number };
        greeter_vt.activate(self.io) catch |err| {
            log.warn("Could not restore greeter VT {d}: {s}", .{ number, @errorName(err) });
        };
    };

    // Use the configured home for chdir even if the session overrides HOME.
    const home = try allocator.dupeSentinel(u8, envmap.get("HOME") orelse "/", 0);
    // Overrides only affect the session environment.
    if (opts.env_map) |overrides| {
        try envmap.putAll(overrides);
        _ = envmap.swapRemove("ZGSLD_WORKER_FD");
    }
    const session_environ = try envmap.createPosixBlock(allocator, .{});
    const environ: std.process.Environ = .{ .block = session_environ };
    var child = try self.runSessionCommand(.{
        .argv = opts.argv,
        .path = environ.getPosix("PATH") orelse "/usr/bin:/bin",
        .environ = session_environ.slice,
        .user_info = user_info,
        .groups = groups,
        .home_dir = home,
        .tty_file = tty_file,
        .stderr = if (opts.class == .greeter) .inherit else .tty,
        .inherit_files = inherited_files,
    });
    defer self.worker_conn.stop(&child, .process);
    // The worker must not keep the greeter's IPC endpoints open while waiting.
    std.Io.File.closeMany(self.io, inherited_files);
    inherited_files = &.{};

    log.debug("Waiting for session to end...", .{});
    while (try self.worker_conn.poll(&child) == null) {
        if (build_options.x11_support and xserver != null) {
            const server = &xserver.?;
            if (try self.worker_conn.poll(&server.child) != null) {
                self.worker_conn.stop(&child, .process);
                break;
            }
        }
        try self.worker_conn.waitForChange();
    }
    const command = self.logout_command orelse return;
    if (command.len == 0) return;
    self.runLogoutCommand(command, session_environ.slice, user_info, groups, home) catch |err| {
        log.err("Logout command failed: {s}", .{@errorName(err)});
    };
}

const source_profiles = "[ -f /etc/profile ] && . /etc/profile; " ++
    "[ -f \"$HOME/.profile\" ] && . \"$HOME/.profile\"; ";
const source_x11_profiles = source_profiles ++ "[ -f /etc/xprofile ] && . /etc/xprofile; " ++
    "[ -f \"$HOME/.xprofile\" ] && . \"$HOME/.xprofile\"; ";

pub fn wrapArgv(
    self: *const Runtime,
    arena: std.mem.Allocator,
    info: ipc.SessionInfo,
) !Argv {
    const load_profiles = "load_profiles() { ";
    const exec_argv = ":; }; load_profiles; exec \"$@\"";
    const prefix: []const ?[*:0]const u8 = if (self.session_wrapper) |wrapper| switch (wrapper) {
        .path => |path| &.{path.ptr},
        .source_profile => &.{
            "/bin/sh",
            "-c",
            if (info.session_type == .x11)
                load_profiles ++ source_x11_profiles ++ exec_argv
            else
                load_profiles ++ source_profiles ++ exec_argv,
            "/bin/sh",
        },
    } else &.{};
    const result = try arena.allocSentinel(?[*:0]const u8, prefix.len + info.argv.len, null);
    @memcpy(result[0..prefix.len], prefix);
    for (info.argv, result[prefix.len..]) |arg, *ptr| ptr.* = try arena.dupeSentinel(u8, arg, 0);
    return result.ptr;
}

pub fn shellArgv(
    self: *const Runtime,
    arena: std.mem.Allocator,
    session_type: ipc.SessionType,
    command: []const u8,
) ![4:null]?[*:0]const u8 {
    // Keep profile variables in scope when the shell evaluates the command.
    const path: ?[:0]const u8, const profiles: []const u8 =
        if (self.session_wrapper) |wrapper| switch (wrapper) {
            .path => |path| .{ path, "" },
            .source_profile => .{
                null,
                if (session_type == .x11) source_x11_profiles else source_profiles,
            },
        } else .{ null, "" };
    const script = try std.mem.concatWithSentinel(arena, u8, &.{ profiles, "exec ", command }, 0);
    if (path) |wrapper| return .{ wrapper.ptr, "/bin/sh", "-c", script.ptr };
    return .{ "/bin/sh", "-c", script.ptr, null };
}

fn runLogoutCommand(
    self: *const Runtime,
    command: [:0]const u8,
    environment: [:null]const ?[*:0]const u8,
    user_info: UserInfo,
    groups: []const std.posix.gid_t,
    home: [:0]const u8,
) !void {
    var child = fork: {
        const input = try std.Io.Dir.openFileAbsolute(self.io, "/dev/null", .{});
        defer input.close(self.io);
        break :fork try self.worker_conn.fork(.wait, .group) orelse {
            // Keep descendants together for emergency cleanup if the manager dies.
            if (std.c.setsid() < 0) std.c._exit(1);
            if (std.c.dup2(input.handle, std.posix.STDIN_FILENO) < 0) std.c._exit(1);
            if (input.handle > 2) _ = std.c.close(input.handle);
            utils.dropPrivileges(user_info, groups) catch std.c._exit(1);
            if (std.c.chdir(home) != 0) std.c._exit(1);
            const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", command.ptr };
            _ = std.c.execve("/bin/sh", &argv, environment.ptr);
            std.c._exit(1);
        };
    };
    const term = try self.worker_conn.wait(&child, .group);
    if (!term.success()) log.err("Logout command failed: {f}", .{term});
}

const SessionCommandOpts = struct {
    argv: Argv,
    path: []const u8,
    user_info: UserInfo,
    groups: []const std.posix.gid_t,
    home_dir: [:0]const u8,
    environ: [:null]const ?[*:0]const u8,
    tty_file: std.Io.File,
    stderr: tty.StderrMode,
    inherit_files: []const std.Io.File = &.{},
};

fn runSessionCommand(self: *const Runtime, opts: SessionCommandOpts) !std.process.Child {
    return try self.worker_conn.fork(.terminate, .process) orelse {
        tty.redirectStdioToTty(opts.tty_file.handle, opts.stderr) catch std.c._exit(1);
        if (opts.tty_file.handle > 2) _ = std.c.close(opts.tty_file.handle);
        for (opts.inherit_files) |file| {
            const flags = std.c.fcntl(file.handle, std.posix.F.GETFD, @as(c_int, 0));
            if (flags < 0) std.c._exit(1);
            const inherited_flags = flags & ~@as(c_int, std.posix.FD_CLOEXEC);
            if (std.c.fcntl(file.handle, std.posix.F.SETFD, inherited_flags) < 0) {
                std.c._exit(1);
            }
        }
        utils.dropPrivileges(opts.user_info, opts.groups) catch std.c._exit(1);
        if (std.c.chdir(opts.home_dir) != 0) std.c._exit(1);
        execSession(opts.argv, opts.environ, opts.path);
    };
}

fn execSession(
    argv: Argv,
    environ: [:null]const ?[*:0]const u8,
    path: []const u8,
) noreturn {
    const executable = std.mem.span(argv[0].?);
    if (std.mem.findScalar(u8, executable, '/') != null) {
        _ = std.c.execve(executable.ptr, argv, environ.ptr);
        std.c._exit(1);
    }
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        const candidate = if (dir.len == 0)
            executable
        else
            std.mem.printSentinel(&buffer, "{s}/{s}", .{ dir, executable }, 0) catch continue;
        const rc = std.c.execve(candidate.ptr, argv, environ.ptr);
        switch (std.c.errno(rc)) {
            .NOENT, .NOTDIR, .ACCES, .NAMETOOLONG => {},
            else => break,
        }
    }
    std.c._exit(1);
}
