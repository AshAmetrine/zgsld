const std = @import("std");
const Connection = @import("worker/Connection.zig");
const Shutdown = @This();
const Endpoint = @import("Endpoint.zig");
const fd_utils = @import("common").fd;
const log = std.log.scoped(.zgsld);
const handled_signals = [_]std.posix.SIG{ .TERM, .INT, .HUP, .QUIT, .ALRM };
const term_seconds: c_uint = 5;
const cleanup_seconds: c_uint = 10;

var wake_fd = std.atomic.Value(std.posix.fd_t).init(-1);
var shutdown_requested = std.atomic.Value(bool).init(false);
var active_handlers = std.atomic.Value(usize).init(0);

io: std.Io,
wake_pipe: [2]std.posix.fd_t,
previous: [handled_signals.len]std.posix.Sigaction,
mutex: std.Io.Mutex = .init,
thread: ?std.Thread = null,
stopped: bool = false,
endpoint: ?*Endpoint = null,
endpoint_worker: ?*Worker = null,
workers: [2]Worker = .{ .{}, .{} },

const Phase = union(enum) {
    running,
    grace,
    term: Connection.Role,
    kill: Connection.Role,
    cleanup,
    killed,
};

pub const Worker = struct {
    process: std.process.Child = undefined,
    pid: ?std.posix.pid_t = null,
    socket: std.posix.fd_t = -1,
    reader: Connection.Reader = .{},
    ipc: ?std.posix.fd_t = null,
    connected: bool = false,
    generation: usize = 0,
    pids: std.EnumArray(Connection.Role, ?std.posix.pid_t) = .initFill(null),
    phase: Phase = .running,
    deadline: ?std.Io.Timestamp = null,
    forced: bool = false,

    fn arm(self: *Worker, control: *Shutdown, phase: Phase, seconds: c_uint) void {
        self.phase = phase;
        self.deadline = std.Io.Clock.awake.now(control.io).addDuration(.fromSeconds(seconds));
    }

    fn signal(self: *Worker, role: Connection.Role, sig: std.posix.SIG) void {
        if (self.pids.get(role)) |pid| std.posix.kill(pid, sig) catch {};
    }

    fn stopChild(self: *Worker, control: *Shutdown, role: Connection.Role) void {
        if (self.pids.get(role) != null) {
            self.signal(role, .TERM);
            self.arm(control, .{ .term = role }, term_seconds);
            return;
        }
        switch (role) {
            .session => self.stopChild(control, .x11),
            .x11 => self.arm(control, .cleanup, cleanup_seconds),
        }
    }

    fn beginStop(self: *Worker, control: *Shutdown, grace_seconds: c_uint) void {
        if (self.phase != .running) return;
        if (grace_seconds != 0 and self.pids.get(.session) != null) {
            self.arm(control, .grace, grace_seconds);
            return;
        }
        self.cancel(control);
        self.stopChild(control, .session);
    }

    fn cancel(self: *Worker, control: *Shutdown) void {
        if (control.endpoint_worker == self) {
            if (control.endpoint) |endpoint| endpoint.interrupt(control.io);
        }
        if (self.ipc) |fd| _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
        if (self.pid) |pid| std.posix.kill(pid, .TERM) catch {};
    }

    fn exited(self: *Worker, control: *Shutdown, role: Connection.Role) void {
        self.pids.set(role, null);
        switch (self.phase) {
            .running => self.beginStop(control, 0),
            .grace => if (role == .session) {
                self.cancel(control);
                self.stopChild(control, .session);
            },
            .term, .kill => |current| if (role == current) self.stopChild(control, current),
            .cleanup, .killed => {},
        }
    }

    fn killChildren(self: *Worker) void {
        self.signal(.session, .KILL);
        self.signal(.x11, .KILL);
        self.pids = .initFill(null);
    }

    fn expire(self: *Worker, control: *Shutdown) void {
        self.deadline = null;
        switch (self.phase) {
            .grace => {
                self.cancel(control);
                self.stopChild(control, .session);
            },
            .term => |role| {
                self.forced = true;
                self.signal(role, .KILL);
                self.arm(control, .{ .kill = role }, cleanup_seconds);
            },
            .kill, .cleanup => {
                self.killChildren();
                if (self.pid) |pid| std.posix.kill(pid, .KILL) catch {};
                self.forced = true;
                self.phase = .killed;
                log.err("Worker did not finish shutdown; sending SIGKILL", .{});
            },
            .running, .killed => unreachable,
        }
    }

    fn disconnected(self: *Worker, control: *Shutdown) void {
        self.connected = false;
        if (control.endpoint_worker == self) {
            if (control.endpoint) |endpoint| endpoint.interrupt(control.io);
        }
        _ = std.c.shutdown(self.socket, std.c.SHUT.RDWR);
        self.killChildren();
        self.arm(control, .cleanup, cleanup_seconds);
    }

    fn receive(self: *Worker, control: *Shutdown, packet: Connection.Packet) !void {
        switch (packet.message) {
            .register => {
                if (self.pids.get(packet.role) != null) return error.DuplicateProcess;
                self.pids.set(packet.role, packet.pid);
                const stopping = self.phase != .running;
                try Connection.send(self.socket, .{
                    .message = if (stopping) .stopping else .accepted,
                    .role = packet.role,
                });
                if (stopping) self.signal(packet.role, .KILL);
            },
            .exited => {
                if (self.pids.get(packet.role) == null) return error.InvalidControlMessage;
                self.exited(control, packet.role);
            },
            .stop => self.beginStop(control, 0),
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

pub fn init(io: std.Io) !Shutdown {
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
    return .{ .io = io, .wake_pipe = pipe, .previous = previous };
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
    _ = std.c.alarm(0);
    // Discard an alarm already pending before restoring its old disposition.
    const ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.ALRM, &ignore, null);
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
            if (!@hasDecl(std.posix.F, "DUPFD_CLOEXEC")) try fd_utils.setCloseOnExec(fd);
            break :blk fd;
        } else null;
        worker.* = .{
            .process = process,
            .pid = process.id.?,
            .socket = socket.handle,
            .ipc = ipc_fd,
            .connected = true,
            .generation = worker.generation +% 1,
        };
        self.wake();
        return worker;
    }
    return error.TooManyWorkers;
}

