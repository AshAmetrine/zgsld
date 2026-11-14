const std = @import("std");
pub const passwd = @import("users/passwd.zig");
pub const AccountService = @import("users/AccountService.zig");

pub const User = struct {
    name: []const u8,
    display_name: []const u8,
    shell: []const u8,
    avatar_path: ?[]const u8 = null,
    language: ?[:0]const u8 = null,
    session: ?[]const u8 = null,
    session_type: ?[]const u8 = null,
    login_frequency: ?u64 = null,
    login_time: ?i64 = null,
};

pub const OwnedUser = struct {
    user: User,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *OwnedUser) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const UserList = struct {
    items: []const User,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *UserList) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn getUsers(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    opts: passwd.Options,
) !UserList {
    var service = AccountService.init(allocator, io, env_map) catch |err| {
        return switch (err) {
            error.OutOfMemory, error.Canceled => err,
            else => passwd.getUsers(allocator, io, opts),
        };
    };
    defer service.deinit();

    return service.getUsers(allocator) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => err,
        else => passwd.getUsers(allocator, io, opts),
    };
}

pub fn getUser(allocator: std.mem.Allocator, io: std.Io, username: [:0]const u8) !?OwnedUser {
    // TODO: Look up the user through AccountService, then fall back.
    return passwd.getUser(allocator, io, username);
}

test {
    _ = passwd;
}
