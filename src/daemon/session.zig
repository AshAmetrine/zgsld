const std = @import("std");
const build_options = @import("build_options");
const ipc = @import("ipc");
const common = @import("common");
const Config = common.Config;
const Entry = common.desktop.Entry;

pub const Resolved = struct {
    info: ipc.SessionInfo,
    environment: ?[3]ipc.SessionEnvVar = null,

    fn validate(self: Resolved) !void {
        try self.info.validate(build_options.x11_support);

        var discarding: std.Io.Writer.Discarding = .init(&.{});
        if (self.environment) |environment| {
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
            .start_session = .{ .custom = self.info },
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
                try session.validate();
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
            resolved.validate() catch continue;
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
