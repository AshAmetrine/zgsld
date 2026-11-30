const ipc = @import("ipc");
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

    const session_info: ipc.SessionInfo = .{
        .session_type = settings.session_type,
        .command = .{
            .session_cmd = settings.command,
            .source_profile = false,
        },
    };
    try runtime.runSession(.{
        .info = session_info,
        .class = .greeter,
        .launch = worker_config.takeGreeterLaunch(),
    });
}
