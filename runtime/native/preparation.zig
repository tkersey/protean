const std = @import("std");
const builtin = @import("builtin");
const kosmos = @import("kosmos");
const contracts = @import("protean_contracts");
const state = @import("state.zig");
const workspace = @import("workspace_state.zig");
const construction = @import("program_construction.zig");
const jobs = @import("protean_jobs");
const Mailbox = @import("worker.zig").Mailbox;
const wc = contracts.workspace;
const assert = std.debug.assert;

pub const jobs_default: u32 = 3;
pub const bytes_default: u64 = 256 * 1024 * 1024;
pub const entries_default: u32 = 256;

const job_allocator = jobs.worker_allocator;

pub const Request = union(enum) {
    compile: struct {
        image: []const u8,
        hooks: kosmos.Instrumentation.Hooks,
        checks: *kosmos.Checks,
    },
    render: struct {
        runtime: []const u8,
        guest: state.Reference,
        section: wc.SemanticSection,
        checks: *kosmos.Checks,
    },

    comptime {
        ownedBytesOnly(Request);
    }

    pub fn size(self: Request) usize {
        return switch (self) {
            .compile => |item| item.image.len,
            .render => |item| item.runtime.len,
        };
    }

    fn owned(borrowed: Request) !Request {
        return switch (borrowed) {
            .compile => |item| {
                const image = try job_allocator.dupe(u8, item.image);
                errdefer job_allocator.free(image);
                return .{ .compile = .{
                    .image = image,
                    .hooks = item.hooks,
                    .checks = try item.checks.retain(),
                } };
            },
            .render => |item| {
                const runtime = try job_allocator.dupe(u8, item.runtime);
                errdefer job_allocator.free(runtime);
                return .{ .render = .{
                    .runtime = runtime,
                    .guest = item.guest,
                    .section = item.section,
                    .checks = try item.checks.retain(),
                } };
            },
        };
    }

    fn deinit(self: Request) void {
        switch (self) {
            .compile => |item| {
                job_allocator.free(item.image);
                item.checks.release();
            },
            .render => |item| {
                job_allocator.free(item.runtime);
                item.checks.release();
            },
        }
    }

    fn produce(self: Request, a: std.mem.Allocator, probe: jobs.Probe) ![]u8 {
        return switch (self) {
            .compile => |item| compileShared(a, item.image, item.hooks, item.checks, probe),
            .render => |item| construction.semanticText(
                a,
                item.runtime,
                item.guest,
                item.section,
                item.checks,
            ),
        };
    }

    pub fn execute(self: Request, a: std.mem.Allocator) error{OutOfMemory}!Outcome {
        return self.observed(a, jobs.no_probe);
    }

    fn observed(self: Request, a: std.mem.Allocator, probe: jobs.Probe) error{OutOfMemory}!Outcome {
        var scope: kosmos.Scope = .{};
        const prior = kosmos.Scope.exchange(&scope);
        defer _ = kosmos.Scope.exchange(prior);
        const bytes = self.produce(a, probe) catch |err| {
            const failure: anyerror = err;
            if (failure == error.OutOfMemory or failure == error.WriteFailed)
                return error.OutOfMemory;
            if (failure == error.CapturedWorkspaceRefusal) return .{ .refused = .{
                .captured = .{ .failure = scope.failure.?, .reason = scope.reason },
            } };
            return .{ .refused = .{ .plain = failure } };
        };
        return .{ .bytes = bytes };
    }
};

fn compileShared(
    a: std.mem.Allocator,
    image: []const u8,
    hooks: kosmos.Instrumentation.Hooks,
    checks: *kosmos.Checks,
    probe: jobs.Probe,
) ![]u8 {
    const bytes = try kosmos.Compiler.compile(a, image, .{ .hooks = hooks });
    if (comptime builtin.is_test) probe.pass(.building);
    @import("workspace_build.zig").warmPlan(a, checks, image, bytes);
    return bytes;
}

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
                .pointer => if (T != []const u8 and T != *kosmos.Checks)
                    @compileError("a preparation reaches " ++ @typeName(T)),
                .bool, .int, .@"enum", .void => {},
                else => @compileError("a preparation reaches " ++ @typeName(T)),
            }
        }
    }
}

