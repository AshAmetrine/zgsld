const std = @import("std");

const WorkerConfig = @import("WorkerConfig.zig");

pub const SpawnOpts = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    worker_path: []const u8,
    worker_config: *const WorkerConfig,
    worker_file: std.Io.File,
};

pub fn spawn(opts: SpawnOpts) !std.process.Child {
    try opts.worker_config.validate(opts.worker_file.handle);
    var worker_envmap = try createWorkerEnv(opts);
    defer worker_envmap.deinit();
    const extra_files: []const std.Io.File = switch (opts.worker_config.session) {
        .greeter => |greeter| greeter.launch.inherit_files,
        .user => |*file| @as(*const [1]std.Io.File, @ptrCast(file)),
        .autologin => &.{},
    };
    var file_buf: [2]std.Io.File = undefined;
    var scratch: std.heap.BufferFirstAllocator = .init(std.mem.asBytes(&file_buf), opts.allocator);
    const allocator = scratch.allocator();
    const files = try std.mem.concat(allocator, std.Io.File, &.{ &.{opts.worker_file}, extra_files });
    defer allocator.free(files);
    return std.process.spawn(opts.io, .{
        .argv = &.{opts.worker_path},
        .environ_map = &worker_envmap,
        .inherit_files = files,
    });
}

fn createWorkerEnv(opts: SpawnOpts) !std.process.Environ.Map {
    var worker_envmap = std.process.Environ.Map.init(opts.allocator);
    errdefer worker_envmap.deinit();

    const inherited_vars = [_][]const u8{
        "PATH",
        "TERM",
        "LANG",
        "LANGUAGE",
        "LOCALE_ARCHIVE",
        "LOCPATH",
        "PATH_LOCALE",
    };
    for (inherited_vars) |key| {
        if (opts.env_map.get(key)) |value| {
            try worker_envmap.put(key, value);
        }
    }

    var it = opts.env_map.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.startsWith(u8, key, "LC_")) {
            try worker_envmap.put(key, entry.value_ptr.*);
        }
    }

    const vt = opts.worker_config.vt;
    const vt_num = vt.ttyNumber(opts.io);
    // PAM also reads the process environment. A PTY must not inherit its outer seat.
    if (vt != .unmanaged or vt_num != null) {
        if (opts.env_map.get("XDG_SEAT")) |seat| {
            try worker_envmap.put("XDG_SEAT", seat);
        }
    }
    if (vt == .unmanaged) {
        if (vt_num) |number| {
            var vt_buf: [3]u8 = undefined;
            const value = try std.fmt.bufPrint(&vt_buf, "{d}", .{number});
            try worker_envmap.put("XDG_VTNR", value);
        }
    }
    var fd_buf: [16]u8 = undefined;
    try worker_envmap.put(
        "ZGSLD_WORKER_FD",
        try std.fmt.bufPrint(&fd_buf, "{d}", .{opts.worker_file.handle}),
    );
    return worker_envmap;
}
