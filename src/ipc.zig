//! IPC events, connections and pluggable codecs for greeters and zgsld.

const std = @import("std");
const Auth = @import("auth");

pub const cbor = @import("ipc/cbor.zig");
pub const EventReader = @import("ipc/EventReader.zig");
pub const StreamConnection = @import("ipc/StreamConnection.zig");
pub const WipingAllocator = @import("ipc/WipingAllocator.zig");
pub const TestConnection = @import("ipc/TestConnection.zig");

test {
    _ = cbor;
}

/// Session backend used to launch a resolved session.
pub const SessionType = enum(u8) {
    command = 0,
    x11 = 1,
};

/// Resolved session launch information.
pub const SessionInfo = struct {
    session_type: SessionType,
    argv: []const []const u8,

    pub fn validate(self: SessionInfo, x11_supported: bool) error{InvalidSession}!void {
        if (self.session_type == .x11 and !x11_supported) return error.InvalidSession;
        try validateArgv(self.argv);
    }

    pub fn validateArgv(argv: []const []const u8) error{InvalidSession}!void {
        // The profile wrapper's exec can interpret a leading '-' in argv[0] as an option.
        if (argv.len == 0 or argv[0].len == 0 or argv[0][0] == '-') return error.InvalidSession;
        for (argv) |arg| {
            if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidSession;
        }
    }
};

/// Session selection for `start_session`.
pub const SessionRequest = union(enum) {
    desktop: []const u8,
    custom: SessionInfo,
};

/// A desktop session that a greeter can offer by ID.
pub const DesktopSession = struct {
    pub const Kind = enum { wayland, x11, tty };

    id: []const u8,
    name: []const u8,
    kind: Kind,
    icon: ?[]const u8 = null,

    /// Creates a copy of the desktop session.
    /// It's recommended to use an arena allocator.
    pub fn clone(
        self: DesktopSession,
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!DesktopSession {
        const id = try allocator.dupe(u8, self.id);
        errdefer allocator.free(id);
        const name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name);
        return .{
            .id = id,
            .name = name,
            .kind = self.kind,
            .icon = if (self.icon) |icon| try allocator.dupe(u8, icon) else null,
        };
    }
};

pub const SessionList = struct {
    items: []const DesktopSession,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *SessionList) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Environment variable entry sent by the greeter before `start_session`.
pub const SessionEnvVar = struct {
    key: []const u8,
    value: []const u8,

    pub fn validate(self: SessionEnvVar) !void {
        if (self.key.len == 0 or
            std.mem.findAny(u8, self.key, "=\x00") != null or
            std.mem.findScalar(u8, self.value, 0) != null)
        {
            return error.InvalidPayload;
        }
    }
};

/// Authentication prompt sent from zgsld to greeter.
pub const AuthPrompt = Auth.Conversation.Prompt;

/// Informational/error message sent from zgsld to greeter.
pub const AuthMessage = Auth.Conversation.Message;

/// Authentication response sent from greeter to zgsld.
pub const AuthResponse = []const u8;

/// Authentication result sent from zgsld to greeter.
pub const AuthResult = enum { success, rejected };

/// An error reported by ZGSLD to the greeter.
pub const ErrorInfo = struct {
    code: Code,
    message: []const u8 = "",

    pub const Code = enum {
        /// Session request failed validation.
        invalid_request,
        internal_error,
    };
};

pub const Autologin = struct {
    user: [:0]const u8,
    timeout_seconds: u16,
};

pub const Event = union(enum) {
    start_auth: union(enum) {
        user: struct {
            user: [:0]const u8,
            locale: ?[:0]const u8 = null,
        },
        autologin: void,
    },
    auth_message: AuthMessage,
    auth_prompt: AuthPrompt,
    auth_response: AuthResponse,
    auth_result: AuthResult,
    login_cancel: void,
    start_session: ?SessionRequest,
    set_session_env: SessionEnvVar,
    err: ErrorInfo,
    session_accepted: void,
    login_cancelled: void,
    list_sessions: void,
    session_list_entry: DesktopSession,
    session_list_end: void,
    get_autologin: void,
    autologin: ?Autologin,
};

