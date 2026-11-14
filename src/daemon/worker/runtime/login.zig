const std = @import("std");
const ipc = @import("ipc");
const Auth = @import("auth");
const session_mod = @import("session.zig");
const signals = @import("signals.zig");
const Runtime = @import("Runtime.zig");

const event_buf_size = 4096;

const log = std.log.scoped(.zgsld_worker);

pub const RunOpts = struct {
    service_name: [:0]const u8,
    ipc_socket: std.Io.File,
};

const SessionSetup = struct {
    env: std.process.Environ.Map,
    info: ipc.SessionInfo,
};

pub fn run(runtime: *const Runtime, opts: RunOpts) !void {
    var event_buf: [event_buf_size]u8 = undefined;
    defer std.crypto.secureZero(u8, &event_buf);
    var rbuf: [event_buf_size]u8 = undefined;
    var wbuf: [event_buf_size]u8 = undefined;
    var connection: ipc.StreamConnection = undefined;
    connection.initSocket(runtime.io, opts.ipc_socket, &rbuf, &wbuf, .{});
    var login: Login = .{
        .runtime = runtime,
        .service_name = opts.service_name,
        .ipc_conn = &connection.interface,
        .event_buf = &event_buf,
    };
    defer connection.interface.close(runtime.io);
    try login.run();
}

const Login = struct {
    runtime: *const Runtime,
    service_name: [:0]const u8,
    ipc_conn: *ipc.Connection,
    event_buf: *[event_buf_size]u8,

    fn run(self: *Login) !void {
        var cancelled = false;

        while (true) {
            defer std.crypto.secureZero(u8, self.event_buf);
            // Confirm cleanup has finished after login_cancel.
            if (cancelled) {
                try self.ipc_conn.writeEvent(self.runtime.io, &.login_cancelled);
                cancelled = false;
            }
            log.debug("Waiting for event", .{});
            const read_result = self.ipc_conn.readEvent(self.runtime.io, self.event_buf);
            const event = read_result catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
            switch (event) {
                .login_cancel => {
                    log.debug("Login cancelled before auth start", .{});
                    cancelled = true;
                    continue;
                },
                .start_auth => |auth| {
                    var conversation: Auth.IpcConversation = .{
                        .io = self.runtime.io,
                        .connection = self.ipc_conn,
                    };
                    var native: Runtime.NativeAuth = undefined;
                    self.runtime.initAuth(&native, .{
                        .username = auth.user,
                        .service_name = self.service_name,
                        .locale = auth.locale,
                        .vt = self.runtime.vt,
                    }) catch |err| {
                        try self.reportInternalError(err);
                        continue;
                    };
                    // Cancellation is acknowledged on the next iteration, after backend cleanup.
                    const backend = &native.interface;
                    defer backend.deinit();
                    const result = backend.authenticate(conversation.interface()) catch |err| {
                        if (conversation.failure) |failure| {
                            if (failure != error.OutOfMemory) return failure;
                        }
                        try self.reportInternalError(err);
                        continue;
                    };
                    switch (result) {
                        .cancelled => {
                            cancelled = true;
                            continue;
                        },
                        .rejected => {
                            try self.ipc_conn.writeEvent(self.runtime.io, &.{
                                .auth_result = .{ .ok = false },
                            });
                            continue;
                        },
                        .authenticated => try self.ipc_conn.writeEvent(self.runtime.io, &.{
                            .auth_result = .{ .ok = true },
                        }),
                    }

                    switch (try self.runSession(backend)) {
                        .cancelled => cancelled = true,
                        .finished => return,
                    }
                },
                else => return error.UnexpectedEvent,
            }
        }
    }

    fn runSession(self: *Login, auth: *Auth) !SessionResult {
        var session = blk: {
            var session_setup = (self.getSession() catch |err| {
                if (err == error.EndOfStream and signals.shutdownRequested()) return .finished;
                return err;
            }) orelse {
                return .cancelled;
            };
            defer session_setup.env.deinit();
            if (signals.shutdownRequested()) return .finished;
            self.ipc_conn.close(self.runtime.io);
            break :blk try self.startSession(auth, session_setup.info, &session_setup.env);
        };
        defer session.deinit(self.runtime.io);

        log.debug("Waiting for session to end...", .{});
        try session.wait();
        return .finished;
    }

    fn getSession(self: *Login) !?SessionSetup {
        var session_envmap = std.process.Environ.Map.init(self.runtime.allocator);
        errdefer session_envmap.deinit();

        while (true) {
            const session_event = try self.ipc_conn.readEvent(self.runtime.io, self.event_buf);
            switch (session_event) {
                .login_cancel => {
                    log.debug("Login cancelled before session start", .{});
                    session_envmap.deinit();
                    return null;
                },
                .set_session_env => |env| {
                    try env.validate();
                    try session_envmap.put(env.key, env.value);
                },
                .start_session => |info| {
                    return .{
                        .info = info,
                        .env = session_envmap,
                    };
                },
                else => return error.UnexpectedEvent,
            }
        }
    }

    fn startSession(
        self: *Login,
        auth: *Auth,
        info: ipc.SessionInfo,
        session_envmap: *std.process.Environ.Map,
    ) !session_mod.Session {
        log.debug("Starting session...", .{});
        const session_vt = self.runtime.resolveSessionVt(info.session_type);
        const tty_file = try session_vt.openSessionTty(self.runtime.io);
        errdefer if (tty_file.handle > 2) tty_file.close(self.runtime.io);

        return self.runtime.startSession(auth, .{
            .info = info,
            .env_map = session_envmap,
            .vt = session_vt,
            .tty_file = tty_file,
        });
    }

    fn reportInternalError(self: *Login, err: anyerror) !void {
        log.err("Authentication internal error: {s}", .{@errorName(err)});
        try self.ipc_conn.writeEvent(self.runtime.io, &.{ .err = .{ .code = .internal_error } });
    }
};

const SessionResult = enum { cancelled, finished };
