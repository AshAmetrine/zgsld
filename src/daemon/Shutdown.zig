const std = @import("std");
const Connection = @import("worker/Connection.zig");
const Shutdown = @This();
const Endpoint = @import("Endpoint.zig");
const common = @import("common");
const log = std.log.scoped(.zgsld);
const handled_signals = [_]std.posix.SIG{ .TERM, .INT, .HUP, .QUIT };
const term_seconds: c_uint = 5;
const cleanup_seconds: c_uint = 10;

var wake_fd = std.atomic.Value(std.posix.fd_t).init(-1);
var shutdown_requested = std.atomic.Value(bool).init(false);
var active_handlers = std.atomic.Value(usize).init(0);

allocator: std.mem.Allocator,
io: std.Io,
wake_pipe: [2]std.posix.fd_t,
previous: [handled_signals.len]std.posix.Sigaction,
mutex: std.Io.Mutex = .init,
thread: ?std.Thread = null,
stopped: bool = false,
endpoint: ?ActiveEndpoint = null,
workers: [2]Worker = .{ .{}, .{} },

const ActiveEndpoint = struct {
    interface: *Endpoint,
    worker: *Worker,
};

const Phase = union(enum) {
    running,
    grace: std.Io.Timestamp,
    stopping: ?std.Io.Timestamp,
    cleanup: std.Io.Timestamp,
    killed,

    fn deadline(self: Phase) ?std.Io.Timestamp {
        return switch (self) {
            .running, .killed => null,
            .grace, .cleanup => |time| time,
            .stopping => |time| time,
        };
    }
};

const Child = struct {
    const ChildPhase = union(enum) {
        running,
        term: std.Io.Timestamp,
        kill: std.Io.Timestamp,

        fn deadline(self: ChildPhase) ?std.Io.Timestamp {
            return switch (self) {
                .running => null,
                .term, .kill => |time| time,
            };
        }
    };

    pid: std.posix.pid_t,
    policy: Connection.ShutdownPolicy,
    scope: Connection.SignalScope,
    phase: ChildPhase = .running,

    fn stop(self: *Child, control: *Shutdown) void {
        if (self.phase != .running) return;
        Connection.signal(self.pid, self.scope, .TERM);
        const now = std.Io.Clock.awake.now(control.io);
        self.phase = .{ .term = now.addDuration(.fromSeconds(term_seconds)) };
    }
};

