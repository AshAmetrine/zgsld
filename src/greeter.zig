const std = @import("std");
const build_options = @import("build_options");
const daemon = if (build_options.embed_daemon) @import("daemon") else void;
const common = @import("common");
pub const ProcessContext = common.ProcessContext;
pub const Worker = common.Worker;
pub const Auth = @import("auth");
pub const Config = common.Config;
pub const Connector = @import("greeter/Connector.zig");
pub const ipc = @import("ipc");

pub const desktop = @import("greeter/desktop.zig");
pub const users = @import("greeter/users.zig");

test {
    _ = desktop;
    _ = users;
}

pub const DispatchOptions = struct {
    greeter: *const fn (std.process.Init) anyerror!void,
    daemon: Daemon = .{},

    pub const Daemon = struct {
        run: ?*const fn (std.process.Init) anyerror!void = null,
        worker: ?*const fn (std.process.Init, Worker) anyerror!void = null,
    };
};

/// Dispatches workers, the embedded daemon, or the greeter before application setup.
pub fn dispatch(init: std.process.Init, opts: DispatchOptions) !void {
    if (build_options.embed_daemon) {
        return daemon.dispatch(init, .{
            .daemon = opts.daemon.run orelse defaultDaemon,
            .greeter = opts.greeter,
            .worker = opts.daemon.worker,
        });
    }
    try opts.greeter(init);
}

fn defaultDaemon(init: std.process.Init) !void {
    try runEmbedded(.fromInit(&init), .{});
}

pub const EmbeddedOptions = struct {
    config: Config = .{},
};

/// Runs the embedded daemon, relaunching this executable as its greeter.
/// Configuration is borrowed until return.
pub fn runEmbedded(process: ProcessContext, opts: EmbeddedOptions) !void {
    if (build_options.embed_daemon) {
        return @import("greeter/embedded.zig").run(process, opts.config);
    }
    return error.EmbeddedDaemonDisabled;
}
