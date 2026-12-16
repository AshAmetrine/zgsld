const std = @import("std");
const ipc = @import("ipc");
const Shutdown = @import("Shutdown.zig");
const Config = @import("common").Config;
const session = @import("session.zig");
const autologin = @import("autologin.zig");

const AuthState = enum {
    idle,
    user_authenticated,
    autologin_authenticating,
    autologin_authenticated,
    autologin_cancelling,

    fn allowsSession(self: AuthState, request: ?ipc.SessionRequest) bool {
        return switch (self) {
            .user_authenticated => request != null,
            .autologin_authenticated => true,
            .idle, .autologin_authenticating, .autologin_cancelling => false,
        };
    }
};

const ForwardIpcCtx = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    src: *ipc.Connection,
    connection: *ipc.Connection,
    mutex: std.Io.Mutex = .init,
    auth_state: AuthState = .idle,
    stopping: bool = false,
    failure: ?union(enum) { worker: anyerror, client: anyerror } = null,

    fn acceptSession(
        self: *ForwardIpcCtx,
        sessions: *session.Cache,
        request: ?ipc.SessionRequest,
        configured_session: ?session.Resolved,
    ) !?session.Resolved {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.failure != null) return error.UnexpectedEvent;
            if (!self.auth_state.allowsSession(request)) {
                try self.connection.writeEvent(self.io, &.{ .err = .{ .code = .invalid_request } });
                return null;
            }
        }
        const result: anyerror!session.Resolved = if (request) |selection|
            sessions.resolve(self.io, selection)
        else fallback: {
            const resolved = configured_session orelse break :fallback error.InvalidSession;
            resolved.validateForIpc() catch |err| break :fallback err;
            break :fallback resolved;
        };

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.auth_state.allowsSession(request) or self.failure != null) {
            return error.UnexpectedEvent;
        }
        const resolved = result catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => {
                try self.connection.writeEvent(self.io, &.{ .err = .{ .code = .invalid_request } });
                return null;
            },
        };
        // Commit the handoff before replying. Losing the reply must not undo it.
        self.auth_state = .idle;
        self.connection.writeEvent(self.io, &.session_accepted) catch {};
        return resolved;
    }
};

pub const Result = enum { disconnected, session_started };

pub const Autologin = struct {
    info: ipc.Autologin,
    session: session.Resolved,
};

