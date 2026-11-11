//! CBOR IPC codec.

const std = @import("std");
const cbor = @import("zbor");
const ipc = @import("../ipc.zig");

/// Maximum size of an encoded event, including CBOR headers and field names.
pub const max_event_bytes = 4096;

pub var interface: ipc.Codec = .{
    .vtable = &.{ .readEvent = readEvent, .writeEvent = writeEvent },
};

/// Returned strings borrow from event_buf until it is reused.
pub fn readEvent(
    _: *ipc.Codec,
    reader: *std.Io.Reader,
    _: *std.Io.Writer,
    event_buf: []u8,
) !ipc.Event {
    // readAlloc grows its buffer geometrically and reserves an extra byte.
    var encoded: [std.ArrayList(u8).growCapacity(max_event_bytes + 1)]u8 = undefined;
    defer std.crypto.secureZero(u8, &encoded);
    errdefer std.crypto.secureZero(u8, event_buf);
    var encoded_allocator = std.heap.FixedBufferAllocator.init(&encoded);
    const item = cbor.DataItem.readAlloc(reader, encoded_allocator.allocator()) catch |err|
        switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.BufferTooSmall,
            else => return err,
        };
    if (item.data.len > max_event_bytes) return error.BufferTooSmall;
    var allocator = std.heap.FixedBufferAllocator.init(event_buf);
    const event = cbor.parse(ipc.Event, item, .{
        .allocator = allocator.allocator(),
        .duplicate_field_behavior = .Error,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.BufferTooSmall,
        else => return err,
    };
    try validate(&event);
    return event;
}

pub fn writeEvent(_: *ipc.Codec, writer: *std.Io.Writer, event: *const ipc.Event) !void {
    try validate(event);
    var buffer: [max_event_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    defer if (event.* == .auth_response) {
        std.crypto.secureZero(u8, writer.buffer[writer.end..]);
    };
    var encoded: std.Io.Writer = .fixed(&buffer);
    cbor.stringify(event.*, .{}, &encoded) catch |err| switch (err) {
        error.WriteFailed => return error.BufferTooSmall,
        else => return err,
    };
    try writer.writeAll(encoded.buffered());
    if (event.* == .auth_response) try writer.flush();
}

fn validate(event: *const ipc.Event) !void {
    switch (event.*) {
        .start_auth => |auth| {
            if (std.mem.findScalar(u8, auth.user, 0) != null) return error.InvalidPayload;
            if (auth.locale) |locale| {
                if (std.mem.findScalar(u8, locale, 0) != null) return error.InvalidPayload;
            }
        },
        .set_session_env => |variable| try variable.validate(),
        else => {},
    }
}
