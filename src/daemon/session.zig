const std = @import("std");
const build_options = @import("build_options");
const ipc = @import("ipc");
const common = @import("common");
const Config = common.Config;
const Entry = common.desktop.Entry;

pub const Resolved = struct {
    info: ipc.SessionInfo,
    environment: ?[3]ipc.SessionEnvVar = null,

    pub fn clone(self: Resolved, arena: std.mem.Allocator) std.mem.Allocator.Error!Resolved {
        var copy = self;
        const argv = try arena.alloc([]const u8, self.info.argv.len);
        for (argv, self.info.argv) |*arg, value| arg.* = try arena.dupe(u8, value);
        copy.info.argv = argv;
        if (copy.environment) |*environment| {
            for (environment) |*variable| {
                variable.key = try arena.dupe(u8, variable.key);
                variable.value = try arena.dupe(u8, variable.value);
            }
        }
        return copy;
    }

    pub fn validate(self: Resolved) !void {
        try self.info.validate(build_options.x11_support);
        if (self.environment) |environment| {
            for (environment) |variable| try variable.validate();
        }
    }

    fn validateForIpc(self: Resolved) !void {
        try self.info.validate(build_options.x11_support);
        var discarding: std.Io.Writer.Discarding = .init(&.{});
        if (self.environment) |environment| {
            for (environment) |variable| {
                try ipc.cbor.interface.writeEvent(&discarding.writer, &.{
                    .set_session_env = variable,
                });
            }
        }
        try ipc.cbor.interface.writeEvent(&discarding.writer, &.{
            .start_session = .{ .custom = self.info },
        });
    }
};

const Desktop = struct {
    entry: Entry,
    kind: ipc.DesktopSession.Kind,

    fn resolve(self: Desktop, key: []const u8) Resolved {
        return .{
            .info = .{
                .session_type = if (self.kind == .x11) .x11 else .command,
                .argv = self.entry.argv,
            },
            .environment = .{
                .{ .key = "XDG_SESSION_TYPE", .value = @tagName(self.kind) },
                .{ .key = "XDG_SESSION_DESKTOP", .value = key },
                .{ .key = "XDG_CURRENT_DESKTOP", .value = if (self.entry.desktop_names) |names|
                    names.value
                else
                    "" },
            },
        };
    }
};

pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    directories: []const Config.SessionDir,
    sessions: ?DesktopSessions = null,

    pub fn init(allocator: std.mem.Allocator, directories: []const Config.SessionDir) Cache {
        return .{ .arena = .init(allocator), .directories = directories };
    }

    pub fn deinit(self: *Cache) void {
        self.arena.deinit();
    }

    pub fn resolve(
        self: *Cache,
        io: std.Io,
        request: ipc.SessionRequest,
    ) !Resolved {
        switch (request) {
            .desktop => |key| {
                const sessions = try self.load(io);
                const resolved = sessions.by_id.get(key) orelse return error.SessionNotFound;
                return resolved orelse error.SessionNotFound;
            },
            .custom => |info| {
                const session: Resolved = .{ .info = info };
                try session.validateForIpc();
                return session;
            },
        }
    }

    pub fn list(self: *Cache, io: std.Io) ![]const ipc.DesktopSession {
        return (try self.load(io)).menu;
    }

    fn load(self: *Cache, io: std.Io) !DesktopSessions {
        if (self.sessions) |sessions| return sessions;
        errdefer _ = self.arena.reset(.free_all);
        const sessions = try readDesktopSessions(
            self.arena.child_allocator,
            self.arena.allocator(),
            io,
            self.directories,
        );
        self.sessions = sessions;
        return sessions;
    }
};

const DesktopSessions = struct {
    by_id: std.StringHashMapUnmanaged(?Resolved) = .empty,
    menu: []const ipc.DesktopSession = &.{},
};

