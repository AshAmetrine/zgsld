const std = @import("std");
const ipc = @import("ipc");
const Auth = @import("auth");
const IpcConversation = @import("Login/IpcConversation.zig");
const build_options = @import("build_options");
const Login = @This();
const log = std.log.scoped(.zgsld_login);

allocator: std.mem.Allocator,
io: std.Io,
opts: Options,
conversation: IpcConversation,
env: std.process.Environ.Map,
authenticated: bool = false,
arena: std.heap.ArenaAllocator,

pub const Options = struct {
    connection: *ipc.Connection,
    auth: *Auth,
    service_name: [:0]const u8,
    tty: [:0]const u8,
    custom_sessions: ?ipc.Capabilities.Custom = .{ .x11 = build_options.x11_support },
    desktop_sessions: ?[]const ipc.DesktopSession = null,
    autologin: ?Autologin = null,
};

pub const Autologin = struct {
    username: [:0]const u8,
    service_name: [:0]const u8,
    authenticate: bool,
};

pub const Request = struct {
    session: ipc.SessionRequest,
    /// Owned by the caller. Free after spawning the session child.
    env: std.process.Environ.Map,
};

/// Borrows options until deinit. Keep Login at a stable address during use.
pub fn init(self: *Login, allocator: std.mem.Allocator, io: std.Io, opts: Options) void {
    self.* = .{
        .allocator = allocator,
        .io = io,
        .opts = opts,
        .conversation = .{ .io = io, .connection = opts.connection },
        .env = .init(allocator),
        .arena = .init(ipc.WipingAllocator.init(&self.allocator)),
    };
}

/// End the attempt after all session children stop. The connection and backend are borrowed.
pub fn deinit(self: *Login) void {
    self.endAttempt();
    self.* = undefined;
}

/// Returns a request with an owned environment, or null on disconnect. Authentication
/// and the decoded request remain alive until deinit or the next call, after session children stop.
/// Connection-owned request data also expires on the next connection read or close.
pub fn nextSession(self: *Login) !?Request {
    self.endAttempt();
    const arena = &self.arena;
    self.conversation.connection = self.opts.connection;
    errdefer self.endAttempt();
    while (true) {
        _ = arena.reset(.free_all);
        const event = self.opts.connection.readEvent(self.io, arena.allocator()) catch |err|
            switch (err) {
                error.EndOfStream => {
                    self.endAttempt();
                    return null;
                },
                else => return err,
            };
        switch (event) {
            .list_sessions => {
                if (self.opts.desktop_sessions) |sessions| {
                    try self.opts.connection.writeSessionList(self.io, sessions);
                } else {
                    try self.opts.connection.writeEvent(self.io, &.{
                        .err = .{ .code = .invalid_request },
                    });
                }
            },
            .login_cancel => {
                self.endAttempt();
                // Confirm cancellation only after credentials and attempt data are released.
                try self.opts.connection.writeEvent(self.io, &.login_cancelled);
            },
            .start_auth => |auth| switch (auth) {
                .user => |request| try self.startAuth(.{
                    .username = request.user,
                    .service_name = self.opts.service_name,
                    .tty = self.opts.tty,
                    .locale = request.locale,
                    .conversation = self.conversation.interface(),
                }, true),
                .autologin => {
                    const autologin = self.opts.autologin orelse {
                        try self.opts.connection.writeEvent(self.io, &.{
                            .err = .{ .code = .invalid_request },
                        });
                        continue;
                    };
                    if (autologin.service_name.len == 0 or
                        std.mem.findScalar(u8, autologin.service_name, 0) != null)
                    {
                        try self.reportInternalError(error.InvalidAutologinService);
                        continue;
                    }
                    try self.startAuth(.{
                        .username = autologin.username,
                        .service_name = autologin.service_name,
                        .tty = self.opts.tty,
                    }, autologin.authenticate);
                },
            },
            .set_session_env => |env| {
                if (!self.authenticated) return error.UnexpectedEvent;
                try env.validate();
                try self.env.put(env.key, env.value);
            },
            .start_session => |selection| {
                if (!self.authenticated) return error.UnexpectedEvent;
                const accepted: ?ipc.SessionRequest = if (selection) |request| switch (request) {
                    .custom => |info| custom: {
                        const capabilities = self.opts.custom_sessions orelse break :custom null;
                        info.validate(capabilities.x11) catch break :custom null;
                        break :custom request;
                    },
                    .desktop => |id| for (self.opts.desktop_sessions orelse &.{}) |session| {
                        if (std.mem.eql(u8, session.id, id)) break request;
                    } else null,
                } else null;
                const request = accepted orelse {
                    try self.opts.connection.writeEvent(self.io, &.{
                        .err = .{ .code = .invalid_request },
                    });
                    continue;
                };
                const env = self.env;
                self.env = .init(self.allocator);
                return .{ .session = request, .env = env };
            },
            else => return error.UnexpectedEvent,
        }
    }
}

