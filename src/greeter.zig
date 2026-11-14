const std = @import("std");
const build_options = @import("build_options");
const daemon = if (build_options.embed_daemon) @import("daemon") else void;
const common = @import("common");
pub const ProcessContext = common.ProcessContext;
pub const Worker = common.Worker;
pub const Auth = @import("auth");
pub const Config = common.Config;
pub const Greeter = @import("greeter/Greeter.zig");
pub const Connector = @import("greeter/Connector.zig");
pub const ipc = @import("ipc");
pub const preview = @import("preview");

/// Helpers for desktop files
pub const desktop = @import("greeter/desktop.zig");
pub const users = @import("greeter/users.zig");

test {
    _ = desktop;
    _ = users;
}

pub const RunOptions = struct {
    greeter: *const fn (ProcessContext) anyerror!void,
    worker: ?*const fn (Worker) anyerror!void = null,
};

/// Dispatches embedded workers before entering application startup.
pub fn run(init: std.process.Init, opts: RunOptions) !void {
    const process = ProcessContext.fromInit(&init);
    if (build_options.embed_daemon) {
        if (try daemon.runWorkerWithCallback(process, opts.worker)) return;
    }
    try opts.greeter(process);
}
