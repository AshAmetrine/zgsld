# Building a greeter

See the [generated Zig docs](pathname:///zgsld/zig/) for the full API reference and [Greeters](../ecosystem.md#greeters) for complete implementations.

## Adding the dependency

Add the dependency with `zig fetch`:

```sh
zig fetch --save git+https://github.com/ashametrine/zgsld
```

Configure the dependency in `build.zig`:

```zig
const zgsld = b.dependency("zgsld", .{
    .target = target,
    .optimize = optimize,
});
```

Add the greeter module as an import:

```zig
exe.root_module.addImport("zgsld-greeter", zgsld.module("greeter"));
```

## Getting Started

The preview connector allows you to simulate authentication while you build your greeter.

```zig
const std = @import("std");
const zgsld = @import("zgsld-greeter");

pub fn main(init: std.process.Init) !void {
    var connector = zgsld.Connector.Preview.init(.fromInit(&init), .{});
    defer connector.deinit();

    // Use this connection in your greeter to exchange events with a daemon.
    const connection = try connector.connect();

    // Run your greeter here.
    _ = connection;
}
```

## Connecting to ZGSLD

When ZGSLD launches your greeter, use `Connector.Zgsld` to open the connection to the daemon.

```zig
const std = @import("std");
const zgsld = @import("zgsld-greeter");

pub fn main(init: std.process.Init) !void {
    var connector = zgsld.Connector.Zgsld.init(.fromInit(&init));
    defer connector.deinit();

    // Use this connection in your greeter to exchange events with a daemon.
    const connection = try connector.connect();

    // Run your greeter here.
    _ = connection;
}
```

See [IPC Protocol](../ipc-protocol.md) for the events your greeter exchanges with ZGSLD.

### Embedding the daemon

Set `.embed_daemon = true` in the ZGSLD dependency options, then pass your greeter's entry point to `zgsld.dispatch` from `main`.
In embedded builds, `dispatch` decides whether the process runs as the daemon, a worker or the greeter.

```zig
const zgsld = b.dependency("zgsld", .{
    .target = target,
    .optimize = optimize,
    .embed_daemon = true,

    // Set to false to disable X11 session support.
    .x11 = true,
});
```

```zig
const std = @import("std");
const zgsld = @import("zgsld-greeter");

pub fn main(init: std.process.Init) !void {
    try zgsld.dispatch(init, .{ .greeter = greeterMain });
}

fn greeterMain(init: std.process.Init) !void {
    var connector = zgsld.Connector.Zgsld.init(.fromInit(&init));
    defer connector.deinit();

    // Use this connection in your greeter to exchange events with a daemon.
    const connection = try connector.connect();

    // Run your greeter here.
    _ = connection;
}
```

To change the embedded daemon's configuration, pass a `.daemon.run` callback to `zgsld.dispatch`.
The callback should supply `zgsld.embedded.Config` to `zgsld.embedded.run`:

```zig
pub fn main(init: std.process.Init) !void {
    try zgsld.dispatch(init, .{
        .greeter = greeterMain,
        .daemon = .{ .run = daemonMain },
    });
}

fn daemonMain(init: std.process.Init) !void {
    try zgsld.embedded.run(.fromInit(&init), .{
        .switch_vt = false,
    });
}
```

## Connecting to other daemons

To connect to a different daemon, use an `ipc.Connection` that implements the daemon's protocol.

Check `connection.capabilities` to see what the daemon supports.

See [Libraries and Daemons](../ecosystem.md#libraries-and-daemons) for libraries that provide connections to other daemons.
