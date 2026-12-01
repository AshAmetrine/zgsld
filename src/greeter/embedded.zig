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

    var command = std.Io.Writer.Allocating.init(process.gpa);
    defer command.deinit();
    writeGreeterCommand(
        &command.writer,
        zgsld_config.greeter.command,
        self_exe_path,
        process.args,
    ) catch return error.OutOfMemory;
    zgsld_config.greeter.command = command.written();

    log.debug("Greeter Cmd: {s}", .{command.written()});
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

fn writeGreeterCommand(
    writer: *std.Io.Writer,
    wrapper: ?[]const u8,
    executable_path: []const u8,
    args: std.process.Args,
) std.Io.Writer.Error!void {
    const prefix = wrapper orelse "";
    if (prefix.len != 0) {
        try writer.writeAll(prefix);
        if (!std.mem.endsWith(u8, prefix, " ")) {
            try writer.writeByte(' ');
        }
    }

    try writeShellQuotedArg(writer, executable_path);

    var args_iter = args.iterate();
    _ = args_iter.skip();
    while (args_iter.next()) |arg| {
        try writer.writeByte(' ');
        try writeShellQuotedArg(writer, arg);
    }
}

fn writeShellQuotedArg(writer: *std.Io.Writer, arg: []const u8) std.Io.Writer.Error!void {
    var parts = std.mem.splitScalar(u8, arg, '\'');
    try writer.writeByte('\'');
    try writer.writeAll(parts.first());
    while (parts.next()) |part| {
        try writer.writeAll("'\"'\"'");
        try writer.writeAll(part);
    }
    try writer.writeByte('\'');
}
