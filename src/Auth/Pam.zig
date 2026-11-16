const std = @import("std");
const pam_mod = @import("pam");
const Auth = @import("auth");
const locale = @import("Pam/locale.zig");
const Self = @This();
const Pam = pam_mod.Pam(Conversation);

interface: Auth = .{ .vtable = &.{
    .begin = begin,
    .authenticate = authenticate,
    .authorize = authorize,
    .openSession = openSession,
    .end = end,
} },
allocator: std.mem.Allocator,
options: Options,
pam: ?Pam = null,
conv_state: Pam.ConvState = undefined,
conversation: Conversation = .{},

pub const Options = struct {
    /// Borrowed until deinit; used to restore the locale before each attempt.
    environ: *const std.process.Environ.Map,
};

pub fn init(allocator: std.mem.Allocator, opts: Options) Self {
    return .{ .allocator = allocator, .options = opts };
}

pub fn auth(self: *Self) *Auth {
    return &self.interface;
}

pub fn deinit(self: *Self) void {
    self.interface.end();
    self.* = undefined;
}

// PAM retains conv_state and its context; begin runs at the backend's final address.
fn begin(interface: *Auth, opts: Auth.BeginOptions) !void {
    const self: *Self = @fieldParentPtr("interface", interface);
    std.debug.assert(self.pam == null);
    self.conversation = .{ .interface = opts.conversation };
    errdefer self.interface.end();
    const allocator = self.allocator;
    try locale.restore(allocator, self.options.environ);
    if (opts.locale) |name| try locale.apply(name);
    self.conv_state = .{ .conv = Conversation.callback, .ctx = &self.conversation };
    self.pam = try Pam.init(allocator, .{
        .service_name = opts.service_name,
        .user = opts.username,
        .state = &self.conv_state,
    });
    try self.pam.?.setItem(.tty, opts.tty);
}

fn authenticate(interface: *Auth) !Auth.Result {
    const self: *Self = @fieldParentPtr("interface", interface);
    return self.authResult(self.check(self.pam.?.authenticate(.{})));
}

fn authorize(interface: *Auth) !Auth.Result {
    const self: *Self = @fieldParentPtr("interface", interface);
    return self.authResult(self.authorizeUser());
}

fn authResult(self: *Self, result: anyerror!void) !Auth.Result {
    result catch |err| {
        if (self.conversation.failure) |failure| return switch (failure) {
            error.AuthCancelled => .cancelled,
            else => failure,
        };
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
    return .success;
}

fn authorizeUser(self: *Self) !void {
    const pam = &self.pam.?;
    self.check(pam.accountMgmt(.{})) catch |err| switch (err) {
        error.NewAuthTokenRequired => {
            // Noninteractive callers cannot satisfy a required password change.
            if (self.conversation.interface == null) return err;
            try self.check(pam.changeAuthToken(.{
                .change_expired_authtok = true,
            }));
        },
        else => return err,
    };
    try self.check(pam.setCred(.{ .action = .establish }));
}

fn check(self: *Self, result: pam_mod.PamError!void) !void {
    if (self.conversation.failure) |err| return err;
    return result;
}

fn openSession(interface: *Auth, opts: Auth.OpenSessionOptions) !Auth.SessionInfo {
    const self: *Self = @fieldParentPtr("interface", interface);
    const pam = &self.pam.?;
    std.debug.assert(!pam.session_open);
    try pam.setItem(.tty, opts.tty);
    var env_buf: [256]u8 = undefined;
    var env_allocator: std.heap.BufferFirstAllocator = .init(&env_buf, self.allocator);
    const allocator = env_allocator.allocator();
    for (opts.env) |variable| {
        const assignment = try std.fmt.allocPrintSentinel(
            allocator,
            "{s}={s}",
            .{ variable.name, variable.value },
            0,
        );
        defer allocator.free(assignment);
        try pam.putEnv(assignment);
    }
    try self.check(pam.openSession(.{}));
    // PAM may change the account during authentication or session setup.
    const username = try pam.getItem(.user) orelse return error.PamUserUnavailable;
    if (username.len == 0) return error.PamUserUnavailable;
    return .{
        .username = username,
        .env = try pam.createEnvListMap(),
    };
}

fn end(interface: *Auth) void {
    const self: *Self = @fieldParentPtr("interface", interface);
    if (self.pam) |*pam| pam.deinit();
    self.* = .init(self.allocator, self.options);
}

const Conversation = struct {
    interface: ?Auth.Conversation = null,
    failure: ?anyerror = null,

    fn callback(_: std.mem.Allocator, msgs: pam_mod.Messages, self: *Conversation) !void {
        if (self.failure) |err| return switch (err) {
            error.AuthCancelled => error.Abort,
            else => err,
        };
        self.respond(msgs) catch |err| {
            self.failure = err;
            return err;
        };
    }

    fn respond(self: *Conversation, msgs: pam_mod.Messages) !void {
        var iter = msgs.iter();
        while (try iter.next()) |msg| switch (msg) {
            .prompt_echo_off, .prompt_echo_on => |prompt| {
                const conv = self.interface orelse return error.PromptNotExpected;
                var buf: [4096]u8 = undefined;
                defer std.crypto.secureZero(u8, &buf);
                const response = try conv.prompt(conv.ctx, .{
                    .echo = msg == .prompt_echo_on,
                    .message = prompt.message,
                }, &buf);
                try prompt.respond(response);
            },
            .text_info, .error_msg => |message| {
                if (self.interface) |conv| try conv.message(conv.ctx, .{
                    .is_error = msg == .error_msg,
                    .message = message,
                });
            },
        };
    }
};
