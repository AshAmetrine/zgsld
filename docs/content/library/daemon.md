# Building a daemon

See the [generated Zig docs](pathname:///zgsld/zig/) for the full API reference and [Libraries and Daemons](../ecosystem.md#libraries-and-daemons) for complete implementations.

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
    .x11 = true, // Enable X11 support.
});
```

Add the daemon module as an import:

```zig
exe.root_module.addImport("zgsld", zgsld.module("daemon"));
```

## Getting Started

Pass your daemon's entry point to `zgsld.dispatch` from `main`.
`dispatch` determines whether the current process should run as the daemon or as a worker.

```zig
const std = @import("std");
const zgsld = @import("zgsld");

pub fn main(init: std.process.Init) !void {
    try zgsld.dispatch(init, .{ .daemon = daemonMain });
}

fn daemonMain(init: std.process.Init) !void {
    try zgsld.run(.fromInit(&init), .{
        .config = .{
            .greeter = .{ .command = "path/to/greeter" },
        },
    });
}
```

See [Configuration](../daemon/configuration.md) for the settings accepted by `.config`.

## Endpoints

An endpoint provides the connection between the daemon and the greeter.
It can also specify environment variables the daemon should set and file descriptors the greeter should inherit at startup.

`zgsld.run` uses `Endpoint.Zgsld` by default. Set `.endpoint` to use a different endpoint.

See [Writing an endpoint](endpoints.md) to create your own.

### Custom IPC codecs

An endpoint may use its own codec or let you supply one. `Endpoint.Zgsld` uses CBOR by default and accepts a custom codec through the `.codec` option.

```zig
var endpoint = zgsld.Endpoint.Zgsld.init(.{
    .codec = &codec.interface,
});
defer endpoint.deinit(init.io);

try zgsld.run(.fromInit(&init), .{
    .config = config,
    .endpoint = &endpoint.interface,
});
```

See [Custom IPC codecs](ipc.md) for details on writing a custom codec.

## Custom authentication

To use a custom authentication backend, pass a worker callback to `zgsld.dispatch`.
Initialise the backend in the worker callback, then call `worker.run`.
If you set `.native_auth = false` in the dependency options, you must supply a backend.

In this example, `AuthBackend` is your authentication backend and its `auth()` method returns `*zgsld.Auth`.

```zig
pub fn main(init: std.process.Init) !void {
    try zgsld.dispatch(init, .{
        .daemon = daemonMain,
        .worker = runWorker,
    });
}

fn runWorker(init: std.process.Init, worker: zgsld.Worker) !void {
    var backend = try AuthBackend.init(init.gpa);
    defer backend.deinit();

    try worker.run(.{ .auth = backend.auth() });
}
```

For an embedded daemon, set `.daemon.worker` in the greeter's dispatch options.