pub const Worker = struct {
    process: std.process.Child = undefined,
    pid: ?std.posix.pid_t = null,
    socket: std.posix.fd_t = -1,
    reader: Connection.Reader = .{},
    ipc: ?std.posix.fd_t = null,
    connected: bool = false,
    children: std.ArrayList(Child) = .empty,
    phase: Phase = .running,
    forced: bool = false,

    fn updateDeadline(self: *Worker, control: *Shutdown) void {
        if (self.phase != .stopping) return;
        // Child termination has its own deadline, and unbounded work must finish
        // first. Retained resources cannot defer worker cleanup indefinitely.
        for (self.children.items) |child| {
            if (child.policy != .retain) {
                self.phase.stopping = null;
                return;
            }
        }
        if (self.phase.stopping == null) {
            const now = std.Io.Clock.awake.now(control.io);
            self.phase.stopping = now.addDuration(.fromSeconds(cleanup_seconds));
        }
    }

    fn beginStop(self: *Worker, control: *Shutdown, grace_seconds: c_uint) void {
        if (self.phase != .running) return;
        if (grace_seconds != 0) {
            for (self.children.items) |child| {
                if (child.policy == .terminate) {
                    const now = std.Io.Clock.awake.now(control.io);
                    self.phase = .{ .grace = now.addDuration(.fromSeconds(grace_seconds)) };
                    return;
                }
            }
        }
        self.startStopping(control);
    }

    fn startStopping(self: *Worker, control: *Shutdown) void {
        self.phase = .{ .stopping = null };
        if (control.endpoint) |endpoint| {
            if (endpoint.worker == self) endpoint.interface.interrupt(control.io);
        }
        if (self.ipc) |fd| _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
        if (self.pid) |pid| std.posix.kill(pid, .TERM) catch {};
        for (self.children.items) |*child| {
            if (child.policy == .terminate) child.stop(control);
        }
        self.updateDeadline(control);
    }

    fn killChildren(self: *Worker) void {
        for (self.children.items) |child| Connection.signal(child.pid, child.scope, .KILL);
        self.children.clearRetainingCapacity();
    }

    fn forceStop(self: *Worker) void {
        self.killChildren();
        if (self.pid) |pid| std.posix.kill(pid, .KILL) catch {};
        self.forced = true;
        self.phase = .killed;
        log.err("Worker did not finish shutdown; sending SIGKILL", .{});
    }

    fn advance(self: *Worker, control: *Shutdown, now: std.Io.Timestamp) void {
        if (self.phase.deadline()) |deadline| {
            if (now.compare(.gte, deadline)) {
                switch (self.phase) {
                    .grace => self.startStopping(control),
                    .stopping, .cleanup => self.forceStop(),
                    .running, .killed => unreachable,
                }
            }
        }
        for (self.children.items) |*child| {
            const deadline = child.phase.deadline() orelse continue;
            if (now.compare(.lt, deadline)) continue;
            switch (child.phase) {
                .term => {
                    self.forced = true;
                    Connection.signal(child.pid, child.scope, .KILL);
                    child.phase = .{ .kill = now.addDuration(.fromSeconds(cleanup_seconds)) };
                },
                .kill => {
                    self.forceStop();
                    break;
                },
                .running => unreachable,
            }
        }
    }

    fn disconnected(self: *Worker, control: *Shutdown) void {
        self.connected = false;
        if (control.endpoint) |endpoint| {
            if (endpoint.worker == self) endpoint.interface.interrupt(control.io);
        }
        _ = std.c.shutdown(self.socket, std.c.SHUT.RDWR);
        self.killChildren();
        if (self.phase != .killed) {
            const now = std.Io.Clock.awake.now(control.io);
            self.phase = .{ .cleanup = now.addDuration(.fromSeconds(cleanup_seconds)) };
        }
    }

    fn findChild(self: *Worker, pid: std.posix.pid_t) ?usize {
        for (self.children.items, 0..) |child, i| {
            if (child.pid == pid) return i;
        }
        return null;
    }

    fn receive(self: *Worker, control: *Shutdown, packet: Connection.Packet) !void {
        switch (packet.message) {
            .register => {
                if (self.findChild(packet.pid) != null) return error.DuplicateProcess;
                const stopping = switch (self.phase) {
                    .running => false,
                    .grace, .stopping => packet.policy != .wait,
                    .cleanup, .killed => true,
                };
                const child = try self.children.addOne(control.allocator);
                child.* = .{
                    .pid = packet.pid,
                    .policy = packet.policy,
                    .scope = packet.scope,
                };
                try Connection.send(self.socket, .{
                    .message = if (stopping) .stopping else .accepted,
                    .pid = packet.pid,
                });
                if (stopping) {
                    Connection.signal(child.pid, child.scope, .KILL);
                    const now = std.Io.Clock.awake.now(control.io);
                    child.phase = .{ .kill = now.addDuration(.fromSeconds(cleanup_seconds)) };
                }
                self.updateDeadline(control);
            },
            .exited => {
                const i = self.findChild(packet.pid) orelse return error.InvalidControlMessage;
                _ = self.children.swapRemove(i);
                self.updateDeadline(control);
            },
            .stop => {
                const i = self.findChild(packet.pid) orelse return error.InvalidControlMessage;
                self.children.items[i].stop(control);
            },
            .cleanup => {
                if (self.children.items.len != 0 or self.phase == .killed) {
                    return error.InvalidControlMessage;
                }
                const now = std.Io.Clock.awake.now(control.io);
                self.phase = .{ .cleanup = now.addDuration(.fromSeconds(cleanup_seconds)) };
            },
            .accepted, .stopping => return error.InvalidControlMessage,
        }
    }

    fn drain(self: *Worker, control: *Shutdown) void {
        while (self.connected) {
            const packet = self.reader.receive(self.socket, true) catch |err| {
                if (err == error.WouldBlock) return;
                log.err("Worker process notification failed: {s}", .{@errorName(err)});
                self.disconnected(control);
                return;
            } orelse {
                self.disconnected(control);
                return;
            };
            self.receive(control, packet) catch |err| {
                log.err("Invalid worker process notification: {s}", .{@errorName(err)});
                self.disconnected(control);
            };
        }
    }
};

