const std = @import("std");
const ipc = @import("ipc");
const Auth = @import("auth");
const IpcConversation = @This();

io: std.Io,
connection: ?*ipc.Connection,
failure: ?anyerror = null,

pub fn interface(self: *IpcConversation) Auth.Conversation {
    return .{ .ctx = self, .prompt = prompt, .message = message };
}

fn prompt(ctx: *anyopaque, request: Auth.Conversation.Prompt, response_buf: []u8) ![]const u8 {
    const self: *IpcConversation = @ptrCast(@alignCast(ctx));
    return self.requestResponse(request, response_buf) catch |err| {
        if (err != error.AuthCancelled) self.failure = err;
        return err;
    };
}

fn requestResponse(self: *IpcConversation, request: Auth.Conversation.Prompt, buf: []u8) ![]const u8 {
    const connection = self.connection orelse return error.PromptNotExpected;
    try connection.writeEvent(self.io, &.{ .auth_prompt = request });
    errdefer std.crypto.secureZero(u8, buf);
    var fba = std.heap.FixedBufferAllocator.init(buf);
    const event = connection.readEvent(self.io, fba.allocator()) catch |err| switch (err) {
        error.OutOfMemory => return error.BufferTooSmall,
        else => return err,
    };
    return switch (event) {
        .auth_response => |response| blk: {
            if (response.len > buf.len) return error.BufferTooSmall;
            // Codecs may return codec-owned strings; the conversation returns caller storage.
            @memmove(buf[0..response.len], response);
            break :blk buf[0..response.len];
        },
        .login_cancel => error.AuthCancelled,
        else => error.UnexpectedEvent,
    };
}

fn message(ctx: *anyopaque, info: Auth.Conversation.Message) !void {
    const self: *IpcConversation = @ptrCast(@alignCast(ctx));
    const connection = self.connection orelse return;
    connection.writeEvent(self.io, &.{ .auth_message = info }) catch |err| {
        self.failure = err;
        return err;
    };
}
