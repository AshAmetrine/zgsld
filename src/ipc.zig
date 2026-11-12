//! IPC events, connections and pluggable codecs for greeters and zgsld.

const std = @import("std");

pub const cbor = @import("ipc/cbor.zig");
pub const StreamConnection = @import("ipc/StreamConnection.zig");

/// Session type chosen by the greeter after authentication succeeds.
pub const SessionType = enum(u8) {
    command = 0,
    x11 = 1,
};

/// Payload for `start_session`.
pub const SessionCommand = struct {
    session_cmd: []const u8,
    source_profile: bool = true,
};

/// Session launch request sent by the greeter.
pub const SessionInfo = struct {
    session_type: SessionType,
    command: SessionCommand,

    pub fn validate(self: SessionInfo, x11_supported: bool) error{InvalidSession}!void {
        if (self.command.session_cmd.len == 0 or
            std.mem.findScalar(u8, self.command.session_cmd, 0) != null or
            (self.session_type == .x11 and !x11_supported))
        {
            return error.InvalidSession;
        }
    }
};

/// Environment variable entry sent by the greeter before `start_session`.
pub const SessionEnvVar = struct {
    key: []const u8,
    value: []const u8,

    pub fn validate(self: SessionEnvVar) !void {
        if (self.key.len == 0 or
            std.mem.findScalar(u8, self.key, '=') != null or
            std.mem.findScalar(u8, self.key, 0) != null or
            std.mem.findScalar(u8, self.value, 0) != null)
        {
            return error.InvalidPayload;
        }
    }
};

/// Authentication prompt sent from zgsld to greeter.
pub const AuthPrompt = struct {
    echo: bool,
    message: []const u8,
};

/// Informational/error message sent from zgsld to greeter.
pub const AuthMessage = struct {
    is_error: bool,
    message: []const u8,

    pub fn info(msg: []const u8) AuthMessage {
        return .{
            .is_error = false,
            .message = msg,
        };
    }

    pub fn err(msg: []const u8) AuthMessage {
        return .{
            .is_error = true,
            .message = msg,
        };
    }
};

/// Authentication response sent from greeter to zgsld.
pub const AuthResponse = []const u8;

/// Authentication result sent from zgsld to greeter.
pub const AuthResult = struct {
    ok: bool,
};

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

pub const Event = union(enum) {
    start_auth: struct {
        user: [:0]const u8,
        locale: ?[:0]const u8 = null,
    },
    auth_message: AuthMessage,
    auth_prompt: AuthPrompt,
    auth_response: AuthResponse,
    auth_result: AuthResult,
    login_cancel: void,
    start_session: SessionInfo,
    set_session_env: SessionEnvVar,
    err: ErrorInfo,
    session_accepted: void,
    login_cancelled: void,
};

pub const Codec = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        readEvent: *const fn (*Codec, *std.Io.Reader, *std.Io.Writer, []u8) anyerror!Event,
        writeEvent: *const fn (*Codec, *std.Io.Writer, *const Event) anyerror!void,
    };

    /// Reads an event. Returned data may borrow event_buf or codec-owned storage,
    /// but must not borrow the stream buffers. The codec may send protocol replies.
    /// Any replies must be flushed before reading more data or returning an event.
    pub fn readEvent(
        self: *Codec,
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        event_buf: []u8,
    ) !Event {
        return self.vtable.readEvent(self, reader, writer, event_buf);
    }

    pub fn writeEvent(self: *Codec, writer: *std.Io.Writer, event: *const Event) !void {
        return self.vtable.writeEvent(self, writer, event);
    }
};

pub const Transport = struct {
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
};

/// An event channel shared by greeters and daemon endpoints.
/// Keep its storage alive until close and all interruption callers have finished.
/// One read and one write may run concurrently. Stop all I/O before closing.
pub const Connection = struct {
    vtable: *const VTable,
    mutex: std.Io.Mutex = .init,
    closed: bool = false,

    pub const VTable = struct {
        readEvent: *const fn (*Connection, std.Io, []u8) anyerror!Event,
        writeEvent: *const fn (*Connection, std.Io, *const Event) anyerror!void,
        interrupt: *const fn (*Connection, std.Io) void,
        close: *const fn (*Connection, std.Io) void,
    };

    /// Returned data remains valid until the next read or close.
    /// Implementations must erase credential storage when it is no longer needed.
    pub fn readEvent(self: *Connection, io: std.Io, event_buf: []u8) !Event {
        return self.vtable.readEvent(self, io, event_buf);
    }

    /// Sends a complete event, including flushing any buffered output.
    /// Borrowed event data is consumed before returning. Close on I/O failure.
    pub fn writeEvent(self: *Connection, io: std.Io, event: *const Event) !void {
        return self.vtable.writeEvent(self, io, event);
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
