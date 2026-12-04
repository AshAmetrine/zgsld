const std = @import("std");
const Runtime = @import("Runtime.zig");
const WorkerConfig = @import("../WorkerConfig.zig");

pub fn run(
    runtime: *const Runtime,
    service_name: [:0]const u8,
    settings: WorkerConfig.Autologin,
) !void {
    const resolved = settings.session;
    const session_type = resolved.info.session_type;
    const session_vt = runtime.resolveSessionVt(session_type);
    try runtime.beginAuth(.{
        .username = settings.username,
        .service_name = service_name,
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
    if (resolved.environment) |environment| {
        for (environment) |variable| try session_envmap.put(variable.key, variable.value);
    } else if (session_type == .x11) {
        try session_envmap.put("XDG_SESSION_TYPE", "x11");
    }

    var arena = std.heap.ArenaAllocator.init(runtime.allocator);
    defer arena.deinit();
    try runtime.runSession(.{
        .session_type = session_type,
        .argv = try runtime.wrapArgv(arena.allocator(), resolved.info),
        .env_map = &session_envmap,
    });
}
