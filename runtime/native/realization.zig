const std = @import("std");
const contracts = @import("protean_contracts");
const builtin = @import("builtin");
const kosmos = @import("kosmos");
const evaluator = @import("protean_evaluator");
const storage = @import("store.zig");
const state = @import("state.zig");
const workspace = @import("workspace_state.zig");
const preparation = @import("preparation.zig");
const Mailbox = @import("worker.zig").Mailbox;
const jobs = @import("protean_jobs");
const Certification = kosmos.Diagnostics.Certification;
const assert = std.debug.assert;

const job_allocator = jobs.worker_allocator;
pub const jobs_max = 4;

const capacities: kosmos.Host.Capacities = .{ .prepared = 2, .resident = 1, .runtime = 4 };

pub const Input = struct {
    image: storage.Content,
    parked: []const u8,
    source: []const u8,
    target: []const u8,
    provenance: kosmos.Capsule.Provenance,
    issuer: ?u64,
    fences: []const Certification.Pair,
    checks: *kosmos.Checks,

    fn owned(borrowed: Input) !Input {
        const image = try job_allocator.dupe(u8, borrowed.image.bytes);
        errdefer job_allocator.free(image);
        const parked = try job_allocator.dupe(u8, borrowed.parked);
        errdefer job_allocator.free(parked);
        const source = try job_allocator.dupe(u8, borrowed.source);
        errdefer job_allocator.free(source);
        const target = try job_allocator.dupe(u8, borrowed.target);
        errdefer job_allocator.free(target);
        const fences = try job_allocator.dupe(Certification.Pair, borrowed.fences);
        errdefer job_allocator.free(fences);
        return .{
            .image = .{ .bytes = image, .reference = borrowed.image.reference },
            .parked = parked,
            .source = source,
            .target = target,
            .provenance = borrowed.provenance,
            .issuer = borrowed.issuer,
            .fences = fences,
            .checks = try borrowed.checks.retain(),
        };
    }

    fn deinit(self: Input) void {
        job_allocator.free(self.image.bytes);
        job_allocator.free(self.parked);
        job_allocator.free(self.source);
        job_allocator.free(self.target);
        job_allocator.free(self.fences);
        self.checks.release();
    }
};

pub const Publication = struct {
    source: []const u8,
    target: []const u8,
    source_code: []const u8,
    target_code: []const u8,
};

pub const Decision = struct {
    decision: kosmos.Capsule.SwitchDecision,
    failure: ?anyerror = null,
};

pub const Relay = struct {
    context: *anyopaque,
    publish: *const fn (*anyopaque, Publication) Decision,
};

pub const Outcome = union(enum) {
    decided: Decision,
    refused: preparation.Refusal,
};

pub fn realize(
    a: std.mem.Allocator,
    input: Input,
    relay: Relay,
    reaper: *evaluator.Reaper,
) Outcome {
    var scope: kosmos.Scope = .{};
    const prior = kosmos.Scope.exchange(&scope);
    defer _ = kosmos.Scope.exchange(prior);
    var relayed: Relayed = .{ .relay = relay, .input = input, .outer = prior };
    switchOn(a, input, &relayed, reaper) catch |err| {
        if (relayed.decided) |decided| return .{ .decided = decided };
        const failure: anyerror = err;
        if (failure == error.CapturedWorkspaceRefusal) return .{ .refused = .{
            .captured = .{ .failure = scope.failure.?, .reason = scope.reason },
        } };
        return .{ .refused = .{ .plain = failure } };
    };
    return .{ .decided = relayed.decided.? };
}

const Relayed = struct {
    relay: Relay,
    input: Input,
    outer: ?*kosmos.Scope,
    decided: ?Decision = null,

    fn owner(self: *Relayed) kosmos.Capsule.SwitchOwner {
        return .{ .context = self, .publish = publish };
    }

    fn publish(
        context: *anyopaque,
        _: kosmos.Capsule.Binding,
        source: []const u8,
        target: []const u8,
    ) kosmos.Capsule.SwitchDecision {
        const self: *Relayed = @ptrCast(@alignCast(context));
        assert(self.decided == null);
        const inner = kosmos.Scope.exchange(self.outer);
        defer _ = kosmos.Scope.exchange(inner);
        const decided = self.relay.publish(self.relay.context, .{
            .source = source,
            .target = target,
            .source_code = self.input.source,
            .target_code = self.input.target,
        });
        self.decided = decided;
        return decided.decision;
    }
};

