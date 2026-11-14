const std = @import("std");
const ipc = @import("ipc");
const Auth = @import("auth");
const Runtime = @import("Runtime.zig");

pub const RunOpts = struct {
    service_name: [:0]const u8,
    user: [:0]const u8,
    info: ipc.SessionInfo,
};

pub fn run(runtime: *const Runtime, opts: RunOpts) !void {
    const session_vt = runtime.resolveSessionVt(opts.info.session_type);
    var native: Runtime.NativeAuth = undefined;
    try runtime.initAuth(&native, .{
        .username = opts.user,
        .service_name = opts.service_name,
        .purpose = .autologin,
        .vt = session_vt,
    });
    defer native.interface.deinit();
    const no_conversation: Auth.Conversation = .{
        .ctx = undefined,
        .prompt = unexpectedPrompt,
        .message = discardMessage,
    };
    switch (try native.interface.authenticate(no_conversation)) {
        .authenticated => {},
        .rejected => return error.AuthRejected,
        .cancelled => return error.AuthCancelled,
    }

    var session = blk: {
        const tty_file = try session_vt.openSessionTty(runtime.io);
        errdefer if (tty_file.handle > 2) tty_file.close(runtime.io);

        var session_envmap = std.process.Environ.Map.init(runtime.allocator);
        defer session_envmap.deinit();
        if (opts.info.session_type == .x11) {
            try session_envmap.put("XDG_SESSION_TYPE", "x11");
        }
        break :blk try runtime.startSession(&native.interface, .{
            .info = opts.info,
            .env_map = &session_envmap,
            .vt = session_vt,
            .tty_file = tty_file,
        });
    };
    defer session.deinit(runtime.io);

    try session.wait();
}

fn unexpectedPrompt(_: *anyopaque, _: ipc.AuthPrompt, _: []u8) ![]const u8 {
    return error.PromptNotExpected;
}

fn discardMessage(_: *anyopaque, _: ipc.AuthMessage) !void {}