pub const Refusal = union(enum) {
    captured: struct { failure: kosmos.Error, reason: ?[]const u8 },
    plain: anyerror,

    pub fn raise(self: Refusal) anyerror {
        return switch (self) {
            .captured => |captured| kosmos.Scope.reraise(captured.failure, captured.reason),
            .plain => |failure| failure,
        };
    }
};

pub const Outcome = union(enum) {
    bytes: []const u8,
    refused: Refusal,
    failed,

    fn size(self: Outcome) u64 {
        return switch (self) {
            .bytes => |bytes| bytes.len,
            .refused, .failed => 0,
        };
    }
};

pub const Prepared = struct {
    value: Outcome,
    owned: bool = false,

    pub fn deinit(self: Prepared) void {
        if (self.owned) release(self.value);
    }
};

const Budget = struct {
    used: std.atomic.Value(u64) = .init(0),
    references: std.atomic.Value(usize) = .init(1),
    waking: std.atomic.Mutex = .unlocked,
    wake: ?Mailbox = null,

    fn take(self: *Budget, bytes: u64, limit: u64) bool {
        if (bytes > limit) return false;
        var prior = self.used.load(.monotonic);
        while (prior <= limit - bytes) {
            prior = self.used.cmpxchgStrong(prior, prior + bytes, .monotonic, .monotonic) orelse
                return true;
        }
        return false;
    }

    fn give(self: *Budget, bytes: u64) void {
        const prior = self.used.fetchSub(bytes, .monotonic);
        assert(prior >= bytes);
    }

    fn retain(self: *Budget) void {
        _ = self.references.fetchAdd(1, .monotonic);
    }

    fn attach(self: *Budget, wake: ?Mailbox) void {
        while (!self.waking.tryLock()) std.atomic.spinLoopHint();
        defer self.waking.unlock();
        self.wake = wake;
    }

    fn notify(self: *Budget) void {
        while (!self.waking.tryLock()) std.atomic.spinLoopHint();
        defer self.waking.unlock();
        if (self.wake) |mailbox| mailbox.signal();
    }

    fn drop(self: *Budget) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        assert(self.used.load(.monotonic) == 0);
        job_allocator.destroy(self);
    }
};

const Phase = enum(u8) { running, finished, abandoned };

const Job = struct {
    probe: jobs.Probe = jobs.no_probe,
    key: state.Digest,
    request: Request,
    result: error{OutOfMemory}!Outcome = error.OutOfMemory,
    budget: *Budget,
    bytes_max: u64,
    reader: std.atomic.Value(bool) = .init(false),
    direct: ?Outcome = null,
    thread: ?jobs.Thread = null,
    phase: std.atomic.Value(Phase) = .init(.running),

    fn run(job: *Job) void {
        const observer = job.probe;
        defer if (comptime builtin.is_test) observer.finish();
        if (comptime builtin.is_test) observer.begin();
        job.execute();
        const budget = job.budget;
        budget.retain();
        defer budget.drop();
        const prior = job.phase.cmpxchgStrong(.running, .finished, .acq_rel, .acquire) orelse
            return budget.notify();
        assert(prior == .abandoned);
        job.destroy();
    }

    fn execute(job: *Job) void {
        const result = job.request.observed(job_allocator, job.probe);
        const input_bytes = job.request.size();
        job.request.deinit();
        job.budget.give(input_bytes);
        job.result = if (result) |outcome| blk: {
            if (job.budget.take(outcome.size(), job.bytes_max)) break :blk outcome;
            if (job.reader.load(.acquire)) {
                job.direct = outcome;
            } else release(outcome);
            break :blk error.OutOfMemory;
        } else |err| err;
    }

    fn destroy(job: *Job) void {
        if (job.result) |outcome| {
            release(outcome);
            job.budget.give(outcome.size());
        } else |_| {}
        assert(job.direct == null);
        job.budget.drop();
        job_allocator.destroy(job);
    }
};