pub fn init(allocator: std.mem.Allocator, io: std.Io) !Shutdown {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    std.debug.assert(wake_fd.load(.seq_cst) == -1);
    shutdown_requested.store(false, .seq_cst);
    wake_fd.store(pipe[1], .seq_cst);
    var previous: [handled_signals.len]std.posix.Sigaction = undefined;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (handled_signals, &previous) |sig, *old| std.posix.sigaction(sig, &action, old);
    return .{ .allocator = allocator, .io = io, .wake_pipe = pipe, .previous = previous };
}

pub fn start(self: *Shutdown) !void {
    self.thread = try std.Thread.spawn(.{}, run, .{self});
}

pub fn deinit(self: *Shutdown) void {
    for (&self.workers) |*worker| {
        if (worker.pid != null) self.requestStop(worker, 0);
    }
    for (&self.workers) |*worker| self.stop(worker);
    self.mutex.lockUncancelable(self.io);
    self.stopped = true;
    self.mutex.unlock(self.io);
    self.wake();
    if (self.thread) |thread| thread.join();
    for (handled_signals, &self.previous) |sig, *old| std.posix.sigaction(sig, old, null);
    wake_fd.store(-1, .seq_cst);
    // A handler that already loaded the descriptor must finish before it closes.
    while (active_handlers.load(.seq_cst) != 0) std.atomic.spinLoopHint();
    for (self.wake_pipe) |fd| _ = std.c.close(fd);
    self.* = undefined;
}

// Takes ownership of the process and socket on success; duplicates the IPC file.
pub fn addWorker(
    self: *Shutdown,
    process: std.process.Child,
    socket: std.Io.File,
    ipc: ?std.Io.File,
) !*Worker {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (&self.workers) |*worker| {
        if (worker.pid != null) continue;
        const ipc_fd = if (ipc) |file| blk: {
            const command = if (@hasDecl(std.posix.F, "DUPFD_CLOEXEC"))
                std.posix.F.DUPFD_CLOEXEC
            else
                std.posix.F.DUPFD;
            const fd = std.c.fcntl(file.handle, command, @as(c_int, 0));
            if (fd < 0) return std.posix.unexpectedErrno(std.c.errno(fd));
            errdefer _ = std.c.close(fd);
            if (!@hasDecl(std.posix.F, "DUPFD_CLOEXEC")) try common.setCloseOnExec(fd);
            break :blk fd;
        } else null;
        worker.* = .{
            .process = process,
            .pid = process.id.?,
            .socket = socket.handle,
            .ipc = ipc_fd,
            .connected = true,
        };
        self.wake();
        return worker;
    }
    return error.TooManyWorkers;
}

// The mutex also waits for in-flight interruption callbacks before unregistering.
pub fn setEndpoint(self: *Shutdown, endpoint: ?ActiveEndpoint) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.endpoint = endpoint;
    const active = endpoint orelse return;
    const greeter_stopped = active.worker.phase != .running or !active.worker.connected;
    if (shutdownRequested() or greeter_stopped) {
        active.interface.interrupt(self.io);
    }
}

pub fn shutdownRequested() bool {
    return shutdown_requested.load(.seq_cst);
}

pub fn requestStop(self: *Shutdown, worker: *Worker, grace_seconds: c_uint) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (worker.pid != null) worker.beginStop(self, grace_seconds);
    self.wake();
}

const WaitResult = struct {
    term: std.process.Child.Term,
    forced: bool,
};

