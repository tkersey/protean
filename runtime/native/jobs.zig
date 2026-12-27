const std = @import("std");
const builtin = @import("builtin");

pub const Site = enum { preparation, realization, verification };

pub const Thread = std.Thread;
pub const worker_allocator: std.mem.Allocator = std.heap.c_allocator;

pub var probe: if (builtin.is_test) ?*const fn (Site) std.Thread.SpawnError!void else void =
    if (builtin.is_test) null else {};

pub inline fn spawn(
    comptime site: Site,
    comptime run: anytype,
    job: anytype,
) std.Thread.SpawnError!Thread {
    if (comptime builtin.is_test) {
        if (probe) |hook| try hook(site);
    }
    return std.Thread.spawn(.{}, run, .{job});
}

pub inline fn wait(io: std.Io, mailbox: anytype, milliseconds: c_int) !void {
    _ = io;
    return mailbox.wait(milliseconds);
}

pub const Hold = if (builtin.is_test) struct {
    const Point = union(enum) {
        started,
        publishing,
        building,
        reader,
        observe: *const fn () void,
    };

    point: Point,
    arrived: std.Io.Event = .unset,
    released: std.Io.Event = .unset,
    done: std.atomic.Value(bool) = .init(false),
    launched: bool = false,
    reader_seen: bool = false,
    shutdown_rejected: bool = false,
    release_seconds: u32 = 300,

    fn timeout(seconds: u32) std.Io.Timeout {
        return .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(seconds) } };
    }

    pub fn reached(self: *Hold, seconds: u32) !void {
        try self.arrived.waitTimeout(std.testing.io, timeout(seconds));
    }

    pub fn release(self: *Hold) void {
        self.released.set(std.testing.io);
    }

    pub fn drain(self: *Hold) void {
        self.release();
        if (!self.launched) return;
        const io = std.testing.io;
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 300_000;
        while (!self.done.load(.acquire)) {
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
                @panic("held worker did not finish");
            io.sleep(.fromMilliseconds(1), .awake) catch @panic("worker drain interrupted");
        }
    }

    fn wait(self: *Hold) void {
        self.arrived.set(std.testing.io);
        self.released.waitTimeout(std.testing.io, timeout(self.release_seconds)) catch |err|
            std.debug.panic("held worker was not released: {s}", .{@errorName(err)});
    }
} else void;

pub const Probe = if (builtin.is_test) struct {
    hold: ?*Hold = null,

    pub fn launched(self: *Probe) void {
        const held = self.hold orelse return;
        held.launched = true;
        self.hold = null;
    }

    pub fn begin(self: Probe) void {
        const held = self.hold orelse return;
        switch (held.point) {
            .started, .reader => held.wait(),
            .observe => |observe| observe(),
            .publishing, .building => {},
        }
    }

    pub fn pass(self: Probe, comptime point: std.meta.Tag(Hold.Point)) void {
        const held = self.hold orelse return;
        if (held.point == point) held.wait();
    }

    pub fn read(self: Probe, reserved: bool) void {
        const held = self.hold orelse return;
        if (held.point != .reader) return;
        held.reader_seen = reserved;
        held.release();
    }

    pub fn finish(self: Probe) void {
        if (self.hold) |held| held.done.store(true, .release);
    }
} else void;

pub const no_probe: Probe = if (builtin.is_test) .{} else {};
