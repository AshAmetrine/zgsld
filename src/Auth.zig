const std = @import("std");
const Auth = @This();

pub const Mock = @import("Auth/Mock.zig");

vtable: *const VTable,

pub const Conversation = struct {
    /// Borrowed until the authentication attempt ends.
    ctx: *anyopaque,
    /// Returns a slice of resp_buf. The backend erases it after consuming it.
    /// Report explicit user cancellation as error.AuthCancelled.
    prompt: *const fn (ctx: *anyopaque, req: Prompt, resp_buf: []u8) anyerror![]const u8,
    message: *const fn (ctx: *anyopaque, msg: Message) anyerror!void,

    pub const Prompt = struct {
        echo: bool,
        message: []const u8,
    };

    pub const Message = struct {
        is_error: bool,
        message: []const u8,

        pub fn info(msg: []const u8) Message {
            return .{
                .is_error = false,
                .message = msg,
            };
        }

        pub fn err(msg: []const u8) Message {
            return .{
                .is_error = true,
                .message = msg,
            };
        }
    };
};

pub const Result = enum { success, rejected, cancelled };

/// Strings are borrowed during begin; backends must copy any they retain.
pub const BeginOptions = struct {
    username: [:0]const u8,
    service_name: [:0]const u8,
    tty: [:0]const u8,
    locale: ?[:0]const u8 = null,
    /// Borrowed until end. Without a conversation, prompts fail and messages are discarded.
    conversation: ?Conversation = null,
};

pub const EnvVar = struct {
    /// Contains neither '=' nor NUL. Values must also be free of NUL bytes.
    name: []const u8,
    value: []const u8,
};

/// Inputs are borrowed for the duration of openSession.
pub const OpenSessionOptions = struct {
    tty: [:0]const u8,
    env: []const EnvVar = &.{},
};
pub const SessionInfo = struct {
    /// Borrows backend storage until end.
    username: [:0]const u8,
    /// Owned by the caller. Free after spawning the session child.
    env: std.process.Environ.Map,
};

pub const VTable = struct {
    begin: *const fn (*Auth, BeginOptions) anyerror!void,
    authenticate: *const fn (*Auth) anyerror!Result,
    authorize: *const fn (*Auth) anyerror!Result,
    openSession: *const fn (*Auth, OpenSessionOptions) anyerror!SessionInfo,
    end: *const fn (*Auth) void,
};

/// Starts an attempt. On failure the backend releases any partial state.
pub fn begin(self: *Auth, opts: BeginOptions) !void {
    return self.vtable.begin(self, opts);
}

/// Verifies the user's identity using the attempt's conversation.
pub fn authenticate(self: *Auth) !Result {
    return self.vtable.authenticate(self);
}

/// Checks account eligibility and establishes credentials, handling required password changes.
pub fn authorize(self: *Auth) !Result {
    return self.vtable.authorize(self);
}

/// Opens a session. The caller decides which authentication and authorization steps precede it.
pub fn openSession(self: *Auth, opts: OpenSessionOptions) !SessionInfo {
    return self.vtable.openSession(self, opts);
}

/// Close any opened session and release credentials after all session children stop.
/// Safe when no attempt is active.
pub fn end(self: *Auth) void {
    self.vtable.end(self);
}
