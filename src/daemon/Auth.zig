const std = @import("std");
const ipc = @import("ipc");
const Auth = @This();

pub const Mock = @import("Auth/Mock.zig");
pub const IpcConversation = @import("worker/runtime/IpcConversation.zig");

vtable: *const VTable,

pub const Conversation = struct {
    /// Borrowed until the authentication attempt ends.
    ctx: *anyopaque,
    /// Returns a slice of resp_buf. The backend erases it after consuming it.
    /// Report explicit user cancellation as error.AuthCancelled.
    prompt: *const fn (ctx: *anyopaque, req: ipc.AuthPrompt, resp_buf: []u8) anyerror![]const u8,
    message: *const fn (ctx: *anyopaque, msg: ipc.AuthMessage) anyerror!void,
};

pub const Result = enum { authenticated, rejected, cancelled };
pub const Purpose = enum { login, autologin, greeter };

/// Strings are borrowed during begin; backends must copy any they retain.
pub const BeginOptions = struct {
    username: [:0]const u8,
    service_name: [:0]const u8,
    tty: [:0]const u8,
    /// Borrowed until the attempt ends.
    host_env: *const std.process.Environ.Map,
    locale: ?[:0]const u8 = null,
    purpose: Purpose = .login,
};

/// Inputs are borrowed for the duration of openSession.
pub const OpenSessionOptions = struct {
    tty: [:0]const u8,
    env: *const std.process.Environ.Map,
    seat: ?[]const u8 = null,
    vt_number: ?u8 = null,
};
pub const SessionInfo = struct {
    /// Both fields borrow backend storage until end.
    username: [:0]const u8,
    env: *const std.process.Environ.Map,
};

pub const VTable = struct {
    begin: *const fn (*Auth, BeginOptions) anyerror!void,
    authenticate: *const fn (*Auth, Conversation) anyerror!Result,
    openSession: *const fn (*Auth, OpenSessionOptions) anyerror!SessionInfo,
    end: *const fn (*Auth) void,
};

/// Starts an attempt. On failure the backend releases any partial state.
pub fn begin(self: *Auth, opts: BeginOptions) !void {
    return self.vtable.begin(self, opts);
}

pub fn authenticate(self: *Auth, conv: Conversation) !Result {
    return self.vtable.authenticate(self, conv);
}

pub fn openSession(self: *Auth, opts: OpenSessionOptions) !SessionInfo {
    return self.vtable.openSession(self, opts);
}

/// Close any opened session and release credentials after all session children stop.
/// Safe when no attempt is active.
pub fn end(self: *Auth) void {
    self.vtable.end(self);
}
