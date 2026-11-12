const std = @import("std");
const builtin = @import("builtin");

const Family = enum(u16) {
    FamilyLocal = 256,
};

const Xauth = struct {
    family: Family,
    address: []const u8,
    display_number: []const u8,
    name: []const u8,
    data: []const u8,

    pub fn writeAll(self: Xauth, writer: *std.Io.Writer) !void {
        try writer.writeInt(u16, @backingInt(self.family), .big);

        for ([_][]const u8{ self.address, self.display_number, self.name, self.data }) |field| {
            try writer.writeInt(u16, @intCast(field.len), .big);
            try writer.writeAll(field);
        }
    }
};

const XauthRootDir = struct {
    path: []const u8,
    dir: std.Io.Dir,
};

pub fn createXauthEntry(
    io: std.Io,
    path_buf: []u8,
    display_num: []const u8,
    uid: std.posix.uid_t,
    gid: std.posix.gid_t,
    runtime_dir: ?[]const u8,
) ![]const u8 {
    if (display_num.len == 0) return error.InvalidDisplay;

    const xauth_file = try createUniqueXauthFile(io, path_buf, uid, gid, runtime_dir);
    errdefer std.Io.Dir.deleteFileAbsolute(io, xauth_file.path) catch {};
    defer xauth_file.file.close(io);

    var magic_cookie: [16]u8 = undefined;
    defer std.crypto.secureZero(u8, &magic_cookie);
    try io.randomSecure(&magic_cookie);
    var hostname_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = try std.posix.gethostname(&hostname_buf);

    const auth = Xauth{
        .family = .FamilyLocal,
        .address = hostname,
        .display_number = display_num,
        .name = "MIT-MAGIC-COOKIE-1",
        .data = &magic_cookie,
    };

    var file_w_buf: [1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &file_w_buf);
    var writer = xauth_file.file.writer(io, &file_w_buf);

    try auth.writeAll(&writer.interface);

    try writer.interface.flush();
    return xauth_file.path;
}

fn resolveXauthDir(
    io: std.Io,
    uid: std.posix.uid_t,
    gid: std.posix.gid_t,
    user_dir_buf: []u8,
    runtime_dir_opt: ?[]const u8,
) !XauthRootDir {
    if (runtime_dir_opt) |runtime_dir_raw| {
        const runtime_dir = std.mem.trimEnd(u8, runtime_dir_raw, "/");
        if (runtime_dir.len != 0 and std.Io.Dir.path.isAbsolute(runtime_dir)) {
            if (std.Io.Dir.openDirAbsolute(io, runtime_dir, .{ .follow_symlinks = false })) |dir| {
                const metadata = getDirMetadata(dir) catch {
                    dir.close(io);
                    return error.UnsafePathOwnership;
                };
                if (metadata.uid == uid and metadata.mode & 0o777 == 0o700) {
                    return .{
                        .path = runtime_dir,
                        .dir = dir,
                    };
                }
                dir.close(io);
            } else |_| {}
        }
    }

    const base_dir = "/tmp/zgsld";
    var tmp_dir = try std.Io.Dir.openDirAbsolute(io, "/tmp", .{ .follow_symlinks = false });
    defer tmp_dir.close(io);

    var base = try ensureOwnedDirAt(tmp_dir, io, "zgsld", @fromBackingInt(@intCast(0o755)), 0, 0);
    defer base.close(io);

    var user_dir_name_buf: [32]u8 = undefined;
    const user_dir_name = try std.mem.print(&user_dir_name_buf, "{d}", .{uid});
    var user_dir = try ensureOwnedDirAt(base, io, user_dir_name, @fromBackingInt(@intCast(0o700)), uid, gid);
    errdefer user_dir.close(io);

    const user_dir_path = try std.mem.print(user_dir_buf, "{s}/{s}", .{ base_dir, user_dir_name });
    return .{
        .path = user_dir_path,
        .dir = user_dir,
    };
}

const CreatedXauthFile = struct {
    path: []const u8,
    file: std.Io.File,
};

/// Finds a suitable dir to store the Xauth file,
/// then creates the file with a unique id.
fn createUniqueXauthFile(
    io: std.Io,
    path_buf: []u8,
    uid: std.posix.uid_t,
    gid: std.posix.gid_t,
    runtime_dir: ?[]const u8,
) !CreatedXauthFile {
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var xauth_dir = try resolveXauthDir(io, uid, gid, &base_buf, runtime_dir);
    defer xauth_dir.dir.close(io);

    for (0..16) |_| {
        var raw: [3]u8 = undefined;
        try io.randomSecure(&raw);
        const id = std.fmt.bytesToHex(&raw, .lower);
        const xauthority = try std.mem.print(path_buf, "{s}/Xauthority-{s}", .{ xauth_dir.path, id });
        const file_name = std.Io.Dir.path.basename(xauthority);

        const file = xauth_dir.dir.createFile(io, file_name, .{
            .permissions = @fromBackingInt(@intCast(0o600)),
            .exclusive = true,
            .truncate = false,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        errdefer {
            file.close(io);
            std.Io.Dir.deleteFileAbsolute(io, xauthority) catch {};
        }
        try file.setOwner(io, uid, gid);
        return .{
            .file = file,
            .path = xauthority,
        };
    }

    return error.PathAlreadyExists;
}

fn ensureOwnedDirAt(
    parent: std.Io.Dir,
    io: std.Io,
    name: []const u8,
    permissions: std.Io.Dir.Permissions,
    uid: std.posix.uid_t,
    gid: std.posix.gid_t,
) !std.Io.Dir {
    const created = blk: {
        parent.createDir(io, name, permissions) catch |err| switch (err) {
            error.PathAlreadyExists => break :blk false,
            else => return err,
        };
        break :blk true;
    };

    var dir = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    errdefer dir.close(io);

    if (created) {
        try dir.setOwner(io, uid, gid);
    } else {
        const owner = try getDirMetadata(dir);
        if (owner.uid != uid or owner.gid != gid) {
            return error.UnsafePathOwnership;
        }
    }
    try dir.setPermissions(io, permissions);
    return dir;
}

fn getDirMetadata(dir: std.Io.Dir) !struct {
    uid: std.posix.uid_t,
    gid: std.posix.gid_t,
    mode: std.posix.mode_t,
} {
    switch (comptime builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var statx = std.mem.zeroes(linux.Statx);
            switch (linux.errno(linux.statx(
                dir.handle,
                "",
                linux.AT.EMPTY_PATH,
                .{ .UID = true, .GID = true, .MODE = true },
                &statx,
            ))) {
                .SUCCESS => {
                    if (!statx.mask.UID or !statx.mask.GID or !statx.mask.MODE) return error.Unexpected;
                    return .{ .uid = statx.uid, .gid = statx.gid, .mode = statx.mode };
                },
                else => |err| return std.posix.unexpectedErrno(err),
            }
        },
        else => {
            var stat: std.c.Stat = undefined;
            const rc = std.c.fstat(dir.handle, &stat);
            switch (std.c.errno(rc)) {
                .SUCCESS => return .{ .uid = stat.uid, .gid = stat.gid, .mode = stat.mode },
                else => |err| return std.posix.unexpectedErrno(err),
            }
        },
    }
}
