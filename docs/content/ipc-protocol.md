# IPC Protocol

Inter-process communication (IPC) is used between the greeter and zgsld to
authenticate users and request a session to launch.

## Events

### Desktop sessions

The greeter can send `list_sessions` if the connection advertises the `desktop_sessions` capability.

#### ZGSLD Response

- `session_list_entry`

  ZGSLD sends one entry per listed session. Each entry contains a desktop ID, display name, session kind, and optional icon.

- `session_list_end`

  Marks the end of the list. An empty list consists of this event alone.

- `err`

  ZGSLD sends this event with code `internal_error` if it fails to load the session list.

### Autologin

The greeter can send `get_autologin` if the connection advertises the `autologin` capability.
It is the greeter's responsibility to wait for `timeout_seconds` before sending `start_autologin`.
Send `null` to use the configured session, or send a [session request](#session-request).
The greeter can send [`login_cancel`](#cancellation) to cancel the countdown.
Sending `start_auth` also cancels any pending autologin. ZGSLD offers autologin only once per boot.

#### ZGSLD Response

- `autologin`

  ZGSLD sends the `user` and `timeout_seconds` in response to `get_autologin`.
  If autologin is unavailable, ZGSLD sends an `autologin` event with a `null` payload.

- `session_accepted`

  ZGSLD accepts `start_autologin`. The greeter should exit as described under [Session Request](#session-request).

- `err`

  ZGSLD sends this event with code `invalid_request` if no autologin is pending or the session is invalid.
  If the session is invalid, the greeter can send another `start_autologin` request.

### Authentication

The greeter sends `start_auth` to start authentication for the supplied username.

#### ZGSLD Response

- `auth_message`

  A message from the authentication backend to display to the user.
  `is_error` does not mean authentication has failed.

- `auth_prompt`

  During authentication, the greeter will receive prompts from the authentication backend.
  The greeter should respond to each with an `auth_response` event.
  Use `echo` to determine whether to display the user's input as they type.

- `auth_result`

  When authentication has concluded, the result is passed through this event.
  On `success`, the greeter can proceed with requesting a session.
  On `rejected`, the greeter can start another authentication attempt with `start_auth`.

- `err`

  If an internal error occurs during authentication, ZGSLD can send an `err` event with code `internal_error`.
  The greeter can then start another authentication attempt with `start_auth`.

### Session Environment

After successful authentication, the greeter can optionally set environment variables through `set_session_env` before sending `start_session`.

### Session Request

After successful authentication, the greeter can send `start_session` with a desktop session ID (`desktop`) or a
session type and argument list (`custom`), depending on the connection's capabilities.

#### ZGSLD Response

- `session_accepted`

  Greeters should exit shortly after receiving this response after requesting a session. Once the greeter process has ended, the requested session will be started.

  If the requested session failed to start, the greeter will be launched again so the user can reauthenticate and start a different session.

- `err`

  ZGSLD can respond with an `err` event with the `invalid_request` code if an invalid session is received.

  This can happen because:
  - An X11 session was requested, when ZGSLD was not built with X11 support.
  - The session command is empty.
  - The command contains a NUL byte.

  If this event is received, the greeter can attempt to start a new session again with `start_session` or send `login_cancel` to abandon the attempt.

### Cancellation

The greeter can send `login_cancel` to cancel during an autologin countdown, during authentication, or before requesting a session.

#### ZGSLD Response

- `login_cancelled`

  ZGSLD sends this event once cancellation and cleanup have finished.
  The greeter should ignore other events while waiting for this response,
  then start a new attempt with `start_auth`.

  After `session_accepted`, the greeter should exit instead of cancelling.