pub const Codec = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        readEvent: *const fn (*Codec, *std.Io.Reader, *std.Io.Writer, std.mem.Allocator) anyerror!Event,
        writeEvent: *const fn (*Codec, *std.Io.Writer, *const Event) anyerror!void,
    };

    /// Reads an event.
    /// The codec must flush replies before reading more data or returning.
    /// Use an arena or fixed-buffer allocator.
    /// Wipe credentials and release event memory after use or on error.
    pub fn readEvent(
        self: *Codec,
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        allocator: std.mem.Allocator,
    ) !Event {
        return self.vtable.readEvent(self, reader, writer, allocator);
    }

    /// Return error.EventTooLarge only if the event exceeds the codec's size limit
    /// and the codec can continue without having written any bytes for that event.
    pub fn writeEvent(self: *Codec, writer: *std.Io.Writer, event: *const Event) !void {
        return self.vtable.writeEvent(self, writer, event);
    }
};

pub const Transport = struct {
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
};

/// Daemon features available to the greeter.
pub const Capabilities = struct {
    /// Supports asking the greeter to handle the autologin timeout.
    autologin: bool = false,

    /// Supports listing desktop sessions and launching them by ID.
    desktop_sessions: bool = false,
    custom_sessions: ?Custom = null,

    pub const Custom = struct {
        x11: bool = false,
    };
};

/// An event channel shared by greeters and daemon endpoints.
/// Keep its storage alive until close and all interruption callers have finished.
/// One read and one write may run concurrently. Stop all I/O before closing.
pub const Connection = struct {
    vtable: *const VTable,
    capabilities: Capabilities,
    mutex: std.Io.Mutex = .init,
    closed: bool = false,

    pub const VTable = struct {
        readEvent: *const fn (*Connection, std.Io, std.mem.Allocator) anyerror!Event,
        writeEvent: *const fn (*Connection, std.Io, *const Event) anyerror!void,
        interrupt: *const fn (*Connection, std.Io) void,
        close: *const fn (*Connection, std.Io) void,
    };

    /// Reads an event.
    /// Returned data can become invalid on the next read or close.
    /// Use an arena or fixed-buffer allocator.
    /// Wipe credentials and release event memory after use or on error.
    pub fn readEvent(self: *Connection, io: std.Io, allocator: std.mem.Allocator) !Event {
        return self.vtable.readEvent(self, io, allocator);
    }

    /// Sends a complete event, including flushing any buffered output.
    /// Borrowed event data is consumed before returning. Close on I/O failure.
    /// On error.EventTooLarge, no bytes were sent for the event and writing can continue.
    pub fn writeEvent(self: *Connection, io: std.Io, event: *const Event) !void {
        return self.vtable.writeEvent(self, io, event);
    }

    /// Lists desktop sessions. Requires an idle connection.
    pub fn listSessions(self: *Connection, io: std.Io, allocator: std.mem.Allocator) !SessionList {
        if (!self.capabilities.desktop_sessions) return error.DesktopSessionsUnsupported;
        try self.writeEvent(io, &.list_sessions);

        var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena_allocator.deinit();
        var event_arena: std.heap.ArenaAllocator = .init(allocator);
        defer event_arena.deinit();

        const arena = arena_allocator.allocator();
        var sessions: std.ArrayList(DesktopSession) = .empty;
        while (true) {
            _ = event_arena.reset(.retain_capacity);
            switch (try self.readEvent(io, event_arena.allocator())) {
                .session_list_entry => |session| {
                    try sessions.append(arena, try session.clone(arena));
                },
                .session_list_end => return .{ .items = sessions.items, .arena = arena_allocator },
                .err => return error.SessionListFailed,
                else => return error.UnexpectedEvent,
            }
        }
    }

    /// Sends a session list, omitting entries that exceed the event size limit.
    pub fn writeSessionList(self: *Connection, io: std.Io, sessions: []const DesktopSession) !void {
        for (sessions) |session| {
            const event: Event = .{ .session_list_entry = session };
            self.writeEvent(io, &event) catch |err| switch (err) {
                error.EventTooLarge => continue,
                else => return err,
            };
        }
        try self.writeEvent(io, &.session_list_end);
    }

    /// Unblocks I/O without releasing resources. Safe concurrently with close.
    /// The callback must be thread-safe, idempotent, and must not wait for I/O.
    pub fn interrupt(self: *Connection, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.closed) self.vtable.interrupt(self, io);
    }

    /// Releases resources once, after readers and writers have finished.
    /// The callback must not reenter lifecycle operations or free connection storage.
    pub fn close(self: *Connection, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return;
        self.closed = true;
        self.vtable.close(self, io);
    }
};

