const std = @import("std");
const Allocator = std.mem.Allocator;

/// Borrows the child allocator and wipes each allocation before freeing it.
pub fn init(child: *Allocator) Allocator {
    // Keep changes to existing allocations on the allocate-and-free path.
    return .{ .ptr = child, .vtable = &.{
        .alloc = alloc,
        .resize = Allocator.noResize,
        .remap = Allocator.noRemap,
        .free = free,
    } };
}

fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    const child: *Allocator = @ptrCast(@alignCast(ctx));
    return child.rawAlloc(len, alignment, ra);
}

fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
    const child: *Allocator = @ptrCast(@alignCast(ctx));
    std.crypto.secureZero(u8, memory);
    child.rawFree(memory, alignment, ra);
}
