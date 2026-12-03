const std = @import("std");
const Runtime = @import("Runtime.zig");
const WorkerConfig = @import("../WorkerConfig.zig");

pub fn run(runtime: *const Runtime, worker_config: *WorkerConfig.Received) !void {
    const value = &worker_config.value;
    const settings = value.session.greeter;
    const session_vt = runtime.resolveSessionVt(settings.session_type);
    try runtime.beginAuth(.{
        .username = settings.username,
        .service_name = value.service_name,
        .vt = session_vt,
    });
    defer {
        runtime.worker_conn.beginCleanup() catch {};
        runtime.auth.end();
    }

    var arena = std.heap.ArenaAllocator.init(runtime.allocator);
    defer arena.deinit();
    const argv = try runtime.shellArgv(arena.allocator(), settings.session_type, settings.command);
    try runtime.runSession(.{
        .session_type = settings.session_type,
        .argv = &argv,
        .class = .greeter,
        .launch = worker_config.takeGreeterLaunch(),
    });
}
