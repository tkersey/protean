const std = @import("std");
const contracts = @import("protean_contracts");
const kosmos = @import("kosmos");
const state = @import("state.zig");
const certification = @import("certification.zig");

pub const capacity = 16;

pub const Recheck = struct {
    key: state.Digest,
    prepared: kosmos.Prepared,
    producer: kosmos.ProducingRoot,
    restore: bool,
    initial: []u8,
    control: []u8,
    quantum: u64,
    guest_work: u64,
    checkpoint: state.Reference,
    outcome: state.Reference,
    resident: ?kosmos.Resident = null,
};

const Refusal = struct { key: state.Digest, err: anyerror };
const Self = @This();

jobs: std.ArrayList(Recheck) = .empty,
cursor: usize = 0,
refusals: [capacity]?Refusal = @splat(null),
refusal_next: usize = 0,
deferred: u64 = 0,
collecting: bool = false,
alternate: bool = false,

pub const Mark = struct { collecting: bool, deferred: u64 };

pub fn collect(self: *Self, on: bool) Mark {
    const mark: Mark = .{ .collecting = self.collecting, .deferred = self.deferred };
    self.collecting = on;
    return mark;
}

pub fn settle(self: *Self, mark: Mark) !void {
    self.collecting = mark.collecting;
    if (self.deferred != mark.deferred) return error.PreparationPending;
}

pub fn queued(self: *const Self, key: state.Digest) bool {
    for (self.jobs.items) |job| if (contracts.eql(job.key, key)) return true;
    return false;
}

pub fn refusal(self: *const Self, key: state.Digest) ?anyerror {
    for (self.refusals) |item| if (item) |held| if (contracts.eql(held.key, key)) return held.err;
    return null;
}

pub fn due(self: *Self) bool {
    if (self.jobs.items.len == 0) return false;
    self.alternate = !self.alternate;
    return self.alternate;
}

pub fn next(self: *Self) ?*Recheck {
    if (self.jobs.items.len == 0) return null;
    return &self.jobs.items[self.cursor];
}

pub fn pass(self: *Self) void {
    self.cursor = (self.cursor + 1) % self.jobs.items.len;
}

pub fn finish(self: *Self, a: std.mem.Allocator, host: *kosmos.Host, failure: ?anyerror) void {
    const job = self.jobs.orderedRemove(self.cursor);
    if (self.cursor == self.jobs.items.len) self.cursor = 0;
    if (failure) |err| if (certification.cutClass(err) == .deterministic) {
        self.refusals[self.refusal_next] = .{ .key = job.key, .err = err };
        self.refusal_next = (self.refusal_next + 1) % capacity;
    };
    release(a, host, job);
}

pub fn clear(self: *Self, a: std.mem.Allocator, host: *kosmos.Host) void {
    for (self.jobs.items) |job| release(a, host, job);
    self.jobs.clearRetainingCapacity();
    self.cursor = 0;
}

pub fn deinit(self: *Self, a: std.mem.Allocator, host: *kosmos.Host) void {
    self.clear(a, host);
    self.jobs.deinit(a);
}

fn release(a: std.mem.Allocator, host: *kosmos.Host, job: Recheck) void {
    if (job.resident) |resident| host.discardResident(resident) catch
        @panic("invalid re-check resident");
    host.releasePrepared(job.prepared) catch @panic("invalid re-check preparation");
    a.free(job.initial);
    a.free(job.control);
}
