const std = @import("std");
const user_utils = @import("../users.zig");
const User = user_utils.User;
const OwnedUser = user_utils.OwnedUser;
const UserList = user_utils.UserList;

pub const Passwd = struct {
    name: []const u8,
    uid: std.posix.uid_t,
    shell: []const u8,
};

pub const Options = struct {
    filter: *const fn (user: Passwd) bool = defaultUserFilter,
};

pub fn defaultUserFilter(user: Passwd) bool {
    if (user.uid < 500) return false;

    const shell_name = std.Io.Dir.path.basename(user.shell);
    for ([_][]const u8{ "false", "nologin" }) |shell| {
        if (std.mem.eql(u8, shell_name, shell)) return false;
    }

    return true;
}

pub fn getUser(allocator: std.mem.Allocator, io: std.Io, username: [:0]const u8) !?OwnedUser {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const user = try getUserLeaky(arena.allocator(), io, username) orelse {
        arena.deinit();
        return null;
    };
    return .{
        .arena = arena,
        .user = user,
    };
}

/// Returns user information from the password database.
/// It's recommended to use a `std.heap.ArenaAllocator` or similar.
/// Allocations are not freed on error.
pub fn getUserLeaky(allocator: std.mem.Allocator, io: std.Io, username: [:0]const u8) !?User {
    while (true) {
        std.c._errno().* = 0;
        if (std.c.getpwnam(username.ptr)) |pwd| return try userFromPwd(io, allocator, pwd);

        switch (std.c.errno(@as(c_int, -1))) {
            .SUCCESS => return null,
            .INTR => continue,
            .NOMEM => return error.OutOfMemory,
            else => return error.UserLookupFailed,
        }
    }
}

/// Returns filtered users from the password database.
/// Call `deinit` on the returned list to free its memory.
pub fn getUsers(allocator: std.mem.Allocator, io: std.Io, opts: Options) !UserList {
    var arena = std.heap.ArenaAllocator.init(allocator);
    const arena_allocator = arena.allocator();
    errdefer arena.deinit();
    const users = try getUsersLeaky(arena_allocator, io, opts);
    return .{
        .arena = arena,
        .items = users,
    };
}

/// Returns filtered users from the password database.
/// It's recommended to use a `std.heap.ArenaAllocator` or similar.
/// Allocations are not freed on error.
pub fn getUsersLeaky(allocator: std.mem.Allocator, io: std.Io, opts: Options) ![]User {
    std.c.setpwent();
    defer std.c.endpwent();

    var users = std.ArrayList(User).empty;

    while (true) {
        std.c._errno().* = 0;
        const pwd = std.c.getpwent() orelse {
            switch (std.c.errno(@as(c_int, -1))) {
                .SUCCESS => break,
                .INTR => continue,
                .NOMEM => return error.OutOfMemory,
                else => return error.UserEnumerationFailed,
            }
        };
        const passwd: Passwd = .{
            .name = std.mem.span(pwd.name.?),
            .uid = pwd.uid,
            .shell = std.mem.span(pwd.shell.?),
        };
        if (!opts.filter(passwd)) continue;

        const user = try userFromPwd(io, allocator, pwd);

        try users.append(allocator, user);
    }

    return users.items;
}

fn getAvatarPath(io: std.Io, allocator: std.mem.Allocator, home: []const u8) !?[]const u8 {
    if (!std.Io.Dir.path.isAbsolute(home)) return null;

    for ([_][]const u8{ ".face", ".face.icon" }) |filename| {
        const path = try std.Io.Dir.path.join(allocator, &.{ home, filename });
        std.Io.Dir.accessAbsolute(io, path, .{ .read = true }) catch |err| {
            allocator.free(path);
            switch (err) {
                error.FileNotFound, error.AccessDenied, error.PermissionDenied => continue,
                else => return err,
            }
        };
        return path;
    }
    return null;
}

fn userFromPwd(io: std.Io, allocator: std.mem.Allocator, pwd: *const std.c.passwd) !User {
    const username = try allocator.dupe(u8, std.mem.span(pwd.name.?));
    const shell = try allocator.dupe(u8, std.mem.span(pwd.shell.?));

    const display_name = blk: {
        if (pwd.gecos) |gecos| {
            const name = std.mem.sliceTo(std.mem.span(gecos), ',');
            if (name.len != 0) break :blk try allocator.dupe(u8, name);
        }
        break :blk username;
    };
    const home = std.mem.span(pwd.dir.?);
    const avatar_path = try getAvatarPath(io, allocator, home);

    return .{
        .display_name = display_name,
        .name = username,
        .shell = shell,
        .avatar_path = avatar_path,
    };
}

test "enumerates users" {
    var users = try getUsers(std.testing.allocator, std.testing.io, .{});
    defer users.deinit();

    for (users.items) |user| {
        try std.testing.expect(user.name.len != 0);
        try std.testing.expect(user.display_name.len != 0);
    }
}

test "get avatar path" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const size = try tmp.dir.realPath(io, &buf);
    const home = buf[0..size];

    try tmp.dir.writeFile(io, .{
        .sub_path = ".face",
        .data = "",
    });

    const avatar_path = try getAvatarPath(io, allocator, home);
    defer allocator.free(avatar_path.?);

    const expected = try std.Io.Dir.path.join(allocator, &.{ home, ".face" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, avatar_path.?);
}
