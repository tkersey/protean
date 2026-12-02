const std = @import("std");
const builtin = @import("builtin");
const kosmos = @import("kosmos");
const contracts = @import("protean_contracts");
const state = @import("state.zig");
const workspace = @import("workspace_state.zig");
const construction = @import("program_construction.zig");
const wc = contracts.workspace;
const assert = std.debug.assert;

pub const jobs_default: u32 = 3;
pub const bytes_default: u64 = 256 * 1024 * 1024;

const job_allocator = std.heap.smp_allocator;

pub const Request = union(enum) {
    compile: struct { image: []const u8, hooks: kosmos.Instrumentation.Hooks },
    render: struct { runtime: []const u8, guest: state.Reference, section: wc.SemanticSection },

    comptime {
        ownedBytesOnly(Request);
    }

    fn owned(borrowed: Request) !Request {
        return switch (borrowed) {
            .compile => |item| .{ .compile = .{
                .image = try job_allocator.dupe(u8, item.image),
                .hooks = item.hooks,
            } },
            .render => |item| .{ .render = .{
                .runtime = try job_allocator.dupe(u8, item.runtime),
                .guest = item.guest,
                .section = item.section,
            } },
        };
    }

    fn deinit(self: Request) void {
        switch (self) {
            .compile => |item| job_allocator.free(item.image),
            .render => |item| job_allocator.free(item.runtime),
        }
    }

    fn execute(self: Request) ![]u8 {
        return switch (self) {
            .compile => |item| kosmos.Compiler.compile(job_allocator, item.image, .{
                .hooks = item.hooks,
            }),
            .render => |item| construction.semanticSourceText(
                job_allocator,
                item.runtime,
                item.guest,
                item.section,
            ),
        };
    }
};

fn ownedBytesOnly(comptime Root: type) void {
    comptime {
        var pending: [64]type = undefined;
        pending[0] = Root;
        var count: usize = 1;
        while (count != 0) {
            count -= 1;
            const T = pending[count];
            switch (@typeInfo(T)) {
                inline .@"struct", .@"union" => |info| for (info.field_types) |Field| {
                    pending[count] = Field;
                    count += 1;
                },
                .optional => |info| {
                    pending[count] = info.child;
                    count += 1;
                },
                .array => |info| {
                    pending[count] = info.child;
                    count += 1;
                },
                .pointer => if (T != []const u8)
                    @compileError("a preparation reaches " ++ @typeName(T)),
                .bool, .int, .@"enum", .void => {},
                else => @compileError("a preparation reaches " ++ @typeName(T)),
            }
        }
    }
}

pub const Outcome = union(enum) { bytes: []const u8, failed };

const Phase = enum(u8) { running, finished, abandoned };

const Job = struct {
    key: state.Digest,
    request: Request,
    result: anyerror![]u8 = error.Pending,
    phase: std.atomic.Value(Phase) = .init(.running),

    fn run(job: *Job) void {
        if (comptime builtin.is_test) {
            if (gate) |hook| hook(job.key);
        }
        job.result = job.request.execute();
        const prior = job.phase.cmpxchgStrong(.running, .finished, .acq_rel, .acquire) orelse
            return;
        assert(prior == .abandoned);
        job.destroy();
    }

    fn destroy(job: *Job) void {
        if (job.result) |bytes| job_allocator.free(bytes) else |_| {}
        job.request.deinit();
        job_allocator.destroy(job);
    }
};

pub var gate: if (builtin.is_test) ?*const fn (state.Digest) void else void =
    if (builtin.is_test) null else {};

const Ready = struct { key: state.Digest, outcome: Outcome };
const Queued = struct { key: state.Digest, request: Request };
const Waiter = struct { subject: workspace.Subject, key: state.Digest };

