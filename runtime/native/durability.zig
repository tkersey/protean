const std = @import("std");
const builtin = @import("builtin");
const c = @import("native_c");

pub const Point = enum {
    opening,
    probe,
    head,
    seal,
    seal_entry,
    ready,
    removal,
    sqlite,
    witness,
    held,
    keys,
    external,
};
pub const Node = struct { device: u64 = 0, inode: u64 = 0 };
pub const Event = struct {
    point: Point,
    action: enum { stable, cached, declared, write },
    node: Node = .{},
};

pub const Testing = if (builtin.is_test) struct {
    pub var active: ?*Testing = null;
    refuse: std.EnumSet(Point) = .empty,
    always: bool = false,
    events: [512]Event = undefined,
    count: usize = 0,

    pub fn record(self: *Testing, event: Event) void {
        std.debug.assert(self.count < self.events.len);
        self.events[self.count] = event;
        self.count += 1;
    }
} else struct {};

pub inline fn observe(point: Point, action: @FieldType(Event, "action")) void {
    if (builtin.is_test) if (Testing.active) |trace| trace.record(.{
        .point = point,
        .action = action,
    });
}

fn attempt(fd: c_int, point: Point) c_int {
    if (builtin.is_test) if (Testing.active) |trace| {
        if (trace.always or trace.refuse.contains(point)) {
            trace.refuse.remove(point);
            return if (c.fsync(fd) == 0) 1 else -2;
        }
    };
    return c.protean_native_sync(fd);
}

pub fn identify(fd: c_int) !Node {
    var stat: c.struct_protean_native_stat = undefined;
    if (c.protean_native_fstat(fd, &stat) != 0) return error.StorageUnavailable;
    return .{ .device = stat.st_dev, .inode = stat.st_ino };
}

pub fn persist(fd: c_int) !void {
    const result = attempt(fd, .external);
    if (result < 0) return error.StorageUnavailable;
    if (builtin.is_test) if (Testing.active) |trace| trace.record(.{
        .point = .external,
        .action = if (result == 0) .stable else .cached,
        .node = try identify(fd),
    });
}

pub const Device = struct {
    witnessed: bool = false,

    pub fn stabilize(
        self: *Device,
        fd: c_int,
        witness: c_int,
        degraded: *bool,
        point: Point,
    ) !void {
        const result = attempt(fd, point);
        if (result == 0) {
            self.witnessed = true;
            observe(point, .stable);
            return;
        }
        if (result == 1 or result == -2) {
            degraded.* = true;
            observe(point, .declared);
        }
        if (result != 1) return error.StorageUnavailable;
        observe(point, .cached);
        const drain = attempt(witness, .witness);
        if (drain < 0 or (drain != 0 and self.witnessed)) return error.StorageUnavailable;
        self.witnessed = drain == 0;
        observe(.witness, if (self.witnessed) .stable else .cached);
    }
};
