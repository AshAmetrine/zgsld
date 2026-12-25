# Custom IPC codecs

This library supports replacing the default IPC codec by implementing `readEvent` and `writeEvent`, which convert between bytes and `ipc.Event`.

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

The greeter and daemon modules both export `ipc`. Use `greeter` for connectors and `daemon` for endpoints.

```zig
exe.root_module.addImport("zgsld-greeter", zgsld.module("greeter"));
```

## Example

In the following example, `readEvent` and `writeEvent` delegate to the built-in CBOR codec. For a custom codec, replace them with your own decoding/encoding implementations.

`readEvent` receives a reader and writer for the same connection, allowing codecs to send protocol replies while decoding events.
If `readEvent` writes a reply, flush the writer before reading more input.

Returned event data remains valid until the next read or close.

```zig
const std = @import("std");
const ipc = @import("zgsld-greeter").ipc;

pub var interface: ipc.Codec = .{
    .vtable = &.{
        .readEvent = readEvent,
        .writeEvent = writeEvent,
    },
};

fn readEvent(
    _: *ipc.Codec,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
) !ipc.Event {
    return ipc.cbor.interface.readEvent(reader, writer, allocator);
}

fn writeEvent(
    _: *ipc.Codec,
    writer: *std.Io.Writer,
    event: *const ipc.Event,
) !void {
    try ipc.cbor.interface.writeEvent(writer, event);
}
```
