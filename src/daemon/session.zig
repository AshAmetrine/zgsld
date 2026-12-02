const std = @import("std");
const build_options = @import("build_options");
const ipc = @import("ipc");
const common = @import("common");
const Config = common.Config;
const Entry = common.desktop.Entry;

pub const Resolved = struct {
    info: ipc.SessionInfo,
    environment: ?[3]ipc.SessionEnvVar = null,
};

/// The resolved data is owned by the request arena or borrows from the request.
pub fn resolve(
    arena: std.mem.Allocator,
    io: std.Io,
    config: Config.SessionConfig,
    request: ipc.SessionRequest,
) !Resolved {
    const session: Resolved = switch (request) {
        .desktop => |key| try resolveDesktop(arena, io, config, key),
        .custom => |info| .{ .info = info },
    };
    try session.info.validate(build_options.x11_support);

    // A desktop entry can expand beyond the IPC limit even when its key fits.
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    if (session.environment) |environment| {
        for (environment) |variable| {
            try ipc.cbor.interface.writeEvent(&discarding.writer, &.{
                .set_session_env = variable,
            });
        }
    }
    var encoded_buf: [ipc.cbor.max_event_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &encoded_buf);
    var encoded: std.Io.Writer = .fixed(&encoded_buf);
    try ipc.cbor.interface.writeEvent(&encoded, &.{
        .start_session = .{ .custom = session.info },
    });

    // Ensure the request fits in the buffer.
    var decoded: [ipc.cbor.max_event_bytes]u8 align(@alignOf([]const u8)) = undefined;
    defer std.crypto.secureZero(u8, &decoded);
    var fba = std.heap.FixedBufferAllocator.init(&decoded);
    var reader: std.Io.Reader = .fixed(encoded.buffered());
    _ = ipc.cbor.interface.readEvent(&reader, &discarding.writer, fba.allocator()) catch |err|
        switch (err) {
            error.OutOfMemory => return error.BufferTooSmall,
            else => return err,
        };
    return session;
}

fn resolveDesktop(
    arena: std.mem.Allocator,
    io: std.Io,
    config: Config.SessionConfig,
    key: []const u8,
) !Resolved {
    if (key.len == 0 or std.mem.findAny(u8, key, "/\\\x00") != null or
        std.mem.eql(u8, key, ".") or std.mem.eql(u8, key, ".."))
        return error.InvalidSession;

    var filename_buf: [std.Io.Dir.max_name_bytes]u8 = undefined;
    const filename = try std.mem.print(&filename_buf, "{s}.desktop", .{key});
    const directories = [_]struct { path: []const u8, session_type: ipc.SessionType }{
        .{ .path = config.wayland_dir, .session_type = .command },
        .{ .path = config.x11_dir, .session_type = .x11 },
    };
    for (directories) |directory| {
        if (directory.session_type == .x11 and !build_options.x11_support) continue;
        if (directory.path.len == 0) continue;

        var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = if (std.Io.Dir.path.isAbsolute(directory.path))
            ""
        else cwd: {
            const cwd_len = try std.process.currentPath(io, &cwd_buf);
            break :cwd cwd_buf[0..cwd_len];
        };
        const path = try std.Io.Dir.path.join(arena, &.{ cwd, directory.path, filename });
        const entry = Entry.parseFile(arena, io, path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return .{
            .info = .{
                .session_type = directory.session_type,
                .argv = entry.argv,
            },
            .environment = .{
                .{ .key = "XDG_SESSION_TYPE", .value = switch (directory.session_type) {
                    .command => "wayland",
                    .x11 => "x11",
                } },
                .{ .key = "XDG_SESSION_DESKTOP", .value = key },
                .{ .key = "XDG_CURRENT_DESKTOP", .value = if (entry.desktop_names) |names|
                    names.value
                else
                    "" },
            },
        };
    }
    return error.SessionNotFound;
}
