const std = @import("std");
const build_zon = @import("build.zig.zon");

pub fn build(b: *std.Build) !void {
    const sem_ver = try std.SemanticVersion.parse(build_zon.version);
    const version_str = try getVersionStr(b, "zgsld", sem_ver);

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const embed_daemon = b.option(
        bool,
        "embed_daemon",
        "Embed the daemon in the greeter executable",
    ) orelse false;
    const native_auth = b.option(
        bool,
        "native_auth",
        "Enable the default OS authentication backend",
    ) orelse true;
    if (b.isRoot() and embed_daemon) {
        std.log.warn(
            "zgsld: -Dembed_daemon only affects the greeter module",
            .{},
        );
    }

    const service_name = b.option([]const u8, "service-name", "Set PAM service name") orelse "login";
    const greeter_user = b.option([]const u8, "greeter-user", "User that runs the greeter") orelse "greeter";
    const greeter_service_name = b.option([]const u8, "greeter_service_name", "PAM service used to open a greeter session");

    const x11_support = b.option(bool, "x11", "Enable X11 session support") orelse true;
    const x11_cmd: []const []const u8 = b.option(
        []const []const u8,
        "x11_cmd",
        "X server executable and arguments (default: /bin/X)",
    ) orelse &.{"/bin/X"};

    const build_options = b.addOptions();
    build_options.addOption(bool, "embed_daemon", embed_daemon);
    build_options.addOption(bool, "native_auth", native_auth);
    build_options.addOption([]const u8, "version", version_str);
    build_options.addOption(
        [:0]const u8,
        "service_name",
        try b.allocator.dupeSentinel(u8, service_name, 0),
    );
    build_options.addOption(
        [:0]const u8,
        "greeter_user",
        try b.allocator.dupeSentinel(u8, greeter_user, 0),
    );
    build_options.addOption(
        ?[:0]const u8,
        "greeter_service_name",
        if (greeter_service_name) |name| try b.allocator.dupeSentinel(u8, name, 0) else null,
    );
    build_options.addOption(bool, "x11_support", x11_support);
    build_options.addOption([]const []const u8, "x11_cmd", x11_cmd);
    const build_options_mod = build_options.createModule();

    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("src/common/c.h"),
        .target = target,
        .optimize = optimize,
    });

    const zbor = b.dependency("zbor", .{
        .target = target,
        .optimize = optimize,
    }).module("zbor");
    const auth = b.createModule(.{
        .root_source_file = b.path("src/Auth.zig"),
        .target = target,
        .optimize = optimize,
    });
    const ipc_mod = b.addModule("ipc", .{
        .root_source_file = b.path("src/ipc.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zbor", .module = zbor },
            .{ .name = "auth", .module = auth },
        },
    });
    const login = b.createModule(.{
        .root_source_file = b.path("src/Login.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "ipc", .module = ipc_mod },
            .{ .name = "auth", .module = auth },
        },
    });
    const common = b.createModule(.{
        .root_source_file = b.path("src/common.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "ipc", .module = ipc_mod },
            .{ .name = "c", .module = translate_c.createModule() },
            .{ .name = "auth", .module = auth },
        },
    });
    const daemon_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/daemon.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "ipc", .module = ipc_mod },
            .{ .name = "auth", .module = auth },
            .{ .name = "login", .module = login },
            .{ .name = "common", .module = common },
            .{ .name = "zbor", .module = zbor },
        },
    };
    const daemon = b.addModule("daemon", daemon_options);
    const goose = b.dependency("goose", .{
        .target = target,
        .optimize = optimize,
    });
    const greeter_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/greeter.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "ipc", .module = ipc_mod },
            .{ .name = "common", .module = common },
            .{ .name = "goose", .module = goose.module("goose") },
            .{ .name = "auth", .module = auth },
            .{ .name = "login", .module = login },
        },
    };
    const greeter = b.addModule("greeter", greeter_options);
    if (embed_daemon) {
        greeter.addImport("daemon", daemon);
    }

    const docs_daemon = b.createModule(daemon_options);
    if (native_auth) {
        switch (target.result.os.tag) {
            .linux, .freebsd => {
                const pam = b.dependency("zig_pam", .{
                    .target = target,
                    .optimize = optimize,
                }).module("pam");
                daemon.addImport("pam", pam);
            },
            else => {},
        }
    }
    const docs_greeter = b.createModule(greeter_options);
    docs_greeter.addImport("daemon", docs_daemon);
    const docs_mod = b.createModule(.{
        .root_source_file = b.path("src/zgsld.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "greeter", .module = docs_greeter },
            .{ .name = "daemon", .module = docs_daemon },
            .{ .name = "ipc", .module = ipc_mod },
        },
    });

    const test_step = b.step("test", "Run all tests.");
    const greeter_tests = b.addTest(.{ .name = "greeter", .root_module = greeter });
    const common_tests = b.addTest(.{ .name = "common", .root_module = common });
    const ipc_tests = b.addTest(.{ .name = "ipc", .root_module = ipc_mod });
    const daemon_tests = b.addTest(.{ .name = "daemon", .root_module = daemon });
    const login_tests = b.addTest(.{ .name = "login", .root_module = login });
    test_step.dependOn(&b.addRunArtifact(greeter_tests).step);
    test_step.dependOn(&b.addRunArtifact(common_tests).step);
    test_step.dependOn(&b.addRunArtifact(ipc_tests).step);
    test_step.dependOn(&b.addRunArtifact(daemon_tests).step);
    test_step.dependOn(&b.addRunArtifact(login_tests).step);

    const docs_obj = b.addObject(.{
        .name = "zgsld",
        .root_module = docs_mod,
    });
    const docs_install = b.addInstallDirectory(.{
        .source_dir = docs_obj.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate documentation");
    docs_step.dependOn(&docs_install.step);
    const fmt_step = b.step("fmt", "Format source files");
    const fmt_cmd = b.addFmt(.{ .paths = b.pathList(&.{ "build.zig", "build.zig.zon", "src" }) });
    fmt_step.dependOn(&fmt_cmd.step);

    // ZGSLD CLI
    if (!b.isRoot()) return;

    const man_pages = b.option(
        enum { auto, enabled, disabled },
        "man-pages",
        "Generate and install the man page (default: auto)",
    ) orelse .auto;

    const clap = try b.dependencyLazy("clap", .{ .target = target, .optimize = optimize });
    const toml = try b.dependencyLazy("toml", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "zgsld",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = build_options_mod },
                .{ .name = "clap", .module = clap.module("clap") },
                .{ .name = "toml", .module = toml.module("toml") },
                .{ .name = "daemon", .module = daemon },
            },
            .link_libc = true,
        }),
    });

    if (man_pages != .disabled) {
        if (b.findProgram(.{ .names = &.{"scdoc"} })) |program| {
            const scdoc = b.addSystemCommand(&.{program});
            scdoc.setStdIn(.{ .lazy_path = b.path("man/zgsld.8.scd") });
            const man = b.addInstallFile(
                scdoc.captureStdOut(.{ .basename = "zgsld.8" }),
                "share/man/man8/zgsld.8",
            );
            b.getInstallStep().dependOn(&man.step);
        } else if (man_pages == .enabled) {
            const fail = b.addFail("scdoc is required when -Dman-pages=enabled");
            b.getInstallStep().dependOn(&fail.step);
        }
    }

    b.installArtifact(exe);
}