const Claim = struct {
    reference: kosmos.Capsule.Reference,
    provenance: kosmos.Capsule.Provenance,

    fn verifier(self: *Claim) kosmos.Capsule.Verifier {
        return .{ .context = self, .claim = claim };
    }

    fn claim(
        context: *anyopaque,
        ref: kosmos.Capsule.Reference,
        record: kosmos.Capsule.Record,
        _: kosmos.Capsule.Reference,
    ) kosmos.Capsule.ClaimError!void {
        const self: *Claim = @ptrCast(@alignCast(context));
        if (!contracts.eql(ref, self.reference) or
            !contracts.eql(record.provenance, self.provenance)) return error.UnauthorizedCapsule;
    }
};

fn switchOn(
    a: std.mem.Allocator,
    input: Input,
    relayed: *Relayed,
    reaper: *evaluator.Reaper,
) !void {
    var private: evaluator.Private = .{
        .host = try kosmos.Host.createWithChecks(a, capacities, input.checks),
    };
    var claim: Claim = .{
        .reference = .{ .digest = storage.digest(input.parked), .bytes = input.parked.len },
        .provenance = input.provenance,
    };
    const driver = openParked(a, input, &private, &claim) catch |err| {
        try private.release();
        return err;
    };
    driver.own(private);
    errdefer evaluator.discardOrReap(driver, reaper);
    const decision = try driver.realize(private.runtimes[1].?, input.provenance, relayed.owner());
    if (decision != .uncertain) try driver.discard();
    try driver.destroy();
}

fn openParked(
    a: std.mem.Allocator,
    input: Input,
    private: *evaluator.Private,
    claim: *Claim,
) !*evaluator.Driver {
    const host = private.host.?;
    if (input.issuer) |issuer| {
        try Certification.attach(host, issuer);
        for (input.fences) |pair| try Certification.importFence(host, pair);
    }
    const source = try host.admitRuntime(a, input.source, storage.digest(input.source));
    private.runtimes[0] = source;
    const target = try host.admitRuntime(a, input.target, storage.digest(input.target));
    private.runtimes[1] = target;
    const approval = try host.approval(target, a);
    const policy = approval.policy();
    try host.releasePrepared(try host.prepareWithRuntime(a, input.image.bytes, target, policy));
    return evaluator.Driver.openCapsule(
        a,
        host.package(),
        input.image,
        source,
        input.parked,
        claim.verifier(),
        null,
        null,
        null,
        .parked,
    );
}

pub const Kind = enum { work, controller };

pub const Order = struct {
    owner_issued: bool = false,
    kind: Kind,
    operation: []const u8,
    task: state.TaskId,
    request: state.Digest,
    command: []const u8,

    fn owned(borrowed: Order) !Order {
        const operation = try job_allocator.dupe(u8, borrowed.operation);
        errdefer job_allocator.free(operation);
        var copy = borrowed;
        copy.operation = operation;
        copy.command = try job_allocator.dupe(u8, borrowed.command);
        return copy;
    }

    fn deinit(self: Order) void {
        job_allocator.free(self.operation);
        job_allocator.free(self.command);
    }
};

const Phase = enum(u8) { running, finished, abandoned };

