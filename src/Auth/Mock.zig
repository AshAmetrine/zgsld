const std = @import("std");
const Auth = @import("../Auth.zig");
const Mock = @This();
const event_buf_size = 4096;

interface: Auth = .{ .vtable = &.{
    .begin = begin,
    .authenticate = authenticate,
    .authorize = authorize,
    .openSession = openSession,
    .end = end,
} },
allocator: std.mem.Allocator,
io: std.Io,
username: ?[:0]u8 = null,
scenario: Scenario,
noninteractive_result: ?Auth.Result = null,
shutdown: ?*std.Io.Event = null,
conv: ?Auth.Conversation = null,
state: StepState = .{},

pub const Options = struct {
    scenario: Scenario = .{},
    /// Overrides the scenario for non-interactive attempts.
    noninteractive_result: ?Auth.Result = null,
    /// Signal to interrupt any pending delay.
    shutdown: ?*std.Io.Event = null,
};

/// Scenario data and the shutdown event are borrowed until deinit.
pub fn init(allocator: std.mem.Allocator, io: std.Io, opts: Options) Mock {
    return .{
        .allocator = allocator,
        .io = io,
        .scenario = opts.scenario,
        .noninteractive_result = opts.noninteractive_result,
        .shutdown = opts.shutdown,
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
    self.conv = opts.conversation;
}

fn authenticate(interface: *Auth) !Auth.Result {
    const self: *Mock = @fieldParentPtr("interface", interface);
    if (self.conv == null) {
        if (self.noninteractive_result) |result| return result;
    }
    return authResult(self.runAuth());
}

fn authorize(interface: *Auth) !Auth.Result {
    const self: *Mock = @fieldParentPtr("interface", interface);
    defer self.state.clear();
    if (self.conv == null and self.noninteractive_result != null) return .success;
    return authResult(self.runSteps(self.scenario.post_auth_steps, &self.state));
}

fn authResult(result: anyerror!bool) !Auth.Result {
    const success = result catch |err| switch (err) {
        error.AuthCancelled => return .cancelled,
        else => return err,
    };
    return if (success) .success else .rejected;
}

fn runAuth(self: *Mock) !bool {
    if (!try self.runSteps(self.scenario.authenticate_steps, &self.state)) return false;
    if (self.scenario.expected_user) |expected| {
        if (!std.mem.eql(u8, expected, self.username.?)) return false;
    }
    return true;
}

fn openSession(interface: *Auth, opts: Auth.OpenSessionOptions) !Auth.SessionInfo {
    const self: *Mock = @fieldParentPtr("interface", interface);
    var env = std.process.Environ.Map.init(self.allocator);
    errdefer env.deinit();
    for (opts.env) |variable| try env.put(variable.name, variable.value);
    return .{ .username = self.username.?, .env = env };
}

fn end(interface: *Auth) void {
    const self: *Mock = @fieldParentPtr("interface", interface);
    if (self.username) |username| self.allocator.free(username);
    self.username = null;
    self.conv = null;
    self.state.clear();
}

const password_auth_steps = [_]Step{
    .challenge("Password: ", .any, .{}),
};

const change_auth_token_steps = [_]Step{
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

    pub const password_auth: Scenario = .{};
    pub const password_change: Scenario = .{ .post_auth_steps = &change_auth_token_steps };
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
    on_failure: []const Auth.Conversation.Message = &.{},
};

pub const Step = union(enum) {
    internal_error: void,
    delay_ms: u32,
    auth_message: Auth.Conversation.Message,
    auth_challenge: struct {
        request: Auth.Conversation.Prompt,
        expected_response: ExpectedResponse,
        on_failure: []const Auth.Conversation.Message = &.{},
    },
    retry_block: struct {
        attempts: usize,
        steps: []const Step,
    },

    pub fn delay(milliseconds: u32) Step {
        return .{ .delay_ms = milliseconds };
    }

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

    fn clear(self: *StepState) void {
        std.crypto.secureZero(u8, &self.previous_response_buf);
        self.previous_response_len = null;
    }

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

fn runSteps(self: *const Mock, steps: []const Step, state: *StepState) !bool {
    for (steps) |step| switch (step) {
        .internal_error => return error.MockFailure,
        .delay_ms => |ms| try self.waitDelay(ms),
        .auth_message => |message| if (self.conv) |c| try c.message(c.ctx, message),
        .auth_challenge => |challenge| {
            const c = self.conv orelse return error.PromptNotExpected;
            var buf: [event_buf_size]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            const response = try c.prompt(c.ctx, challenge.request, &buf);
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
                for (challenge.on_failure) |message| try c.message(c.ctx, message);
                return false;
            }
            state.setPreviousResponse(response);
        },
        .retry_block => |retry| {
            if (retry.attempts == 0) return error.InvalidPreviewConfiguration;
            for (0..retry.attempts) |attempt| {
                var attempt_state = state.*;
                defer std.crypto.secureZero(u8, &attempt_state.previous_response_buf);
                if (try self.runSteps(retry.steps, &attempt_state)) {
                    state.* = attempt_state;
                    break;
                }
                if (attempt + 1 == retry.attempts) return false;
            }
        },
    };
    return true;
}

fn waitDelay(self: *const Mock, milliseconds: u32) error{AuthCancelled}!void {
    if (milliseconds == 0) return;
    const duration: std.Io.Duration = .fromMilliseconds(milliseconds);
    const shutdown = self.shutdown orelse {
        self.io.sleep(duration, .awake) catch return error.AuthCancelled;
        return;
    };
    const deadline: std.Io.Clock.Timestamp = .fromNow(self.io, .{
        .raw = duration,
        .clock = .awake,
    });
    shutdown.waitTimeout(self.io, .{ .deadline = deadline }) catch |err| switch (err) {
        error.Timeout => return,
        error.Canceled => return error.AuthCancelled,
    };
    return error.AuthCancelled;
}
