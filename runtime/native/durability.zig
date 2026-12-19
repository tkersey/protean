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
    unsupported: ?Node = null,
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

fn note(fd: c_int, point: Point, action: @FieldType(Event, "action")) void {
    if (builtin.is_test) if (Testing.active) |trace| trace.record(.{
        .point = point,
        .action = action,
        .node = if (point == .external) identify(fd) catch .{} else .{},
    });
}

fn attempt(fd: c_int, point: Point) c_int {
    var refused = false;
    if (builtin.is_test) if (Testing.active) |trace| {
        refused = trace.always or trace.refuse.contains(point);
        if (trace.unsupported) |node| {
            const file = identify(fd) catch return -1;
            if (file.device == node.device and file.inode == node.inode) refused = true;
        }
        trace.refuse.remove(point);
    };
    return c.protean_native_sync(fd, @intFromBool(refused));
}

pub fn identify(fd: c_int) !Node {
    var stat: c.struct_protean_native_stat = undefined;
    if (c.protean_native_fstat(fd, &stat) != 0) return error.StorageUnavailable;
    return .{ .device = stat.st_dev, .inode = stat.st_ino };
}

pub const Device = struct {
    witnessed: bool = false,
    degraded: bool = false,

    pub fn stabilize(
        self: *Device,
        fd: c_int,
        witness: c_int,
        point: Point,
    ) !void {
        const result = attempt(fd, point);
        if (result == 0) {
            self.witnessed = true;
            note(fd, point, .stable);
            return;
        }
        if (result == 1 or result == -2) {
            self.degraded = true;
            note(fd, point, .declared);
        }
        if (result != 1) return error.StorageUnavailable;
        note(fd, point, .cached);
        const drain = attempt(witness, .witness);
        if (drain < 0 or (drain != 0 and self.witnessed)) return error.StorageUnavailable;
        self.witnessed = drain == 0;
        observe(.witness, if (self.witnessed) .stable else .cached);
    }
};
