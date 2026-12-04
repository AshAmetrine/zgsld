const Runtime = @import("Runtime.zig");
const WorkerConfig = @import("../WorkerConfig.zig");

pub fn run(runtime: *const Runtime, worker_config: *WorkerConfig.Received) !void {
    const value = &worker_config.value;
    const settings = value.session.greeter;
    try runtime.beginAuth(settings.username, value.service_name, settings.info.session_type);
    defer runtime.endAuth();

    try runtime.runSession(.{
        .info = settings.info,
        .class = .greeter,
        .launch = worker_config.takeGreeterLaunch(),
    });
}
