const std = @import("std");
const ipc = @import("ipc");
const env_mod = @import("env.zig");
const Pam = @import("pam").Pam;
const Runtime = @import("Runtime.zig");
const WorkerConfig = @import("../WorkerConfig.zig");

pub fn run(runtime: *const Runtime, worker_config: *WorkerConfig.Received) !void {
    const value = &worker_config.value;
    const settings = value.session.greeter;
    var pam = try Pam(void).init(runtime.allocator, .{
        .user = settings.username,
        .service_name = value.service_name,
        .state = .discardAll(),
    });
    defer pam.deinit();

    var session = blk: {
        defer worker_config.closeFiles(runtime.io);

        const session_vt = runtime.resolveSessionVt(settings.session_type);
        var tty_file = try session_vt.openSessionTty(runtime.io);
        errdefer if (tty_file.handle > 2) tty_file.close(runtime.io);

        var tty_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const tty_path = try session_vt.resolveTtyDevicePath(runtime.io, &tty_path_buf);
        try pam.setItem(.tty, tty_path);

        try env_mod.preparePamSessionEnv(void, &pam, runtime.io, runtime.env_map, session_vt, .greeter);
        try pam.openSession(.{});
        var envmap = try pam.createEnvListMap();
        defer envmap.deinit();
        const user_info = try env_mod.applyUserEnv(void, &pam, &envmap);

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
