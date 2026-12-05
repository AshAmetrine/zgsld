const std = @import("std");
const ipc = @import("../ipc.zig");
const TestConnection = @This();

interface: ipc.Connection = .{
    .capabilities = .{},
    .vtable = &.{
        .readEvent = readEvent,
        .writeEvent = writeEvent,
        .interrupt = interrupt,
        .close = close,
    },
},
remaining: []const Step,
interrupted: bool = false,

pub const Step = union(enum) {
    read: anyerror!ipc.Event,
    write: struct {
        event: ipc.Event,
        result: anyerror!void = {},
    },

    pub fn expectRead(result: anyerror!ipc.Event) Step {
        return .{ .read = result };
    }

    pub fn expectWrite(event: ipc.Event) Step {
        return .{ .write = .{ .event = event } };
    }

    pub fn failWrite(event: ipc.Event, err: anyerror) Step {
        return .{ .write = .{ .event = event, .result = err } };
    }
};

pub fn init(steps: []const Step) TestConnection {
    return .{ .remaining = steps };
}

fn writeEvent(conn: *ipc.Connection, _: std.Io, event: *const ipc.Event) !void {
    const self: *TestConnection = @fieldParentPtr("interface", conn);
    try std.testing.expect(self.remaining.len > 0 and self.remaining[0] == .write);
    const expected = self.remaining[0].write;
    try std.testing.expectEqualDeep(expected.event, event.*);
    self.remaining = self.remaining[1..];
    return expected.result;
}

fn readEvent(conn: *ipc.Connection, _: std.Io, _: std.mem.Allocator) !ipc.Event {
    const self: *TestConnection = @fieldParentPtr("interface", conn);
    try std.testing.expect(self.remaining.len > 0 and self.remaining[0] == .read);
    const result = self.remaining[0].read;
    self.remaining = self.remaining[1..];
    return result;
}

fn interrupt(conn: *ipc.Connection, _: std.Io) void {
    const self: *TestConnection = @fieldParentPtr("interface", conn);
    self.interrupted = true;
}

fn close(_: *ipc.Connection, _: std.Io) void {}

pub fn expectComplete(self: *const TestConnection) !void {
    try std.testing.expectEqual(0, self.remaining.len);
}
