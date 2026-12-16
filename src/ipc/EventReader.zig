//! Reads events on a separate thread and queues them for polling.

const std = @import("std");
const ipc = @import("../ipc.zig");
const EventReader = @This();

io: std.Io,
allocator: std.mem.Allocator,
connection: *ipc.Connection,
thread: ?std.Thread = null,
queue: std.Io.Queue(OwnedEvent),
read_error: anyerror = undefined,

pub const OwnedEvent = struct {
    event: ipc.Event,
    arena: std.heap.ArenaAllocator,

    /// Frees the event's payloads. Call this before `EventReader.deinit()`.
    pub fn deinit(self: *OwnedEvent) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Borrows the connection and a nonempty queue buffer until deinit.
/// Use a thread-safe allocator.
pub fn init(
    io: std.Io,
    allocator: std.mem.Allocator,
    connection: *ipc.Connection,
    event_buf: []OwnedEvent,
) EventReader {
    std.debug.assert(event_buf.len > 0);
    return .{
        .io = io,
        .allocator = allocator,
        .connection = connection,
        .queue = .init(event_buf),
    };
}

/// Starts the reader thread on the first call.
/// Returns an owned event or `null` if none is ready.
/// Returns queued events before reporting an error from the reader thread.
pub fn poll(self: *EventReader) !?OwnedEvent {
    if (self.thread == null) self.thread = try std.Thread.spawn(.{}, run, .{self});

    var incoming: [1]OwnedEvent = undefined;
    const count = self.queue.getUncancelable(self.io, &incoming, 0) catch
        return self.read_error;
    return if (count == 0) null else incoming[0];
}

/// Interrupts the connection to wake a blocked read before joining the thread.
/// Free polled events before calling this and close the connection afterwards.
pub fn deinit(self: *EventReader) void {
    defer self.* = undefined;
    const thread = self.thread orelse return;
    self.queue.close(self.io);
    self.connection.interrupt(self.io);
    thread.join();
    while (true) {
        var incoming = self.queue.getOneUncancelable(self.io) catch break;
        incoming.deinit();
    }
}

fn run(self: *EventReader) void {
    while (self.readOne()) |_| {} else |err| {
        self.read_error = err;
        self.queue.close(self.io);
    }
}

fn readOne(self: *EventReader) !void {
    var incoming: OwnedEvent = .{
        .event = undefined,
        .arena = .init(ipc.WipingAllocator.init(&self.allocator)),
    };
    errdefer incoming.deinit();
    const allocator = incoming.arena.allocator();
    incoming.event = try self.connection.readEvent(self.io, allocator);

    // Queued events must stay valid across reads.
    try copyPayloads(allocator, &incoming.event);
    try self.queue.putOneUncancelable(self.io, incoming);
}

fn copyPayloads(allocator: std.mem.Allocator, event: *ipc.Event) !void {
    switch (event.*) {
        .start_auth => |*auth| switch (auth.*) {
            .user => |*request| {
                request.user = try allocator.dupeSentinel(u8, request.user, 0);
                if (request.locale) |locale| {
                    request.locale = try allocator.dupeSentinel(u8, locale, 0);
                }
            },
            .autologin => {},
        },
        .auth_message => |*message| message.message = try allocator.dupe(u8, message.message),
        .auth_prompt => |*prompt| prompt.message = try allocator.dupe(u8, prompt.message),
        .auth_response => |*response| response.* = try allocator.dupe(u8, response.*),
        .start_session => |*request| if (request.*) |*value| switch (value.*) {
            .desktop => |*id| id.* = try allocator.dupe(u8, id.*),
            .custom => |*session| {
                const argv = try allocator.alloc([]const u8, session.argv.len);
                for (argv, session.argv) |*arg, data| arg.* = try allocator.dupe(u8, data);
                session.argv = argv;
            },
        },
        .set_session_env => |*env| {
            env.key = try allocator.dupe(u8, env.key);
            env.value = try allocator.dupe(u8, env.value);
        },
        .err => |*info| info.message = try allocator.dupe(u8, info.message),
        .session_list_entry => |*session| session.* = try session.clone(allocator),
        .autologin => |*info| if (info.*) |*value| {
            value.user = try allocator.dupeSentinel(u8, value.user, 0);
        },
        .auth_result,
        .login_cancel,
        .session_accepted,
        .login_cancelled,
        .list_sessions,
        .session_list_end,
        .get_autologin,
        => {},
    }
}
