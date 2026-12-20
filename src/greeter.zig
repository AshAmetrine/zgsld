const std = @import("std");
const build_options = @import("build_options");
const daemon = @import("daemon");
const common = @import("common");
pub const ProcessContext = common.ProcessContext;
pub const Connector = @import("greeter/Connector.zig");
pub const ipc = @import("ipc");

pub const desktop = common.desktop;
pub const embedded = @import("greeter/embedded.zig");
pub const users = @import("greeter/users.zig");
pub const vt = @import("greeter/vt.zig");

test {
    _ = users;
}

pub const DispatchOptions = struct {
    greeter: *const fn (std.process.Init) anyerror!void,
    daemon: Daemon = .{},

    pub const Daemon = struct {
        run: ?*const fn (std.process.Init) anyerror!void = null,
        worker: ?*const fn (std.process.Init, embedded.Worker) anyerror!void = null,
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
    try embedded.run(.fromInit(&init), .{});
}