fn readDesktopSessions(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    directories: []const Config.SessionDir,
) !DesktopSessions {
    var sessions: DesktopSessions = .{};
    var menu: std.ArrayList(ipc.DesktopSession) = .empty;
    for (directories) |directory| {
        if (!isSearchable(directory)) continue;
        var dir = std.Io.Dir.cwd().openDir(io, directory.path, .{ .iterate = true }) catch |err|
            switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
        defer dir.close(io);

        var iterator = common.desktop.Iterator.init(dir);
        while (try iterator.next(io)) |filename| {
            const id = std.Io.Dir.path.stem(filename);
            const slot = try sessions.by_id.getOrPut(arena, id);
            if (slot.found_existing) continue;
            const key = try arena.dupe(u8, id);
            slot.key_ptr.* = key;
            slot.value_ptr.* = null;

            // A higher-priority file can shadow one found by the iterator.
            const desktop = findDesktop(gpa, arena, io, directories, key) catch |err|
                switch (err) {
                    error.OutOfMemory, error.Canceled => return err,
                    else => continue,
                };
            const resolved = desktop.resolve(key);
            resolved.validateForIpc() catch continue;
            slot.value_ptr.* = resolved;

            const entry = desktop.entry;
            if (entry.hidden or entry.no_display) continue;
            try menu.append(arena, .{
                .id = key,
                .name = entry.name,
                .kind = desktop.kind,
                .icon = entry.icon,
            });
        }
    }
    sessions.menu = menu.items;
    return sessions;
}

fn isSearchable(directory: Config.SessionDir) bool {
    return directory.path.len != 0 and (directory.kind != .x11 or build_options.x11_support);
}

pub fn resolve(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    directories: []const Config.SessionDir,
    request: ipc.SessionRequest,
) !Resolved {
    const resolved: Resolved = switch (request) {
        .desktop => |id| desktop: {
            const desktop = try findDesktop(gpa, arena, io, directories, id);
            break :desktop desktop.resolve(id);
        },
        .custom => |info| .{ .info = info },
    };
    try resolved.validate();
    return resolved;
}

fn findDesktop(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    directories: []const Config.SessionDir,
    key: []const u8,
) !Desktop {
    if (key.len == 0 or std.mem.findAny(u8, key, "/\\\x00") != null or
        std.mem.eql(u8, key, ".") or std.mem.eql(u8, key, ".."))
        return error.InvalidSession;

    var filename_buf: [std.Io.Dir.max_name_bytes]u8 = undefined;
    const filename = try std.mem.print(&filename_buf, "{s}.desktop", .{key});
    for (directories) |directory| {
        if (!isSearchable(directory)) continue;

        var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = if (std.Io.Dir.path.isAbsolute(directory.path))
            ""
        else cwd: {
            const cwd_len = try std.process.currentPath(io, &cwd_buf);
            break :cwd cwd_buf[0..cwd_len];
        };
        const path = try std.Io.Dir.path.join(gpa, &.{ cwd, directory.path, filename });
        defer gpa.free(path);
        const entry = Entry.parseFile(gpa, arena, io, path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return .{ .entry = entry, .kind = directory.kind };
    }
    return error.SessionNotFound;
}

test "first matching session directory wins" {
    const io = std.testing.io;
    var first = std.testing.tmpDir(.{});
    defer first.cleanup();
    var second = std.testing.tmpDir(.{});
    defer second.cleanup();

    try first.dir.writeFile(io, .{
        .sub_path = "demo.desktop",
        .data =
        \\[Desktop Entry]
        \\Name=First Desktop
        \\Exec=/bin/first
        ,
    });
    try second.dir.writeFile(io, .{
        .sub_path = "demo.desktop",
        .data =
        \\[Desktop Entry]
        \\Name=Second Desktop
        \\Exec=/bin/second
        ,
    });

    var first_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var second_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directories = [_]Config.SessionDir{
        .{ .path = first_path[0..try first.dir.realPath(io, &first_path)], .kind = .wayland },
        .{ .path = second_path[0..try second.dir.realPath(io, &second_path)], .kind = .tty },
    };
    var cache = Cache.init(std.testing.allocator, &directories);
    defer cache.deinit();

    const sessions = try cache.list(io);
    try std.testing.expectEqual(1, sessions.len);
    try std.testing.expectEqualStrings("First Desktop", sessions[0].name);

    const resolved = try cache.resolve(io, .{ .desktop = "demo" });
    const expected_argv: []const []const u8 = &.{"/bin/first"};
    try std.testing.expectEqualDeep(expected_argv, resolved.info.argv);
}
