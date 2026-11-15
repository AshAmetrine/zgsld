const builtin = @import("builtin");

pub const Backend = switch (builtin.os.tag) {
    .linux, .freebsd => @import("Pam.zig"),
    else => @compileError("Unsupported native authentication platform"),
};
