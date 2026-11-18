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
        },
    },
});
```

Use `post_auth_steps` to add steps that run after authentication succeeds.
