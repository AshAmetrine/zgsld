const std = @import("std");
const ipc = @import("ipc");
const Shutdown = @import("Shutdown.zig");
const build_options = @import("build_options");

const event_buf_size = 4096;

const ForwardIpcCtx = struct {
    io: std.Io,
    src: *ipc.Connection,
    connection: *ipc.Connection,
    mutex: std.Io.Mutex = .init,
    authenticated: bool = false,
    stopping: bool = false,
    failure: ?union(enum) { worker: anyerror, client: anyerror } = null,

    fn acceptSession(self: *ForwardIpcCtx, info: ipc.SessionInfo) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.authenticated or self.failure != null) return error.UnexpectedEvent;
        info.validate(build_options.x11_support) catch {
            try self.connection.writeEvent(self.io, &.{ .err = .{ .code = .invalid_request } });
            return false;
        };
        // Commit the handoff before replying. Losing the reply must not undo it.
        self.authenticated = false;
        self.connection.writeEvent(self.io, &.session_accepted) catch {};
        return true;
    }
};

pub const Result = enum { disconnected, session_started };

// All arguments are borrowed. Interrupt and join forwarding before returning.
pub fn run(
    io: std.Io,
    connection: *ipc.Connection,
    worker_conn: *ipc.Connection,
    shutdown: *Shutdown,
    greeter_worker_proc: *Shutdown.Worker,
) !Result {
    var worker_to_greeter = ForwardIpcCtx{
        .io = io,
        .src = worker_conn,
        .connection = connection,
    };

    const worker_to_greeter_thread = try std.Thread.spawn(
        .{},
        forwardIpcThread,
        .{&worker_to_greeter},
    );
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

        var event_buf: [event_buf_size]u8 = undefined;
        while (true) {
            defer std.crypto.secureZero(u8, &event_buf);
            const read_result = connection.readEvent(io, &event_buf);
            const event = read_result catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => break :client .disconnected,
            };

            switch (event) {
                .start_auth, .login_cancel => {
                    worker_to_greeter.mutex.lockUncancelable(io);
                    worker_to_greeter.authenticated = false;
                    worker_to_greeter.mutex.unlock(io);
                },
                .start_session => |info| {
                    const accepted = worker_to_greeter.acceptSession(info) catch |err|
                        switch (err) {
                            error.OutOfMemory => return err,
                            else => break :client .disconnected,
                        };
                    if (!accepted) continue;
                    shutdown.requestStop(greeter_worker_proc, 5);
                    try shutdown.waitChecked(greeter_worker_proc);
                    if (Shutdown.shutdownRequested()) return error.Shutdown;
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
    if (result == .session_started) return result;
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
    forwardIpcEvents(ctx);
}

fn forwardIpcEvents(ctx: *ForwardIpcCtx) void {
    var event_buf: [event_buf_size]u8 = undefined;
    while (true) {
        defer std.crypto.secureZero(u8, &event_buf);
        const event = ctx.src.readEvent(ctx.io, &event_buf) catch |err| {
            ctx.mutex.lockUncancelable(ctx.io);
            defer ctx.mutex.unlock(ctx.io);
            if (!ctx.stopping) ctx.failure = .{ .worker = if (err == error.EndOfStream)
                error.WorkerError
            else
                err };
            return;
        };

        ctx.mutex.lockUncancelable(ctx.io);
        defer ctx.mutex.unlock(ctx.io);
        switch (event) {
            .auth_result => |result| ctx.authenticated = result.ok,
            .err, .login_cancelled => ctx.authenticated = false,
            else => {},
        }
        ctx.connection.writeEvent(ctx.io, &event) catch |err| {
            if (!ctx.stopping) ctx.failure = .{ .client = err };
            return;
        };
    }
}
