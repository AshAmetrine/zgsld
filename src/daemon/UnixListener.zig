const std = @import("std");

const UnixListener = @This();
const Server = std.Io.net.Server;
const UnixAddress = std.Io.net.UnixAddress;
// Include room for the terminator, including on targets with a shorter sockaddr_un.
const path_capacity = @sizeOf(@FieldType(std.posix.sockaddr.un, "path"));

server: ?Server = null,
path_buf: [path_capacity]u8 = @splat(0),
interrupted: std.atomic.Value(bool) = .init(false),

pub const Options = struct {
    /// Absolute prefix under an existing parent that prevents others
    /// from moving or deleting the socket directory.
    path_prefix: []const u8,
    uid: std.posix.uid_t,
    gid: std.posix.gid_t,
};

/// Opens the listener and returns a path borrowed until `close`.
/// Keep the listener at a stable address while using the returned path.
pub fn listen(self: *UnixListener, io: std.Io, opts: Options) ![:0]const u8 {
    if (self.server != null) return error.AlreadyListening;
    if (!std.Io.Dir.path.isAbsolute(opts.path_prefix) or
        std.mem.findScalar(u8, opts.path_prefix, 0) != null)
        return error.InvalidPathPrefix;

    var random: [12]u8 = undefined;
    io.random(&random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    const path = std.mem.printSentinel(
        &self.path_buf,
        "{s}-{s}/socket",
        .{ opts.path_prefix, suffix },
        0,
    ) catch return error.NameTooLong;
    const address = try UnixAddress.init(path);
    const dir_path = std.Io.Dir.path.dirname(path).?;

    try std.Io.Dir.createDirAbsolute(io, dir_path, .fromMode(0o700));
    errdefer removePaths(io, path);
    var server = try address.listen(io, .{ .kernel_backlog = 1 });
    errdefer server.deinit(io);

    // Threaded.dirSetFileOwner is unimplemented. Keep the directory private
    // until the socket path has the greeter's ownership and permissions.
    const status = std.c.fchownat(std.posix.AT.FDCWD, path, opts.uid, opts.gid, 0);
    switch (std.c.errno(status)) {
        .SUCCESS => {},
        .ACCES => return error.AccessDenied,
        .PERM => return error.PermissionDenied,
        else => |err| return std.posix.unexpectedErrno(err),
    }
    try std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(0o600), .{});
    try std.Io.Dir.cwd().setFilePermissions(io, dir_path, .fromMode(0o711), .{});

    self.server = server;
    return path;
}

/// Returns a stream owned by the caller. Only one accept may be in progress at a time.
pub fn accept(self: *UnixListener, io: std.Io) Server.AcceptError!std.Io.net.Stream {
    if (self.interrupted.load(.acquire)) return error.SocketNotListening;
    const server = if (self.server) |*server| server else return error.SocketNotListening;
    const result = server.accept(io);
    if (self.interrupted.load(.acquire)) {
        if (result) |stream| stream.close(io) else |_| {}
        return error.SocketNotListening;
    }
    return result;
}

/// Stops acceptance until `close`. May run concurrently with `accept`.
pub fn interrupt(self: *UnixListener) void {
    const server = if (self.server) |*server| server else return;
    self.interrupted.store(true, .release);
    _ = std.c.shutdown(server.socket.handle, std.c.SHUT.RDWR);
}

/// Releases the listening socket and its paths. Call after all `accept` and `interrupt` calls have returned.
pub fn close(self: *UnixListener, io: std.Io) void {
    const server = if (self.server) |*server| server else return;
    server.deinit(io);
    removePaths(io, std.mem.sliceTo(&self.path_buf, 0));
    self.* = .{};
}

fn removePaths(io: std.Io, path: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    std.Io.Dir.deleteDirAbsolute(io, std.Io.Dir.path.dirname(path).?) catch {};
}
