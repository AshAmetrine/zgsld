const std = @import("std");
const Entry = @import("Entry.zig");

const EntryField = enum { name, exec, comment, icon, desktop_names, try_exec, no_display, hidden };
const fields = std.StaticStringMap(EntryField).initComptime(.{
    .{ "Name", .name },
    .{ "Exec", .exec },
    .{ "Comment", .comment },
    .{ "Icon", .icon },
    .{ "DesktopNames", .desktop_names },
    .{ "TryExec", .try_exec },
    .{ "NoDisplay", .no_display },
    .{ "Hidden", .hidden },
});

pub fn parseFile(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) !Entry {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024));
    defer gpa.free(text);
    var reader = std.Io.Reader.fixed(text);
    return parse(arena, &reader, path);
}

fn parse(allocator: std.mem.Allocator, reader: *std.Io.Reader, path: []const u8) !Entry {
    var entry: Entry = .{ .name = "", .argv = &.{} };
    errdefer entry.deinit(allocator);
    var exec: []const u8 = "";
    defer allocator.free(exec);

    var in_entry: bool = false;
    while (try reader.takeDelimiter('\n')) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;

        if (line[0] == '[') {
            if (line[line.len - 1] != ']') return error.InvalidHeader;
            in_entry = std.mem.eql(u8, "[Desktop Entry]", line);
            continue;
        }

        if (!in_entry) continue;
        const raw_key, const raw_value = std.mem.cutScalar(u8, line, '=') orelse
            return error.InvalidProperty;

        const key = std.mem.trimEnd(u8, raw_key, " \t");
        const value = std.mem.trimStart(u8, raw_value, " \t");

        const field = fields.get(key) orelse continue;
        switch (field) {
            inline .name, .comment, .icon => |tag| {
                const buf = try parseValue(allocator, value);
                // Overwrite value if duplicate key is found.
                const dest = &@field(entry, @tagName(tag));
                const old: ?[]const u8 = dest.*;
                if (old) |v| allocator.free(v);
                dest.* = buf;
            },
            .exec => {
                const buf = try parseValue(allocator, value);
                allocator.free(exec);
                exec = buf;
            },
            .desktop_names => {
                const names = try parseDesktopNames(allocator, value);
                if (entry.desktop_names) |old| allocator.free(old.value);
                entry.desktop_names = names;
            },
            .try_exec => {
                const executable: ?[]const u8 = parseValue(allocator, value) catch |err|
                    switch (err) {
                        error.InvalidEscape => null,
                        error.OutOfMemory => return err,
                    };
                if (entry.try_exec) |old| allocator.free(old);
                entry.try_exec = executable;
            },
            .no_display => entry.no_display = std.mem.eql(u8, value, "true"),
            .hidden => entry.hidden = std.mem.eql(u8, value, "true"),
        }
    }

    if (entry.name.len == 0) return error.MissingName;
    entry.argv = try parseExec(allocator, exec, &entry, path);
    return entry;
}

fn parseValue(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    const len = value.len - try countEscapes(value);
    const buf = try allocator.alloc(u8, len);
    errdefer allocator.free(buf);

    var i: usize = 0;
    for (buf) |*byte| {
        if (value[i] == '\\') {
            byte.* = try parseEscape(value[i + 1]);
            i += 2;
        } else {
            byte.* = value[i];
            i += 1;
        }
    }
    std.debug.assert(i == value.len);
    return buf;
}

fn parseExec(
    allocator: std.mem.Allocator,
    exec: []const u8,
    entry: *const Entry,
    path: []const u8,
) ![]const []const u8 {
    const separators = " \t";
    var rest = std.mem.trimStart(u8, exec, separators);
    if (rest.len == 0) return error.MissingExec;

    var argv: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (argv.items) |arg| allocator.free(arg);
        argv.deinit(allocator);
    }
    var arg: std.ArrayList(u8) = .empty;
    defer arg.deinit(allocator);
    var has_file_code = false;

    while (rest.len != 0) : (rest = std.mem.trimStart(u8, rest, separators)) {
        arg.clearRetainingCapacity();
        const executable = argv.items.len == 0;
        if (std.mem.cutPrefix(u8, rest, "\"")) |quoted| {
            rest = try parseQuotedArg(allocator, quoted, &arg);
            if (rest.len != 0 and std.mem.findScalar(u8, separators, rest[0]) == null)
                return error.InvalidExec;
        } else {
            const end = std.mem.findAny(u8, rest, separators) orelse rest.len;
            const token = rest[0..end];
            rest = rest[end..];
            if (std.mem.eql(u8, token, "%i")) {
                if (executable) return error.InvalidExec;
                const icon = entry.icon orelse continue;
                if (icon.len == 0) continue;
                try appendExecArg(allocator, &argv, "--icon");
                try appendExecArg(allocator, &argv, icon);
                continue;
            }
            try expandExecArg(allocator, token, entry.name, path, &has_file_code, &arg);
            if (!executable and arg.items.len == 0) continue;
        }
        if (executable and (arg.items.len == 0 or std.mem.findScalar(u8, arg.items, '=') != null))
            return error.InvalidExec;
        try appendExecArg(allocator, &argv, arg.items);
    }
    return argv.toOwnedSlice(allocator);
}

fn appendExecArg(
    allocator: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    arg: []const u8,
) !void {
    if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidExec;
    try argv.ensureUnusedCapacity(allocator, 1);
    argv.appendAssumeCapacity(try allocator.dupe(u8, arg));
}

