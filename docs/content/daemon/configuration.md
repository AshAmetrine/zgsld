---
slug: /configuration
---

# Configuration

The default config file path is `/etc/zgsld/zgsld.ini`.
Set `command` in the `[greeter]` section to your greeter executable.

See [`res/zgsld.ini`](https://github.com/ashametrine/zgsld/blob/main/res/zgsld.ini) for the available sections and settings.

## Example

```ini
# VT handling mode for the greeter/session.
# valid values: current, unmanaged, or a VT number
vt = current

# Switch to the configured VT instead of waiting for it at startup.
switch_vt = true

[session]
# PAM service used for user authentication and session management
service_name = zgsld

# Leave empty to run session commands directly, with no wrapper.
# valid values: empty, source_profile, absolute path to a wrapper
wrapper = source_profile

# Optional command run as the session user after logout
logout_command =

[autologin]
# Autologin user
user =

# Session backend used for autologin.
# valid values: command, x11
session_type = command

# Session command with optional args
command =

# Delay before autologin starts.
# Any local input during the delay will spawn the greeter instead.
timeout_seconds = 0

[greeter]
# The user the greeter is run as
user = greeter

# PAM service for starting a greeter session
service_name = zgsld-greeter

# Session backend used to run the greeter.
# valid values: command, x11
session_type = command

# Greeter command with optional args
command = /usr/bin/zgsld-agetty-greeter

# Only when built with X11 support (enabled by default)
[x11]
# X server command with optional args
command = /bin/X

# Time to wait for the X server to become ready.
startup_timeout_seconds = 10

# VT used for X11 sessions.
# Leave empty to use the main vt setting.
# valid values: empty or a VT number
vt =
```

## Option Reference

### `vt`

Controls how zgsld manages the active TTY/VT for the greeter and session.

- Default: `current`
- Valid values: `current`, `unmanaged`, or a VT number such as `1`

Use `current` when zgsld is started with a current controlling TTY.

Use `unmanaged` when another launcher is already responsible for VT setup. In this mode, zgsld avoids managing the controlling TTY and respects environment such as `XDG_VTNR`.

Use a number to select a specific VT. See [`switch_vt`](#switch_vt) to choose
whether zgsld switches to it or waits for it at startup.

Example:

```ini
vt = current
```

### `switch_vt`

Controls whether zgsld switches the active virtual terminal.

- Default: `true`
- Valid values: `true`, `false`

When `false`, zgsld waits at startup for that VT to become active before starting the greeter or autologin.

if `vt` is set to `current` or `unmanaged`, this setting has no effect.

Example:

```ini
vt = 2
switch_vt = false
```

### `[session]`
#### `service_name`

Controls which PAM service is used for user authentication and session management.

- Default: `login`
- Valid values: PAM service name

Example:

```ini
[session]
service_name = login
```

#### `wrapper`

Selects the wrapper used to launch user sessions. A custom wrapper receives the session executable as its first argument, followed by its arguments.

- Default: `source_profile`
- Valid values: empty, `source_profile` or an absolute path to a wrapper

Example:
```ini
[session]
wrapper = /usr/local/bin/zgsld-session-wrapper
```

#### `logout_command`

Runs a shell command as the session user after their session process exits.

- Default: unset

Example:

```ini
[session]
logout_command = /usr/local/bin/session-cleanup
```

### `[autologin]`
#### `user`

Sets the account used for autologin. Leave it empty to disable autologin.

- Default: unset
- Valid values: username or empty

Example:

```ini
[autologin]
user = alice
```

#### `session_type`

Controls how the autologin session is launched.

- Default: `command`
- Valid values: `command`, or `x11` when built with X11 support

Example:

```ini
[autologin]
session_type = command
```

#### `command`

Sets the session command run for autologin. This should usually point to the user's session or session wrapper.

- Default: unset
- Valid values: command string with optional args

Example:

```ini
[autologin]
command = /usr/bin/sway
```

#### `timeout_seconds`

Sets how long zgsld waits before launching autologin. Any local input during the delay cancels autologin and starts the greeter instead.

- Default: `0`
- Valid values: non-negative integer

Example:

```ini
[autologin]
timeout_seconds = 5
```

### `[greeter]`
#### `user`

Sets the system account used to run the greeter process.

- Default: `greeter`
- Valid values: username

Example:

```ini
[greeter]
user = greeter
```

#### `service_name`

Controls which PAM service is used when opening the greeter session.
When unset, it defaults to the same `service_name` as in `[session]`.

- Default: unset
- Valid values: PAM service name

Example:

```ini
[greeter]
service_name =
```

#### `session_type`

Controls how the greeter session is launched.

- Default: `command`
- Valid values: `command`, or `x11` when built with X11 support

Example:

```ini
[greeter]
session_type = command
```

#### `command`

Sets the greeter command zgsld runs. This has to be set or zgsld has no greeter to display and will result in an error.

- Default: unset
- Valid values: command string with optional args

Example:

```ini
[greeter]
command = /usr/bin/zgsld-agetty-greeter
```

### `[x11]`

This section is only relevant if ZGSLD was built with X11 support, which is enabled by default.

#### `command`

Sets the X server command used for X11 sessions. Only applicable when zgsld is built with X11 support.

- Default: `/bin/X`
- Valid values: X server command with optional args

Example:

```ini
[x11]
command = /bin/X
```

#### `startup_timeout_seconds`

Sets how long ZGSLD waits for the X server to become ready.

- Default: `10`
- Valid values: an integer greater than 0

Example:

```ini
[x11]
startup_timeout_seconds = 10
```

#### `vt`

Sets the VT used to launch X11 sessions.

- Default: unset
- Valid values: empty or a VT number such as `7`

Example:

```ini
[x11]
vt = 7
```
