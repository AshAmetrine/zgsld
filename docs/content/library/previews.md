# Previews

The default preview (`.password_auth`) prompts for a password and accepts any response.

To simulate a required password change, set `.preview = .password_change` in the preview options.

## Custom scenario

Set `authenticate_steps` to define prompts and expected responses. The following example accepts `demo` as the password.

```zig
var connector = zgsld.Connector.Preview.init(.fromInit(&init), .{
    .preview = .{
        .authenticate_steps = &.{
            .challenge("Password: ", .expect("demo"), .{}),
            .delay(1000),
        },
    },
});
```

Use `post_auth_steps` to add steps that run after authentication succeeds.

## Desktop sessions

Pass a session list to preview desktop session selection and launch.

```zig
const sessions: []const zgsld.ipc.DesktopSession = &.{
    .{ .id = "demo", .name = "Demo Desktop", .kind = .wayland, .icon = "computer" },
};
var connector = zgsld.Connector.Preview.init(.fromInit(&init), .{
    .capabilities = .{ .desktop_sessions = true },
    .desktop_sessions = sessions,
});
```

Preview returns the configured list in response to `list_sessions` and sends `session_accepted` when the greeter requests a launch by an ID in that list.

## Autologin

Set `autologin` to preview the greeter's countdown and session selection.

```zig
var connector = zgsld.Connector.Preview.init(.fromInit(&init), .{
    .autologin = .{
        .user = "demo",
        .timeout_seconds = 5,
        .session = .{ .custom = .{ .session_type = .command, .argv = &.{"/bin/true"} } },
    },
});
```

Preview acknowledges the session request without launching it. Set
`autologin.result` to `.rejected` to test fallback to manual login.
