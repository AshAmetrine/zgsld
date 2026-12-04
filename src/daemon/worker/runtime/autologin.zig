const std = @import("std");
const Runtime = @import("Runtime.zig");
const WorkerConfig = @import("../WorkerConfig.zig");

pub fn run(
    runtime: *const Runtime,
    service_name: [:0]const u8,
    settings: WorkerConfig.Autologin,
) !void {
    const resolved = settings.session;
    const session_vt = runtime.resolveSessionVt(resolved.info.session_type);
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
    }

    try runtime.runSession(.{
        .info = resolved.info,
        .env_map = &session_envmap,
    });
}
