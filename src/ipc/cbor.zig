//! CBOR IPC codec.

const std = @import("std");
const zbor = @import("zbor");
const ipc = @import("../ipc.zig");

/// Maximum encoded event size, excluding the frame length prefix.
pub const max_event_bytes = 4096;

pub var interface: ipc.Codec = .{
    .vtable = &.{ .readEvent = readEvent, .writeEvent = writeEvent },
};

/// Returned data uses the caller's allocator.
pub fn readEvent(
    _: *ipc.Codec,
    reader: *std.Io.Reader,
    _: *std.Io.Writer,
    allocator: std.mem.Allocator,
) !ipc.Event {
    var encoded: [max_event_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &encoded);
    const bytes = try readRecord(reader, &encoded);
    const event = try decode(ipc.Event, bytes, allocator);
    try validate(&event);
    return event;
}

/// Read a length-prefixed record into buffer. Close the stream on error.
pub fn readRecord(reader: *std.Io.Reader, buffer: []u8) ![]const u8 {
    var header: [@sizeOf(u32)]u8 = undefined;
    const header_len = try reader.readSliceShort(&header);
    if (header_len == 0) return error.EndOfStream;
    if (header_len != header.len) return error.Malformed;

    const len = std.mem.readInt(u32, &header, .little);
    if (len == 0) return error.Malformed;
    if (len > buffer.len) return error.BufferTooSmall;
    const payload = buffer[0..len];
    if (try reader.readSliceShort(payload) != len) return error.Malformed;
    return payload;
}

/// Encode a record before writing its little-endian payload length and bytes.
pub fn writeRecord(writer: *std.Io.Writer, value: anytype, buffer: []u8) !void {
    var encoded: std.Io.Writer = .fixed(buffer);
    zbor.stringify(value, .{}, &encoded) catch |err| switch (err) {
        error.WriteFailed => return error.EventTooLarge,
        else => return err,
    };
    const payload = encoded.buffered();
    if (payload.len == 0) return error.InvalidPayload;
    const len = std.math.cast(u32, payload.len) orelse return error.EventTooLarge;
    try writer.writeInt(u32, len, .little);
    try writer.writeAll(payload);
}

/// Decode a complete item, checking its structure before allocating decoded data.
/// Use an arena or fixed-buffer allocator for the decoded value.
pub fn decode(comptime T: type, bytes: []const u8, allocator: ?std.mem.Allocator) !T {
    const item = try zbor.DataItem.new(bytes);
    var end: usize = 0;
    zbor.advance(bytes, &end) orelse return error.Malformed;
    if (end != bytes.len) return error.Malformed;

    return zbor.parse(T, item, .{
        .allocator = allocator,
        .duplicate_field_behavior = .Error,
        .ignore_unknown_fields = false,
    });
}

pub fn writeEvent(_: *ipc.Codec, writer: *std.Io.Writer, event: *const ipc.Event) !void {
    try validate(event);
    var buffer: [max_event_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    defer if (event.* == .auth_response) {
        std.crypto.secureZero(u8, writer.buffer[writer.end..]);
    };
    try writeRecord(writer, event.*, &buffer);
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
