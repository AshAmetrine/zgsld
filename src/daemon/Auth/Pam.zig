const std = @import("std");
const pam_mod = @import("pam");
const Auth = @import("auth");
const locale = @import("Pam/locale.zig");
const Self = @This();
const Pam = pam_mod.Pam(Self);
const log = std.log.scoped(.zgsld_worker);

interface: Auth = .{ .vtable = &.{
    .authenticate = authenticate,
    .openSession = openSession,
    .deinit = deinit,
} },
arena: std.heap.ArenaAllocator,
env: std.process.Environ.Map,
opts: Auth.InitOptions,
pam: ?Pam = null,
conv_state: Pam.ConvState = undefined,
conv: ?Auth.Conversation = null,
conv_error: ?anyerror = null,
cancelled: bool = false,
authenticated: bool = false,

/// PAM retains conv_state and its context, so initialize at the final address.
pub fn init(self: *Self, allocator: std.mem.Allocator, io: std.Io, opts: Auth.InitOptions) !void {
    _ = io;
    self.* = .{ .arena = .init(allocator), .env = .init(allocator), .opts = opts };
    errdefer self.interface.deinit();
    if (opts.purpose == .login) {
        try locale.restore(allocator, opts.host_env);
        if (opts.locale) |name| try locale.apply(name);
    } else if (std.c.setlocale(locale.all, "") == null) {
        log.warn("Failed to initialize locale", .{});
    }
    self.conv_state = .{ .conv = conversation, .ctx = self };
    self.pam = try Pam.init(allocator, .{
        .service_name = opts.service_name,
        .user = opts.username,
        .state = &self.conv_state,
    });
    try self.pam.?.setItem(.tty, opts.tty);
}

fn authenticate(auth: *Auth, conv: Auth.Conversation) !Auth.Result {
    const self: *Self = @fieldParentPtr("interface", auth);
    std.debug.assert(self.opts.purpose != .greeter);
    // Autologin retains the old noninteractive conversation policy.
    if (self.opts.purpose == .login) self.conv = conv;
    self.authenticateUser() catch |err| {
        if (self.cancelled) return .cancelled;
        if (self.conv_error) |failure| return failure;
        return switch (err) {
            error.AuthError,
            error.UserUnknown,
            error.PermissionDenied,
            error.AccountExpired,
            error.MaximumTries,
            error.CredentialsExpired,
            error.CredentialsInsufficient,
            => .rejected,
            else => err,
        };
    };
    self.authenticated = true;
    return .authenticated;
}

fn authenticateUser(self: *Self) !void {
    const pam = &self.pam.?;
    if (self.opts.purpose == .login) {
        try self.check(pam.authenticate(.{}));
        self.check(pam.accountMgmt(.{})) catch |err| switch (err) {
            error.NewAuthTokenRequired => try self.check(pam.changeAuthToken(.{
                .change_expired_authtok = true,
            })),
            else => return err,
        };
    } else {
        try self.check(pam.accountMgmt(.{}));
    }
    try self.check(pam.setCred(.{ .action = .establish }));
}

fn check(self: *Self, result: pam_mod.PamError!void) !void {
    if (self.cancelled) return error.AuthCancelled;
    if (self.conv_error) |err| return err;
    return result;
}

fn openSession(auth: *Auth, opts: Auth.OpenSessionOptions) !Auth.SessionInfo {
    const self: *Self = @fieldParentPtr("interface", auth);
    if (self.opts.purpose != .greeter and !self.authenticated) return error.NotAuthenticated;
    const pam = &self.pam.?;
    std.debug.assert(!pam.session_open);
    try pam.setItem(.tty, opts.tty);
    if (self.opts.purpose != .greeter) {
        for ([_][]const u8{
            "XDG_CURRENT_DESKTOP", "XDG_SESSION_DESKTOP", "XDG_SESSION_TYPE",
        }) |key| {
            if (opts.env.get(key)) |value| try pam.putEnvAlloc(key, value);
        }
    }
    if (opts.vt_number) |number| {
        var buf: [3]u8 = undefined;
        try pam.putEnvAlloc("XDG_VTNR", try std.mem.print(&buf, "{d}", .{number}));
    }
    if (opts.seat) |seat| try pam.putEnvAlloc("XDG_SEAT", seat);
    try pam.putEnv(if (self.opts.purpose == .greeter)
        "XDG_SESSION_CLASS=greeter"
    else
        "XDG_SESSION_CLASS=user");
    try self.check(pam.openSession(.{}));
    try pam.addEnvListToMap(&self.env);
    if (self.opts.purpose != .greeter and opts.seat == null) {
        _ = self.env.swapRemove("XDG_SEAT");
        _ = self.env.swapRemove("XDG_VTNR");
    }
    // PAM may change the account during authentication or session setup.
    const username = try pam.getItem(.user) orelse return error.PamUserUnavailable;
    if (username.len == 0) return error.PamUserUnavailable;
    return .{
        .username = try self.arena.allocator().dupeSentinel(u8, username, 0),
        .env = &self.env,
    };
}

fn deinit(auth: *Auth) void {
    const self: *Self = @fieldParentPtr("interface", auth);
    if (self.pam) |*pam| pam.deinit();
    self.env.deinit();
    self.arena.deinit();
    self.* = undefined;
}

fn conversation(_: std.mem.Allocator, msgs: pam_mod.Messages, self: *Self) !void {
    if (self.cancelled) return error.Abort;
    if (self.conv_error) |err| return err;
    self.respond(msgs) catch |err| {
        if (err == error.AuthCancelled) self.cancelled = true else self.conv_error = err;
        return err;
    };
}

fn respond(self: *Self, msgs: pam_mod.Messages) !void {
    var iter = msgs.iter();
    while (try iter.next()) |msg| switch (msg) {
        .prompt_echo_off, .prompt_echo_on => |prompt| {
            const conv = self.conv orelse return error.PromptNotExpected;
            var buf: [4096]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            const response = try conv.prompt(conv.ctx, .{
                .echo = msg == .prompt_echo_on,
                .message = prompt.message,
            }, &buf);
            try prompt.respond(response);
        },
        .text_info, .error_msg => |message| {
            if (self.conv) |conv| try conv.message(conv.ctx, .{
                .is_error = msg == .error_msg,
                .message = message,
            });
        },
    };
}