// The mutex also waits for in-flight interruption callbacks before unregistering.
pub fn setEndpoint(self: *Shutdown, endpoint: ?*Endpoint, greeter: ?*Worker) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.endpoint = endpoint;
    self.endpoint_worker = greeter;
    const greeter_stopped = if (greeter) |worker|
        worker.phase != .running or !worker.connected
    else
        false;
    if (shutdownRequested() or greeter_stopped) {
        if (endpoint) |active| active.interrupt(self.io);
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

pub fn wait(self: *Shutdown, worker: *Worker) !std.process.Child.Term {
    const protection = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(protection);
    const term = try worker.process.wait(self.io);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    worker.drain(self);
    worker.killChildren();
    worker.pid = null;
    worker.connected = false;
    worker.deadline = null;
    _ = std.c.close(worker.socket);
    worker.socket = -1;
    if (worker.ipc) |fd| _ = std.c.close(fd);
    worker.ipc = null;
    self.wake();
    return term;
}

pub fn waitChecked(self: *Shutdown, worker: *Worker) !void {
    if (worker.process.id == null) return;
    const term = try self.wait(worker);
    if (worker.forced) return;
    if (term != .exited or term.exited != 0) return error.WorkerError;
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
            if (self.endpoint) |endpoint| endpoint.interrupt(self.io);
        }
        const now = std.Io.Clock.awake.now(self.io);
        var next: ?std.Io.Timestamp = null;
        var fds: [3]std.c.pollfd = undefined;
        var generations: [2]usize = undefined;
        fds[0] = .{ .fd = self.wake_pipe[0], .events = std.c.POLL.IN, .revents = 0 };
        for (&self.workers, 0..) |*worker, i| {
            if (worker.pid != null) {
                if (shutdownRequested()) worker.beginStop(self, 0);
                if (worker.deadline) |deadline| {
                    if (now.compare(.gte, deadline)) worker.expire(self);
                }
                if (worker.deadline) |deadline| {
                    if (next == null or deadline.compare(.lt, next.?)) next = deadline;
                }
            }
            fds[i + 1] = .{
                .fd = if (worker.connected) worker.socket else -1,
                .events = std.c.POLL.IN,
                .revents = 0,
            };
            generations[i] = worker.generation;
        }
        const seconds: c_uint = if (next) |deadline| blk: {
            const remaining = std.Io.Clock.awake.now(self.io).durationTo(deadline).toNanoseconds();
            const rounded_seconds = @divCeil(remaining, std.time.ns_per_s);
            break :blk @intCast(@max(1, rounded_seconds));
        } else 0;
        _ = std.c.alarm(seconds);
        self.mutex.unlock(self.io);

        const rc = std.c.poll(&fds, fds.len, -1);
        if (rc < 0 and std.c.errno(rc) == .INTR) continue;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (rc < 0) {
            if (self.endpoint) |endpoint| endpoint.interrupt(self.io);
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
        for (&self.workers, 0..) |*worker, i| {
            if (worker.connected and
                worker.generation == generations[i] and
                fds[i + 1].revents != 0)
            {
                worker.drain(self);
            }
        }
    }
}

fn handleSignal(sig: std.posix.SIG) callconv(.c) void {
    const saved_errno = std.c._errno().*;
    defer std.c._errno().* = saved_errno;
    _ = active_handlers.fetchAdd(1, .seq_cst);
    defer _ = active_handlers.fetchSub(1, .seq_cst);
    if (sig != .ALRM) shutdown_requested.store(true, .seq_cst);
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
