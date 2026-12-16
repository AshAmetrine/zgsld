//! Configuration used by zgsld.
//!
//! The concrete field types depend on build options:
//! - `x11` is `void` when built with `-Dx11=false`.

const std = @import("std");
const build_options = @import("build_options");
const builtin = @import("builtin");
const ipc = @import("ipc");
pub const Vt = @import("vt.zig").Vt;
const share_dir = if (builtin.os.tag == .freebsd) "/usr/local/share/" else "/usr/share/";

pub const X11Config = struct {
    /// X server executable and arguments.
    command: []const []const u8 = build_options.x11_cmd,

    /// VT used for X11 sessions. `null` follows the main `vt` setting.
    vt: ?u8 = null,

    /// Timeout for Xorg startup
    startup_timeout_seconds: u16 = 10,
};

pub const GreeterConfig = struct {
    /// System user that runs the greeter process.
    user: [:0]const u8 = build_options.greeter_user,

    /// PAM service used to start the greeter's session.
    service_name: ?[:0]const u8 = null,

    /// Session backend used to run the greeter process.
    session_type: ipc.SessionType = .command,

    /// Command used to launch the greeter.
    /// This is ignored for embedded daemons.
    command: []const []const u8 = &.{},

    /// Wrapper executable and arguments prepended to the greeter command.
    wrapper: []const []const u8 = &.{},
};

pub const SessionDir = struct {
    path: []const u8,
    kind: ipc.DesktopSession.Kind,
};

pub const SessionConfig = struct {
    /// PAM service used for user authentication and session management.
    service_name: [:0]const u8 = build_options.service_name,

    /// Directories searched in order for desktop sessions.
    session_dirs: []const SessionDir = &.{
        .{ .path = share_dir ++ "wayland-sessions", .kind = .wayland },
        .{ .path = share_dir ++ "xsessions", .kind = .x11 },
    },

    /// Use .none to launch the session without a wrapper.
    wrapper: Wrapper = .source_profile,

    /// Command run as the session user after logout.
    logout_command: ?[:0]const u8 = null,

    pub fn validate(self: SessionConfig) error{ InvalidSessionWrapper, InvalidLogoutCommand }!void {
        try self.wrapper.validate();
        if (self.logout_command) |command| {
            if (std.mem.findScalar(u8, command, 0) != null) return error.InvalidLogoutCommand;
        }
    }

    pub const Wrapper = union(enum) {
        none,
        source_profile,
        /// Absolute path to a wrapper executable. The wrapper receives the session argv.
        path: [:0]const u8,

        pub fn validate(self: Wrapper) error{InvalidSessionWrapper}!void {
            if (self == .path and
                (!std.Io.Dir.path.isAbsolute(self.path) or
                    std.mem.findScalar(u8, self.path, 0) != null))
            {
                return error.InvalidSessionWrapper;
            }
        }
    };
};

pub const AutologinConfig = struct {
    pub const Mode = enum { daemon, greeter };

    /// Where the autologin countdown runs.
    mode: Mode = .daemon,

    /// User account to autologin. Unset/empty disables autologin.
    user: ?[:0]const u8 = null,

    /// Session to launch automatically.
    session: ?ipc.SessionRequest = null,

    /// PAM service for autologin.
    service_name: [:0]const u8 = "zgsld-autologin",

    /// Run PAM authentication before checking account eligibility.
    authenticate: bool = true,

    /// Delay before autologin. 0 for immediate start.
    timeout_seconds: u16 = 0,
};

/// VT handling policy for greeter/session startup.
/// `unmanaged` uses tty/VT context established by an external launcher.
vt: Vt = .current,
switch_vt: bool = true,

greeter: GreeterConfig = .{},
session: SessionConfig = .{},
autologin: AutologinConfig = .{},

/// X11 configuration (`void` when built with `-Dx11=false`).
x11: if (build_options.x11_support) X11Config else void =
    if (build_options.x11_support) .{} else {},
