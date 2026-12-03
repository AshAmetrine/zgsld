const std = @import("std");
const ipc = @import("ipc");
const Login = @import("login");
const signals = @import("signals.zig");
const Runtime = @import("Runtime.zig");

pub const RunOpts = struct {
    service_name: [:0]const u8,
    ipc_socket: std.Io.File,
};

pub fn run(runtime: *const Runtime, opts: RunOpts) !void {
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var connection: ipc.StreamConnection = undefined;
    connection.initSocket(runtime.io, opts.ipc_socket, &rbuf, &wbuf, .{ .capabilities = .{} });
    defer connection.interface.close(runtime.io);
    var tty_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tty = try runtime.vt.resolveTtyDevicePath(runtime.io, &tty_buf);
    var login: Login = undefined;
    login.init(runtime.allocator, runtime.io, .{
        .connection = &connection.interface,
        .auth = runtime.auth,
        .service_name = opts.service_name,
        .tty = tty,
    });
    // Authentication must outlive the session and all its children.
    defer {
        runtime.worker_conn.beginCleanup() catch {};
        login.deinit();
    }
    var request = try login.nextSession() orelse return;
    defer request.env.deinit();
    if (signals.shutdownRequested()) return;
    // The daemon resolves desktop IDs before forwarding the request to the worker.
    const info = request.session.custom;
    if (info.session_type == .x11 and !request.env.contains("XDG_SESSION_TYPE")) {
        try request.env.put("XDG_SESSION_TYPE", "x11");
    }
    var arena = std.heap.ArenaAllocator.init(runtime.allocator);
    defer arena.deinit();
    const argv = try runtime.wrapArgv(arena.allocator(), info);
    login.conversation.connection = null;
    connection.interface.close(runtime.io);
    try runtime.runSession(.{
        .session_type = info.session_type,
        .argv = argv,
        .env_map = &request.env,
    });
}
