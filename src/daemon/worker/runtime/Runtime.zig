const std = @import("std");
const ipc = @import("ipc");
const tty = @import("tty.zig");
const env_mod = @import("env.zig");
const build_options = @import("build_options");
const XServer = if (build_options.x11_support) @import("session/XServer.zig");
const utils = @import("user.zig");
const Auth = @import("auth");
const UserInfo = utils.UserInfo;
const Vt = @import("common").Config.Vt;
const Connection = @import("../Connection.zig");

const Session = @import("session.zig").Session;
const X11Options = @import("session.zig").X11Options;
const Runtime = @This();

allocator: std.mem.Allocator,
io: std.Io,
worker_conn: *Connection,
env_map: *const std.process.Environ.Map,
auth: *Auth,
vt: Vt,
x11: X11Options,

const StderrMode = enum {
    inherit,
    tty,
};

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

pub fn openAuthSession(
    self: *const Runtime,
    vt: Vt,
    env: ?*const std.process.Environ.Map,
    class: enum { user, greeter },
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

pub const StartOptions = struct {
    info: ipc.SessionInfo,
    env_map: *std.process.Environ.Map,
    vt: Vt,
    tty_file: std.Io.File,
};

/// Takes ownership of opts.tty_file on success.
pub fn startSession(self: *const Runtime, opts: StartOptions) !Session {
    var authenticated = try self.openAuthSession(opts.vt, opts.env_map, .user);
    defer authenticated.env.deinit();
    const environment = &authenticated.env;
    try env_mod.applyTermEnv(environment, self.env_map);
    const user_info = try env_mod.applyUserEnv(authenticated.username, environment);
    return self.spawnSession(.{
        .session_info = opts.info,
        .envmap = environment,
        .overrides = opts.env_map,
        .user_info = user_info,
        .vt = opts.vt,
        .tty_file = opts.tty_file,
    });
}

const SpawnOpts = struct {
    session_info: ipc.SessionInfo,
    envmap: *std.process.Environ.Map,
    inherit_files: []const std.Io.File = &.{},
    overrides: ?*std.process.Environ.Map = null,
    user_info: UserInfo,
    vt: Vt,
    tty_file: std.Io.File,
    stderr: StderrMode = .tty,
};

// Takes ownership of opts.tty_file on success.
pub fn spawnSession(self: *const Runtime, opts: SpawnOpts) !Session {
    if (!build_options.x11_support and opts.session_info.session_type == .x11) {
        return error.X11UnsupportedBuild;
    }
    // Worker dispatch metadata must not reach greeters, sessions, or the X server.
    _ = opts.envmap.swapRemove("ZGSLD_WORKER_FD");
    if (opts.overrides) |overrides| _ = overrides.swapRemove("ZGSLD_WORKER_FD");
    var xserver: if (build_options.x11_support) ?XServer else void =
        if (build_options.x11_support) null else {};
    errdefer if (build_options.x11_support) {
        if (xserver) |*server| server.deinit(self.io);
    };
    if (build_options.x11_support and opts.session_info.session_type == .x11) {
        xserver = try XServer.spawn(self.allocator, .{
            .io = self.io,
            .worker_conn = self.worker_conn,
            .command = self.x11.command,
            .startup_timeout_seconds = self.x11.startup_timeout_seconds,
            .envmap = opts.envmap,
            .vt = opts.vt,
            .user = opts.user_info,
        });
    }

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();

    // Overrides only affect the session environment.
    const environment = opts.overrides orelse opts.envmap;
    if (opts.overrides) |overrides| {
        var it = opts.envmap.iterator();
        while (it.next()) |entry| {
            if (!overrides.contains(entry.key_ptr.*)) {
                try overrides.put(entry.key_ptr.*, entry.value_ptr.*);
            }
        }
    }
    const session_environ = try environment.createPosixBlock(arena.allocator(), .{});

    const session_child = try self.runSessionCommand(.{
        .cmd = opts.session_info.command,
        .environ = session_environ.slice,
        .user_info = opts.user_info,
        .home_dir = opts.envmap.get("HOME"),
        .vt = opts.vt,
        .stderr = opts.stderr,
        .inherit_files = opts.inherit_files,
    });
    return .{
        .child = session_child,
        .tty_file = opts.tty_file,
        .worker_conn = self.worker_conn,
        .x11 = xserver,
    };
}

const SessionCommandOpts = struct {
    cmd: ipc.SessionCommand,
    user_info: UserInfo,
    home_dir: ?[]const u8,
    environ: [:null]const ?[*:0]const u8,
    vt: Vt,
    stderr: StderrMode,
    inherit_files: []const std.Io.File = &.{},
};

fn runSessionCommand(self: *const Runtime, opts: SessionCommandOpts) !std.process.Child {
    const prefix = if (opts.cmd.source_profile)
        "[ -f /etc/profile ] && . /etc/profile; [ -f $HOME/.profile ] && . $HOME/.profile; exec "
    else
        "exec ";

    const shell_cmd = try std.mem.concatWithSentinel(
        self.allocator,
        u8,
        &.{ prefix, opts.cmd.session_cmd },
        0,
    );
    defer self.allocator.free(shell_cmd);

    const wrapper = [_:null]?[*:0]const u8{ "/bin/sh", "-c", shell_cmd.ptr };

    // The session VT is already active. Reactivation would reset Xorg's VT mode.
    const tty_file = try opts.vt.openDevice(self.io, .read_write);
    defer tty_file.close(self.io);
    const groups = try utils.getGroups(self.allocator, opts.user_info);
    defer self.allocator.free(groups);
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try std.mem.printSentinel(&dir_buf, "{s}", .{opts.home_dir orelse "/"}, 0);

    const session_pid = try self.worker_conn.fork(.session);
    if (session_pid == 0) {
        (switch (opts.stderr) {
            .inherit => tty.redirectStdinAndStdoutToTty(tty_file.handle),
            .tty => tty.redirectStdioToTty(tty_file.handle),
        }) catch std.c._exit(1);
        if (tty_file.handle > 2) _ = std.c.close(tty_file.handle);
        for (opts.inherit_files) |file| {
            const flags = std.c.fcntl(file.handle, std.posix.F.GETFD, @as(c_int, 0));
            if (flags < 0) std.c._exit(1);
            const inherited_flags = flags & ~@as(c_int, std.posix.FD_CLOEXEC);
            if (std.c.fcntl(file.handle, std.posix.F.SETFD, inherited_flags) < 0) {
                std.c._exit(1);
            }
        }
        utils.dropPrivileges(opts.user_info, groups) catch std.c._exit(1);
        if (std.c.chdir(dir) != 0) std.c._exit(1);
        _ = std.c.execve("/bin/sh", &wrapper, opts.environ.ptr);
        std.c._exit(1);
    }

    return Connection.childFromPid(session_pid);
}
