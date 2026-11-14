//! A borrowed worker invocation, valid only during the worker callback.

const Auth = @import("auth");
const ProcessContext = @import("ProcessContext.zig");
const Worker = @This();

process: ProcessContext,
context: *anyopaque,
runFn: *const fn (*anyopaque, ?*Auth) anyerror!void,

pub const Options = struct {
    /// Borrowed until run returns. Null selects native authentication when enabled.
    /// Otherwise, null returns error.MissingAuthBackend.
    auth: ?*Auth = null,
};

/// Runs the requested worker once, retaining authentication until session cleanup.
pub fn run(self: Worker, opts: Options) !void {
    return self.runFn(self.context, opts.auth);
}