pub const Job = struct {
    probe: jobs.Probe = jobs.no_probe,
    owner: *Realizations,
    io: std.Io,
    link: std.Io.Mutex = .init,
    order: Order,
    ticket: state.Digest,
    key: state.Digest,
    issuer: workspace.Subject,
    target: workspace.Subject,
    input: Input,
    outcome: Outcome = .{ .refused = .{ .plain = error.InvalidState } },
    receipt: ?state.Receipt = null,
    phase: std.atomic.Value(Phase) = .init(.running),
    thread: ?jobs.Thread = null,
    reaper: evaluator.Reaper = .{},

    fn run(job: *Job) void {
        const observer = job.probe;
        defer if (comptime builtin.is_test) observer.finish();
        if (comptime builtin.is_test) observer.begin();
        const relayed: Relay = .{ .context = job, .publish = relay };
        job.outcome = realize(job_allocator, job.input, relayed, &job.reaper);
        job.link.lockUncancelable(job.io);
        if (job.phase.load(.acquire) == .abandoned) {
            job.link.unlock(job.io);
            if (comptime builtin.is_test) {
                if (observer.hold) |held| {
                    held.shutdown_rejected = job.outcome == .decided and
                        job.outcome.decided.decision == .rejected and
                        job.outcome.decided.failure != null and
                        job.outcome.decided.failure.? == error.Shutdown;
                }
            }
            job.reaper.drain() catch |err|
                std.log.err("abandoned realization end failed: {s}", .{@errorName(err)});
            return job.destroy();
        }
        job.phase.store(.finished, .release);
        job.owner.signal();
        job.link.unlock(job.io);
    }

    fn relay(context: *anyopaque, publication: Publication) Decision {
        const job: *Job = @ptrCast(@alignCast(context));
        if (comptime builtin.is_test) job.probe.pass(.publishing);
        var request: Switch = .{ .job = job, .publication = publication };
        if (!job.enqueue(&request)) return .{
            .decision = .rejected,
            .failure = error.Shutdown,
        };
        request.answered.waitUncancelable(job.io);
        return request.answer;
    }

    fn enqueue(job: *Job, request: *Switch) bool {
        job.link.lockUncancelable(job.io);
        defer job.link.unlock(job.io);
        if (job.phase.load(.acquire) == .abandoned) return false;
        return job.owner.enqueue(request);
    }

    fn abandon(job: *Job) bool {
        job.link.lockUncancelable(job.io);
        defer job.link.unlock(job.io);
        if (job.phase.load(.acquire) == .finished) return false;
        if (job.thread) |thread| thread.detach();
        job.thread = null;
        job.phase.store(.abandoned, .release);
        return true;
    }

    pub fn finished(job: *const Job) bool {
        return job.phase.load(.acquire) == .finished;
    }

    pub fn committed(job: *Job, receipt: state.Receipt) Decision {
        assert(job.receipt == null);
        assert(std.mem.eql(u8, receipt.client_operation_id.bytes, job.order.operation));
        var kept = receipt;
        kept.client_operation_id = .{ .bytes = job.order.operation };
        job.receipt = kept;
        return .{ .decision = .committed };
    }

    fn destroy(job: *Job) void {
        if (job.thread) |thread| thread.join();
        job.input.deinit();
        job.order.deinit();
        job_allocator.destroy(job);
    }
};

pub const Switch = struct {
    job: *Job,
    publication: Publication,
    answer: Decision = .{ .decision = .rejected },
    answered: std.Io.Event = .unset,
};

