const std = @import("std");
const ipc = @import("ipc");
const Login = @import("login");
const signals = @import("signals.zig");
const Runtime = @import("Runtime.zig");

const log = std.log.scoped(.zgsld_worker);

pub const RunOpts = struct {
    service_name: [:0]const u8,
    ipc_socket: std.Io.File,
};

pub fn run(runtime: *const Runtime, opts: RunOpts) !void {
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var connection: ipc.StreamConnection = undefined;
    connection.initSocket(runtime.io, opts.ipc_socket, &rbuf, &wbuf, .{});
    defer connection.interface.close(runtime.io);
    var tty_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tty = try runtime.vt.resolveTtyDevicePath(runtime.io, &tty_buf);
    var login = Login.init(runtime.allocator, runtime.io, .{
        .connection = &connection.interface,
        .auth = runtime.auth,
        .service_name = opts.service_name,
        .tty = tty,
    });
    // Authentication must outlive the session and all its children.
    defer login.deinit();
    var session = blk: {
        var request = try login.nextSession() orelse return;
        defer request.env.deinit();
        if (signals.shutdownRequested()) return;
        connection.interface.close(runtime.io);
        const session_vt = runtime.resolveSessionVt(request.info.session_type);
        const tty_file = try session_vt.openSessionTty(runtime.io);
        errdefer if (tty_file.handle > 2) tty_file.close(runtime.io);
        break :blk try runtime.startSession(.{
            .info = request.info,
            .env_map = &request.env,
            .vt = session_vt,
            .tty_file = tty_file,
        });
    };
    defer session.deinit(runtime.io);
    log.debug("Waiting for session to end...", .{});
    try session.wait();
}