// All arguments are borrowed. Interrupt and join forwarding before returning.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    session_config: Config.SessionConfig,
    connection: *ipc.Connection,
    worker_conn: *ipc.Connection,
    shutdown: *Shutdown,
    greeter_worker_proc: *Shutdown.Worker,
    autologin_offer: ?Autologin,
) !Result {
    var autologin_state: enum { available, pending, unavailable } =
        if (autologin_offer != null) .available else .unavailable;
    var worker_to_greeter = ForwardIpcCtx{
        .io = io,
        .allocator = allocator,
        .src = worker_conn,
        .connection = connection,
    };

    const worker_to_greeter_thread = try std.Thread.spawn(
        .{},
        forwardIpcThread,
        .{&worker_to_greeter},
    );
    var sessions = session.Cache.init(allocator, session_config.session_dirs);
    defer sessions.deinit();
    const result: Result = client: {
        defer {
            // A blocked client write may hold the forwarding mutex.
            connection.interrupt(io);
            worker_to_greeter.mutex.lockUncancelable(io);
            worker_to_greeter.stopping = true;
            worker_to_greeter.mutex.unlock(io);
            worker_conn.interrupt(io);
            worker_to_greeter_thread.join();
        }

        while (true) {
            var arena: std.heap.ArenaAllocator =
                .init(ipc.WipingAllocator.init(&worker_to_greeter.allocator));
            defer arena.deinit();
            var event = connection.readEvent(io, arena.allocator()) catch
                break :client .disconnected;
            switch (event) {
                .list_sessions => {
                    const menu = sessions.list(io) catch |err| {
                        if (err == error.Canceled) return err;
                        connection.writeEvent(io, &.{ .err = .{ .code = .internal_error } }) catch
                            break :client .disconnected;
                        continue;
                    };
                    connection.writeSessionList(io, menu) catch break :client .disconnected;
                    continue;
                },
                .get_autologin => {
                    if (autologin_state == .available) {
                        autologin_state = if (autologin.createMarker(io)) .pending else .unavailable;
                    }
                    const info = if (autologin_state == .pending) autologin_offer.?.info else null;
                    connection.writeEvent(io, &.{ .autologin = info }) catch
                        break :client .disconnected;
                    continue;
                },
                .start_auth => |auth| {
                    worker_to_greeter.mutex.lockUncancelable(io);
                    defer worker_to_greeter.mutex.unlock(io);
                    const allowed = switch (auth) {
                        .user => switch (worker_to_greeter.auth_state) {
                            .idle, .user_authenticated => true,
                            else => false,
                        },
                        .autologin => autologin_state == .pending,
                    };
                    if (!allowed) {
                        connection.writeEvent(io, &.{
                            .err = .{ .code = .invalid_request },
                        }) catch break :client .disconnected;
                        continue;
                    }
                    autologin_state = .unavailable;
                    worker_to_greeter.auth_state = switch (auth) {
                        .user => .idle,
                        .autologin => .autologin_authenticating,
                    };
                },
                .login_cancel => {
                    autologin_state = .unavailable;
                    worker_to_greeter.mutex.lockUncancelable(io);
                    defer worker_to_greeter.mutex.unlock(io);
                    worker_to_greeter.auth_state = switch (worker_to_greeter.auth_state) {
                        .idle, .user_authenticated => .idle,
                        .autologin_authenticating,
                        .autologin_authenticated,
                        => .autologin_cancelling,
                        .autologin_cancelling => continue,
                    };
                },
                .start_session => |request| {
                    const resolved = worker_to_greeter.acceptSession(
                        &sessions,
                        request,
                        if (autologin_offer) |offer| offer.session else null,
                    ) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => break :client .disconnected,
                    } orelse continue;
                    shutdown.requestStop(greeter_worker_proc, 5);
                    try shutdown.waitChecked(greeter_worker_proc);
                    if (Shutdown.shutdownRequested()) return error.Shutdown;

                    if (resolved.environment) |environment| {
                        for (environment) |variable| {
                            try worker_conn.writeEvent(io, &.{ .set_session_env = variable });
                        }
                    }
                    event = .{ .start_session = .{ .custom = resolved.info } };
                },
                else => {},
            }

            worker_conn.writeEvent(io, &event) catch |err| {
                worker_to_greeter.mutex.lockUncancelable(io);
                const failure = worker_to_greeter.failure;
                worker_to_greeter.mutex.unlock(io);
                // Client output failure can interrupt the worker pipe concurrently.
                if (failure) |cause| switch (cause) {
                    .client => |client_err| {
                        if (client_err == error.OutOfMemory) return client_err;
                        if (event == .start_session) return err;
                        break :client .disconnected;
                    },
                    .worker => {},
                };
                return err;
            };
            if (event == .start_session) break :client .session_started;
        }
    };

    if (Shutdown.shutdownRequested()) return error.Shutdown;
    if (result != .disconnected) return result;
    if (worker_to_greeter.failure) |failure| switch (failure) {
        .worker => |err| return err,
        .client => |err| if (err == error.OutOfMemory) return err,
    };
    return result;
}

fn forwardIpcThread(ctx: *ForwardIpcCtx) void {
    defer {
        ctx.src.interrupt(ctx.io);
        ctx.connection.interrupt(ctx.io);
    }
    while (true) {
        var arena: std.heap.ArenaAllocator = .init(ipc.WipingAllocator.init(&ctx.allocator));
        defer arena.deinit();
        const read_result = ctx.src.readEvent(ctx.io, arena.allocator());

        ctx.mutex.lockUncancelable(ctx.io);
        defer ctx.mutex.unlock(ctx.io);
        const event = read_result catch |err| {
            if (!ctx.stopping) ctx.failure = .{ .worker = switch (err) {
                error.EndOfStream => error.WorkerError,
                else => err,
            } };
            return;
        };

        // PAM may finish before the worker reads login_cancel.
        if (ctx.auth_state == .autologin_cancelling and (event == .auth_result or event == .err)) {
            continue;
        }
        switch (event) {
            .auth_result => |result| ctx.auth_state = switch (result) {
                .success => switch (ctx.auth_state) {
                    .idle, .user_authenticated => .user_authenticated,
                    .autologin_authenticating, .autologin_authenticated => .autologin_authenticated,
                    .autologin_cancelling => unreachable,
                },
                .rejected => .idle,
            },
            .err, .login_cancelled => ctx.auth_state = .idle,
            else => {},
        }
        ctx.connection.writeEvent(ctx.io, &event) catch |err| {
            if (!ctx.stopping) ctx.failure = .{ .client = err };
            return;
        };
    }
}
