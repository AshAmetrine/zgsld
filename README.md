# ZGSLD

ZGSLD (Zig Greeter and Session Launcher Daemon) is a display manager daemon that runs a configured greeter and starts the requested user session.

The library includes modules for building greeters and custom daemons. Greeters can connect to an external daemon or embed the ZGSLD daemon in the same executable.

## Features

- Greeters with an optional embedded ZGSLD daemon.
- Custom greeter connections, daemon endpoints, and IPC codecs.
- Greeter previews with mock authentication.
- Autologin with an optional interruptible delay.
- X11 session support.

## Running the daemon

Choose a [greeter](docs/content/ecosystem.md#greeters) to run with ZGSLD.

### Dependencies

- libc
- pam
- scdoc (optional: man pages)

### Installation

#### Nix Flake

Add `zgsld` as a flake input:

```nix
{
  inputs.zgsld.url = "github:ashametrine/zgsld";
}
```

For NixOS, import the module and enable the service:

```nix
{
  outputs = { nixpkgs, zgsld, ... }: {
    nixosConfigurations.my-host = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        zgsld.nixosModules.default
        {
          services.zgsld = {
            enable = true;
            vt = 1;
            greeter = {
              command = [ "/path/to/your-greeter" ];
              sessionType = "command"; # or "x11"
            };
          };
        }
      ];
    };
  };
}
```

#### From Source

Building from source requires Zig 0.17.0.

**Build and install the `zgsld` executable:**

```sh
zig build --release=safe

sudo install -m 755 zig-out/bin/zgsld /usr/local/bin/zgsld
```

Example config, PAM, and service files are available in `res/`.

**Create the greeter user:**

```sh
# Linux
sudo useradd -M greeter

# FreeBSD
sudo pw useradd greeter -d /nonexistent -s /usr/sbin/nologin
```

**Copy the config and PAM files:**

```sh
sudo mkdir -p /etc/zgsld /etc/pam.d
sudo cp res/zgsld.toml /etc/zgsld/zgsld.toml
sudo cp res/pam.d/zgsld /etc/pam.d/zgsld
sudo cp res/pam.d/zgsld-greeter /etc/pam.d/zgsld-greeter
```

**If you enable autologin, install its PAM policy:**

```sh
sudo cp res/pam.d/zgsld-autologin /etc/pam.d/zgsld-autologin
```

Then **install the appropriate service file for your init system** from `res/services/`.

### Configuration

The default config file path is `/etc/zgsld/zgsld.toml`.
Set `command` in the `[greeter]` section to an array containing your greeter executable and its arguments.

See [`res/zgsld.toml`](res/zgsld.toml) for the available sections and settings.

## Using the library

### Adding the dependency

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

### Modules

Choose the module for your project.

#### Greeter

See [Building a greeter](docs/content/library/greeter.md) for setup and examples.

```zig
exe.root_module.addImport("zgsld-greeter", zgsld.module("greeter"));
```

#### Daemon

See [Building a daemon](docs/content/library/daemon.md) for setup and [Writing an endpoint](docs/content/library/endpoints.md) for custom endpoints.

```zig
exe.root_module.addImport("zgsld", zgsld.module("daemon"));
```

#### IPC

Use this module to implement a custom IPC connection or [codec](docs/content/library/ipc.md).

```zig
exe.root_module.addImport("zgsld-ipc", zgsld.module("ipc"));
```

### Build options

| Option         | Default | Modules         | Description                                       |
|----------------|---------|-----------------|---------------------------------------------------|
| `embed_daemon` | `false` | Greeter         | Embed the ZGSLD daemon in the greeter executable. |
| `native_auth`  | `true`  | Daemon, Greeter | Enable the default authentication backend         |
| `x11`          | `true`  | Daemon, Greeter | Enable X11 session support.                       |

For greeters, `x11` and `native_auth` only apply when `embed_daemon = true`.

Set `embed_daemon = true` and call `zgsld.dispatch` from `main` to embed the daemon.