pub const Realizations = struct {
    probe: jobs.Probe = jobs.no_probe,
    io: std.Io,
    lock: std.Io.Mutex = .init,
    closed: bool = false,
    wake: ?Mailbox = null,
    jobs: [jobs_max]?*Job = @splat(null),
    queue: [jobs_max]?*Switch = @splat(null),
    stale: u64 = 0,
    reaper: *evaluator.Reaper,

    pub fn create(a: std.mem.Allocator, io: std.Io, reaper: *evaluator.Reaper) !*Realizations {
        const self = try a.create(Realizations);
        self.* = .{ .io = io, .reaper = reaper };
        return self;
    }
    fn release(self: *Realizations, job: *Job) void {
        self.reaper.adopt(&job.reaper);
        job.destroy();
    }

    pub fn destroy(self: *Realizations, a: std.mem.Allocator) void {
        self.stop();
        a.destroy(self);
    }

    pub fn attach(self: *Realizations, wake: ?Mailbox) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.wake = wake;
    }

    fn signal(self: *Realizations) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.wake) |mailbox| mailbox.signal();
    }

    fn enqueue(self: *Realizations, request: *Switch) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.closed) return false;
        const slot = for (&self.queue) |*slot| {
            if (slot.* == null) break slot;
        } else unreachable;
        slot.* = request;
        if (self.wake) |mailbox| mailbox.signal();
        return true;
    }

    pub fn take(self: *Realizations) ?*Switch {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        for (&self.queue) |*slot| if (slot.*) |request| {
            slot.* = null;
            return request;
        };
        return null;
    }

    pub fn queued(self: *Realizations) usize {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var count: usize = 0;
        for (self.queue) |slot| count += @intFromBool(slot != null);
        return count;
    }

    pub fn answer(self: *Realizations, request: *Switch, decision: Decision) void {
        request.answer = decision;
        request.answered.set(self.io);
    }

    pub fn vacant(self: *const Realizations) bool {
        for (self.jobs) |slot| if (slot == null) return true;
        return false;
    }

    pub fn running(self: *const Realizations) bool {
        for (self.jobs) |slot| if (slot) |job| if (!job.finished()) return true;
        return false;
    }

    pub fn hasReady(self: *Realizations) bool {
        if (self.queued() != 0) return true;
        for (self.jobs) |slot| if (slot) |job| if (job.finished()) return true;
        return false;
    }

    pub fn blocks(self: *const Realizations, subject: workspace.Subject) bool {
        for (self.jobs) |slot| if (slot) |job| {
            if (job.finished()) continue;
            if (contracts.eql(job.issuer, subject) or contracts.eql(job.target, subject))
                return true;
        };
        return false;
    }

    pub fn find(self: *const Realizations, ticket: state.Digest) ?*Job {
        for (self.jobs) |slot| if (slot) |job| {
            if (contracts.eql(job.ticket, ticket)) return job;
        };
        return null;
    }

    pub fn start(
        self: *Realizations,
        order: Order,
        ticket: state.Digest,
        key: state.Digest,
        subjects: [2]workspace.Subject,
        input: Input,
    ) !void {
        if (comptime builtin.single_threaded) return error.Unthreaded;
        assert(self.find(ticket) == null);
        const slot = for (&self.jobs) |*slot| {
            if (slot.* == null) break slot;
        } else return error.PreparationCapacity;
        const job = try job_allocator.create(Job);
        errdefer job_allocator.destroy(job);
        const owned = try order.owned();
        errdefer owned.deinit();
        job.* = .{
            .probe = self.probe,
            .owner = self,
            .io = self.io,
            .order = owned,
            .ticket = ticket,
            .key = key,
            .issuer = subjects[0],
            .target = subjects[1],
            .input = try input.owned(),
        };
        errdefer job.input.deinit();
        job.thread = jobs.spawn(.realization, Job.run, job) catch return error.Unthreaded;
        if (comptime builtin.is_test) self.probe.launched();
        slot.* = job;
    }

    pub fn remove(self: *Realizations, job: *Job) void {
        assert(job.finished());
        for (&self.jobs) |*slot| if (slot.* == job) {
            slot.* = null;
            self.release(job);
            return;
        };
        unreachable;
    }

    pub fn retain(self: *Realizations, live: []const workspace.Subject) void {
        for (&self.jobs) |*slot| if (slot.*) |job| {
            if (!job.finished()) continue;
            const alive = for (live) |subject| {
                if (contracts.eql(subject, job.issuer)) break true;
            } else false;
            if (alive) continue;
            slot.* = null;
            self.release(job);
        };
    }

    pub fn stop(self: *Realizations) void {
        self.close();
        for (&self.jobs) |*slot| if (slot.*) |job| {
            slot.* = null;
            if (!job.abandon()) self.release(job);
        };
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.closed = false;
    }

    pub fn close(self: *Realizations) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.closed = true;
        for (&self.queue) |*slot| if (slot.*) |request| {
            slot.* = null;
            self.answer(request, .{ .decision = .rejected, .failure = error.Shutdown });
        };
    }
};
