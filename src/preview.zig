const std = @import("std");
const ipc = @import("ipc");
const Auth = @import("auth");
const Login = @import("login");
const Mock = Auth.Mock;

pub const password_auth_steps = Mock.password_auth_steps;
pub const change_auth_token_steps = Mock.change_auth_token_steps;
pub const Step = Mock.Step;
pub const ExpectedResponse = Mock.ExpectedResponse;
pub const ChallengeOptions = Mock.ChallengeOptions;
pub const Options = Mock.Scenario;

pub const Codecs = struct {
    greeter: *ipc.Codec,
    daemon: *ipc.Codec,
};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    connection: *ipc.Connection,
    options: Options,
) !void {
    var mock = Mock.init(allocator, .{ .scenario = options });
    defer mock.deinit();
    var host_env = std.process.Environ.Map.init(allocator);
    defer host_env.deinit();
    var login = Login.init(allocator, io, .{
        .connection = connection,
        .auth = mock.auth(),
        .service_name = "",
        .tty = "",
        .host_env = &host_env,
    });
    defer login.deinit();
    _ = (login.nextSession() catch |err| switch (err) {
        error.UnexpectedEvent => return error.UnexpectedPreviewEvent,
        else => return err,
    }) orelse return;
    try connection.writeEvent(io, &.session_accepted);
}
