const std = @import("std");
const PamMessages = @import("pam").Messages;
const ipc = @import("ipc");

const event_buf_size = 4096;

pub const PamCtx = struct {
    io: std.Io,
    cancelled: bool = false,
    conv_error: ?anyerror = null,
    ipc_conn: *ipc.Connection,
};

pub fn loginConv(
    _: std.mem.Allocator,
    msgs: PamMessages,
    ctx: *PamCtx,
) !void {
    if (ctx.cancelled) return error.Abort;
    if (ctx.conv_error) |err| return err;
    runConversation(msgs, ctx) catch |err| {
        if (!ctx.cancelled) ctx.conv_error = err;
        return err;
    };
}

fn runConversation(msgs: PamMessages, ctx: *PamCtx) !void {
    var ipc_buf: [event_buf_size]u8 = undefined;
    defer std.crypto.secureZero(u8, &ipc_buf);

    var iter = msgs.iter();
    while (try iter.next()) |msg| {
        switch (msg) {
            .prompt_echo_off, .prompt_echo_on => |m| {
                defer std.crypto.secureZero(u8, &ipc_buf);
                try ctx.ipc_conn.writeEvent(ctx.io, &.{
                    .auth_prompt = .{
                        .echo = msg == .prompt_echo_on,
                        .message = m.message,
                    },
                });

                const event = try ctx.ipc_conn.readEvent(ctx.io, &ipc_buf);
                switch (event) {
                    .auth_response => |resp_bytes| {
                        try m.respond(resp_bytes);
                    },
                    .login_cancel => {
                        ctx.cancelled = true;
                        return error.Abort;
                    },
                    else => return error.UnexpectedEvent,
                }
            },
            .text_info, .error_msg => |m| {
                try ctx.ipc_conn.writeEvent(ctx.io, &.{
                    .auth_message = .{
                        .is_error = msg == .error_msg,
                        .message = m,
                    },
                });
            },
        }
    }
}
