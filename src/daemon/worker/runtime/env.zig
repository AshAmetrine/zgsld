const builtin = @import("builtin");
const std = @import("std");
const UserInfo = @import("user.zig").UserInfo;

pub fn applyUserEnv(
    user: [:0]const u8,
    session_envmap: *std.process.Environ.Map,
) !UserInfo {
    if (user.len == 0) return error.PamUserUnavailable;
    const pw = std.c.getpwnam(user) orelse return error.UserUnknown;

    if (pw.dir) |home_dir| {
        const s = std.mem.span(home_dir);
        try session_envmap.put("HOME", s);
        try session_envmap.put("PWD", s);
    }

    try session_envmap.put("USER", user);
    try session_envmap.put("LOGNAME", user);
    if (pw.shell) |shell| {
        try session_envmap.put("SHELL", std.mem.span(shell));
    }

    return .{
        .username = user,
        .uid = pw.uid,
        .gid = pw.gid,
    };
}

pub fn applyTermEnv(session_envmap: *std.process.Environ.Map, host_env_map: *const std.process.Environ.Map) !void {
    if (session_envmap.get("TERM") != null) return;

    const term = host_env_map.get("TERM") orelse switch (builtin.os.tag) {
        .linux => "linux",
        .freebsd => "xterm",
        else => return,
    };
    try session_envmap.put("TERM", term);
}
