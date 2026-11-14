const std = @import("std");
const ipc = @import("ipc");
const Auth = @import("../Auth.zig");
const Mock = @This();
const event_buf_size = 4096;

interface: Auth = .{ .vtable = &.{
    .begin = begin,
    .authenticate = authenticate,
    .openSession = openSession,
    .end = end,
} },
allocator: std.mem.Allocator,
username: ?[:0]u8 = null,
scenario: Scenario,
env: std.process.Environ.Map,
authenticated: bool = false,
purpose: Auth.Purpose = .login,

pub const Options = struct {
    scenario: Scenario = .{},
};

/// Scenario data is borrowed until deinit.
pub fn init(allocator: std.mem.Allocator, opts: Options) Mock {
    return .{
        .allocator = allocator,
        .scenario = opts.scenario,
        .env = .init(allocator),
    };
}

pub fn auth(self: *Mock) *Auth {
    return &self.interface;
}

pub fn deinit(self: *Mock) void {
    self.interface.end();
    self.* = undefined;
}

fn begin(interface: *Auth, opts: Auth.BeginOptions) !void {
    const self: *Mock = @fieldParentPtr("interface", interface);
    std.debug.assert(self.username == null);
    if (std.mem.findScalar(u8, opts.username, 0) != null) return error.InvalidUsername;
    self.username = try self.allocator.dupeSentinel(u8, opts.username, 0);
    self.purpose = opts.purpose;
}

fn authenticate(interface: *Auth, conv: Auth.Conversation) !Auth.Result {
    const self: *Mock = @fieldParentPtr("interface", interface);
    self.authenticated = self.runAuth(conv) catch |err| switch (err) {
        error.AuthCancelled => return .cancelled,
        else => return err,
    };
    return if (self.authenticated) .authenticated else .rejected;
}

fn runAuth(self: *Mock, conv: Auth.Conversation) !bool {
    var state: StepState = .{};
    defer std.crypto.secureZero(u8, &state.previous_response_buf);
    if (!try runSteps(conv, self.scenario.authenticate_steps, &state)) return false;
    if (self.scenario.expected_user) |expected| {
        if (!std.mem.eql(u8, expected, self.username.?)) return false;
    }
    return runSteps(conv, self.scenario.post_auth_steps, &state);
}

fn openSession(interface: *Auth, opts: Auth.OpenSessionOptions) !Auth.SessionInfo {
    const self: *Mock = @fieldParentPtr("interface", interface);
    if (self.purpose != .greeter and !self.authenticated) return error.NotAuthenticated;
    const env = try opts.env.clone(self.allocator);
    self.env.deinit();
    self.env = env;
    return .{ .username = self.username.?, .env = &self.env };
}

fn end(interface: *Auth) void {
    const self: *Mock = @fieldParentPtr("interface", interface);
    self.env.deinit();
    if (self.username) |username| self.allocator.free(username);
    self.* = .init(self.allocator, .{ .scenario = self.scenario });
}

pub const password_auth_steps = [_]Step{
    .challenge("Password: ", .any, .{}),
};

pub const change_auth_token_steps = [_]Step{
    .info("Authentication token update required."),
    .challenge("Current password: ", .expect_previous, .{
        .on_failure = &.{
            .err("Current password is incorrect."),
        },
    }),
    .retry(3, &.{
        .challenge("New password: ", .any, .{}),
        .challenge("Retype new password: ", .expect_previous, .{
            .on_failure = &.{
                .err("Passwords do not match."),
            },
        }),
    }),
};

pub const Scenario = struct {
    authenticate_steps: []const Step = &password_auth_steps,
    post_auth_steps: []const Step = &.{},
    expected_user: ?[]const u8 = null,
};

pub const ExpectedResponse = union(enum) {
    pub fn expect(value: []const u8) ExpectedResponse {
        return .{ .value = value };
    }

    value: []const u8,
    any: void,
    expect_previous: void,
};

pub const ChallengeOptions = struct {
    echo: bool = false,
    on_failure: []const ipc.AuthMessage = &.{},
};

pub const Step = union(enum) {
    internal_error: void,
    auth_message: ipc.AuthMessage,
    auth_challenge: struct {
        request: ipc.AuthPrompt,
        expected_response: ExpectedResponse,
        on_failure: []const ipc.AuthMessage = &.{},
    },
    retry_block: struct {
        attempts: usize,
        steps: []const Step,
    },

    pub fn challenge(
        msg: []const u8,
        expected_response: ExpectedResponse,
        opts: ChallengeOptions,
    ) Step {
        return .{
            .auth_challenge = .{
                .request = .{
                    .echo = opts.echo,
                    .message = msg,
                },
                .expected_response = expected_response,
                .on_failure = opts.on_failure,
            },
        };
    }

    pub fn retry(attempts: usize, steps: []const Step) Step {
        return .{
            .retry_block = .{
                .attempts = attempts,
                .steps = steps,
            },
        };
    }

    pub fn info(msg: []const u8) Step {
        return .{
            .auth_message = .info(msg),
        };
    }

    pub fn err(msg: []const u8) Step {
        return .{
            .auth_message = .err(msg),
        };
    }
};

const StepState = struct {
    previous_response_buf: [event_buf_size]u8 = undefined,
    previous_response_len: ?usize = null,

    fn previousResponse(self: *const StepState) ?[]const u8 {
        const len = self.previous_response_len orelse return null;
        return self.previous_response_buf[0..len];
    }

    fn setPreviousResponse(self: *StepState, resp: []const u8) void {
        std.crypto.secureZero(u8, &self.previous_response_buf);
        @memcpy(self.previous_response_buf[0..resp.len], resp);
        self.previous_response_len = resp.len;
    }
};

fn runSteps(conv: Auth.Conversation, steps: []const Step, state: *StepState) !bool {
    for (steps) |step| switch (step) {
        .internal_error => return error.MockFailure,
        .auth_message => |message| try conv.message(conv.ctx, message),
        .auth_challenge => |challenge| {
            var buf: [event_buf_size]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            const response = try conv.prompt(conv.ctx, challenge.request, &buf);
            const matches = switch (challenge.expected_response) {
                .value => |expected| std.mem.eql(u8, response, expected),
                .any => true,
                .expect_previous => blk: {
                    const previous = state.previousResponse() orelse
                        return error.InvalidPreviewConfiguration;
                    break :blk std.mem.eql(u8, response, previous);
                },
            };
            if (!matches) {
                for (challenge.on_failure) |message| try conv.message(conv.ctx, message);
                return false;
            }
            state.setPreviousResponse(response);
        },
        .retry_block => |retry| {
            if (retry.attempts == 0) return error.InvalidPreviewConfiguration;
            for (0..retry.attempts) |attempt| {
                var attempt_state = state.*;
                defer std.crypto.secureZero(u8, &attempt_state.previous_response_buf);
                if (try runSteps(conv, retry.steps, &attempt_state)) {
                    state.* = attempt_state;
                    break;
                }
                if (attempt + 1 == retry.attempts) return false;
            }
        },
    };
    return true;
}
