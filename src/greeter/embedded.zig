const std = @import("std");
const build_options = @import("build_options");
const daemon = @import("daemon");
const common = @import("common");
const ProcessContext = common.ProcessContext;
const log = std.log.scoped(.zgsld);

pub const Config = common.Config;
pub const Worker = common.Worker;
pub const Auth = @import("auth");

/// Runs the embedded daemon, relaunching this executable as its greeter.
pub fn run(process: ProcessContext, config: Config) !void {
    if (!build_options.embed_daemon) return error.EmbeddedDaemonDisabled;

    var zgsld_config = config;
    var self_exe_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_exe_path_len = try std.process.executablePath(process.io, &self_exe_path_buf);
    const self_exe_path = self_exe_path_buf[0..self_exe_path_len];

    var command: std.ArrayList([]const u8) = .empty;
    defer command.deinit(process.gpa);
    try command.appendSlice(process.gpa, zgsld_config.greeter.command orelse &.{});
    try command.append(process.gpa, self_exe_path);
    var args = process.args.iterate();
    _ = args.skip();
    while (args.next()) |arg| try command.append(process.gpa, arg);
    zgsld_config.greeter.command = command.items;

    log.debug("Greeter Path: {s}", .{self_exe_path});
    log.debug("Greeter User: {s}", .{zgsld_config.greeter.user});
    log.debug("User Session PAM Service Name: {s}", .{zgsld_config.session.service_name});
    log.debug("Greeter PAM Service Name: {s}", .{
        zgsld_config.greeter.service_name orelse zgsld_config.session.service_name,
    });

    try daemon.run(process, .{
        .config = zgsld_config,
    });
}
