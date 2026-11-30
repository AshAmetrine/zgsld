const std = @import("std");
const ipc = @import("ipc");
const Runtime = @import("Runtime.zig");

pub const RunOpts = struct {
    service_name: [:0]const u8,
    user: [:0]const u8,
    info: ipc.SessionInfo,
};

pub fn run(runtime: *const Runtime, opts: RunOpts) !void {
    const session_vt = runtime.resolveSessionVt(opts.info.session_type);
    try runtime.beginAuth(.{
        .username = opts.user,
        .service_name = opts.service_name,
        .vt = session_vt,
    });
    defer {
        runtime.worker_conn.beginCleanup() catch {};
        runtime.auth.end();
    }
    switch (try runtime.auth.authorize()) {
        .success => {},
        .rejected => return error.AuthRejected,
        .cancelled => return error.AuthCancelled,
    }

    var session_envmap = std.process.Environ.Map.init(runtime.allocator);
    defer session_envmap.deinit();
    if (opts.info.session_type == .x11) {
        try session_envmap.put("XDG_SESSION_TYPE", "x11");
    }
    try runtime.runSession(.{ .info = opts.info, .env_map = &session_envmap });
}