fn getVersionStr(b: *std.Build, name: []const u8, version: std.SemanticVersion) ![]const u8 {
    const version_str = b.fmt("{d}.{d}.{d}", .{ version.major, version.minor, version.patch });
    const git_describe_raw = switch (b.runFallible(&[_][]const u8{
        "git",
        "-C",
        b.root.root_dir.path orelse ".",
        "describe",
        "--match",
        "*.*.*",
        "--tags",
    }, .{ .stderr_behavior = .ignore })) {
        .success => |stdout| stdout,
        else => return version_str,
    };
    var git_describe = std.mem.trim(u8, git_describe_raw, " \n\r");
    git_describe = std.mem.trimStart(u8, git_describe, "v");

    switch (std.mem.count(u8, git_describe, "-")) {
        0 => {
            if (!std.mem.eql(u8, version_str, git_describe)) {
                std.debug.print("{s} version '{s}' does not match git tag: '{s}'\n", .{ name, version_str, git_describe });
                std.process.exit(1);
            }
            return version_str;
        },
        2 => {
            // Untagged development build (e.g. 0.10.0-dev.2025+ecf0050a9).
            var it = std.mem.splitScalar(u8, git_describe, '-');
            const tagged_ancestor = it.first();
            const commit_height = it.next().?;
            const commit_id = it.next().?;

            const ancestor_ver = try std.SemanticVersion.parse(tagged_ancestor);
            if (version.order(ancestor_ver) != .gt) {
                std.debug.print("{s} version '{f}' must be greater than tagged ancestor '{f}'\n", .{ name, version, ancestor_ver });
                std.process.exit(1);
            }

            // Check that the commit hash is prefixed with a 'g' (a Git convention).
            const commit_hash = std.mem.cutPrefix(u8, commit_id, "g") orelse {
                std.debug.print("Unexpected `git describe` output: {s}\n", .{git_describe});
                return version_str;
            };

            // The version is reformatted in accordance with the https://semver.org specification.
            return b.fmt("{s}-dev.{s}+{s}", .{ version_str, commit_height, commit_hash });
        },
        else => {
            std.debug.print("Unexpected `git describe` output: {s}\n", .{git_describe});
            return version_str;
        },
    }
}
