const builtin = @import("builtin");
const C = @import("kosmos").Diagnostics.Certification;

pub const enabled = builtin.is_test;

pub const Slice = struct {
    binding: C.Binding,
    from: u64,
    next: u64,
    end: ?C.End,
    records: []const C.Measured,
};

pub const Observer = struct {
    context: *anyopaque,
    observe: *const fn (*anyopaque, Slice) void,
};

pub const Hook = if (enabled) ?Observer else void;
pub const none: Hook = if (enabled) null else {};

pub fn observe(hook: Hook, slice: Slice) void {
    if (comptime !enabled) return;
    const observer = hook orelse return;
    observer.observe(observer.context, slice);
}

pub fn measuring(hook: Hook) bool {
    if (comptime !enabled) return false;
    return hook != null;
}
