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
    guest_work: ?u64,
    checkpoint: state.Reference,
    outcome: state.Reference,
    resident: ?kosmos.Resident = null,

    pub fn reset(self: *Recheck, host: *kosmos.Host) void {
        if (self.resident) |resident| host.discardResident(resident) catch
            @panic("invalid re-check resident");
        self.resident = null;
    }
};

const Refusal = struct { key: state.Digest, err: anyerror };
const Progress = std.AutoHashMapUnmanaged(state.Digest, bool);
const Self = @This();

jobs: std.ArrayList(Recheck) = .empty,
cursor: usize = 0,
refusals: [capacity]?Refusal = @splat(null),
refusal_next: usize = 0,
collection: Mark = .{},
completed: u64 = 0,
transfers: std.AutoHashMapUnmanaged(state.Digest, Progress) = .empty,
alternate: bool = false,

pub const Mark = struct {
    transfer: ?state.Digest = null,
    waiting: enum { none, full, pending } = .none,
};

pub fn collect(self: *Self, transfer: ?state.Digest) Mark {
    const mark = self.collection;
    self.collection = .{ .transfer = transfer };
    return mark;
}

pub fn proven(self: *Self, a: std.mem.Allocator, key: state.Digest, cached: bool) !bool {
    const id = self.collection.transfer orelse return cached;
    const progress = try self.transfers.getOrPut(a, id);
    if (!progress.found_existing) progress.value_ptr.* = .empty;
    const proof = try progress.value_ptr.getOrPut(a, key);
    if (!proof.found_existing or cached) proof.value_ptr.* = cached;
    return proof.value_ptr.*;
}

pub fn retire(self: *Self, a: std.mem.Allocator, id: state.Digest) void {
    var progress = self.transfers.fetchRemove(id) orelse return;
    progress.value.deinit(a);
}

pub fn abandon(self: *Self, a: std.mem.Allocator, mark: Mark) void {
    if (self.collection.transfer) |id| self.retire(a, id);
    self.collection = mark;
}

pub fn settle(self: *Self, a: std.mem.Allocator, mark: Mark) !void {
    const current = self.collection;
    self.collection = mark;
    if (current.waiting == .pending) return error.PreparationPending;
    if (current.transfer) |id| self.retire(a, id);
    if (current.waiting == .full) return error.Capacity;
}

pub fn reserve(self: *Self, a: std.mem.Allocator, key: state.Digest) !bool {
    for (self.jobs.items) |job| if (contracts.eql(job.key, key)) {
        self.collection.waiting = .pending;
        return false;
    };
    if (self.jobs.items.len == capacity) {
        if (self.collection.waiting == .none) self.collection.waiting = .full;
        return false;
    }
    try self.jobs.ensureUnusedCapacity(a, 1);
    self.collection.waiting = .pending;
    return true;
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
    const job = self.take();
    if (failure == null) {
        var pending = self.transfers.valueIterator();
        while (pending.next()) |progress| {
            if (progress.getPtr(job.key)) |proof| proof.* = true;
        }
    }
    if (failure) |err| if (certification.cutClass(err) == .deterministic) {
        self.refusals[self.refusal_next] = .{ .key = job.key, .err = err };
        self.refusal_next = (self.refusal_next + 1) % capacity;
    };
    release(a, host, job);
}

fn take(self: *Self) Recheck {
    const job = self.jobs.orderedRemove(self.cursor);
    self.completed +%= 1;
    if (self.cursor == self.jobs.items.len) self.cursor = 0;
    return job;
}

const Pending = @import("tasks/types.zig").PlacementPending;

pub fn drain(self: *Self, a: std.mem.Allocator, host: *kosmos.Host, pending: []const Pending) void {
    for (pending) |item| {
        if (item.kind == .move and self.transfers.contains(item.id)) break;
    } else return self.clear(a, host);
    for (0..self.jobs.items.len) |_| {
        const key = self.next().?.key;
        for (pending) |item| {
            if (item.kind != .move) continue;
            const progress = self.transfers.get(item.id) orelse continue;
            if (progress.contains(key)) break;
        } else {
            release(a, host, self.take());
            continue;
        }
        self.pass();
    }
}

pub fn clear(self: *Self, a: std.mem.Allocator, host: *kosmos.Host) void {
    self.completed +%= self.jobs.items.len;
    for (self.jobs.items) |job| release(a, host, job);
    self.jobs.clearRetainingCapacity();
    var pending = self.transfers.valueIterator();
    while (pending.next()) |progress| progress.deinit(a);
    self.transfers.clearAndFree(a);
    self.cursor = 0;
}

pub fn deinit(self: *Self, a: std.mem.Allocator, host: *kosmos.Host) void {
    self.clear(a, host);
    self.jobs.clearAndFree(a);
}

fn release(a: std.mem.Allocator, host: *kosmos.Host, job: Recheck) void {
    var owned = job;
    owned.reset(host);
    host.releasePrepared(job.prepared) catch @panic("invalid re-check preparation");
    a.free(job.initial);
    a.free(job.control);
}

test "placement waits only for rechecks needed by the current pass" {
    const a = std.testing.allocator;
    var checks: Self = .{};
    defer checks.jobs.deinit(a);
    const transfer: state.Digest = @splat(42);
    const shared: state.Digest = @splat(0);
    const missing: state.Digest = @splat(99);
    const initial = checks.collect(transfer);
    for (0..capacity) |i| {
        const key: state.Digest = @splat(@intCast(i));
        try std.testing.expect(try checks.reserve(a, key));
        checks.jobs.addOneAssumeCapacity().key = key;
    }
    try std.testing.expect(!try checks.reserve(a, missing));
    try std.testing.expectError(error.PreparationPending, checks.settle(a, initial));
    for ([_][2]state.Digest{ .{ shared, missing }, .{ missing, shared } }) |order| {
        const mark = checks.collect(transfer);
        for (order) |key| try std.testing.expect(!try checks.reserve(a, key));
        try std.testing.expectError(error.PreparationPending, checks.settle(a, mark));
    }
    const blocked = checks.collect(transfer);
    try std.testing.expect(!try checks.reserve(a, missing));
    try std.testing.expectError(error.Capacity, checks.settle(a, blocked));
    const cancelled = checks.collect(transfer);
    try std.testing.expect(!try checks.reserve(a, shared));
    checks.abandon(a, cancelled);
    const complete = checks.collect(transfer);
    try checks.settle(a, complete);
}