fn startAuth(self: *Login, opts: Auth.BeginOptions, run_authenticate: bool) !void {
    if (self.authenticated) return error.UnexpectedEvent;
    self.conversation.failure = null;
    const result = self.authenticate(opts, run_authenticate) catch |err| outcome: {
        if (self.conversation.failure) |failure| {
            if (failure != error.OutOfMemory) return failure;
        }
        if (opts.conversation == null) switch (err) {
            error.PromptNotExpected, error.NewAuthTokenRequired => break :outcome .rejected,
            else => {},
        };
        try self.reportInternalError(err);
        return;
    };
    self.authenticated = result == .success;
    if (!self.authenticated) self.endAttempt();
    const reply: ipc.Event = switch (result) {
        .cancelled => if (opts.conversation == null)
            .{ .auth_result = .rejected }
        else
            .login_cancelled,
        .success => .{ .auth_result = .success },
        .rejected => .{ .auth_result = .rejected },
    };
    try self.opts.connection.writeEvent(self.io, &reply);
}

fn authenticate(self: *Login, opts: Auth.BeginOptions, run_authenticate: bool) !Auth.Result {
    const backend = self.opts.auth;
    try backend.begin(opts);
    if (run_authenticate) {
        const result = try backend.authenticate();
        if (result != .success) return result;
    }
    return backend.authorize();
}

fn endAttempt(self: *Login) void {
    self.opts.auth.end();
    self.env.deinit();
    self.env = .init(self.allocator);
    self.authenticated = false;
    _ = self.arena.reset(.free_all);
}

fn reportInternalError(self: *Login, err: anyerror) !void {
    self.endAttempt();
    log.debug("Authentication internal error: {s}", .{@errorName(err)});
    try self.opts.connection.writeEvent(self.io, &.{ .err = .{ .code = .internal_error } });
}

test "login can retry after cancellation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const start_auth: ipc.Event = .{ .start_auth = .{ .user = .{ .user = "alice" } } };
    const prompt: ipc.Event = .{ .auth_prompt = .{ .message = "Password: ", .echo = false } };
    const session: ipc.SessionRequest = .{
        .custom = .{ .argv = &.{"/bin/true"}, .session_type = .command },
    };
    var conn = ipc.TestConnection.init(&.{
        .expectRead(start_auth),
        .expectWrite(prompt),
        .expectRead(.login_cancel),
        .expectWrite(.login_cancelled),
        .expectRead(start_auth),
        .expectWrite(prompt),
        .expectRead(.{ .auth_response = "test-password" }),
        .expectWrite(.{ .auth_result = .success }),
        .expectRead(.{ .start_session = session }),
    });

    var mock = Auth.Mock.init(allocator, io, .{});
    defer mock.deinit();
    var login: Login = undefined;
    login.init(allocator, io, .{
        .connection = &conn.interface,
        .auth = mock.auth(),
        .service_name = "",
        .tty = "",
    });
    defer login.deinit();

    var request = (try login.nextSession()).?;
    defer request.env.deinit();
    try std.testing.expectEqualDeep(session, request.session);
    try conn.expectComplete();
}
