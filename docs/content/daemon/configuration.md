---
slug: /configuration
---

# Configuration

The default config file path is `/etc/zgsld/zgsld.toml`.
Set `command` in the `[greeter]` section to an array containing your greeter executable and its arguments.

See [`res/zgsld.toml`](https://github.com/ashametrine/zgsld/blob/main/res/zgsld.toml) for the available sections and settings.

## Example

```toml
# VT handling mode for the greeter/session.
# Valid values are "current", "unmanaged", or { number = 1 }.
vt = "current"

# Switch to the configured VT instead of waiting for it at startup.
switch_vt = true

[session]
# PAM service used for user authentication and session management
service_name = "zgsld"

# Use "none" to run the session command directly.
wrapper = "source_profile"

# Optional command run as the session user after logout
# logout_command = "/usr/local/bin/session-cleanup"

[autologin]
# Autologin user
# user = "alice"

# Desktop ID without the .desktop suffix
# session = { desktop = "sway" }
# Or run a custom command
# session = { custom = { session_type = "command", argv = ["/usr/bin/sway"] } }

# Where the autologin countdown runs.
# Valid values are "daemon" and "greeter".
mode = "daemon"

# Delay before autologin starts.
# In daemon mode, any local input during the delay starts the greeter instead.
timeout_seconds = 0

[greeter]
# The user the greeter is run as
user = "greeter"

# PAM service for starting a greeter session
service_name = "zgsld-greeter"

# Session backend used to run the greeter.
# valid values: command, x11
session_type = "command"

# Greeter command with optional arguments
command = ["/usr/bin/zgsld-agetty-greeter"]

# Optional wrapper executable and arguments
# wrapper = ["/usr/local/bin/greeter-wrapper"]

# Uncomment these settings only when built with X11 support.
# [x11]
# command = ["/bin/X"]

# Time to wait for the X server to become ready.
# startup_timeout_seconds = 10

# VT used for X11 sessions.
# Omit to use the main vt setting.
# vt = 7
```

## Option Reference

### `vt`

Controls how zgsld manages the active TTY/VT for the greeter and session.

- Default: `current`
- Valid values: `"current"`, `"unmanaged"`, or `{ number = 1 }`

Use `current` when zgsld is started with a current controlling TTY.

Use `unmanaged` when another launcher is already responsible for VT setup. In this mode, zgsld avoids managing the controlling TTY and respects environment such as `XDG_VTNR`.

Use a number to select a specific VT. See [`switch_vt`](#switch_vt) to choose
whether zgsld switches to it or waits for it at startup.

Example:

```toml
vt = "current"
```

### `switch_vt`

Controls whether zgsld switches the active virtual terminal.

- Default: `true`
- Valid values: `true`, `false`

When `false`, zgsld waits at startup for that VT to become active before starting the greeter or autologin.

if `vt` is set to `current` or `unmanaged`, this setting has no effect.

Example:

```toml
vt = { number = 2 }
switch_vt = false
```

### `[session]`
#### `session_dirs`

ZGSLD searches `session_dirs` in order. The first directory containing the requested desktop file determines the session type from its `kind` (`wayland`, `x11`, or `tty`). Builds without X11 support skip `x11` entries.

```toml
[session]
session_dirs = [
  { path = "/usr/share/wayland-sessions", kind = "wayland" },
  { path = "/usr/share/xsessions", kind = "x11" },

  # Example TTY session directory
  # { path = "/etc/zgsld/tty-sessions", kind = "tty" },
]
```

#### `service_name`

Controls which PAM service is used for user authentication and session management.

- Default: `login`
- Valid values: PAM service name

Example:

```toml
[session]
service_name = "login"
```

#### `wrapper`

Selects the wrapper used to launch user sessions. A custom wrapper receives the session executable as its first argument, followed by its arguments.

- Default: `source_profile`
- Valid values: `"source_profile"`, `"none"`, or a table containing an absolute `path`

Example:
```toml
[session]
wrapper = { path = "/usr/local/bin/zgsld-session-wrapper" }
```

#### `logout_command`

Runs a shell command as the session user after their session process exits.

- Default: unset

Example:

```toml
[session]
logout_command = "/usr/local/bin/session-cleanup"
```

### `[autologin]`
#### `mode`

Controls where the autologin countdown runs.

- Default: `daemon`
- Valid values: `daemon`, `greeter`

In `daemon` mode, ZGSLD starts the session directly. With a positive timeout, it shows an interruptible countdown on the terminal first.

In `greeter` mode, a supporting greeter displays the countdown and requests
authentication for the configured account. After authentication, it can use
the configured session or select another one. A zero timeout still launches
the greeter, which can request autologin as soon as it's ready.

Example:

```toml
[autologin]
mode = "greeter"
```

#### `user`

Sets the account used for autologin. Omit it to disable autologin.

- Default: unset
- Valid values: username

Example:

```toml
[autologin]
user = "alice"
```

#### `session`

Selects the autologin session. Use `desktop` with an ID from `session_dirs`,
without the `.desktop` suffix. The directory determines the session type.
If ZGSLD cannot resolve the ID, it starts the greeter.

```toml
[autologin]
user = "alice"
session = { desktop = "sway" }
```

Use `custom` to supply a session type and an argument array. The session type
is `command` or, in builds with X11 support, `x11`. Put the executable first
in `argv` and each argument in its own string.

```toml
[autologin]
user = "alice"
session = { custom = { session_type = "x11", argv = ["/usr/bin/startxfce4"] } }
```

#### `service_name`

Selects the PAM service for autologin.

- Default: `zgsld-autologin`
- Valid values: PAM service name

#### `authenticate`

Controls whether to run `pam_authenticate` for autologin. If the PAM service
requires user input, autologin fails. The greeter can then offer manual login.

- Default: `true`
- Valid values: `true`, `false`

#### `timeout_seconds`

Sets the delay before launching autologin. In `daemon` mode, any local input
during the delay cancels autologin and starts the greeter instead. In `greeter`
mode, the greeter handles the countdown and cancellation.

- Default: `0`
- Valid values: integers from `0` to `65535`

Example:

```toml
[autologin]
timeout_seconds = 5
```

### `[greeter]`
#### `user`

Sets the system account used to run the greeter process.

- Default: `greeter`
- Valid values: username

Example:

```toml
[greeter]
user = "greeter"
```

#### `service_name`

Controls which PAM service is used when opening the greeter session.
When unset, it defaults to the same `service_name` as in `[session]`.

- Default: unset
- Valid values: PAM service name

Example:

```toml
[greeter]
# service_name = "zgsld-greeter"
```

#### `session_type`

Controls how the greeter session is launched.

- Default: `command`
- Valid values: `command`, or `x11` when built with X11 support

Example:

```toml
[greeter]
session_type = "command"
```

#### `command`

Sets the greeter executable and its arguments. An embedded daemon relaunches its own executable with its original arguments.

- Default: unset
- Valid values: a nonempty array of strings

Example:

```toml
[greeter]
command = ["/usr/bin/zgsld-agetty-greeter"]
```

#### `wrapper`

The greeter executable and its arguments are appended to this array.
An empty array launches the greeter directly.

Example:

```toml
[greeter]
wrapper = ["/usr/bin/zgsld-greeter-wrapper"]
```

### `[x11]`

This section is only relevant if ZGSLD was built with X11 support, which is enabled by default.

#### `command`

Sets the X server executable and its arguments. ZGSLD appends the flags it
needs for the display, authentication, and VT.

- Default: `["/bin/X"]`
- Valid values: a nonempty array of strings

Example:

```toml
[x11]
command = ["/bin/X"]
```

#### `startup_timeout_seconds`

Sets how long ZGSLD waits for the X server to become ready.

- Default: `10`
- Valid values: integers from `1` to `65535`

Example:

```toml
[x11]
startup_timeout_seconds = 10
```

#### `vt`

Sets the VT used to launch X11 sessions.

- Default: unset
- Valid values: a VT number such as `7`

Example:

```toml
[x11]
vt = 7
```
