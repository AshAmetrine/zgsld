const std = @import("std");
const ipc = @import("ipc");
const Runtime = @import("Runtime.zig");

pub const RunOpts = struct {
    service_name: [:0]const u8,
    user: [:0]const u8,
    session_type: ipc.SessionType,
    command: []const u8,
};

pub fn run(runtime: *const Runtime, opts: RunOpts) !void {
    const session_vt = runtime.resolveSessionVt(opts.session_type);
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
    if (opts.session_type == .x11) {
        try session_envmap.put("XDG_SESSION_TYPE", "x11");
    }
    var arena = std.heap.ArenaAllocator.init(runtime.allocator);
    defer arena.deinit();
    const argv = try runtime.shellArgv(arena.allocator(), opts.session_type, opts.command);
    try runtime.runSession(.{
        .session_type = opts.session_type,
        .argv = &argv,
        .env_map = &session_envmap,
    });
}
