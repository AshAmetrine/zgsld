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
    /// X server command, optionally with args.
    command: []const u8 = build_options.x11_cmd,

    /// VT used for X11 sessions. `null` follows the main `vt` setting.
    vt: ?u8 = null,

    /// Timeout for Xorg startup
    startup_timeout_seconds: u32 = 10,
};

pub const GreeterConfig = struct {
    /// System user that runs the greeter process.
    user: [:0]const u8 = build_options.greeter_user,

    /// PAM service used to start the greeter's session.
    service_name: ?[:0]const u8 = build_options.greeter_service_name,

    /// Session backend used to run the greeter process.
    session_type: ipc.SessionType = .command,

    /// Command used to launch the greeter.
    /// When using the embedded daemon, the greeter's executable path and arguments are appended.
    command: ?[]const u8 = null,
};

pub const SessionDir = struct {
    path: []const u8,
    kind: enum { wayland, x11, tty },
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
    /// User account to autologin. Unset/empty disables autologin.
    user: ?[:0]const u8 = null,

    /// Session backend used for autologin.
    session_type: ipc.SessionType = .command,

    /// Session command with optional args.
    command: ?[]const u8 = null,

    /// Delay before autologin. 0 for immediate start.
    timeout_seconds: u64 = 0,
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
