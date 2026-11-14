const std = @import("std");
const ipc = @import("ipc");
const Auth = @import("auth");
const build_options = @import("build_options");
const Mock = Auth.Mock;
const event_buf_size = 4096;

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

pub fn run(io: std.Io, connection: *ipc.Connection, options: Options) !void {
    var conversation: Auth.IpcConversation = .{ .io = io, .connection = connection };

    // Snapshot the username before prompts reuse the event buffer. Preview does
    // not open a system session, so this bounded storage is sufficient per attempt.
    var auth_buf: [event_buf_size + 1]u8 = undefined;
    var allocator = std.heap.FixedBufferAllocator.init(&auth_buf);
    var mock = Mock.init(allocator.allocator(), .{ .scenario = options });
    defer mock.deinit();
    var host_env = std.process.Environ.Map.init(allocator.allocator());
    defer host_env.deinit();
    var event_buf: [event_buf_size]u8 = undefined;
    var authenticated = false;

    while (true) {
        defer std.crypto.secureZero(u8, &event_buf);
        const event = connection.readEvent(io, &event_buf) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        switch (event) {
            .login_cancel => {
                mock.interface.end();
                authenticated = false;
                try connection.writeEvent(io, &.login_cancelled);
            },
            .start_auth => |request| {
                if (authenticated) return error.UnexpectedPreviewEvent;
                mock.interface.end();
                allocator.reset();
                try mock.interface.begin(.{
                    .username = request.user,
                    .service_name = "",
                    .tty = "",
                    .host_env = &host_env,
                });
                const result = mock.interface.authenticate(conversation.interface()) catch |err|
                    switch (err) {
                        error.MockFailure => {
                            try connection.writeEvent(io, &.{
                                .err = .{ .code = .internal_error },
                            });
                            continue;
                        },
                        error.UnexpectedEvent => return error.UnexpectedPreviewEvent,
                        else => return err,
                    };
                authenticated = result == .authenticated;
                switch (result) {
                    .cancelled => {
                        mock.interface.end();
                        try connection.writeEvent(io, &.login_cancelled);
                    },
                    .authenticated, .rejected => try connection.writeEvent(io, &.{
                        .auth_result = .{ .ok = authenticated },
                    }),
                }
            },
            .set_session_env => {
                if (!authenticated) return error.UnexpectedPreviewEvent;
            },
            .start_session => |info| {
                if (!authenticated) return error.UnexpectedPreviewEvent;
                info.validate(build_options.x11_support) catch {
                    try connection.writeEvent(io, &.{ .err = .{ .code = .invalid_request } });
                    continue;
                };
                try connection.writeEvent(io, &.session_accepted);
                return;
            },
            else => return error.UnexpectedPreviewEvent,
        }
    }
}
