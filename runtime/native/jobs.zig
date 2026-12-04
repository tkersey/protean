const std = @import("std");
const builtin = @import("builtin");

pub const Site = enum { preparation, realization, verification };

pub const Thread = std.Thread;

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
