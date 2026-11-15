const std = @import("std");
const ipc = @import("ipc");
const Auth = @import("auth");
const build_options = @import("build_options");
const Login = @This();
const log = std.log.scoped(.zgsld_login);

allocator: std.mem.Allocator,
io: std.Io,
opts: Options,
conversation: Auth.IpcConversation,
env: std.process.Environ.Map,
authenticated: bool = false,
event_buf: [4096]u8 = undefined,

pub const Options = struct {
    connection: *ipc.Connection,
    auth: *Auth,
    service_name: [:0]const u8,
    tty: [:0]const u8,
    host_env: *const std.process.Environ.Map,
};

pub const Request = struct {
    info: ipc.SessionInfo,
    env: *std.process.Environ.Map,
};

/// Borrows options until deinit. Keep Login at a stable address during use.
pub fn init(allocator: std.mem.Allocator, io: std.Io, opts: Options) Login {
    return .{
        .allocator = allocator,
        .io = io,
        .opts = opts,
        .conversation = .{ .io = io, .connection = opts.connection },
        .env = .init(allocator),
    };
}

/// End the attempt after all session children stop. The connection and backend are borrowed.
pub fn deinit(self: *Login) void {
    self.endAttempt();
    self.* = undefined;
}

/// Returns borrowed request data, or null on disconnect. Authentication, environment,
/// and event buffer remain alive until deinit or the next call, after session children stop.
/// Connection-owned request data also expires on the next connection read or close.
pub fn nextSession(self: *Login) !?Request {
    self.endAttempt();
    errdefer self.endAttempt();
    while (true) {
        std.crypto.secureZero(u8, &self.event_buf);
        const event = self.opts.connection.readEvent(self.io, &self.event_buf) catch |err|
            switch (err) {
                error.EndOfStream => {
                    self.endAttempt();
                    return null;
                },
                else => return err,
            };
        switch (event) {
            .login_cancel => {
                self.endAttempt();
                // Confirm cancellation only after credentials and attempt data are released.
                try self.opts.connection.writeEvent(self.io, &.login_cancelled);
            },
            .start_auth => |request| {
                if (self.authenticated) return error.UnexpectedEvent;
                self.conversation.failure = null;
                const backend = self.opts.auth;
                backend.begin(.{
                    .username = request.user,
                    .service_name = self.opts.service_name,
                    .tty = self.opts.tty,
                    .host_env = self.opts.host_env,
                    .locale = request.locale,
                }) catch |err| {
                    try self.reportInternalError(err);
                    continue;
                };
                const result = backend.authenticate(self.conversation.interface()) catch |err| {
                    if (self.conversation.failure) |failure| {
                        if (failure != error.OutOfMemory) return failure;
                    }
                    try self.reportInternalError(err);
                    continue;
                };
                self.authenticated = result == .authenticated;
                if (!self.authenticated) self.endAttempt();
                const reply: ipc.Event = switch (result) {
                    .cancelled => .login_cancelled,
                    .authenticated, .rejected => .{
                        .auth_result = .{ .ok = self.authenticated },
                    },
                };
                try self.opts.connection.writeEvent(self.io, &reply);
            },
            .set_session_env => |env| {
                if (!self.authenticated) return error.UnexpectedEvent;
                try env.validate();
                try self.env.put(env.key, env.value);
            },
            .start_session => |info| {
                if (!self.authenticated) return error.UnexpectedEvent;
                info.validate(build_options.x11_support) catch {
                    try self.opts.connection.writeEvent(self.io, &.{
                        .err = .{ .code = .invalid_request },
                    });
                    continue;
                };
                return .{ .info = info, .env = &self.env };
            },
            else => return error.UnexpectedEvent,
        }
    }
}

fn endAttempt(self: *Login) void {
    self.opts.auth.end();
    self.env.deinit();
    self.env = .init(self.allocator);
    self.authenticated = false;
    std.crypto.secureZero(u8, &self.event_buf);
}

fn reportInternalError(self: *Login, err: anyerror) !void {
    self.endAttempt();
    log.debug("Authentication internal error: {s}", .{@errorName(err)});
    try self.opts.connection.writeEvent(self.io, &.{ .err = .{ .code = .internal_error } });
}