fn parseQuotedArg(
    allocator: std.mem.Allocator,
    input: []const u8,
    arg: *std.ArrayList(u8),
) ![]const u8 {
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const byte = switch (input[i]) {
            '"' => return input[i + 1 ..],
            '\\' => escaped: {
                i += 1;
                if (i == input.len or std.mem.findScalar(u8, "\"`$\\", input[i]) == null)
                    return error.InvalidExec;
                break :escaped input[i];
            },
            '%' => literal: {
                i += 1;
                if (i == input.len or input[i] != '%') return error.InvalidFieldCode;
                break :literal '%';
            },
            '$', '`' => return error.InvalidExec,
            else => |byte| byte,
        };
        try arg.append(allocator, byte);
    }
    return error.InvalidExec;
}

fn expandExecArg(
    allocator: std.mem.Allocator,
    token: []const u8,
    name: []const u8,
    path: []const u8,
    has_file_code: *bool,
    arg: *std.ArrayList(u8),
) !void {
    const reserved = "\r\n\"'\\><~|&;$*?#()`";
    var rest = token;
    while (std.mem.findAny(u8, rest, reserved ++ "%")) |index| {
        if (rest[index] != '%') return error.InvalidExec;
        try arg.appendSlice(allocator, rest[0..index]);
        rest = rest[index + 1 ..];
        if (rest.len == 0) return error.InvalidFieldCode;
        switch (rest[0]) {
            '%' => try arg.append(allocator, '%'),
            'c' => try arg.appendSlice(allocator, name),
            'k' => try arg.appendSlice(allocator, path),
            'f', 'F', 'u', 'U' => |code| {
                if (has_file_code.*) return error.InvalidFieldCode;
                if ((code == 'F' or code == 'U') and token.len != 2)
                    return error.InvalidFieldCode;
                has_file_code.* = true;
            },
            'd', 'D', 'n', 'N', 'v', 'm' => {},
            else => return error.InvalidFieldCode,
        }
        rest = rest[1..];
    }
    try arg.appendSlice(allocator, rest);
}

fn countEscapes(value: []const u8) !usize {
    var count: usize = 0;
    var rest = value;
    while (std.mem.findScalar(u8, rest, '\\')) |index| {
        if (index + 1 == rest.len) return error.InvalidEscape;
        rest = rest[index + 2 ..];
        count += 1;
    }
    return count;
}

fn parseEscape(c: u8) !u8 {
    return switch (c) {
        's' => ' ',
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        '\\' => '\\',
        else => error.InvalidEscape,
    };
}

fn parseDesktopNames(allocator: std.mem.Allocator, value: []const u8) !?Entry.DesktopNames {
    const len = try desktopNamesSize(value);
    if (len == 0) return null;

    const buf = try allocator.alloc(u8, len);
    errdefer allocator.free(buf);
    try formatDesktopNames(buf, value);
    return .{ .value = buf };
}

fn desktopNamesSize(value: []const u8) !usize {
    var len: usize = 0;
    var i: usize = 0;
    var separator = false;

    while (i < value.len) : (i += 1) {
        if (value[i] == ';') {
            separator = len != 0;
            continue;
        }
        if (value[i] == '\\') {
            i += 1;
            if (i == value.len) return error.InvalidEscape;
        }
        if (separator) {
            len += 1;
            separator = false;
        }
        len += 1;
    }
    return len;
}

fn formatDesktopNames(output: []u8, input: []const u8) !void {
    var i: usize = 0;
    var written: usize = 0;
    var separator = false;

    while (i < input.len) : (i += 1) {
        var c = input[i];
        if (c == ';') {
            separator = written != 0;
            continue;
        }
        if (c == '\\') {
            i += 1;
            if (i == input.len) return error.InvalidEscape;
            // Preserve escaped semicolons
            c = if (input[i] == ';') ';' else try parseEscape(input[i]);
        }

        // XDG_CURRENT_DESKTOP is separated by colons.
        if (c == ':') return error.InvalidDesktopName;
        if (separator) {
            output[written] = ':';
            written += 1;
            separator = false;
        }
        output[written] = c;
        written += 1;
    }
    std.debug.assert(written == output.len);
}

test "parses desktop entry fields" {
    const content =
        \\[Desktop Entry]
        \\Name=Test Entry
        \\Exec=/bin/test
        \\Comment = This is a test
        \\Icon=testicon.png
        \\DesktopNames=test;test1\;test2
        \\TryExec=/bin/test\sexec
        \\NoDisplay=true
        \\Hidden=true
    ;

    var reader = std.Io.Reader.fixed(content);
    var entry = try parse(std.testing.allocator, &reader, "/test.desktop");
    defer entry.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("Test Entry", entry.name);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"/bin/test"}), entry.argv);
    try std.testing.expectEqualStrings("This is a test", entry.comment.?);
    try std.testing.expectEqualStrings("testicon.png", entry.icon.?);
    try std.testing.expectEqualStrings("test:test1;test2", entry.desktop_names.?.value);
    try std.testing.expectEqualStrings("/bin/test exec", entry.try_exec.?);
    try std.testing.expect(entry.no_display);
    try std.testing.expect(entry.hidden);

    var names = entry.desktop_names.?.iterator();
    try std.testing.expectEqualStrings("test", names.next().?);
    try std.testing.expectEqualStrings("test1;test2", names.next().?);
    try std.testing.expect(names.next() == null);
}
