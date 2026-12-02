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

pub const UserLookup = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    account_service: ?AccountService = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map) !UserLookup {
        return .{
            .allocator = allocator,
            .io = io,
            .account_service = AccountService.init(allocator, io, env_map) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => null,
            },
        };
    }

    pub fn deinit(self: *UserLookup) void {
        if (self.account_service) |*service| service.deinit();
        self.* = undefined;
    }

    pub fn getUsers(self: *UserLookup, opts: passwd.Options) !UserList {
        if (self.account_service) |*service| blk: {
            return service.getUsers(self.allocator) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => err,
                else => break :blk,
            };
        }

        return passwd.getUsers(self.allocator, self.io, opts);
    }

    pub fn getUser(self: *UserLookup, username: [:0]const u8) !?OwnedUser {
        if (self.account_service) |*service| blk: {
            return service.getUser(self.allocator, username) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => err,
                else => break :blk,
            };
        }

        return passwd.getUser(self.allocator, self.io, username);
    }
};

test {
    _ = passwd;
}
