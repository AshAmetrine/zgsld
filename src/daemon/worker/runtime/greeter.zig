const std = @import("std");
const ipc = @import("ipc");
const env_mod = @import("env.zig");
const Auth = @import("auth");
const Runtime = @import("Runtime.zig");
const WorkerConfig = @import("../WorkerConfig.zig");

pub fn run(runtime: *const Runtime, worker_config: *WorkerConfig.Received) !void {
    const value = &worker_config.value;
    const settings = value.session.greeter;
    const session_vt = runtime.resolveSessionVt(settings.session_type);
    var native: Runtime.NativeAuth = undefined;
    try runtime.initAuth(&native, .{
        .username = settings.username,
        .service_name = value.service_name,
        .purpose = .greeter,
        .vt = session_vt,
    });
    defer native.interface.deinit();

    var session = blk: {
        defer worker_config.closeFiles(runtime.io);

        var tty_file = try session_vt.openSessionTty(runtime.io);
        errdefer if (tty_file.handle > 2) tty_file.close(runtime.io);

        var empty_env = std.process.Environ.Map.init(runtime.allocator);
        defer empty_env.deinit();
        const authenticated = try runtime.openAuthSession(
            &native.interface,
            session_vt,
            &empty_env,
        );
        var envmap = try authenticated.env.clone(runtime.allocator);
        defer envmap.deinit();
        const user_info = try env_mod.applyUserEnv(authenticated.username, &envmap);

        try env_mod.applyTermEnv(&envmap, runtime.env_map);
        for (settings.launch.environment) |variable| {
            try envmap.put(variable.name, variable.value);
        }

        const session_info: ipc.SessionInfo = .{
            .session_type = settings.session_type,
            .command = .{
                .session_cmd = settings.command,
                .source_profile = false,
            },
        };

        break :blk try runtime.spawnSession(.{
            .session_info = session_info,
            .envmap = &envmap,
            .user_info = user_info,
            .vt = session_vt,
            .tty_file = tty_file,
            .stderr = .inherit,
            .inherit_files = settings.launch.inherit_files,
        });
    };
    defer session.deinit(runtime.io);

    try session.wait();
}