pub const Preparations = struct {
    allocator: std.mem.Allocator,
    jobs_max: u32 = jobs_default,
    bytes_max: u64 = bytes_default,
    current: ?workspace.Subject = null,
    running: std.ArrayList(*Job) = .empty,
    queued: std.ArrayList(Queued) = .empty,
    ready: std.ArrayList(Ready) = .empty,
    waiting: std.ArrayList(Waiter) = .empty,
    bytes: u64 = 0,
    started: u64 = 0,

    pub fn init(a: std.mem.Allocator) Preparations {
        return .{ .allocator = a };
    }

    pub fn close(self: *Preparations) void {
        for (self.running.items) |job| {
            if (job.phase.cmpxchgStrong(.running, .abandoned, .acq_rel, .acquire)) |prior| {
                assert(prior == .finished);
                job.destroy();
            }
        }
        self.running.deinit(self.allocator);
        self.abandon();
        self.queued.deinit(self.allocator);
        self.ready.deinit(self.allocator);
        self.waiting.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn abandon(self: *Preparations) void {
        for (self.queued.items) |item| item.request.deinit();
        self.queued.clearRetainingCapacity();
        for (self.ready.items) |item| self.forget(item);
        self.ready.clearRetainingCapacity();
        self.waiting.clearRetainingCapacity();
        assert(self.bytes == 0);
    }

    pub fn lookup(self: *const Preparations, key: state.Digest) ?Outcome {
        for (self.ready.items) |item| if (std.meta.eql(item.key, key)) return item.outcome;
        return null;
    }

    pub fn deferring(self: *const Preparations) bool {
        return self.current != null;
    }

    pub fn blocks(self: *const Preparations, subject: workspace.Subject) bool {
        for (self.waiting.items) |item| if (std.meta.eql(item.subject, subject)) return true;
        return false;
    }

    pub fn request(self: *Preparations, key: state.Digest, borrowed: Request) !void {
        const subject = self.current orelse return error.InvalidState;
        assert(self.lookup(key) == null);
        try self.waiting.ensureUnusedCapacity(self.allocator, 1);
        if (!self.known(key)) {
            try self.queued.ensureUnusedCapacity(self.allocator, 1);
            const owned = try borrowed.owned();
            self.queued.appendAssumeCapacity(.{ .key = key, .request = owned });
        }
        self.waiting.appendAssumeCapacity(.{ .subject = subject, .key = key });
    }

    fn known(self: *const Preparations, key: state.Digest) bool {
        for (self.queued.items) |item| if (std.meta.eql(item.key, key)) return true;
        for (self.running.items) |job| if (std.meta.eql(job.key, key)) return true;
        return self.lookup(key) != null;
    }

    pub fn advance(self: *Preparations) !bool {
        var progressed = try self.collect();
        while (self.queued.items.len != 0 and self.running.items.len < self.jobs_max) {
            try self.start();
            progressed = true;
        }
        return progressed;
    }

    fn start(self: *Preparations) !void {
        try self.running.ensureUnusedCapacity(self.allocator, 1);
        const job = try job_allocator.create(Job);
        const item = self.queued.orderedRemove(0);
        job.* = .{ .key = item.key, .request = item.request };
        self.running.appendAssumeCapacity(job);
        if (comptime builtin.single_threaded) return unstarted(job);
        const thread = std.Thread.spawn(.{}, Job.run, .{job}) catch return unstarted(job);
        thread.detach();
        self.started += 1;
    }

    fn unstarted(job: *Job) void {
        job.result = error.ConcurrencyUnavailable;
        job.phase.store(.finished, .release);
    }

    fn collect(self: *Preparations) !bool {
        var progressed = false;
        var index: usize = 0;
        while (index < self.running.items.len) {
            const job = self.running.items[index];
            if (job.phase.load(.acquire) != .finished) {
                index += 1;
                continue;
            }
            try self.ready.ensureUnusedCapacity(self.allocator, 1);
            _ = self.running.orderedRemove(index);
            const outcome: Outcome = if (job.result) |bytes| .{ .bytes = bytes } else |_| .failed;
            const key = job.key;
            job.request.deinit();
            job_allocator.destroy(job);
            self.ready.appendAssumeCapacity(.{ .key = key, .outcome = outcome });
            if (outcome == .bytes) self.bytes += outcome.bytes.len;
            self.settle(key);
            progressed = true;
        }
        self.evict();
        return progressed;
    }

    fn settle(self: *Preparations, key: state.Digest) void {
        var index: usize = 0;
        while (index < self.waiting.items.len) {
            if (std.meta.eql(self.waiting.items[index].key, key)) {
                _ = self.waiting.swapRemove(index);
            } else index += 1;
        }
    }

    fn evict(self: *Preparations) void {
        var index: usize = 0;
        while (self.bytes > self.bytes_max and index + 1 < self.ready.items.len) {
            const item = self.ready.items[index];
            if (item.outcome == .failed) {
                index += 1;
                continue;
            }
            _ = self.ready.orderedRemove(index);
            self.forget(item);
        }
    }

    fn forget(self: *Preparations, item: Ready) void {
        switch (item.outcome) {
            .bytes => |bytes| {
                assert(self.bytes >= bytes.len);
                self.bytes -= bytes.len;
                job_allocator.free(bytes);
            },
            .failed => {},
        }
    }
};
