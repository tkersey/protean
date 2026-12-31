const std = @import("std");

pub const Budget = struct {
    parent: std.mem.Allocator,
    limit: usize,
    live: usize = 0,
    peak: usize = 0,
    required: u64 = 0,
    failed: bool = false,

    pub fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .free = release,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
        } };
    }
    fn allocate(
        context: *anyopaque,
        length: usize,
        alignment: std.mem.Alignment,
        ra: usize,
    ) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(context));
        const required = @as(u64, self.live) +| length;
        self.required = @max(self.required, required);
        if (required > self.limit or length > std.math.maxInt(usize) - self.live) {
            self.failed = true;
            return null;
        }
        const result = self.parent.rawAlloc(length, alignment, ra) orelse return null;
        self.live += length;
        self.peak = @max(self.peak, self.live);
        return result;
    }
    fn release(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(context));
        self.parent.rawFree(bytes, alignment, ra);
        self.live -= bytes.len;
    }
};