fn release(outcome: Outcome) void {
    switch (outcome) {
        .bytes => |bytes| job_allocator.free(bytes),
        .refused, .failed => {},
    }
}

const Ready = struct { key: state.Digest, outcome: Outcome, used: u64, held: u32 };
const Queued = struct { key: state.Digest, request: Request };
const Waiter = struct { subject: workspace.Subject, key: state.Digest };
const Delivery = struct { subject: workspace.Subject, key: state.Digest, failed: bool };
const LastHold = enum { retain, discard };

pub const Preparations = struct {
    probe: jobs.Probe = jobs.no_probe,
    allocator: std.mem.Allocator,
    jobs_max: u32 = jobs_default,
    bytes_max: u64 = bytes_default,
    entries_max: u32 = entries_default,
    current: ?workspace.Subject = null,
    running: std.ArrayList(*Job) = .empty,
    queued: std.ArrayList(Queued) = .empty,
    ready: std.ArrayList(Ready) = .empty,
    waiting: std.ArrayList(Waiter) = .empty,
    deliveries: std.ArrayList(Delivery) = .empty,
    bytes: u64 = 0,
    budget: ?*Budget = null,
    wake: ?Mailbox = null,
    clock: u64 = 0,
    started: u64 = 0,

    pub fn init(a: std.mem.Allocator) Preparations {
        return .{ .allocator = a };
    }

    pub fn close(self: *Preparations) void {
        for (self.running.items) |job| {
            if (job.thread) |thread| thread.detach();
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
        self.deliveries.deinit(self.allocator);
        if (self.budget) |budget| {
            budget.attach(null);
            budget.drop();
        }
        self.* = undefined;
    }

    pub fn abandon(self: *Preparations) void {
        for (self.queued.items) |item| self.discardQueued(item);
        self.queued.clearRetainingCapacity();
        for (self.ready.items) |item| self.forget(item);
        self.ready.clearRetainingCapacity();
        self.waiting.clearRetainingCapacity();
        self.deliveries.clearRetainingCapacity();
        assert(self.bytes == 0);
    }

    pub fn lookup(self: *Preparations, key: state.Digest) ?Outcome {
        if (self.current) |subject| if (self.delivered(subject, key)) |failed| {
            if (failed) return .failed;
        };
        const index = self.find(key) orelse return null;
        const item = &self.ready.items[index];
        self.clock += 1;
        item.used = self.clock;
        return item.outcome;
    }

    fn delivered(self: *Preparations, subject: workspace.Subject, key: state.Digest) ?bool {
        for (self.deliveries.items, 0..) |item, index| {
            if (!contracts.eql(item.subject, subject) or !contracts.eql(item.key, key)) continue;
            _ = self.deliveries.swapRemove(index);
            if (!item.failed) self.releaseHold(key, .retain);
            return item.failed;
        }
        return null;
    }

    fn releaseHold(self: *Preparations, key: state.Digest, last: LastHold) void {
        const index = self.find(key).?;
        assert(self.ready.items[index].held > 0);
        self.ready.items[index].held -= 1;
        if (last == .discard and self.ready.items[index].held == 0)
            self.forget(self.ready.swapRemove(index));
    }

    fn find(self: *const Preparations, key: state.Digest) ?usize {
        for (self.ready.items, 0..) |item, index| if (contracts.eql(item.key, key)) return index;
        return null;
    }

    pub fn attach(self: *Preparations, wake: ?Mailbox) void {
        self.wake = wake;
        if (self.budget) |budget| budget.attach(wake);
    }

    pub fn deferring(self: *const Preparations) bool {
        return self.current != null;
    }

    pub fn blocks(self: *const Preparations, subject: workspace.Subject) bool {
        for (self.waiting.items) |item| if (contracts.eql(item.subject, subject)) return true;
        return false;
    }

    pub fn retain(self: *Preparations, live: []const workspace.Subject) void {
        var index: usize = 0;
        while (index < self.deliveries.items.len) {
            const item = self.deliveries.items[index];
            const alive = for (live) |subject| {
                if (contracts.eql(subject, item.subject)) break true;
            } else false;
            if (alive) {
                index += 1;
                continue;
            }
            self.undeliver(index, .retain);
        }
    }

    fn undeliver(self: *Preparations, index: usize, last: LastHold) void {
        const item = self.deliveries.swapRemove(index);
        if (!item.failed) self.releaseHold(item.key, last);
    }

    fn supersede(self: *Preparations, subject: workspace.Subject, last: LastHold) void {
        var index: usize = 0;
        while (index < self.deliveries.items.len) {
            if (contracts.eql(self.deliveries.items[index].subject, subject)) {
                self.undeliver(index, last);
            } else index += 1;
        }
    }

    pub fn cancelWait(self: *Preparations, subject: workspace.Subject) void {
        var index: usize = 0;
        while (index < self.waiting.items.len) {
            if (contracts.eql(self.waiting.items[index].subject, subject)) {
                const item = self.waiting.swapRemove(index);
                if (self.waiters(item.key) == 0) {
                    for (self.queued.items, 0..) |queued, i| {
                        if (!contracts.eql(queued.key, item.key)) continue;
                        self.discardQueued(self.queued.orderedRemove(i));
                        break;
                    }
                }
            } else index += 1;
        }
        self.supersede(subject, .discard);
    }

    pub fn cancelTaskWaits(self: *Preparations, task_id: state.TaskId) void {
        var index: usize = 0;
        while (index < self.waiting.items.len) {
            if (contracts.eql(self.waiting.items[index].subject.task, task_id)) {
                const item = self.waiting.swapRemove(index);
                if (self.waiters(item.key) == 0) {
                    for (self.queued.items, 0..) |queued, i| {
                        if (!contracts.eql(queued.key, item.key)) continue;
                        self.discardQueued(self.queued.orderedRemove(i));
                        break;
                    }
                }
            } else index += 1;
        }
        var delivery: usize = 0;
        while (delivery < self.deliveries.items.len) {
            if (contracts.eql(self.deliveries.items[delivery].subject.task, task_id)) {
                self.undeliver(delivery, .discard);
            } else delivery += 1;
        }
    }

    fn discardQueued(self: *Preparations, item: Queued) void {
        const size = item.request.size();
        item.request.deinit();
        self.budget.?.give(size);
    }

    pub fn request(self: *Preparations, key: state.Digest, borrowed: Request) !void {
        const subject = self.current orelse return error.InvalidState;
        assert(self.find(key) == null);
        try self.waiting.ensureUnusedCapacity(self.allocator, 1);
        self.supersede(subject, .retain);
        if (self.pending(key) == null) {
            try self.queued.ensureUnusedCapacity(self.allocator, 1);
            if (!try self.claim(borrowed.size())) return error.PreparationCapacity;
            errdefer self.budget.?.give(borrowed.size());
            const owned = try borrowed.owned();
            self.queued.appendAssumeCapacity(.{ .key = key, .request = owned });
        }
        self.waiting.appendAssumeCapacity(.{ .subject = subject, .key = key });
    }

    pub fn prepare(self: *Preparations, key: state.Digest, borrowed: Request) !Prepared {
        if (self.lookup(key)) |outcome| return .{ .value = outcome };
        if (self.pending(key)) |pending_job| return self.readPending(key, pending_job);
        self.started += 1;
        const outcome = borrowed.execute(job_allocator) catch |err| {
            self.shed();
            return err;
        };
        const stored = self.insert(key, outcome, 0) catch |err| {
            release(outcome);
            self.shed();
            return err;
        };
        return .{ .value = outcome, .owned = !stored };
    }

    const Pending = union(enum) { queued: usize, running: usize };

    fn pending(self: *const Preparations, key: state.Digest) ?Pending {
        for (self.queued.items, 0..) |item, i| {
            if (contracts.eql(item.key, key)) return .{ .queued = i };
        }
        for (self.running.items, 0..) |job, i| {
            if (contracts.eql(job.key, key)) return .{ .running = i };
        }
        return null;
    }

    fn readPending(self: *Preparations, key: state.Digest, selected: Pending) !Prepared {
        switch (selected) {
            .running => |index| {
                const job = self.running.items[index];
                const reservation = self.reserveDeliveries(self.waiters(key));
                if (reservation) |_| job.reader.store(true, .release) else |_| {}
                if (comptime builtin.is_test) job.probe.read(job.reader.load(.acquire));
                if (job.thread) |thread| {
                    thread.join();
                    job.thread = null;
                }
                reservation catch {
                    return .{ .value = job.result catch .failed };
                };
                return self.takeFinished(index);
            },
            .queued => |index| {
                try self.reserveDeliveries(self.waiters(key));
                const item = self.queued.orderedRemove(index);
                var job: Job = .{
                    .request = item.request,
                    .key = key,
                    .budget = self.budget.?,
                    .bytes_max = self.bytes_max,
                    .reader = .init(true),
                };
                self.started += 1;
                job.execute();
                return self.consume(&job);
            },
        }
    }

    pub fn advance(self: *Preparations) !bool {
        const collected = try self.collect();
        return try self.startQueued() or collected;
    }

    pub fn startQueued(self: *Preparations) !bool {
        var progressed = false;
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
        const budget = self.budget.?;
        _ = budget.references.fetchAdd(1, .monotonic);
        job.* = .{
            .probe = self.probe,
            .key = item.key,
            .request = item.request,
            .budget = budget,
            .bytes_max = self.bytes_max,
        };
        self.running.appendAssumeCapacity(job);
        self.started += 1;
        if (comptime builtin.single_threaded) return unstarted(job);
        const thread = jobs.spawn(.preparation, Job.run, job) catch return unstarted(job);
        if (comptime builtin.is_test) self.probe.launched();
        job.thread = thread;
    }

    fn unstarted(job: *Job) void {
        job.probe = jobs.no_probe;
        job.run();
    }

    pub fn hasFinished(self: *const Preparations) bool {
        for (self.running.items) |job| {
            if (job.phase.load(.acquire) == .finished) return true;
        }
        return false;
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
            const count = self.waiters(job.key);
            if (count == 0) {
                self.removeFinished(index).destroy();
            } else {
                try self.reserveDeliveries(count);
                self.takeFinished(index).deinit();
            }
            progressed = true;
        }
        return progressed;
    }

    fn reserveDeliveries(self: *Preparations, count: usize) !void {
        try self.deliveries.ensureUnusedCapacity(self.allocator, count);
        try self.ready.ensureUnusedCapacity(self.allocator, 1);
    }

    fn removeFinished(self: *Preparations, index: usize) *Job {
        const job = self.running.orderedRemove(index);
        assert(job.phase.load(.acquire) == .finished);
        if (job.thread) |thread| thread.detach();
        return job;
    }

    fn takeFinished(self: *Preparations, index: usize) Prepared {
        const job = self.removeFinished(index);
        defer job_allocator.destroy(job);
        defer job.budget.drop();
        return self.consume(job);
    }

    fn consume(self: *Preparations, job: *Job) Prepared {
        const prepared = self.settle(job.key, job.result);
        if (job.direct) |outcome| {
            assert(prepared.value == .failed);
            return .{ .value = outcome, .owned = true };
        }
        return prepared;
    }

    fn waiters(self: *const Preparations, key: state.Digest) usize {
        var count: usize = 0;
        for (self.waiting.items) |item| count += @intFromBool(contracts.eql(item.key, key));
        return count;
    }

    fn settle(
        self: *Preparations,
        key: state.Digest,
        result: error{OutOfMemory}!Outcome,
    ) Prepared {
        const count: u32 = @intCast(self.waiters(key));
        const prepared: Prepared = if (result) |outcome| blk: {
            if (self.find(key)) |index| {
                release(outcome);
                self.budget.?.give(outcome.size());
                self.ready.items[index].held += count;
                break :blk .{ .value = self.ready.items[index].outcome };
            }
            if (self.entryAvailable()) {
                self.place(key, outcome, count);
                break :blk .{ .value = outcome };
            }
            self.budget.?.give(outcome.size());
            break :blk .{ .value = outcome, .owned = true };
        } else |_| blk: {
            self.shed();
            break :blk .{ .value = .failed };
        };
        var index: usize = 0;
        while (index < self.waiting.items.len) {
            const item = self.waiting.items[index];
            if (!contracts.eql(item.key, key)) {
                index += 1;
                continue;
            }
            _ = self.waiting.swapRemove(index);
            self.deliveries.appendAssumeCapacity(.{
                .subject = item.subject,
                .key = key,
                .failed = prepared.owned or prepared.value == .failed,
            });
        }
        return prepared;
    }

    fn insert(self: *Preparations, key: state.Digest, outcome: Outcome, held: u32) !bool {
        try self.ready.ensureUnusedCapacity(self.allocator, 1);
        if (outcome.size() > self.bytes_max or !self.entryAvailable()) return false;
        if (!try self.claim(outcome.size())) return false;
        self.place(key, outcome, held);
        return true;
    }

    fn place(self: *Preparations, key: state.Digest, outcome: Outcome, held: u32) void {
        assert(self.ready.unusedCapacitySlice().len != 0);
        assert(self.bytes <= self.bytes_max - outcome.size());
        self.clock += 1;
        self.ready.appendAssumeCapacity(.{
            .key = key,
            .outcome = outcome,
            .used = self.clock,
            .held = held,
        });
        self.bytes += outcome.size();
    }

    fn claim(self: *Preparations, incoming: u64) !bool {
        if (incoming > self.bytes_max) return false;
        if (self.budget == null) {
            const budget = try job_allocator.create(Budget);
            budget.* = .{ .wake = self.wake };
            self.budget = budget;
        }
        while (!self.budget.?.take(incoming, self.bytes_max)) {
            const index = self.victim() orelse return false;
            self.forget(self.ready.swapRemove(index));
        }
        return true;
    }

    fn entryAvailable(self: *Preparations) bool {
        while (self.ready.items.len >= self.entries_max) {
            const index = self.victim() orelse return false;
            self.forget(self.ready.swapRemove(index));
        }
        return true;
    }

    fn victim(self: *const Preparations) ?usize {
        var oldest: ?usize = null;
        for (self.ready.items, 0..) |item, index| {
            if (item.held != 0) continue;
            if (oldest == null or item.used < self.ready.items[oldest.?].used) oldest = index;
        }
        return oldest;
    }

    pub fn shed(self: *Preparations) void {
        var index: usize = 0;
        while (index < self.ready.items.len) {
            if (self.ready.items[index].held != 0) {
                index += 1;
                continue;
            }
            self.forget(self.ready.swapRemove(index));
        }
    }

    fn forget(self: *Preparations, item: Ready) void {
        const size = item.outcome.size();
        assert(self.bytes >= size);
        self.bytes -= size;
        release(item.outcome);
        self.budget.?.give(size);
    }
};

