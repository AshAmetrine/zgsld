const std = @import("std");

pub const Argv = [*:null]const ?[*:0]const u8;

pub fn makeArgv(
    arena: std.mem.Allocator,
    prefix: []const ?[*:0]const u8,
    args: []const []const u8,
    suffix: []const ?[*:0]const u8,
) !Argv {
    const result = try arena.allocSentinel(
        ?[*:0]const u8,
        prefix.len + args.len + suffix.len,
        null,
    );
    @memcpy(result[0..prefix.len], prefix);
    for (args, result[prefix.len..][0..args.len]) |arg, *ptr| {
        ptr.* = try arena.dupeSentinel(u8, arg, 0);
    }
    @memcpy(result[prefix.len + args.len ..], suffix);
    return result.ptr;
}

pub fn run(argv: Argv, block: std.process.Environ.PosixBlock) noreturn {
    const executable = std.mem.span(argv[0].?);
    if (std.mem.findScalar(u8, executable, '/') != null) {
        _ = std.c.execve(executable.ptr, argv, block.slice.ptr);
        std.c._exit(1);
    }
    const environ: std.process.Environ = .{ .block = block };
    const path = environ.getPosix("PATH") orelse "/usr/bin:/bin:/usr/local/bin";
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        const candidate = if (dir.len == 0)
            executable
        else
            std.mem.printSentinel(&buffer, "{s}/{s}", .{ dir, executable }, 0) catch continue;
        const rc = std.c.execve(candidate.ptr, argv, block.slice.ptr);
        switch (std.c.errno(rc)) {
            .NOENT, .NOTDIR, .ACCES, .NAMETOOLONG => {},
            else => break,
        }
    }
    std.c._exit(1);
}