test "listSessions collects entries in order" {
    const entries: []const DesktopSession = &.{
        .{ .id = "test1", .name = "Test 1", .kind = .wayland, .icon = "computer" },
        .{ .id = "test2", .name = "Test 2", .kind = .tty },
    };
    var conn = TestConnection.init(&.{
        .expectWrite(.list_sessions),
        .expectRead(.{ .session_list_entry = entries[0] }),
        .expectRead(.{ .session_list_entry = entries[1] }),
        .expectRead(.session_list_end),
    });
    conn.interface.capabilities.desktop_sessions = true;

    var sessions = try conn.interface.listSessions(std.testing.io, std.testing.allocator);
    defer sessions.deinit();
    try std.testing.expectEqualDeep(entries, sessions.items);
    try std.testing.expect(entries[0].id.ptr != sessions.items[0].id.ptr);
    try std.testing.expect(entries[0].name.ptr != sessions.items[0].name.ptr);
    try std.testing.expect(entries[0].icon.?.ptr != sessions.items[0].icon.?.ptr);
    try conn.expectComplete();
}

test "listSessions accepts an empty list" {
    var conn = TestConnection.init(&.{
        .expectWrite(.list_sessions),
        .expectRead(.session_list_end),
    });
    conn.interface.capabilities.desktop_sessions = true;

    var sessions = try conn.interface.listSessions(std.testing.io, std.testing.failing_allocator);
    defer sessions.deinit();
    try std.testing.expectEqual(0, sessions.items.len);
    try conn.expectComplete();
}

test "listSessions requires desktop session support" {
    var conn = TestConnection.init(&.{});
    try std.testing.expectError(
        error.DesktopSessionsUnsupported,
        conn.interface.listSessions(std.testing.io, std.testing.allocator),
    );
}

test "listSessions discards entries on daemon error" {
    var conn = TestConnection.init(&.{
        .expectWrite(.list_sessions),
        .expectRead(.{ .session_list_entry = .{ .id = "test", .name = "Test", .kind = .tty } }),
        .expectRead(.{ .err = .{ .code = .internal_error } }),
    });
    conn.interface.capabilities.desktop_sessions = true;

    try std.testing.expectError(
        error.SessionListFailed,
        conn.interface.listSessions(std.testing.io, std.testing.allocator),
    );
    try conn.expectComplete();
}

test "writeSessionList terminates an empty list" {
    var conn = TestConnection.init(&.{
        .expectWrite(.session_list_end),
    });

    try conn.interface.writeSessionList(std.testing.io, &.{});
    try conn.expectComplete();
}

test "writeSessionList sends entries in order" {
    const sessions: []const DesktopSession = &.{
        .{
            .id = "test1",
            .name = "Test 1",
            .kind = .tty,
        },
        .{
            .id = "test2",
            .name = "Test 2",
            .kind = .wayland,
        },
    };
    var conn = TestConnection.init(&.{
        .expectWrite(.{ .session_list_entry = sessions[0] }),
        .expectWrite(.{ .session_list_entry = sessions[1] }),
        .expectWrite(.session_list_end),
    });

    try conn.interface.writeSessionList(std.testing.io, sessions);
    try conn.expectComplete();
}

test "writeSessionList skips oversized entries" {
    const sessions: []const DesktopSession = &.{
        .{
            .id = "test1",
            .name = "Test 1",
            .kind = .tty,
        },
        .{
            .id = "test2",
            .name = "Test 2",
            .kind = .wayland,
        },
    };
    var conn = TestConnection.init(&.{
        .failWrite(.{ .session_list_entry = sessions[0] }, error.EventTooLarge),
        .expectWrite(.{ .session_list_entry = sessions[1] }),
        .expectWrite(.session_list_end),
    });

    try conn.interface.writeSessionList(std.testing.io, sessions);
    try conn.expectComplete();
}

test "writeSessionList returns WriteFailed" {
    const test_session: DesktopSession = .{
        .id = "test",
        .name = "Test",
        .kind = .tty,
    };
    var conn = TestConnection.init(&.{
        .expectWrite(.{ .session_list_entry = test_session }),
        .failWrite(.{ .session_list_entry = test_session }, error.WriteFailed),
    });

    const res = conn.interface.writeSessionList(std.testing.io, &.{ test_session, test_session });
    try std.testing.expectError(error.WriteFailed, res);
    try conn.expectComplete();
}
