# Writing an endpoint

Follow [Adding the dependency](daemon.md#adding-the-dependency) to import the `daemon` module.

## Example

`Endpoint.Zgsld` creates a socket pair. The greeter inherits one socket, and the daemon uses the other to exchange events with it.

The endpoint struct exposes its callbacks through an `interface` field.

```zig
interface: zgsld.Endpoint = .{
    .vtable = &.{
        .prepare = prepare,
        .connect = connect,
        .close = close,
    },
},
```

## Preparing the greeter

Before launching the greeter, the daemon calls `prepare` to set up the resources needed for the connection.
The callback returns the environment variables to set and the files the greeter should inherit.

`Endpoint.Zgsld` creates a socket pair, lists the greeter's socket in `inherit_files`, and sets `ZGSLD_SOCK` to that socket's file descriptor number.

```zig
fn prepare(interface: *zgsld.Endpoint, _: std.Io) !zgsld.Endpoint.Launch {
    const self: *CustomEndpoint = @fieldParentPtr("interface", interface);
    std.debug.assert(self.sockets == null);
    self.sockets = try SocketPair.init();
    const sockets = self.sockets.?;

    self.environment[0] = .{
        .name = "ZGSLD_SOCK",
        .value = try std.mem.print(&self.fd_buf, "{d}", .{sockets.child.handle}),
    };
    self.files[0] = sockets.child;
    return .{ .environment = &self.environment, .inherit_files = &self.files };
}
```

## Connecting to the greeter

During greeter startup, the daemon calls `connect` to obtain an `ipc.Connection`.

`Endpoint.Zgsld` closes its copy of the greeter's socket, wraps the other
socket in a `StreamConnection`, and sends its capabilities to the greeter.

```zig
fn connect(interface: *zgsld.Endpoint, io: std.Io) !?*zgsld.ipc.Connection {
    const self: *CustomEndpoint = @fieldParentPtr("interface", interface);
    const sockets = self.sockets orelse return null;
    self.sockets = null;
    sockets.child.close(io);
    self.connection.initSocket(io, sockets.parent, &self.read_buf, &self.write_buf, .{
        .capabilities = .{},
        .codec = self.codec,
    });
    return &self.connection.interface;
}
```

If the greeter disconnects, ZGSLD calls `connect` again.
`Endpoint.Zgsld` creates one socket pair per greeter launch, so a second call to `connect` returns `null`.

## Interrupting and closing the endpoint

ZGSLD closes the connection returned by `connect` before calling the endpoint's `close` callback.
Use `close` to release resources stored on the endpoint. ZGSLD also calls it if `prepare` fails.

`Endpoint.Zgsld` closes both sockets if the pair is still stored in the endpoint.

```zig
fn close(interface: *zgsld.Endpoint, io: std.Io) void {
    const self: *CustomEndpoint = @fieldParentPtr("interface", interface);
    if (self.sockets) |sockets| {
        sockets.parent.close(io);
        sockets.child.close(io);
        self.sockets = null;
    }
}
```

If `connect` waits for the greeter, implement `interruptConnect` so the daemon can stop waiting during shutdown.

## Using your endpoint

Pass a pointer to your endpoint's `interface` field to `zgsld.run`.

```zig
try zgsld.run(.fromInit(&init), .{
    .config = config,
    .endpoint = &endpoint.interface,
});
```
