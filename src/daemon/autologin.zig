const std = @import("std");
const builtin = @import("builtin");
const log = std.log.scoped(.zgsld);

pub fn createMarker(io: std.Io) bool {
    const path = switch (builtin.os.tag) {
        .linux => "/run/zgsld-autologin",
        .freebsd => "/var/run/zgsld-autologin",
        else => unreachable,
    };
    const marker = std.Io.Dir.createFileAbsolute(io, path, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    }) catch |err| {
        if (err != error.PathAlreadyExists) {
            log.warn("Could not create autologin marker {s}: {s}", .{ path, @errorName(err) });
        }
        return false;
    };
    marker.close(io);
    return true;
}
