---
slug: /
---

# ZGSLD

ZGSLD (Zig Greeter and Session Launcher Daemon) provides a daemon for launching greeters and user sessions, alongside a Zig library.

The library includes modules for building greeters and custom daemons. Greeters can connect to an external daemon or embed the ZGSLD daemon in the same executable.

## Features

- Greeters with an optional embedded ZGSLD daemon.
- Custom greeter connections, daemon endpoints, and IPC codecs.
- Greeter previews with mock authentication.
- Autologin with an optional interruptible delay.
- X11 session support.

## Running the daemon

- [Installation](daemon/installation.md)
- [Greeters](ecosystem.md#greeters)
- [Configuration](daemon/configuration.md)

## Using the library

- [Building a greeter](library/greeter.md)
- [Building a daemon](library/daemon.md)
- [Previews](library/previews.md)
- [Writing an endpoint](library/endpoints.md)
- [Custom IPC codecs](library/ipc.md)
- [API reference](pathname:///zgsld/zig/)

## IPC protocol

See [IPC protocol](ipc-protocol.md) for the events exchanged between ZGSLD and its greeters.

## Ecosystem

See [Ecosystem](ecosystem.md) for greeters, daemons, and libraries built with ZGSLD.