fn readyText(pool: *Preparations, key: u8, length: usize, held: u32) !void {
    const text = try job_allocator.alloc(u8, length);
    @memset(text, key);
    errdefer job_allocator.free(text);
    if (!try pool.insert(@splat(key), .{ .bytes = text }, held)) return error.PreparationCapacity;
}

fn deliver(pool: *Preparations, subject: workspace.Subject, key: u8, failed: bool) !void {
    try pool.deliveries.append(pool.allocator, .{
        .subject = subject,
        .key = @splat(key),
        .failed = failed,
    });
}

test "preparations keep recently used results within their byte and entry bounds" {
    var pool: Preparations = .init(std.testing.allocator);
    defer pool.close();
    pool.bytes_max = 300;
    pool.entries_max = 3;
    for (0..3) |key| try readyText(&pool, @intCast(key), 100, 0);
    try std.testing.expect(pool.lookup(@splat(0)) != null);
    try readyText(&pool, 3, 100, 0);
    try std.testing.expect(pool.lookup(@splat(1)) == null);
    for ([_]u8{ 0, 2, 3 }) |key| try std.testing.expect(pool.lookup(@splat(key)) != null);
    try std.testing.expect(pool.bytes <= pool.bytes_max);
    try std.testing.expect(try pool.insert(@splat(4), .{
        .refused = .{ .plain = error.InvalidReference },
    }, 0));
    try std.testing.expectEqual(@as(usize, 3), pool.ready.items.len);
    try std.testing.expectError(
        error.PreparationCapacity,
        readyText(&pool, 5, 4 * pool.bytes_max, 0),
    );
    try std.testing.expect(pool.bytes <= pool.bytes_max);
    try readyText(&pool, 6, 100, 0);
    try std.testing.expectEqual(@as(usize, 3), pool.ready.items.len);
    try std.testing.expect(pool.lookup(@splat(5)) == null);
}

