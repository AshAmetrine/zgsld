const std = @import("std");
const build_options = @import("build_options");
const ipc = @import("ipc");
const Mock = @import("auth").Mock;
const Login = @import("login");
const common = @import("common");
const Connector = @import("../Connector.zig");
const ProcessContext = common.ProcessContext;
const Preview = @This();
const log = std.log.scoped(.zgsld);

interface: Connector = .{ .connectFn = connectInterface },
process: ProcessContext,
options: Options,
client: Endpoint = undefined,
server: Endpoint = undefined,
thread: ?std.Thread = null,
shutdown: std.Io.Event = .unset,

pub const Step = Mock.Step;
pub const ExpectedResponse = Mock.ExpectedResponse;
pub const ChallengeOptions = Mock.ChallengeOptions;
pub const Scenario = Mock.Scenario;

pub const Codecs = struct {
    greeter: *ipc.Codec,
    daemon: *ipc.Codec,
};

pub const Options = struct {
    codecs: ?Codecs = null,
    preview: Scenario = .{},
    capabilities: ipc.Capabilities = .{ .custom_sessions = .{ .x11 = build_options.x11_support } },
    desktop_sessions: []const ipc.DesktopSession = &.{},
};

const Endpoint = struct {
    read_buf: [4096]u8 = undefined,
    write_buf: [4096]u8 = undefined,
    socket: ipc.StreamConnection,

    fn init(
        self: *Endpoint,
        io: std.Io,
        file: std.Io.File,
        codec: *ipc.Codec,
        capabilities: ipc.Capabilities,
    ) void {
        self.socket.initSocket(io, file, &self.read_buf, &self.write_buf, .{
            .capabilities = capabilities,
            .codec = codec,
        });
    }
};

/// Scenario data, desktop sessions, and codecs are borrowed until deinit.
pub fn init(process: ProcessContext, opts: Options) Preview {
    return .{ .process = process, .options = opts };
}

pub fn deinit(self: *Preview) void {
    const thread = self.thread orelse return;
    // Prevent a cancellation reply during shutdown.
    self.shutdownSockets();
    self.shutdown.set(self.process.io);
    thread.join();
    self.client.socket.interface.close(self.process.io);
    self.server.socket.interface.close(self.process.io);
    self.thread = null;
}

/// Keep this connector at a stable address until deinit, after all connection I/O
/// and interruption callers have finished.
pub fn connect(self: *Preview) !*ipc.Connection {
    if (self.thread == null) {
        const io = self.process.io;
        const fds = try common.SocketPair.init();
        errdefer fds.parent.close(io);
        errdefer fds.child.close(io);

        const codecs = self.options.codecs orelse Codecs{
            .greeter = &ipc.cbor.interface,
            .daemon = &ipc.cbor.interface,
        };
        self.client.init(io, fds.child, codecs.greeter, self.options.capabilities);
        self.server.init(io, fds.parent, codecs.daemon, .{});
        self.shutdown.reset();
        self.thread = try std.Thread.spawn(.{}, ipcThreadMain, .{self});
    }
    return &self.client.socket.interface;
}

fn connectInterface(interface: *Connector, _: std.Io) !*ipc.Connection {
    const self: *Preview = @fieldParentPtr("interface", interface);
    return self.connect();
}

fn ipcThreadMain(self: *Preview) void {
    const result = self.run();
    self.shutdownSockets();
    result catch |err| {
        if (self.shutdown.isSet()) return;
        log.err("Preview failed: {s}", .{@errorName(err)});
    };
}

fn run(self: *Preview) !void {
    const allocator = self.process.gpa;
    const io = self.process.io;
    const connection = &self.server.socket.interface;
    const options = self.options;
    var mock = Mock.init(allocator, io, .{
        .scenario = options.preview,
        .shutdown = &self.shutdown,
    });
    defer mock.deinit();
    var login: Login = undefined;
    login.init(allocator, io, .{
        .connection = connection,
        .auth = mock.auth(),
        .service_name = "",
        .tty = "",
        .custom_sessions = options.capabilities.custom_sessions,
        .desktop_sessions = if (options.capabilities.desktop_sessions)
            options.desktop_sessions
        else
            null,
    });
    defer login.deinit();
    var request = (login.nextSession() catch |err| switch (err) {
        error.UnexpectedEvent => return error.UnexpectedPreviewEvent,
        else => return err,
    }) orelse return;
    defer request.env.deinit();
    try connection.writeEvent(io, &.session_accepted);
}

fn shutdownSockets(self: *Preview) void {
    // Wake either endpoint before joining; storage and files remain alive until then.
    self.client.socket.interface.interrupt(self.process.io);
    self.server.socket.interface.interrupt(self.process.io);
}