fn wait(self: *Shutdown, worker: *Worker) !WaitResult {
    const protection = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(protection);
    const term = try worker.process.wait(self.io);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    worker.drain(self);
    worker.killChildren();
    worker.children.deinit(self.allocator);
    _ = std.c.close(worker.socket);
    if (worker.ipc) |fd| _ = std.c.close(fd);
    const result: WaitResult = .{ .term = term, .forced = worker.forced };
    worker.* = .{};
    self.wake();
    return result;
}

pub fn waitChecked(self: *Shutdown, worker: *Worker) !void {
    if (worker.pid == null or worker.process.id == null) return;
    const result = try self.wait(worker);
    if (!result.forced and !result.term.success()) return error.WorkerError;
}

pub fn stop(self: *Shutdown, worker: *Worker) void {
    if (worker.pid == null) return;
    self.requestStop(worker, 0);
    _ = self.wait(worker) catch |err| log.err("Failed to wait for worker: {s}", .{@errorName(err)});
}

fn wake(self: *Shutdown) void {
    notify(self.wake_pipe[1]);
}

fn run(self: *Shutdown) void {
    while (true) {
        self.mutex.lockUncancelable(self.io);
        if (self.stopped) {
            self.mutex.unlock(self.io);
            return;
        }
        if (shutdownRequested()) {
            if (self.endpoint) |endpoint| endpoint.interface.interrupt(self.io);
        }
        const now = std.Io.Clock.awake.now(self.io);
        var next: ?std.Io.Timestamp = null;
        var fds: [1 + self.workers.len]std.c.pollfd = undefined;
        fds[0] = .{ .fd = self.wake_pipe[0], .events = std.c.POLL.IN, .revents = 0 };
        for (&self.workers, fds[1..]) |*worker, *fd| {
            if (worker.pid != null) {
                if (shutdownRequested()) worker.beginStop(self, 0);
                worker.advance(self, now);
                for (worker.children.items) |child| {
                    if (child.phase.deadline()) |deadline| {
                        if (next == null or deadline.compare(.lt, next.?)) next = deadline;
                    }
                }
                if (worker.phase.deadline()) |deadline| {
                    if (next == null or deadline.compare(.lt, next.?)) next = deadline;
                }
            }
            fd.* = .{
                .fd = if (worker.connected) worker.socket else -1,
                .events = std.c.POLL.IN,
                .revents = 0,
            };
        }
        self.mutex.unlock(self.io);

        const timeout_ms: c_int = if (next) |deadline| blk: {
            const remaining = std.Io.Clock.awake.now(self.io).durationTo(deadline).toNanoseconds();
            const rounded_ms = @divCeil(@max(0, remaining), std.time.ns_per_ms);
            break :blk @intCast(@min(rounded_ms, std.math.maxInt(c_int)));
        } else -1;

        const rc = std.c.poll(&fds, fds.len, timeout_ms);
        if (rc == 0) continue;
        if (rc < 0 and std.c.errno(rc) == .INTR) continue;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (rc < 0) {
            if (self.endpoint) |endpoint| endpoint.interface.interrupt(self.io);
            for (&self.workers) |*worker| {
                const pid = worker.pid orelse continue;
                worker.killChildren();
                std.posix.kill(pid, .KILL) catch {};
            }
            return;
        }
        if (fds[0].revents != 0) {
            var bytes: [64]u8 = undefined;
            while (std.c.read(self.wake_pipe[0], &bytes, bytes.len) > 0) {}
        }
        // Poll only wakes us; nonblocking reads use the current workers even if
        // a slot was reused while the mutex was unlocked.
        for (&self.workers) |*worker| worker.drain(self);
    }
}

fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    const saved_errno = std.c._errno().*;
    defer std.c._errno().* = saved_errno;
    _ = active_handlers.fetchAdd(1, .seq_cst);
    defer _ = active_handlers.fetchSub(1, .seq_cst);
    shutdown_requested.store(true, .seq_cst);
    const fd = wake_fd.load(.seq_cst);
    if (fd >= 0) notify(fd);
}

fn notify(fd: std.posix.fd_t) void {
    while (true) {
        const rc = std.c.write(fd, &[_]u8{1}, 1);
        if (rc < 0 and std.c.errno(rc) == .INTR) continue;
        // A full nonblocking pipe already contains a wakeup.
        return;
    }
}