test "a finished preparation stays with each waiting subject until that subject reads it" {
    var pool: Preparations = .init(std.testing.allocator);
    defer pool.close();
    pool.bytes_max = 100;
    const reader: workspace.Subject = .{ .task = @splat(1) };
    const other: workspace.Subject = .{ .task = @splat(2) };
    try deliver(&pool, reader, 0, false);
    try readyText(&pool, 0, 100, 1);
    for (1..4) |key| try std.testing.expectError(
        error.PreparationCapacity,
        readyText(&pool, @intCast(key), 100, 0),
    );
    try std.testing.expect(pool.find(@splat(0)) != null);
    pool.current = other;
    try std.testing.expect(pool.lookup(@splat(0)) != null);
    try std.testing.expectEqual(@as(u32, 1), pool.ready.items[pool.find(@splat(0)).?].held);
    pool.current = reader;
    try std.testing.expect(pool.lookup(@splat(0)) != null);
    try std.testing.expectEqual(@as(usize, 0), pool.deliveries.items.len);
    try readyText(&pool, 4, 100, 0);
    try std.testing.expect(pool.find(@splat(0)) == null);
    try deliver(&pool, other, 4, false);
    pool.ready.items[pool.find(@splat(4)).?].held = 1;
    pool.retain(&.{reader});
    try std.testing.expectEqual(@as(usize, 0), pool.deliveries.items.len);
    try std.testing.expectEqual(@as(u32, 0), pool.ready.items[pool.find(@splat(4)).?].held);
    try deliver(&pool, reader, 9, true);
    try std.testing.expect(pool.lookup(@splat(9)).? == .failed);
    try std.testing.expect(pool.lookup(@splat(9)) == null);
    try deliver(&pool, reader, 4, false);
    pool.ready.items[pool.find(@splat(4)).?].held = 1;
    pool.supersede(reader, .retain);
    try std.testing.expectEqual(@as(usize, 0), pool.deliveries.items.len);
    try std.testing.expectEqual(@as(u32, 0), pool.ready.items[pool.find(@splat(4)).?].held);
}

test "preparations keep the first result of a key and release a duplicate" {
    var pool: Preparations = .init(std.testing.allocator);
    defer pool.close();
    try readyText(&pool, 1, 10, 0);
    const duplicate = try job_allocator.alloc(u8, 20);
    try std.testing.expect(try pool.claim(duplicate.len));
    const kept = pool.settle(@splat(1), .{ .bytes = duplicate });
    defer kept.deinit();
    try std.testing.expectEqual(@as(usize, 10), pool.lookup(@splat(1)).?.bytes.len);
    try std.testing.expectEqual(@as(usize, 1), pool.ready.items.len);
}
