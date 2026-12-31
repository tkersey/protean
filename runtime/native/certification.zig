const std = @import("std");
const contracts = @import("protean_contracts");
const builtin = @import("builtin");
const c = @import("native_c");
const kosmos = @import("kosmos");
const evaluator = @import("protean_evaluator");
const state = @import("state.zig");
const Namespace = @import("namespace.zig").Namespace;

const runner = @import("certification_runner.zig");
const replay_seam = @import("replay_seam.zig");
const verification = @import("verification.zig");
const Certification = kosmos.Diagnostics.Certification;
pub const Key = evaluator.AttemptKey;
pub const Pair = Certification.Pair;
pub const Verdict = Certification.Verdict;
pub const Subject = evaluator.Subject;
pub const Attempt = evaluator.Attempt;
pub const Certified = evaluator.Certified;
pub const Source = evaluator.Source;
pub const request_stage = @import("tasks/request_stage.zig");
pub const RequestStage = request_stage.Stage;

pub const probation: u64 = 32;
pub const sampling_permille: u64 = 100;
pub const estimate_default: u64 = 1_000_000;
pub const refusal_envelope: u64 = 64;
pub const window_max: u64 = 1024;
pub const program_capacity = 16;
pub const pending_capacity = 16;
pub const arrival_capacity = 64;
pub const lease_block: u64 = 1 << 32;
pub const lease_reserve: u64 = lease_block / 2;
pub const report_limit = 64;
pub const floor_permille: u64 = sampling_permille;
pub const floor_burst: u64 = 1_000_000_000;

comptime {
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

pub const Kind = enum(u8) {
    pair = 1,
    job = 2,
    exposure = 3,
    ledger = 4,
    evidence = 5,
    origin = 6,
    suspect = 7,
    policy = 8,
    overflow = 9,
    request_stage = 16,
    adaptive_slice = 10,
    adaptive_cursor = 11,
    adaptive_transfer = 12,
    adaptive_authority = 13,
    adaptive_selection = 17,
    adaptive_stream = 18,
    report = 19,
    adaptive_surrender = 20,
    unpaired = 21,
    artifact_usage = 22,
    export_state = 23,
    pending_manifest = 24,
    exposure_window = 25,
    adaptive_arrival = 27,
    request_outer = 28,
    pending_drop = 29,
};

pub const ExportState = extern struct {
    pub const id = "export";

    committed: u64 = 0,
    pending: u64 = 0,
    generation: state.Digest = @splat(0),
};

pub const ArtifactUsage = extern struct {
    artifact: state.Digest,
    publications: u64 = 0,
    sessions: u64 = 0,
    last_session: [16]u8 = @splat(0),
    since: u64 = 0,
    interval: u64 = 0,
};

pub const Code = extern struct {
    artifact: [32]u8,
    compiler: [32]u8,
    code: [32]u8,

    pub fn of(value: Pair) Code {
        return .{ .artifact = value.artifact, .compiler = value.compiler, .code = value.code };
    }
    pub fn toPair(self: Code) Pair {
        return .{ .artifact = self.artifact, .compiler = self.compiler, .code = self.code };
    }
};

pub const Id = Key;

pub const Witness = extern struct {
    issuer: u64 = 0,
    sequence: u64 = 0,
    step: u64 = 0,
    field: u64 = 0,
};

pub const Executor = enum(u64) {
    unobserved,
    compiled,
    ahead,
    generated,
    _,

    pub fn of(reported: ?Certification.Executor) Executor {
        return switch (reported orelse return .unobserved) {
            .compiled => .compiled,
            .ahead => .ahead,
            .generated => .generated,
            .base, .direct, .pending => .unobserved,
        };
    }
};

pub const PairState = extern struct {
    pair: Code,
    ordinal: u64 = 0,
    publications: u64 = 0,
    refusals: u64 = 0,
    mandatory: u64 = 0,
    probation_refusals: u64 = 0,
    overflow: u64 = 0,
    selected: u64 = 0,
    unchecked: u64 = 0,
    agreements: u64 = 0,
    incomplete: u64 = 0,
    holds: u64 = 0,
    hold_nanoseconds: u64 = 0,
    replay_nanoseconds: u64 = 0,
    estimate: u64 = estimate_default,
    fenced: u64 = 0,
    witness: Witness = .{},
    hold_wall_nanoseconds: u64 = 0,
    compared_publications: u64 = 0,
    compared_refusals: u64 = 0,
    omitted_publications: u64 = 0,
    omitted_refusals: u64 = 0,
    first32_end_ordinal: u64 = 0,
    first32_refusals: u64 = 0,
    first32_publications_compared: u64 = 0,
    first32_refusals_compared: u64 = 0,

    pending_publications: u64 = 0,
    executor: Executor = .unobserved,
    pending_refusals: u64 = 0,

    fn probationary(self: *const PairState) bool {
        return self.compared_publications < probation;
    }

    fn needsPublication(self: *const PairState) bool {
        return self.pending_publications < probation -| self.compared_publications;
    }

    pub fn fromRow(bytes: []const u8) !PairState {
        return decode(PairState, bytes);
    }

    pub fn observe(self: *PairState, executor: Executor) !void {
        if (executor == .unobserved or executor == self.executor) return;
        if (self.executor != .unobserved) return error.CorruptState;
        self.executor = executor;
    }

    fn advance(self: *PairState, outcome: Outcome) bool {
        const first32 = self.publications < probation;
        self.ordinal += 1;
        switch (outcome) {
            .publication => {
                self.publications += 1;
                if (self.publications == probation) self.first32_end_ordinal = self.ordinal;
            },
            .refusal => {
                self.refusals += 1;
                if (first32) self.first32_refusals += 1;
            },
        }
        return first32;
    }

    fn admit(self: *PairState, job: Job) void {
        switch (job.obligation) {
            .probation => {
                switch (job.outcome) {
                    .publication => self.pending_publications += 1,
                    .refusal => {
                        self.probation_refusals += 1;
                        self.pending_refusals += 1;
                    },
                }
                self.mandatory += 1;
            },
            .adaptive => self.selected += 1,
        }
    }

    fn compared(self: *PairState, outcome: Outcome, first32: u64) void {
        switch (outcome) {
            .publication => {
                self.compared_publications += 1;
                self.first32_publications_compared += first32;
            },
            .refusal => {
                self.compared_refusals += 1;
                self.first32_refusals_compared += first32;
            },
        }
    }
};

pub const Obligation = enum(u64) { probation, adaptive };
pub const Outcome = enum(u64) { publication, refusal };
pub const Phase = enum(u64) { pending, running, residual };

pub const Job = extern struct {
    key: Id,
    pair: Code,
    task: state.TaskId,
    has_work: u64,
    work: state.Digest,
    image: state.Digest,
    ordinal: u64,
    revision: u64,
    obligation: Obligation,
    outcome: Outcome,
    phase: Phase = .pending,
    estimate: u64,
    charged: u64 = 0,
    spent: u64 = 0,
    lost: u64 = 0,
    runs: u64 = 0,
    bytes: u64,
    queued_at: u64 = 0,
    epoch: [16]u8 = @splat(0),

    fn unstarted(self: Job) bool {
        return self.phase == .pending and self.runs == 0 and self.charged == 0 and
            self.spent == 0 and self.lost == 0;
    }

    pub fn subject(self: Job) Subject {
        return .{ .task = self.task, .work = if (self.has_work != 0) self.work else null };
    }
};

pub const JobTotals = struct {
    const Store = @import("store.zig").Store;

    runnable: u64 = 0,
    retained: u128 = 0,

    pub fn add(self: *JobTotals, bytes: []const u8) !void {
        const job = try decode(Job, bytes);
        self.runnable += @intFromBool(job.phase != .residual);
        self.retained += job.bytes;
    }

    pub fn current(store: *Store) !JobTotals {
        if (store.job_totals) |known| return known;
        var rows = try store.database.prepare(
            "SELECT body FROM certification WHERE kind=?",
            &.{.{ .integer = @backingInt(Kind.job) }},
        );
        defer rows.deinit();
        var totals: JobTotals = .{};
        while (try rows.step() == .row) try totals.add(try rows.bytes(0));
        store.job_totals = totals;
        return totals;
    }

    pub fn replacing(store: *Store, id: []const u8, next: ?[]const u8) !JobTotals {
        var totals = try current(store);
        var prior = try store.database.prepare(
            "SELECT body FROM certification WHERE kind=? AND id=?",
            &.{ .{ .integer = @backingInt(Kind.job) }, .{ .blob = id } },
        );
        defer prior.deinit();
        if (try prior.step() == .row) {
            const job = try decode(Job, try prior.bytes(0));
            totals.runnable -= @intFromBool(job.phase != .residual);
            totals.retained -= job.bytes;
        }
        if (next) |body| try totals.add(body);
        return totals;
    }
};

pub const Slice = extern struct {
    task: state.TaskId,
    key: Id,
    worker_epoch: [16]u8 = @splat(0),
    number: u64 = 0,
    fuel: u64 = 1,
    nanoseconds: u64 = runner.minimum_charge,
    authorized_cursor: state.Digest = @splat(0),
    cursor_bytes: u64 = 0,
    stalls: u64 = 0,
};

pub const Exposure = extern struct {
    task: state.TaskId,
    has_work: u64 = 0,
    work: state.Digest = @splat(0),
    pair: Code,
    first: u64 = 0,
    last: u64 = 0,
    uses: u64 = 0,
    unchecked: u64 = 0,
    suspect: u64 = 0,
    witness: Witness = .{},
    inherited: u64 = 0,
    shared: u64 = 0,

    fn subject(self: Exposure) Subject {
        return .{ .task = self.task, .work = if (self.has_work == 0) null else self.work };
    }

    fn contributes(self: Exposure) bool {
        return self.unchecked != 0 or self.suspect != 0;
    }

    fn range(self: Exposure) Unchecked {
        return .{ .count = self.unchecked, .first = self.first, .last = self.last };
    }

    fn update(self: *Exposure, remaining: Unchecked) void {
        self.unchecked = remaining.count;
        self.first = remaining.first;
        self.last = remaining.last;
    }
};

pub const Unchecked = extern struct {
    count: u64 = 0,
    first: u64 = 0,
    last: u64 = 0,

    fn include(self: *Unchecked, other: Unchecked) void {
        if (other.count == 0) return;
        self.first = if (self.count == 0) other.first else @min(self.first, other.first);
        self.last = if (self.count == 0) other.last else @max(self.last, other.last);
        self.count +|= other.count;
    }

    pub fn add(self: *Unchecked, revision: u64) void {
        self.include(.{ .count = 1, .first = revision, .last = revision });
    }
};

pub const ExposureWindow = extern struct {
    pub const Entry = extern struct { key: Id = .{}, revision: u64 = 0 };

    fixed: Unchecked,
    pending: [probation + 1]Entry = @splat(.{}),

    pub fn track(self: *ExposureWindow, key: Id, revision: u64) !void {
        if (!try self.append(key, revision)) return error.CorruptState;
    }

    fn contains(self: *const ExposureWindow, key: Id, revision: u64) !bool {
        if (key.empty()) return error.CorruptState;
        for (self.pending) |entry| {
            if (!contracts.eql(entry.key, key)) continue;
            if (entry.revision != revision) return error.CorruptState;
            return true;
        }
        return false;
    }

    fn append(self: *ExposureWindow, key: Id, revision: u64) !bool {
        if (try self.contains(key, revision)) return true;
        for (&self.pending) |*entry| {
            if (!entry.key.empty()) continue;
            entry.* = .{ .key = key, .revision = revision };
            return true;
        }
        return false;
    }

    fn release(self: *ExposureWindow, job: Job) !bool {
        return self.remove(.{ .key = job.key, .revision = job.revision });
    }

    fn remove(self: *ExposureWindow, target: Entry) !bool {
        var removed = false;
        for (&self.pending) |*entry| {
            if (!contracts.eql(entry.key, target.key)) continue;
            if (entry.revision != target.revision) return error.CorruptState;
            entry.* = .{};
            removed = true;
        }
        return removed;
    }

    fn active(self: *const ExposureWindow) bool {
        for (&self.pending) |*entry| if (!entry.key.empty()) return true;
        return false;
    }

    fn range(self: *const ExposureWindow) Unchecked {
        var remaining = self.fixed;
        for (&self.pending) |*entry| {
            if (!entry.key.empty()) remaining.add(entry.revision);
        }
        return remaining;
    }
};

pub const Ledger = extern struct {
    task: state.TaskId,
    earned: u64 = 0,
    spent: u64 = 0,
    reserved: u64 = 0,
    lost: u64 = 0,
    outstanding: Id = .{},
    closed: u64 = 0,
    eligible: u64 = 0,
    seed: u64 = 0,
    opportunities: u64 = 0,
    selections: u64 = 0,
    gap: u64 = 0,
    overrun: u64 = 0,

    pub fn available(self: Ledger) u64 {
        return self.earned -| (self.spent +| self.reserved +| self.overrun);
    }

    pub fn unspent(self: Ledger) u64 {
        return self.earned -| self.consumed();
    }

    pub fn consumed(self: Ledger) u64 {
        return self.spent +| self.overrun;
    }
};

pub const Stream = extern struct {
    task: state.TaskId,
    pair: Code,
    opportunities: u64 = 0,
    target: u64 = 0,
    selections: u64 = 0,

    eligible: u64 = 0,
    served: u64 = 0,
    clock: [16]u8 = @splat(0),
    observed_at: u64 = 0,
    gap: u64 = 0,
    served_high: u64 = 0,

    pub const Address = [16 + @sizeOf(Code)]u8;

    pub fn fromRow(raw: []const u8) !Stream {
        return decode(Stream, raw);
    }

    pub fn id(task: state.TaskId, pair: Pair) Address {
        const code: Code = .of(pair);
        return task ++ std.mem.asBytes(&code).*;
    }

    pub fn totalServed(self: Stream) u128 {
        return (@as(u128, self.served_high) << 64) | @as(u128, self.served);
    }

    pub fn creditServed(self: *Stream, delta: u64) void {
        self.setServed(self.totalServed() +| delta);
    }

    pub fn debitServed(self: *Stream, delta: u64) bool {
        const total = self.totalServed();
        if (total < delta) return false;
        self.setServed(total - delta);
        return true;
    }

    pub fn saturatingDebitServed(self: *Stream, delta: u64) void {
        self.setServed(self.totalServed() -| delta);
    }

    fn setServed(self: *Stream, total: u128) void {
        self.served = @truncate(total);
        self.served_high = @truncate(total >> 64);
    }

    fn serviceOrder(left: *const Stream, right: *const Stream) std.math.Order {
        const lhs = @as(u192, left.totalServed()) * @max(1, right.eligible);
        const rhs = @as(u192, right.totalServed()) * @max(1, left.eligible);
        if (lhs != rhs) return std.math.order(lhs, rhs);
        return std.mem.order(u8, std.mem.asBytes(&left.pair), std.mem.asBytes(&right.pair));
    }
};

pub const Report = extern struct {
    base_publications: u64 = 0,
    evidence_high_water: u64 = 0,
    probation_lost: u64 = 0,

    const id = "report";
};
pub const AttemptKeys = struct {
    origin: [32]u8 = @splat(0),
    issued: u64 = 0,
    durable: u64 = 0,

    fn issuer(namespace: *const Namespace) u64 {
        return std.mem.readInt(u64, namespace.identity[0..8], .little) | 1;
    }

    pub fn claim(namespace: *Namespace, io: std.Io) !void {
        const keys = &namespace.attempt_keys;
        if (keys.durable != 0) return;
        const prior = try namespace.keyClaim();
        try io.randomSecure(&keys.origin);
        const next = prior +| lease_block;
        if (next != prior) try namespace.claimKeys(next);
        keys.issued = prior;
        keys.durable = next;
    }

    fn take(namespace: *Namespace) !Key {
        if (namespace.store.fenced) return error.StorageUnavailable;
        const keys = &namespace.attempt_keys;
        std.debug.assert(keys.issued <= keys.durable);
        if (keys.issued == keys.durable) return error.SequenceExhausted;
        keys.issued += 1;
        return .{ .issuer = issuer(namespace), .sequence = keys.issued, .origin = keys.origin };
    }

    pub fn cover(namespace: *Namespace) !void {
        const store = &namespace.store;
        const keys = &namespace.attempt_keys;
        std.debug.assert(!store.fenced and !store.transaction and !store.projecting);
        std.debug.assert(keys.issued <= keys.durable);
        if (keys.durable == 0 or keys.durable - keys.issued >= lease_reserve) return;
        const prior = try namespace.keyClaim();
        if (prior < keys.durable) return error.CorruptState;
        const next = prior +| lease_block;
        if (next == prior) return;
        try namespace.claimKeys(next);
        keys.durable = next;
    }
};

pub const Policy = extern struct { task: state.TaskId };

pub const FenceView = struct {
    host: ?*kosmos.Host = null,

    pub fn init(owner: *const Owner) !FenceView {
        const host = try kosmos.Host.create(owner.allocator, .{
            .prepared = 0,
            .resident = 0,
            .runtime = 0,
        });
        const view: FenceView = .{ .host = host };
        errdefer view.deinit();
        try Certification.attach(host, owner.keyIssuer());
        return view;
    }

    pub fn deinit(self: FenceView) void {
        const host = self.host orelse return;
        host.destroy() catch |err| {
            std.debug.panic("certification fence host destruction failed: {s}", .{@errorName(err)});
        };
    }

    pub fn add(self: FenceView, pair: Pair) !void {
        try Certification.importFence(self.host.?, pair);
    }

    pub fn fenced(self: FenceView, pair: Pair) !bool {
        return Certification.fenced(self.host orelse return false, pair);
    }
};

pub const FenceLog = struct {
    committed: ?*Certification.Fences = null,
    written: std.AutoArrayHashMapUnmanaged(Code, void) = .empty,
    pending: std.AutoArrayHashMapUnmanaged(Code, void) = .empty,
    borrowers: std.AutoHashMapUnmanaged(*kosmos.Host, usize) = .empty,

    pub fn deinit(self: *FenceLog, a: std.mem.Allocator) void {
        if (self.committed) |committed| committed.release();
        self.written.deinit(a);
        self.pending.deinit(a);
        self.borrowers.deinit(a);
    }

    pub fn confirm(
        self: *FenceLog,
        a: std.mem.Allocator,
        store: *@import("store.zig").Store,
    ) !void {
        var index: usize = 0;
        while (index < self.written.count()) {
            const code = self.written.keys()[index];
            const kind = @backingInt(Kind.pair);
            const row = try store.certification(a, kind, std.mem.asBytes(&code)) orelse {
                self.written.swapRemoveAt(index);
                continue;
            };
            defer a.free(row);
            if ((try PairState.fromRow(row)).fenced != 0) {
                index += 1;
            } else self.written.swapRemoveAt(index);
        }
    }

    pub fn ensurePending(self: *FenceLog, a: std.mem.Allocator) !void {
        try self.pending.ensureUnusedCapacity(a, self.written.count());
    }

    pub fn stagePending(self: *FenceLog) void {
        for (self.written.keys()) |code| self.pending.putAssumeCapacity(code, {});
        self.written.clearRetainingCapacity();
    }

    pub fn publishCommitted(self: *FenceLog) void {
        if (self.committed) |committed| {
            for (self.pending.keys()) |code| committed.commit(code.toPair());
        }
        self.pending.clearRetainingCapacity();
    }

    pub fn discardPending(self: *FenceLog) void {
        self.written.clearRetainingCapacity();
        self.pending.clearRetainingCapacity();
    }

    fn write(self: *FenceLog, a: std.mem.Allocator, pair: Pair) !void {
        try self.written.put(a, .of(pair), {});
    }

    fn acquire(self: *FenceLog, namespace: *Namespace, host: *kosmos.Host) !void {
        const a = namespace.allocator;
        const entry = try self.borrowers.getOrPut(a, host);
        if (entry.found_existing) {
            entry.value_ptr.* += 1;
            return;
        }
        errdefer _ = self.borrowers.remove(host);
        const committed = self.committed orelse try self.load(a, &namespace.store);
        try Certification.attach(host, AttemptKeys.issuer(namespace));
        errdefer detach(host);
        try Certification.follow(host, committed);
        entry.value_ptr.* = 1;
    }

    fn release(self: *FenceLog, host: *kosmos.Host) void {
        const count = self.borrowers.getPtr(host).?;
        std.debug.assert(count.* > 0);
        count.* -= 1;
        if (count.* != 0) return;
        _ = self.borrowers.remove(host);
        detach(host);
    }

    fn detach(host: *kosmos.Host) void {
        Certification.detach(host) catch |err| {
            std.log.err("certification detach failed: {s}", .{@errorName(err)});
        };
    }

    fn load(
        self: *FenceLog,
        a: std.mem.Allocator,
        store: *@import("store.zig").Store,
    ) !*Certification.Fences {
        const committed = try Certification.Fences.create(a);
        errdefer committed.release();
        const rows = try store.certifications(a, @backingInt(Kind.pair));
        defer free(a, rows);
        for (rows) |row| {
            const value = try PairState.fromRow(row);
            if (value.fenced == 0 or self.written.contains(value.pair) or
                self.pending.contains(value.pair)) continue;
            committed.commit(value.pair.toPair());
        }
        self.committed = committed;
        return committed;
    }
};

pub const Occupancy = struct {
    active: ?struct { key: Id, task: state.TaskId } = null,

    fn claim(self: *Occupancy, job: *const Job) bool {
        if (self.active != null) return false;
        self.active = .{ .key = job.key, .task = job.task };
        return true;
    }

    pub fn holds(self: *const Occupancy, key: Id) bool {
        return contracts.eql((self.active orelse return false).key, key);
    }

    pub fn running(self: *const Occupancy, task: state.TaskId) bool {
        return contracts.eql((self.active orelse return false).task, task);
    }

    fn vacate(self: *Occupancy) void {
        self.active = null;
    }
};

pub const Replays = struct {
    runs: std.AutoHashMapUnmanaged(Id, Run) = .empty,

    pub const failures_max = 3;

    pub const Run = struct {
        live: bool = false,
        cpu_us: u64 = verification.whole_cpu_us,
        stalls: u64 = 0,
        failures: u64 = 0,

        pub fn next(self: Run, reason: runner.Retry) ?Run {
            var run: Run = .{ .cpu_us = self.cpu_us, .stalls = self.stalls };
            switch (reason) {
                .operational => {
                    if (self.failures + 1 >= failures_max) return null;
                    run.failures = self.failures + 1;
                },
                .exhausted => {
                    if (self.cpu_us >= runner.cpu_us_max) return null;
                    run.cpu_us = @min(runner.cpu_us_max, self.cpu_us *| 2);
                },
                .hung => {
                    if (!runner.widens(self.cpu_us, self.stalls)) return null;
                    run.stalls += 1;
                },
                .restricted => unreachable,
            }
            return run;
        }

        fn decide(self: *Run, key: Key, pair: Pair, output: runner.Output) Next {
            self.live = false;
            const reason: runner.Retry = switch (restrictedIncomplete(output, key)) {
                .verdict => |known| {
                    if (matchesAttempt(known, key, pair)) return .{ .decided = known };
                    return .{ .decided = .{ .incomplete = .{
                        .key = key.raw(),
                        .reason = .origin,
                    } } };
                },
                .cursor => .operational,
                .retry => |reason| reason,
            };
            self.* = self.next(reason) orelse
                return .{ .decided = .{ .incomplete = .{ .key = key.raw(), .reason = .capture } } };
            return .retry;
        }
    };

    pub const Next = union(enum) { decided: Verdict, retry };

    pub fn deinit(self: *Replays, a: std.mem.Allocator) void {
        self.runs.deinit(a);
    }

    fn live(self: *const Replays, key: Id) bool {
        const run = self.runs.get(key) orelse return false;
        return run.live;
    }

    fn paced(self: *const Replays, key: Id) bool {
        const run = self.runs.get(key) orelse return false;
        return run.failures != 0 or run.stalls != 0 or run.cpu_us != verification.whole_cpu_us;
    }

    fn grant(self: *const Replays, key: Id) Run {
        return self.runs.get(key) orelse .{};
    }

    fn reserve(self: *Replays, a: std.mem.Allocator, key: Id) !Run {
        const entry = try self.runs.getOrPut(a, key);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        std.debug.assert(!entry.value_ptr.live);
        entry.value_ptr.live = true;
        return entry.value_ptr.*;
    }

    fn release(self: *Replays, key: Id) void {
        if (self.runs.getPtr(key)) |run| run.live = false;
    }

    fn forget(self: *Replays, key: Id) void {
        _ = self.runs.remove(key);
    }

    pub fn settle(
        self: *Replays,
        a: std.mem.Allocator,
        key: Key,
        pair: Pair,
        output: runner.Output,
    ) !Next {
        var run = self.grant(key);
        const result = run.decide(key, pair, output);
        if (result == .retry) try self.runs.put(a, key, run) else self.forget(key);
        return result;
    }
};

pub const Unpaired = extern struct {
    task: state.TaskId,
    has_work: u64 = 0,
    work: state.Digest = @splat(0),
    pair: Code,
    witness: Witness,

    pub fn id(task: state.TaskId, key: Id) [16 + @sizeOf(Id)]u8 {
        return task ++ std.mem.toBytes(key);
    }
};

pub const Origin = extern struct {
    artifact: state.Digest,
    image: state.Digest,
    image_bytes: u64,
    runtime: state.Digest,
    runtime_bytes: u64,

    fn id(artifact: state.Digest, image: state.Digest) [64]u8 {
        return artifact ++ image;
    }
};

pub const ReservedOrigin = struct {
    allocator: std.mem.Allocator,
    artifact: state.Digest,
    image: kosmos.Capsule.Reference,
    runtime: union(enum) { stored: state.Reference, encoded: []u8 },

    pub fn deinit(self: ReservedOrigin) void {
        if (self.runtime == .encoded) self.allocator.free(self.runtime.encoded);
    }

    pub fn bind(self: ReservedOrigin, owner: *Owner) !void {
        const runtime = switch (self.runtime) {
            .stored => |ref| ref,
            .encoded => |bytes| try owner.namespace.store.putObject(bytes),
        };
        const id = Origin.id(self.artifact, self.image.digest);
        try owner.put(.origin, &id, Origin{
            .artifact = self.artifact,
            .image = self.image.digest,
            .image_bytes = self.image.bytes,
            .runtime = runtime.digest,
            .runtime_bytes = runtime.bytes,
        });
    }
};

pub const Statistics = struct {
    pairs: u64 = 0,
    publications: u64 = 0,
    refusals: u64 = 0,
    mandatory: u64 = 0,
    selected: u64 = 0,
    overflow: u64 = 0,
    unchecked: u64 = 0,
    agreements: u64 = 0,
    incomplete: u64 = 0,
    holds: u64 = 0,
    hold_nanoseconds: u64 = 0,
    replay_nanoseconds: u64 = 0,
    fenced: u64 = 0,
    suspects: u64 = 0,
    pending: u64 = 0,
    interrupted: u64 = 0,
    residual: u64 = 0,
    lost: u64 = 0,
    first32_publications: u64 = 0,
    first32_publications_compared: u64 = 0,
    first32_refusals: u64 = 0,
    first32_refusals_compared: u64 = 0,
    hold_wall_nanoseconds: u64 = 0,
    probation_publications: u64 = 0,
    probation_publications_compared: u64 = 0,
    probation_publications_omitted: u64 = 0,
    probation_refusals: u64 = 0,
    probation_refusals_compared: u64 = 0,
    probation_refusals_omitted: u64 = 0,
    oldest_pending_age_nanoseconds: u64 = 0,
    evidence_retained_bytes: u64 = 0,
    evidence_high_water_bytes: u64 = 0,
    base_publications: u64 = 0,
    t_share_permille: u64 = 0,
    adaptive_earned_nanoseconds: u64 = 0,
    adaptive_spent_nanoseconds: u64 = 0,
    adaptive_rate_permille: u64 = 0,
    adaptive_opportunities: u64 = 0,
    adaptive_selections: u64 = 0,
    unreconciled_reserved_nanoseconds: u64 = 0,
    unreconciled_selections: u64 = 0,
    escrowed_rights: u64 = 0,
    overrun_nanoseconds: u64 = 0,
};

const StageBinding = struct {
    digest: state.Digest,
    revision: u64,
    role: request_stage.Role = .work,
};

pub const Held = struct {
    cost: u64,
    wall: u64 = 0,
    subject: Subject,
    key: Key,
    pair: Pair,
    record: state.Digest,

    stage: StageBinding,

    fn authorizes(self: Held, subject: Subject, candidate: Certified) bool {
        const attempt = candidate.evidence() orelse return false;
        return contracts.eql(self.subject, subject) and contracts.eql(self.key, attempt.key) and
            contracts.eql(self.pair, candidate.pair) and contracts.eql(self.pair, attempt.pair) and
            contracts.eql(self.record, @import("protean_content").digest(attempt.record));
    }
};

pub fn turnAttempt(operation: ?state.OuterOperation) ?state.OpenAttempt {
    return (operation orelse return null).attempt;
}

pub fn workAttempts(work: @import("workspace_state.zig").Work) [2]?state.OpenAttempt {
    const guard = if (work.guard) |held| turnAttempt(held.reference_operation) else null;
    return .{ turnAttempt(work.outer_operation), guard };
}

pub fn workSlots(work: *@import("workspace_state.zig").Work) [2]?*?state.OuterOperation {
    const guard = if (work.guard) |*held| &held.reference_operation else null;
    return .{ &work.outer_operation, guard };
}

pub fn settledKey(settlement: evaluator.Refusal) ?Key {
    return switch (settlement) {
        .captured => |held| held.key,
        .missing => |lost| if (lost.dropped) |dropped| dropped.key else null,
    };
}

pub fn retryable(err: anyerror) bool {
    return evaluator.Failure.of(err).retryable();
}

pub fn deferrable(err: anyerror) bool {
    return evaluator.Failure.of(err).deferrable();
}

pub fn cutClass(err: anyerror) state.CutClass {
    return if (evaluator.Failure.of(err).transient()) .transient else .deterministic;
}

fn restrictedIncomplete(output: runner.Output, key: Key) runner.Output {
    if (output != .retry or output.retry != .restricted) return output;
    return .{ .verdict = .{ .incomplete = .{ .key = key.raw(), .reason = .capture } } };
}

pub fn matchesAttempt(verdict: Verdict, key: Key, pair: Pair) bool {
    return switch (verdict) {
        .agreement => |v| contracts.eql(key.raw(), v.key) and
            contracts.eql(@as(?Pair, pair), v.pair),
        .mismatch => |v| contracts.eql(key.raw(), v.key) and
            (v.pair == null or contracts.eql(@as(?Pair, pair), v.pair)),
        .incomplete => |v| contracts.eql(key.raw(), v.key),
    };
}

pub const Ruling = enum { agreement, mismatch, unpaired, incomplete };

pub fn ruling(verdict: Verdict) Ruling {
    return switch (verdict) {
        .agreement => .agreement,
        .mismatch => |v| if (v.pair == null) .unpaired else .mismatch,
        .incomplete => .incomplete,
    };
}

fn witnessOf(verdict: Verdict) Witness {
    const m = verdict.mismatch;
    return .{
        .issuer = m.key.issuer,
        .sequence = m.key.sequence,
        .step = m.step,
        .field = @backingInt(m.field),
    };
}
pub const Gate = union(enum) { release: ?Held, suspect, mismatch, incomplete, fenced, deferred };
pub const Point = enum { start, replay, verdict };

const Probe = struct {
    promotion_root: ?state.Digest = null,
    replay_allocator: ?std.mem.Allocator = null,
    crash: ?Point = null,
    cost: ?u64 = null,
    staged: ?*const fn () anyerror!void = null,
    comparing: ?*const fn (*Owner, Subject, Certified) anyerror!void = null,
    agreed: ?*const fn (*Owner, Held) anyerror!void = null,
    releasing: ?*const fn () anyerror!void = null,
    burn: u64 = 0,
    spin: u64 = 0,
    kill: bool = false,
    cpu_limit: ?u64 = null,
    setup: u64 = 0,
    cursor_cpu: u64 = 0,
    completed_cursor: bool = false,
    slice_cost: u64 = 0,
    child_cpu: ?u64 = null,
    suspect_read_failure: ?error{OutOfMemory} = null,
    response_allocator: ?std.mem.Allocator = null,
    tamper: ?*const fn ([]u8) void = null,
    verdict: ?*const fn (Verdict) Verdict = null,
    slice_verdict: ?*const fn (Verdict) Verdict = null,
};

const Program = struct {
    artifact: state.Digest,
    image: kosmos.Capsule.Reference,
    prepared: kosmos.Prepared,
    owned: bool,
};
pub const Selection = extern struct {
    key: Id,
    has_work: u64,
    work: state.Digest,

    fn forSubject(self: Selection, subject: Subject) bool {
        return self.has_work == @intFromBool(subject.work != null) and
            contracts.eql(self.work, subject.work orelse @as(state.Digest, @splat(0)));
    }
};
pub const Authority = extern struct {
    epoch: state.Digest = @splat(0),
    explicit: u64 = 0,
    admitted: u64 = 1,

    pub fn local(self: Authority) bool {
        return self.admitted == 1;
    }
};

const LiveStream = struct {
    row: Stream,
    persisted: ?u64 = null,
    first_grant: u64 = 0,

    fn horizon(self: LiveStream) u64 {
        return self.row.gap *| 2;
    }

    fn observe(self: *LiveStream, instant: u64, clock: [16]u8) void {
        self.persisted = null;
        self.row.opportunities +|= 1;
        if (contracts.eql(self.row.clock, clock)) {
            const last = self.row.observed_at;
            if (instant <= last) return;
            const elapsed = instant - last;
            const gap = self.row.gap;
            if (gap == 0 or elapsed <= self.horizon()) {
                self.row.eligible +|= elapsed;
                self.row.gap = if (gap == 0) elapsed else gap - gap / 4 + elapsed / 4;
            } else {
                self.row.gap = 0;
                self.row.target = 0;
            }
        } else {
            self.row.clock = clock;
            self.row.gap = 0;
        }
        self.row.observed_at = instant;
    }

    fn precedes(self: *const LiveStream, next: *const LiveStream, now: u64, available: u64) bool {
        if (self == next or self.row.gap == 0 or self.first_grant > available) return false;
        if (self.row.target > self.row.opportunities +| 1) return false;
        const age = now -| self.row.observed_at;
        if (age > self.horizon()) return false;
        return self.row.serviceOrder(&next.row) == .lt;
    }
};

fn firstGrant(estimate: u64) u64 {
    return @max(estimate, runner.minimum_charge);
}

const Account = struct {
    clock: [16]u8,
    next_expiry: u64 = std.math.maxInt(u64),
    epoch: state.Digest = @splat(0),
    ledger: Ledger,
    accrued_at: u64 = 0,
    streams: std.AutoArrayHashMapUnmanaged(Code, LiveStream) = .empty,
    reload_service: ?Code = null,

    fn prefers(self: *const Account, next: *const LiveStream, instant: u64) bool {
        const available = self.ledger.unspent();
        for (self.streams.values()) |*other| {
            if (other.precedes(next, instant, available)) return false;
        }
        return true;
    }
};

pub const Accounts = struct {
    tasks: std.AutoHashMapUnmanaged(state.TaskId, Account) = .empty,

    pub fn deinit(self: *Accounts, a: std.mem.Allocator) void {
        var accounts = self.tasks.valueIterator();
        while (accounts.next()) |task| task.streams.deinit(a);
        self.tasks.deinit(a);
    }

    pub fn remove(self: *Accounts, a: std.mem.Allocator, task: state.TaskId) void {
        const removed = self.tasks.fetchRemove(task) orelse return;
        var streams = removed.value.streams;
        streams.deinit(a);
    }
};
const Capture = struct {
    key: Key,
    pair: Pair,
    bytes: u64,
    record: union(enum) {
        retained: []const u8,
        omitted,
    },

    fn of(attempt: Attempt) Capture {
        return .{
            .key = attempt.key,
            .pair = attempt.pair,
            .bytes = attempt.record.len,
            .record = .{ .retained = attempt.record },
        };
    }
};

const Missing = struct { reason: evaluator.MissingCapture, dropped: ?evaluator.Dropped = null };

const Arrival = union(enum) {
    capture: Capture,
    missing: Missing,

    fn key(self: Arrival) ?Key {
        return switch (self) {
            .capture => |held| held.key,
            .missing => |lost| if (lost.dropped) |dropped| dropped.key else null,
        };
    }
};

pub const Overflow = extern struct {
    key: Id,
    pair: Code,
    task: state.TaskId,
    ordinal: u64,
    bytes: u64,
    estimate: u64,
    obligation: Obligation,
    outcome: Outcome,
    has_work: u64,
    work: state.Digest,
    revision: u64,
    boundary: enum(u64) {
        pending_capture_capacity,
        probation_refusal_envelope,
        no_program_slot,
        key_lease_unavailable,
        evidence_unavailable,
    },

    pub fn id(pair: Code, ordinal: u64) [@sizeOf(Code) + @sizeOf(u64)]u8 {
        return std.mem.toBytes(pair) ++ std.mem.toBytes(ordinal);
    }
};

pub const DropScope = struct {
    execution_revision: u64 = 0,
    realization_revision: u64 = 0,
    next_message: u64 = 0,
    cancelled: bool = false,
    scoped: bool = false,

    pub fn forTask(task: state.Task, settling: bool) ?DropScope {
        if (!settling and task.terminal()) return null;
        return .{
            .execution_revision = task.execution_revision,
            .realization_revision = task.realization_revision,
            .cancelled = task.cancellation != null,
            .scoped = true,
        };
    }

    pub fn forWork(work: @import("workspace_state.zig").Work, settling: bool) ?DropScope {
        if (!settling and work.terminal()) return null;
        return .{
            .execution_revision = work.execution_revision,
            .realization_revision = work.realization_revision,
            .cancelled = work.cancellation != null,
            .scoped = true,
        };
    }

    pub fn forResidual(residual: state.ControllerResidual, settling: bool) ?DropScope {
        if (!settling and Owner.residualTerminal(residual)) return null;
        return .{
            .execution_revision = residual.execution_revision,
            .cancelled = residual.cancellation_applied,
            .scoped = true,
        };
    }

    pub fn forBoot(
        task: state.Task,
        succ: state.ControllerSuccession,
        settling: bool,
    ) ?DropScope {
        if (!settling) {
            if (task.terminal() or task.cancellation != null or
                !contracts.eql(task.controller_succession, @as(?state.Digest, succ.id)) or
                succ.phase != .preparing or succ.next_message != task.next_message) return null;
        } else if (succ.phase != .preparing and succ.phase != .ready) return null;
        return .{
            .execution_revision = task.execution_revision,
            .realization_revision = task.realization_revision,
            .next_message = succ.next_message,
            .cancelled = task.cancellation != null,
            .scoped = true,
        };
    }
};

const PendingDrop = extern struct {
    key: Id,
    pair: Code,
    bytes: u64,
    reason: u64,
    execution_revision: u64,
    realization_revision: u64,
    next_message: u64,
    cancelled: u8,
    scoped: u8,
    pad: [6]u8 = @splat(0),

    fn encode(omitted: evaluator.Omission, scope: DropScope) ?PendingDrop {
        const dropped = omitted.dropped orelse return null;
        return .{
            .key = dropped.key,
            .pair = .of(omitted.pair),
            .bytes = dropped.bytes,
            .reason = @backingInt(omitted.reason),
            .execution_revision = scope.execution_revision,
            .realization_revision = scope.realization_revision,
            .next_message = scope.next_message,
            .cancelled = @intFromBool(scope.cancelled),
            .scoped = @intFromBool(scope.scoped),
        };
    }

    fn decodeRow(raw: []const u8) !PendingDrop {
        const row = try decode(PendingDrop, raw);
        if (row.cancelled > 1 or row.scoped > 1 or !std.mem.allEqual(u8, &row.pad, 0))
            return error.CorruptState;
        if (std.enums.fromInt(evaluator.MissingCapture, row.reason) == null)
            return error.CorruptState;
        return row;
    }

    fn matches(self: PendingDrop, cur: DropScope, settling_revision: ?u64) bool {
        if (self.scoped == 0 or !cur.scoped) return true;
        if (self.realization_revision != cur.realization_revision or
            self.next_message != cur.next_message or
            (self.cancelled != 0) != cur.cancelled) return false;
        if (self.execution_revision == cur.execution_revision) return true;
        if (settling_revision) |rev| return self.execution_revision == rev -| 1;
        return false;
    }

    fn omission(self: PendingDrop) !evaluator.Omission {
        const reason = std.enums.fromInt(evaluator.MissingCapture, self.reason) orelse
            return error.CorruptState;
        return .{
            .pair = self.pair.toPair(),
            .reason = reason,
            .dropped = .{ .key = self.key, .bytes = self.bytes },
        };
    }
};

const PublisherAddress = request_stage.Address;

const Pending = struct {
    owner: *Owner,
    subject: Subject,
    key: Key,

    fn flush(self: *Pending) !void {
        try self.owner.decide(self.subject, self.key);
    }
};

const CaptureSpool = struct {
    stream: ?*c.FILE = null,
    end: u64 = 0,

    fn close(self: *CaptureSpool) void {
        if (self.stream) |stream| _ = c.fclose(stream);
        self.* = .{};
    }

    fn file(self: *CaptureSpool) std.Io.File {
        return .{ .handle = c.fileno(self.stream.?), .flags = .{ .nonblocking = false } };
    }

    fn append(self: *CaptureSpool, io: std.Io, bytes: []const u8) !u64 {
        if (self.stream == null) {
            self.stream = c.protean_native_spool() orelse return error.StorageUnavailable;
        }
        const offset = self.end;
        const end = try std.math.add(u64, offset, bytes.len);
        try self.file().writePositionalAll(io, bytes, offset);
        self.end = end;
        return offset;
    }

    fn read(self: *CaptureSpool, io: std.Io, bytes: []u8, offset: u64) !void {
        if (self.stream == null or bytes.len > self.end -| offset) return error.CorruptState;
        if (try self.file().readPositionalAll(io, bytes, offset) != bytes.len)
            return error.CorruptState;
    }
};

const ArrivalOwners = struct {
    id: u64 = 0,
    next: ?*Owner = null,
};

const ArrivalRow = extern struct {
    owner: u64,
    task: state.TaskId,
    work: state.Digest,
    has_work: u64,
    key: Id,

    fn encode(entry: *const Pending) ArrivalRow {
        return .{
            .owner = entry.owner.arrivals.id,
            .task = entry.subject.task,
            .has_work = @intFromBool(entry.subject.work != null),
            .work = entry.subject.work orelse @splat(0),
            .key = entry.key,
        };
    }

    fn decodeEntry(row: ArrivalRow, owner: *Owner) !Pending {
        if (row.has_work > 1 or owner.arrivals.id != row.owner) return error.CorruptState;
        return .{
            .owner = owner,
            .subject = .{ .task = row.task, .work = if (row.has_work == 1) row.work else null },
            .key = row.key,
        };
    }
};

pub const Refusals = struct {
    entries: std.ArrayList(Pending) = .empty,
    count: usize = 0,
    rows: CaptureSpool = .{},
    owners: ?*Owner = null,
    reserve_end: usize = 0,
    flushed: usize = 0,
    epoch: u64 = 0,

    fn append(self: *Refusals, entry: Pending) void {
        const owner = entry.owner;
        if (owner.arrivals.id == 0) {
            const id = if (self.owners) |prior| prior.arrivals.id + 1 else 1;
            owner.arrivals = .{ .id = id, .next = self.owners };
            self.owners = owner;
        }
        self.entries.appendAssumeCapacity(entry);
        self.count += 1;
    }

    fn clearEntries(self: *Refusals) void {
        self.rows.close();
        self.entries.clearRetainingCapacity();
        self.count = 0;
        self.flushed = 0;
    }

    pub fn clear(self: *Refusals) void {
        if (self.owners == null) return;
        self.clearEntries();
        while (self.owners) |owner| {
            self.owners = owner.arrivals.next;
            owner.arrivals = .{};
        }
    }

    fn detach(self: *Refusals, target: *Owner) void {
        if (target.arrivals.id == 0) return;
        var link: *?*Owner = &self.owners;
        while (link.*) |owner| {
            if (owner == target) {
                link.* = owner.arrivals.next;
                owner.arrivals = .{};
                return;
            }
            link = &owner.arrivals.next;
        }
        target.arrivals = .{};
    }

    pub fn acceptStage(self: *Refusals) void {
        if (self.count == 0) return;
        std.debug.assert(self.flushed == self.count);
        self.clearEntries();
    }

    fn reserve(self: *Refusals, a: std.mem.Allocator) !void {
        if (self.entries.items.len < self.reserve_end) return;
        if (self.entries.items.len + 2 > arrival_capacity) try self.spill();
        const needed = self.entries.items.len + 2;
        if (needed > self.entries.capacity) {
            const grown = @min(arrival_capacity, @max(needed, self.entries.capacity * 2));
            try self.entries.ensureTotalCapacityPrecise(a, grown);
        }
        self.reserve_end = self.entries.capacity - 1;
    }

    fn spill(self: *Refusals) !void {
        var written: usize = 0;
        defer {
            const tail = self.entries.items[written..];
            @memmove(self.entries.items[0..tail.len], tail);
            self.entries.items.len = tail.len;
        }
        for (self.entries.items) |*entry| {
            const row = ArrivalRow.encode(entry);
            _ = try self.rows.append(entry.owner.io, std.mem.asBytes(&row));
            written += 1;
        }
    }

    fn entryAt(self: *Refusals, io: std.Io, index: usize) !Pending {
        std.debug.assert(index < self.count);
        const prefix = self.count - self.entries.items.len;
        if (index >= prefix) return self.entries.items[index - prefix];
        var row: ArrivalRow = undefined;
        const offset = try std.math.mul(u64, index, @sizeOf(ArrivalRow));
        try self.rows.read(io, std.mem.asBytes(&row), offset);
        var next = self.owners;
        while (next) |owner| : (next = owner.arrivals.next) {
            if (owner.arrivals.id == row.owner) return row.decodeEntry(owner);
        }
        return error.CorruptState;
    }

    pub fn deinit(self: *Refusals, allocator: std.mem.Allocator) void {
        self.clear();
        self.entries.deinit(allocator);
    }

    pub fn flush(self: *Refusals, namespace: *Namespace) !void {
        if (self.count == 0) return;
        try namespace.store.writing();
        if (self.epoch != namespace.store.transition_epoch) {
            self.flushed = 0;
            self.epoch = namespace.store.transition_epoch;
        }
        errdefer namespace.store.rollback();
        const owner = self.owners.?;
        while (self.flushed < self.count) : (self.flushed += 1) {
            var entry = try self.entryAt(owner.io, self.flushed);
            try entry.flush();
        }
    }
};
const Compared = struct { verdict: ?Verdict, cost: u64 };

const HoldRun = struct {
    publisher: request_stage.Publisher,
    key: Key,
    pair: Pair,
    record: state.Digest,
    binding: StageBinding,
};

const Adaptive = struct { job: Job, right: Slice, closed: u64 };

pub const Ticket = struct {
    setup: u64,
    issued: std.Io.Timestamp = .zero,
    run: union(enum) { probation: Job, adaptive: Adaptive, hold: HoldRun },
};

pub const Verifier = verification.Verifications(Ticket);

pub const VerificationTurn = struct {
    progressed: bool = false,
    yield_adaptive: bool = false,
};

const SliceProgress = enum {
    launched,
    settled,
    yielded,

    fn of(output: runner.Output) SliceProgress {
        return if (output == .retry and output.retry == .operational) .yielded else .settled;
    }
};

pub const RequestHolds = struct {
    stages: std.AutoHashMapUnmanaged(request_stage.Publisher, Progress) = .empty,
    changes: std.AutoHashMapUnmanaged(request_stage.Publisher, ?state.Digest) = .empty,

    const Progress = struct {
        key: Key,
        binding: StageBinding,
        started: bool = false,
        waiting: bool = false,
        run: Replays.Run = .{},
        verdict: ?Verdict = null,
        cost: u64 = 0,
        wall: u64 = 0,
    };

    pub fn deinit(self: *RequestHolds, a: std.mem.Allocator) void {
        self.stages.deinit(a);
        self.changes.deinit(a);
    }

    pub fn bindInitial(
        self: *RequestHolds,
        a: std.mem.Allocator,
        publisher: request_stage.Publisher,
        key: Key,
        initial: []const u8,
        checkpoint: []const u8,
    ) !void {
        std.debug.assert(publisher.child != null and publisher.roleOf() == .work);
        const held = self.stages.getPtr(publisher) orelse return;
        if (self.changes.contains(publisher) or !contracts.eql(held.key, key)) return;
        const digest = @import("protean_content").digest;
        if (!contracts.eql(held.binding.digest, digest(initial))) return;
        try self.changes.put(a, publisher, digest(checkpoint));
    }

    pub fn retire(
        self: *RequestHolds,
        a: std.mem.Allocator,
        subject: request_stage.Publisher,
        raw: ?[]const u8,
    ) !void {
        const held = self.stages.getPtr(subject) orelse return;
        if (raw) |bytes| {
            const expected = if (self.changes.get(subject)) |change|
                change orelse return
            else
                held.binding.digest;
            const digest = @import("protean_content").digest(bytes);
            if (contracts.eql(digest, expected)) return;
        }
        try self.changes.put(a, subject, null);
    }

    pub fn retireTask(self: *RequestHolds, a: std.mem.Allocator, task: state.TaskId) !void {
        var subjects = self.stages.keyIterator();
        while (subjects.next()) |subject| {
            if (contracts.eql(subject.task, task)) try self.changes.put(a, subject.*, null);
        }
    }

    pub fn retireTaskControl(self: *RequestHolds, a: std.mem.Allocator, task: state.TaskId) !void {
        var subjects = self.stages.keyIterator();
        while (subjects.next()) |subject| {
            if (!contracts.eql(subject.task, task)) continue;
            if (subject.child == null or subject.child.?.role == .boot)
                try self.changes.put(a, subject.*, null);
        }
    }

    pub fn comparingRoot(self: *const RequestHolds, task: state.TaskId) bool {
        var entries = self.stages.iterator();
        while (entries.next()) |entry| {
            const subject = entry.key_ptr.*;
            if (!contracts.eql(subject.task, task)) continue;
            if (subject.child != null and subject.child.?.role != .boot) continue;
            if (entry.value_ptr.started or entry.value_ptr.waiting) return true;
        }
        return false;
    }

    pub fn finish(self: *RequestHolds, accepted: bool) void {
        if (self.changes.count() == 0) return;
        defer self.changes.clearRetainingCapacity();
        if (!accepted) return;
        var changes = self.changes.iterator();
        while (changes.next()) |entry| {
            const subject = entry.key_ptr.*;
            if (entry.value_ptr.*) |digest| {
                self.stages.getPtr(subject).?.binding.digest = digest;
            } else _ = self.stages.remove(subject);
        }
    }

    fn lookup(self: *RequestHolds, pending: HoldRun) ?*Progress {
        const held = self.stages.getPtr(pending.publisher) orelse return null;
        if (!contracts.eql(held.key, pending.key) or
            !contracts.eql(held.binding.digest, pending.binding.digest)) return null;
        const control_bound =
            pending.publisher.child == null or pending.publisher.child.?.role == .boot;
        if (control_bound and held.binding.revision != pending.binding.revision) return null;
        return held;
    }

    fn reserve(self: *RequestHolds, a: std.mem.Allocator, pending: HoldRun) !*Progress {
        if (self.lookup(pending)) |held| return held;
        const entry = try self.stages.getOrPut(a, pending.publisher);
        entry.value_ptr.* = .{ .key = pending.key, .binding = pending.binding };
        return entry.value_ptr;
    }
};

const ReplayComparison = union(enum) {
    replayed: Compared,
    unreplayable: u64,
    deferred: struct { err: anyerror, cost: u64 },
};
const Floor = struct { at: u64 = 0, owed: u64 = 0, overrun: u64 = 0 };

pub const Owner = struct {
    allocator: std.mem.Allocator,
    namespace: *Namespace,
    host: *kosmos.Host,
    io: std.Io,
    hold: bool,
    session: [16]u8,
    frozen: ?u64 = null,
    arrivals: ArrivalOwners = .{},
    floor: Floor = .{},
    programs: [program_capacity]?Program = @splat(null),
    probe: if (builtin.is_test) Probe else void = if (builtin.is_test) .{} else {},
    observer: replay_seam.Hook = replay_seam.none,
    epoch: [16]u8 = @splat(0),
    verifier: Verifier,
    stale_holds: u64 = 0,
    selection_failures: u64 = 0,

    pub fn init(
        a: std.mem.Allocator,
        namespace: *Namespace,
        host: *kosmos.Host,
        io: std.Io,
        hold: bool,
    ) !Owner {
        var self: Owner = .{
            .allocator = a,
            .namespace = namespace,
            .host = host,
            .io = io,
            .hold = hold,
            .session = undefined,
            .verifier = .init(io),
        };
        try io.randomSecure(&self.session);
        try io.randomSecure(&self.epoch);
        try self.importPolicies();
        _ = try self.runnableJobs();
        try namespace.fences.acquire(namespace, host);
        return self;
    }

    pub fn deinit(self: *Owner) !void {
        defer self.releaseResources();
        if (self.namespace.store.fenced) {
            self.namespace.refusals.clear();
            return;
        }
        if (self.arrivals.id != 0) {
            self.namespace.barrier() catch |err| {
                self.namespace.store.fence();
                self.namespace.refusals.clear();
                return err;
            };
            self.namespace.refusals.detach(self);
        }
    }

    pub fn abandon(self: *Owner) void {
        self.deinit() catch |err| {
            std.log.err("certification settlement failed during cleanup: {s}", .{@errorName(err)});
        };
    }

    fn releaseResources(self: *Owner) void {
        self.discardVerifications();
        for (&self.programs) |*slot| if (slot.*) |held| {
            if (held.owned) self.host.releasePrepared(held.prepared) catch |err| {
                std.log.err("certification program release failed: {s}", .{@errorName(err)});
            };
            slot.* = null;
        };
        self.namespace.fences.release(self.host);
    }

    pub fn certifier(self: *Owner) evaluator.Certifier {
        return self.certifierFor(.work);
    }

    pub fn certifierFor(self: *Owner, comptime role: request_stage.Role) evaluator.Certifier {
        const Selector = struct {
            fn select(
                context: *anyopaque,
                subject: Subject,
                pair: Pair,
                source: Source,
            ) anyerror!evaluator.CaptureSelection {
                const owner: *Owner = @ptrCast(@alignCast(context));
                errdefer owner.selection_failures +%= 1;
                return owner.selectAttempt(.of(subject, role), pair, source);
            }
        };
        return .{
            .context = self,
            .select = Selector.select,
            .hold = holdFor,
            .surrender = surrender,
            .release = releaseCustody,
        };
    }

    fn holdFor(context: *anyopaque, subject: Subject) anyerror!bool {
        const self: *Owner = @ptrCast(@alignCast(context));
        return self.currentHold(subject.task);
    }

    pub fn settleIn(
        self: *Owner,
        subject: Subject,
        revision: u64,
        settlement: evaluator.Refusal,
        image: state.Digest,
    ) !void {
        try self.settleFor(.of(subject, .work), revision, settlement, image);
    }

    pub fn settleFor(
        self: *Owner,
        publisher: request_stage.Publisher,
        revision: u64,
        settlement: evaluator.Refusal,
        image: state.Digest,
    ) !void {
        try self.settleTurn(publisher, revision, settlement, image, .release);
    }

    fn dropScope(
        self: *Owner,
        publisher: request_stage.Publisher,
        settling: bool,
    ) !?DropScope {
        return readDropScope(self.allocator, &self.namespace.store, publisher, settling);
    }

    fn readDropScope(
        a: std.mem.Allocator,
        store: *@import("store.zig").Store,
        publisher: request_stage.Publisher,
        settling: bool,
    ) !?DropScope {
        var root = store.decodedTask(a, publisher.task) catch |err|
            return if (err == error.UnknownTask) .{} else err;
        defer root.deinit();
        const task = root.value;
        const child = publisher.child orelse return DropScope.forTask(task, settling);
        const item = child.work;
        return switch (child.role) {
            .work => blk: {
                const Work = @import("workspace_state.zig").Work;
                var held = try parkRecord(Work, "workspace_work", store, a, item, task.id) orelse
                    break :blk .{};
                defer held.deinit();
                break :blk DropScope.forWork(held.value, settling);
            },
            .residual => blk: {
                const Res = state.ControllerResidual;
                var held = try parkRecord(
                    Res,
                    "controller_residual",
                    store,
                    a,
                    item,
                    task.id,
                ) orelse break :blk .{};
                defer held.deinit();
                break :blk DropScope.forResidual(held.value, settling);
            },
            .boot => bootDropScope(a, store, task, item, settling),
        };
    }

    fn bootDropScope(
        a: std.mem.Allocator,
        store: *@import("store.zig").Store,
        task: state.Task,
        item: state.Digest,
        settling: bool,
    ) !?DropScope {
        const Succ = state.ControllerSuccession;
        var held = try parkRecord(
            Succ,
            "controller_succession",
            store,
            a,
            item,
            task.id,
        ) orelse return .{};
        defer held.deinit();
        return DropScope.forBoot(task, held.value, settling);
    }

    pub fn archiveDrops(
        a: std.mem.Allocator,
        store: *@import("store.zig").Store,
        task: state.TaskId,
    ) ![]state.ArchiveDrop {
        var drops: std.ArrayList(state.ArchiveDrop) = .empty;
        errdefer drops.deinit(a);
        var query = try store.database.prepare(
            "SELECT id,body FROM certification WHERE kind=? AND substr(id,1,16)=? ORDER BY id",
            &.{ .{ .integer = @backingInt(Kind.pending_drop) }, .{ .blob = &task } },
        );
        defer query.deinit();
        while (try query.step() == .row) {
            const publisher = try request_stage.publisherOf(try query.bytes(0));
            const row = try PendingDrop.decodeRow(try query.bytes(1));
            const scope = try readDropScope(store.allocator, store, publisher, false) orelse
                continue;
            if (!scope.scoped or !row.matches(scope, null)) continue;
            try drops.append(a, .{
                .child = publisher.child,
                .scope = scope,
                .report = try row.omission(),
            });
        }
        return drops.toOwnedSlice(a);
    }

    pub fn restoreDrop(self: *Owner, task: state.TaskId, drop: state.ArchiveDrop) !void {
        const publisher: request_stage.Publisher = .{ .task = task, .child = drop.child };
        const scope = try self.dropScope(publisher, false) orelse return error.InvalidArchive;
        if (!scope.scoped or !contracts.eql(scope, drop.scope)) return error.InvalidArchive;
        try self.stagePendingDropScoped(publisher, drop.report, scope);
    }

    pub fn stagePendingDropScoped(
        self: *Owner,
        publisher: request_stage.Publisher,
        omitted: evaluator.Omission,
        scope: ?DropScope,
    ) !void {
        const held = scope orelse return;
        const row = PendingDrop.encode(omitted, held) orelse return;
        const addr = PublisherAddress.of(publisher);
        try self.put(.pending_drop, addr.slice(), row);
    }

    pub fn stagePendingDrop(
        self: *Owner,
        publisher: request_stage.Publisher,
        omitted: evaluator.Omission,
    ) !void {
        try self.stagePendingDropScoped(publisher, omitted, try self.dropScope(publisher, false));
    }

    pub fn persistPendingDropScoped(
        self: *Owner,
        publisher: request_stage.Publisher,
        omitted: evaluator.Omission,
        scope: ?DropScope,
    ) !void {
        const held = scope orelse return;
        const row = PendingDrop.encode(omitted, held) orelse return;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        const addr = PublisherAddress.of(publisher);
        try self.put(.pending_drop, addr.slice(), row);
        try self.namespace.commit("certification.pending-drop");
    }

    pub fn persistPendingDrop(
        self: *Owner,
        publisher: request_stage.Publisher,
        omitted: evaluator.Omission,
    ) !void {
        if (omitted.dropped == null) return;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        const scope = try self.dropScope(publisher, false) orelse return;
        const row = PendingDrop.encode(omitted, scope) orelse return;
        const addr = PublisherAddress.of(publisher);
        try self.put(.pending_drop, addr.slice(), row);
        try self.namespace.commit("certification.pending-drop");
    }

    pub fn pendingDrop(
        self: *Owner,
        publisher: request_stage.Publisher,
    ) !?evaluator.Omission {
        const addr = PublisherAddress.of(publisher);
        const raw = try self.body(.pending_drop, addr.slice(), self.allocator) orelse
            return null;
        defer self.allocator.free(raw);
        const row = try PendingDrop.decodeRow(raw);
        const cur = try self.dropScope(publisher, false) orelse return null;
        if (!row.matches(cur, null)) return null;
        return try row.omission();
    }

    fn pendingDropSettling(
        self: *Owner,
        publisher: request_stage.Publisher,
        revision: u64,
        outcome: Outcome,
    ) !?evaluator.Omission {
        const addr = PublisherAddress.of(publisher);
        const raw = try self.body(.pending_drop, addr.slice(), self.allocator) orelse
            return null;
        defer self.allocator.free(raw);
        const row = try PendingDrop.decodeRow(raw);
        const cur = try self.dropScope(publisher, true) orelse return null;
        const settling_revision: ?u64 = if (outcome == .publication and
            (publisher.child == null or publisher.roleOf() != .boot)) revision else null;
        if (!row.matches(cur, settling_revision)) return null;
        return try row.omission();
    }

    pub fn clearPendingDrop(self: *Owner, publisher: request_stage.Publisher) !void {
        const addr = PublisherAddress.of(publisher);
        try self.namespace.store.deleteCertification(
            @backingInt(Kind.pending_drop),
            addr.slice(),
        );
    }

    pub fn persistClearPendingDrop(
        self: *Owner,
        publisher: request_stage.Publisher,
    ) !void {
        const addr = PublisherAddress.of(publisher);
        const raw = try self.body(.pending_drop, addr.slice(), self.allocator) orelse return;
        self.allocator.free(raw);
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        try self.clearPendingDrop(publisher);
        try self.namespace.commit("certification.pending-drop-clear");
    }

    pub fn syncPendingDrop(
        self: *Owner,
        publisher: request_stage.Publisher,
        live_dropped: ?evaluator.Omission,
        recaptured: bool,
    ) !void {
        if (live_dropped) |dropped| return self.persistPendingDrop(publisher, dropped);
        if (recaptured) return self.persistClearPendingDrop(publisher);
    }

    pub fn restoreOmission(
        saved_drop: ?evaluator.Omission,
        resume_omission: ?evaluator.Omission,
        pending_drop: ?evaluator.Omission,
    ) ?evaluator.Omission {
        if (saved_drop) |dropped| return dropped;
        if (pending_drop) |saved| {
            if (resume_omission) |base| {
                var merged = base;
                merged.dropped = saved.dropped;
                return merged;
            }
            var drop = saved;
            drop.reason = .unpaired_drop;
            return drop;
        }
        return resume_omission;
    }

    pub const GuardDivergenceCheck = enum { agreement, mismatch, deferred, incomplete };

    pub fn checkGuardDivergence(
        self: *Owner,
        subject: Subject,
        attempt: evaluator.Attempt,
        source: evaluator.Source,
    ) !GuardDivergenceCheck {
        const replayed = self.foreground(
            attempt.pair.artifact,
            source,
            attempt.record,
        ) catch |err| return if (deferrable(err)) .deferred else err;
        const compared = switch (replayed) {
            .replayed => |result| result,
            .unreplayable => return .incomplete,
            .deferred => return .deferred,
        };
        const verdict = compared.verdict orelse return .incomplete;
        if (!matchesAttempt(verdict, attempt.key, attempt.pair)) return .incomplete;
        return switch (ruling(verdict)) {
            .agreement => .agreement,
            .mismatch => mismatch: {
                try self.reject(attempt.key, attempt.pair, verdict);
                break :mismatch .mismatch;
            },
            .unpaired => unpaired: {
                try self.persistUnpaired(subject, attempt.key, attempt.pair, verdict);
                break :unpaired .incomplete;
            },
            .incomplete => .incomplete,
        };
    }

    pub fn settleTurn(
        self: *Owner,
        publisher: request_stage.Publisher,
        revision: u64,
        settlement: evaluator.Refusal,
        image: state.Digest,
        local: request_stage.LocalStage,
    ) !void {
        std.debug.assert(self.namespace.store.transaction);
        const pair = switch (settlement) {
            inline else => |value| value.pair,
        };
        const arrival: Arrival = switch (settlement) {
            .missing => |omitted| .{ .missing = .{
                .reason = omitted.reason,
                .dropped = omitted.dropped,
            } },
            .captured => |attempt| .{ .capture = Capture.of(attempt) },
        };
        const settled = try self.record(
            publisher,
            revision,
            pair,
            .unobserved,
            arrival,
            image,
            .refusal,
            null,
        );
        if (settled) |key|
            try request_stage.settleKey(&self.namespace.store, publisher, key, local);
    }

    pub fn registerSettlement(
        self: *Owner,
        settlement: evaluator.Refusal,
        source: Source,
    ) !?ReservedOrigin {
        if (settlement != .captured) return null;
        const artifact = settlement.captured.pair.artifact;
        if (try self.register(artifact, source)) return null;
        return self.reserveOrigin(artifact, source);
    }

    pub fn keyIssuer(self: *const Owner) u64 {
        return AttemptKeys.issuer(self.namespace);
    }

    pub fn fenced(self: *Owner, pair: Pair) !bool {
        return Certification.fenced(self.host, pair);
    }

    fn importPolicies(self: *Owner) !void {
        const store = &self.namespace.store;
        const rows = try store.certifications(self.allocator, @backingInt(Kind.policy));
        defer free(self.allocator, rows);
        for (rows) |row| try self.rememberHold((try decode(Policy, row)).task);
    }

    fn rememberHold(self: *Owner, task: state.TaskId) !void {
        try self.namespace.stageHold(task);
    }

    pub fn holds(self: *const Owner, task: state.TaskId) bool {
        return self.hold or self.namespace.hasHold(task);
    }

    pub fn adoptHold(self: *Owner, task: state.TaskId) !void {
        try self.put(.policy, &task, Policy{ .task = task });
        try self.rememberHold(task);
    }

    pub fn admit(self: *Owner, task: state.TaskId) !void {
        if (self.hold) try self.adoptHold(task);
    }

    pub fn pairState(self: *Owner, pair: Pair) !PairState {
        const code: Code = .of(pair);
        const bytes = try self.namespace.store.certification(
            self.allocator,
            @backingInt(Kind.pair),
            std.mem.asBytes(&code),
        ) orelse return .{ .pair = code };
        defer self.allocator.free(bytes);
        return PairState.fromRow(bytes);
    }

    pub fn exportState(self: *Owner) !ExportState {
        const raw = try self.body(.export_state, ExportState.id, self.allocator) orelse return .{};
        defer self.allocator.free(raw);
        const value = try decode(ExportState, raw);
        if (value.pending < value.committed or value.pending - value.committed > 1)
            return error.CorruptState;
        return value;
    }

    fn countPublication(self: *Owner, artifact: state.Digest) !void {
        const raw = try self.body(.artifact_usage, &artifact, self.allocator);
        defer if (raw) |bytes| self.allocator.free(bytes);
        var usage: ArtifactUsage = if (raw) |bytes| try decode(ArtifactUsage, bytes) else .{
            .artifact = artifact,
        };
        if (!contracts.eql(usage.artifact, artifact)) return error.CorruptState;
        const interval = (try self.exportState()).pending;
        if (usage.interval != interval) usage.since = 0;
        usage.interval = interval;
        if (usage.sessions == 0 or !contracts.eql(usage.last_session, self.session)) {
            const db = self.namespace.store.database;
            try db.exec(
                "CREATE TEMP TABLE IF NOT EXISTS promotion_sessions(" ++
                    "session BLOB, artifact BLOB, PRIMARY KEY(session,artifact)) WITHOUT ROWID",
            );
            try db.run("INSERT OR IGNORE INTO temp.promotion_sessions VALUES(?,?)", &.{
                .{ .blob = &self.session }, .{ .blob = &artifact },
            });
            usage.sessions = try std.math.add(u64, usage.sessions, try db.changes());
            usage.last_session = self.session;
        }
        usage.publications = try std.math.add(u64, usage.publications, 1);
        usage.since = try std.math.add(u64, usage.since, 1);
        try self.put(.artifact_usage, &artifact, usage);
    }

    fn put(self: *Owner, comptime kind: Kind, id: []const u8, value: anytype) !void {
        try self.namespace.store.putCertification(@backingInt(kind), id, std.mem.asBytes(&value));
    }

    fn quiescent(self: *Owner) bool {
        const store = &self.namespace.store;
        return !store.transaction and !store.projecting and !store.fenced;
    }

    pub fn lease(self: *Owner) !Key {
        return AttemptKeys.take(self.namespace);
    }

    pub fn now(self: *Owner) u64 {
        if (self.frozen) |instant| return instant;
        return instantOf(std.Io.Clock.awake.now(self.io).nanoseconds);
    }

    fn cpu(self: *Owner) u64 {
        return instantOf(std.Io.Clock.cpu_thread.now(self.io).nanoseconds);
    }

    pub fn register(self: *Owner, artifact: state.Digest, source: Source) !bool {
        if (self.program(artifact, source.image.digest) != null) return true;
        const slot = (try self.vacantProgram()) orelse return false;
        self.install(slot, .{
            .artifact = artifact,
            .image = source.image,
            .prepared = try self.host.derive(source.prepared, .core),
            .owned = true,
        });
        return true;
    }

    pub fn registerResident(self: *Owner, source: Source) !void {
        const described = try Certification.describePrepared(self.host, source.prepared);
        if (self.program(described.artifact, source.image.digest) != null) return;
        const slot = (try self.vacantProgram()) orelse return error.Capacity;
        self.install(slot, .{
            .artifact = described.artifact,
            .image = source.image,
            .prepared = source.prepared,
            .owned = false,
        });
    }

    fn cached(self: *Owner, artifact: state.Digest, image: state.Digest) ?*const Program {
        for (&self.programs) |*slot| if (slot.*) |*known| {
            if (contracts.eql(known.artifact, artifact) and
                contracts.eql(known.image.digest, image)) return known;
        };
        return null;
    }

    fn program(self: *Owner, artifact: state.Digest, image: state.Digest) ?kosmos.Prepared {
        const known = self.cached(artifact, image) orelse return null;
        return known.prepared;
    }

    fn install(self: *Owner, slot: usize, held: Program) void {
        std.debug.assert(self.programs[slot] == null);
        self.programs[slot] = held;
    }

    fn vacantProgram(self: *Owner) !?usize {
        for (self.programs, 0..) |slot, index| if (slot == null) return index;
        const rows = try self.namespace.store.certifications(
            self.allocator,
            @backingInt(Kind.job),
        );
        defer free(self.allocator, rows);
        slots: for (&self.programs, 0..) |*slot, index| {
            const held = slot.*.?;
            if (!held.owned) continue;
            for (rows) |row| {
                const job = try decode(Job, row);
                if (job.phase == .residual or job.obligation == .adaptive) continue;
                if (contracts.eql(job.pair.artifact, held.artifact) and
                    contracts.eql(job.image, held.image.digest)) continue :slots;
            }
            try self.host.releasePrepared(held.prepared);
            slot.* = null;
            return index;
        }
        return null;
    }

    fn recordOrigin(self: *Owner, artifact: state.Digest, image: state.Digest) !void {
        const known = self.cached(artifact, image) orelse return;
        try self.bindOrigin(artifact, .{ .prepared = known.prepared, .image = known.image });
    }

    pub fn bindOrigin(self: *Owner, artifact: state.Digest, source: Source) !void {
        const held = try self.reserveOrigin(artifact, source) orelse return;
        defer held.deinit();
        try held.bind(self);
    }

    fn reserveOrigin(self: *Owner, artifact: state.Digest, source: Source) !?ReservedOrigin {
        const id = Origin.id(artifact, source.image.digest);
        const store = &self.namespace.store;
        if (try store.certification(self.allocator, @backingInt(Kind.origin), &id)) |bytes| {
            self.allocator.free(bytes);
            return null;
        }
        return .{
            .allocator = self.allocator,
            .artifact = artifact,
            .image = source.image,
            .runtime = if (store.objectReference(artifact, null)) |ref|
                .{ .stored = ref }
            else |err| switch (err) {
                error.MissingArtifact => .{ .encoded = try self.encodeRuntime(source.prepared) },
                else => return err,
            },
        };
    }

    fn encodeRuntime(self: *Owner, prepared: kosmos.Prepared) ![]u8 {
        const runtime = try self.host.retainRuntime(prepared);
        defer self.host.releaseRuntime(runtime) catch |err| {
            std.log.err("certification runtime release failed: {s}", .{@errorName(err)});
        };
        return self.host.encodeRuntime(runtime, self.allocator);
    }

    pub const Stored = struct { runtime: []u8, image: []u8 };

    pub fn storedOrigin(
        self: *Owner,
        a: std.mem.Allocator,
        artifact: state.Digest,
        image: state.Digest,
    ) !?Stored {
        const id = Origin.id(artifact, image);
        const encoded = try self.body(.origin, &id, a) orelse return null;
        defer a.free(encoded);
        const origin = try decode(Origin, encoded);
        if (!contracts.eql(origin.runtime, artifact) or !contracts.eql(origin.image, image))
            return null;
        const store = &self.namespace.store;
        const image_ref: state.Reference = .{ .digest = image, .bytes = origin.image_bytes };
        const code_ref: state.Reference = .{ .digest = artifact, .bytes = origin.runtime_bytes };
        const image_bytes = store.object(a, image_ref, null) catch |err|
            return if (err == error.MissingArtifact) null else err;
        if (!contracts.eql(@import("protean_content").digest(image_bytes), image)) {
            a.free(image_bytes);
            return null;
        }
        const runtime_bytes = store.object(a, code_ref, null) catch |err| {
            a.free(image_bytes);
            return if (err == error.MissingArtifact) null else err;
        };
        return .{ .runtime = runtime_bytes, .image = image_bytes };
    }

    const Resolved = union(enum) { prepared: kosmos.Prepared, unavailable, lost };

    fn unresolved(err: anyerror) anyerror!Resolved {
        if (retryable(err)) return .unavailable;
        if (kosmos.Scope.code(err) == error.Busy) return err;
        return .lost;
    }

    fn resolve(self: *Owner, job: Job) !Resolved {
        const artifact = job.pair.artifact;
        if (self.program(artifact, job.image)) |prepared| return .{ .prepared = prepared };
        const stored = try self.storedOrigin(self.allocator, artifact, job.image) orelse
            return .lost;
        defer self.allocator.free(stored.image);
        defer self.allocator.free(stored.runtime);
        const slot = (try self.vacantProgram()) orelse return .unavailable;
        const runtime = self.host.admitRuntime(self.allocator, stored.runtime, artifact) catch |err|
            return unresolved(err);
        defer self.host.releaseRuntime(runtime) catch |err| {
            std.log.err("certification runtime release failed: {s}", .{@errorName(err)});
        };
        const approval = self.host.approval(runtime, self.allocator) catch |err|
            return unresolved(err);
        const policy = approval.policy();
        const prepared =
            self.host.prepareWithRuntime(self.allocator, stored.image, runtime, policy) catch |err|
                return unresolved(err);
        self.install(slot, .{
            .artifact = artifact,
            .image = .{ .digest = job.image, .bytes = stored.image.len },
            .prepared = prepared,
            .owned = true,
        });
        return .{ .prepared = prepared };
    }

    pub fn retain(self: *Owner, attempt: Attempt) !state.OpenAttempt {
        return .{
            .key = attempt.key,
            .artifact = attempt.pair.artifact,
            .compiler = attempt.pair.compiler,
            .code = attempt.pair.code,
            .record = try self.namespace.store.putObject(attempt.record),
        };
    }

    pub fn reopen(self: *Owner, a: std.mem.Allocator, saved: state.OpenAttempt) !Attempt {
        if (try self.fencedAttempt(saved)) return error.AttemptFenced;
        const key = saved.key;
        const pair = retainedPair(saved);
        const bytes = try self.namespace.store.object(a, saved.record, null);
        errdefer a.free(bytes);
        if (!evaluator.matchAttemptRecord(bytes, key, pair)) return error.InvalidArchive;
        return .{ .key = key, .pair = pair, .record = bytes };
    }

    pub fn fencedAttempt(self: *Owner, saved: state.OpenAttempt) !bool {
        return self.fenced(retainedPair(saved));
    }

    pub fn retireAttempt(self: *Owner, subject: Subject, key: Key) !void {
        std.debug.assert(self.namespace.store.transaction);
        try self.namespace.refusals.flush(self.namespace);
        try self.decide(subject, key);
    }

    pub fn retireDisplaced(
        self: *Owner,
        subject: Subject,
        prior: []const ?state.OpenAttempt,
        next: []const ?state.OpenAttempt,
    ) !void {
        for (prior) |held| {
            const attempt = held orelse continue;
            const kept = for (next) |candidate| {
                const value = candidate orelse continue;
                if (contracts.eql(value.key, attempt.key)) break true;
            } else false;
            if (!kept) try self.retireAttempt(subject, attempt.key);
        }
    }

    fn decide(self: *Owner, subject: Subject, key: Key) !void {
        if (self.namespace.custody.get(key)) |resident| {
            if (try self.custodyLive(subject, resident, key)) return;
        }
        const chosen = (try self.selection(subject.task)) orelse return;
        if (!chosen.forSubject(subject) or !contracts.eql(chosen.key, key)) return;
        if (try self.parked(subject, chosen.key)) return;
        _ = try self.takeSelection(.of(subject, .work), key, .attempt, .surrender);
    }

    fn retainedPair(saved: state.OpenAttempt) Pair {
        return .{ .artifact = saved.artifact, .compiler = saved.compiler, .code = saved.code };
    }

    fn selectAttempt(
        self: *Owner,
        publisher: request_stage.Publisher,
        pair: Pair,
        source: Source,
    ) anyerror!evaluator.CaptureSelection {
        if (try self.fenced(pair)) return .skipped;
        const value = try self.pairState(pair);
        const registered = try self.register(pair.artifact, source);
        if (value.needsPublication() and registered) return self.selectMandatory();
        const held = try self.currentHold(publisher.task);
        if (!registered and !held and value.probationary())
            return .{ .omitted = .no_program_slot };
        if (held and value.probationary()) return self.selectMandatory();
        if (try self.adaptiveFor(publisher, pair, value.estimate, self.now())) |key|
            return .{ .selected = key };
        if (held) return self.selectMandatory();
        if (value.probationary()) return .{ .contingent = try self.lease() };
        return .skipped;
    }

    fn selectMandatory(self: *Owner) !evaluator.CaptureSelection {
        return .{ .selected = try self.lease() };
    }

    fn newClock(self: *Owner) ![16]u8 {
        var clock: [16]u8 = undefined;
        try self.io.randomSecure(&clock);
        clock[0] |= 1;
        return clock;
    }

    fn account(self: *Owner, stored: Ledger) !*Account {
        const task = stored.task;
        if (self.namespace.accounts.tasks.getPtr(task)) |held| return held;
        const clock = try self.newClock();
        const entry = try self.namespace.accounts.tasks.getOrPut(self.namespace.allocator, task);
        std.debug.assert(!entry.found_existing);
        entry.value_ptr.* = .{ .ledger = stored, .clock = clock };
        return entry.value_ptr;
    }

    pub fn budgetAuthority(self: *Owner, task: state.TaskId) !Authority {
        const row = try self.body(.adaptive_authority, &task, self.allocator) orelse
            return self.initialBudgetAuthority(task);
        defer self.allocator.free(row);
        const known = try decode(Authority, row);
        if (known.explicit != 1 or known.admitted > 1) return error.CorruptState;
        return known;
    }

    fn initialBudgetAuthority(self: *Owner, task: state.TaskId) !Authority {
        const store = &self.namespace.store;
        var source = try store.database.prepare(
            "SELECT 1 FROM tasks WHERE id=? EXCEPT SELECT 1 FROM local_admissions WHERE task=?",
            &.{ .{ .blob = &task }, .{ .blob = &task } },
        );
        defer source.deinit();
        if (try source.step() == .row) return .{ .admitted = 0 };
        const journal = @import("placement_journal.zig");
        var custody = try journal.custody(store, self.allocator, .{ .task = task }) orelse
            return .{};
        defer custody.deinit();
        return .{ .admitted = @intFromBool(custody.value.phase == .local and
            contracts.eql(custody.value.owner.namespace, self.namespace.identity)) };
    }

    pub fn setBudgetAuthority(
        self: *Owner,
        task: state.TaskId,
        epoch: state.Digest,
        local: bool,
    ) !void {
        try self.stageBudgetAuthority(task, epoch, local);
        try self.namespace.stageAccountEvict(task);
    }

    pub fn stageBudgetAuthority(
        self: *Owner,
        task: state.TaskId,
        epoch: state.Digest,
        local: bool,
    ) !void {
        try self.put(.adaptive_authority, &task, Authority{
            .epoch = epoch,
            .admitted = @intFromBool(local),
            .explicit = 1,
        });
    }

    pub fn freezeBalance(self: *Owner, task: state.TaskId) !Ledger {
        const stored = try self.loadLedger(task);
        if (stored.closed != 0) return stored;
        return (try self.refreshOpenAccount(stored, self.now())).ledger;
    }

    fn refreshAccount(self: *Owner, task: state.TaskId, instant: u64) !?*Account {
        const stored = try self.loadLedger(task);
        if (stored.closed != 0) return null;
        return try self.refreshOpenAccount(stored, instant);
    }

    fn refreshOpenAccount(self: *Owner, stored: Ledger, instant: u64) !*Account {
        std.debug.assert(stored.closed == 0);
        const account_value = try self.account(stored);
        const authority = try self.budgetAuthority(stored.task);
        if (!authority.local() or !contracts.eql(authority.epoch, account_value.epoch)) {
            const clock = try self.newClock();
            account_value.streams.deinit(self.namespace.allocator);
            account_value.* = .{ .ledger = stored, .epoch = authority.epoch, .clock = clock };
        }
        if (account_value.reload_service) |code| {
            if (account_value.streams.getPtr(code)) |window| {
                const pair = code.toPair();
                const id = Stream.id(stored.task, pair);
                const row = try self.storedStream(id, stored.task, pair);
                window.row.setServed(row.totalServed());
            }
            if (self.quiescent()) account_value.reload_service = null;
        }
        if (authority.local()) accrue(account_value, instant);
        account_value.ledger = observedLedger(account_value.ledger, stored);
        return account_value;
    }

    fn observedLedger(local: Ledger, stored: Ledger) Ledger {
        if (stored.closed != 0) return stored;
        var value = local;
        value.spent = stored.spent;
        value.lost = stored.lost;
        value.reserved = stored.reserved;
        value.overrun = stored.overrun;
        value.outstanding = stored.outstanding;
        value.earned = @max(value.earned, stored.earned);
        value.selections = stored.selections;
        return value;
    }

    fn loadLedger(self: *Owner, task: state.TaskId) !Ledger {
        const bytes = try self.namespace.store.certification(
            self.allocator,
            @backingInt(Kind.ledger),
            &task,
        ) orelse return .{ .task = task };
        defer self.allocator.free(bytes);
        return decode(Ledger, bytes);
    }

    pub fn ledger(self: *Owner, task: state.TaskId) !Ledger {
        const stored = try self.loadLedger(task);
        if (self.namespace.accounts.tasks.get(task)) |held| {
            const authority = try self.budgetAuthority(task);
            if (authority.local() and contracts.eql(authority.epoch, held.epoch))
                return observedLedger(held.ledger, stored);
        }
        return stored;
    }

    fn putLedger(self: *Owner, value: Ledger) !void {
        try self.put(.ledger, &value.task, value);
    }

    fn count(self: *Owner, kind: Kind) !u64 {
        var query = try self.namespace.store.database.prepare(
            "SELECT count(*) FROM certification WHERE kind=?",
            &.{.{ .integer = @backingInt(kind) }},
        );
        defer query.deinit();
        if (try query.step() != .row) return error.CorruptState;
        return @intCast(try query.integer(0));
    }

    fn share(elapsed: u64, permille: u64) u64 {
        return elapsed / 1000 * permille + elapsed % 1000 * permille / 1000;
    }

    pub const Due = enum { none, boundary, starved };

    pub fn runnableJobs(self: *Owner) !u64 {
        return (try JobTotals.current(&self.namespace.store)).runnable;
    }

    pub fn due(self: *Owner) Due {
        const instant = self.now();
        const last = self.floor.at;
        self.floor.at = instant;
        const totals = self.namespace.store.job_totals;
        if (totals != null and totals.?.runnable == 0) {
            self.floor = .{ .at = instant };
            return .none;
        }
        if (last == 0 or instant <= last) return .none;
        const credit = share(instant - last, floor_permille);
        const repaid = @min(credit, self.floor.overrun);
        self.floor.overrun -= repaid;
        self.floor.owed = @min(floor_burst, self.floor.owed +| (credit - repaid));
        if (self.floor.overrun != 0 or self.floor.owed == 0) return .none;
        return if (self.floor.owed == floor_burst) .starved else .boundary;
    }

    fn serve(self: *Owner, cost: u64) void {
        const paid = @min(cost, self.floor.owed);
        self.floor.owed -= paid;
        self.floor.overrun +|= cost - paid;
    }

    fn accrue(held: *Account, instant: u64) void {
        if (instant <= held.accrued_at) return;
        defer held.accrued_at = instant;
        const value = &held.ledger;
        if (value.closed != 0 or value.eligible == 0 or held.accrued_at == 0) return;
        value.earned +|= share(instant - held.accrued_at, sampling_permille);
    }

    fn stream(self: *Owner, held: *Account, pair: Pair) !*LiveStream {
        const code = Code.of(pair);
        if (held.streams.getPtr(code)) |known| return known;
        const task = held.ledger.task;
        const row = try self.storedStream(Stream.id(task, pair), task, pair);
        const entry = try held.streams.getOrPut(self.namespace.allocator, code);
        entry.value_ptr.* = .{ .row = row };
        return entry.value_ptr;
    }

    fn pruneStreams(self: *Owner, held: *Account, current: Code, instant: u64) !?*Account {
        if (instant <= held.next_expiry or !self.quiescent()) return held;
        const store = &self.namespace.store;
        const task = held.ledger.task;
        var writing = false;
        defer if (writing) store.rollback();
        for (held.streams.values()) |*window| {
            if (contracts.eql(window.row.pair, current)) continue;
            if (instant <= window.row.observed_at +| window.horizon()) continue;
            if (store.acceptsValidation(window.persisted)) continue;
            if (!writing) {
                try store.begin();
                writing = true;
            }
            try self.putStream(window.row);
        }
        var active = held;
        if (writing) {
            try self.namespace.commit("certification.expired-streams");
            active = self.namespace.accounts.tasks.getPtr(task) orelse return null;
            active.ledger = observedLedger(active.ledger, try self.loadLedger(task));
        }
        active.next_expiry = std.math.maxInt(u64);
        var index = active.streams.count();
        while (index > 0) {
            index -= 1;
            const window = &active.streams.values()[index];
            if (contracts.eql(window.row.pair, current)) continue;
            const expiry = window.row.observed_at +| window.horizon();
            if (instant > expiry) active.streams.swapRemoveAt(index) else {
                active.next_expiry = @min(active.next_expiry, expiry);
            }
        }
        return active;
    }

    fn storedStream(self: *Owner, id: Stream.Address, task: state.TaskId, pair: Pair) !Stream {
        const bytes = try self.body(.adaptive_stream, &id, self.allocator) orelse
            return .{ .task = task, .pair = .of(pair) };
        defer self.allocator.free(bytes);
        const value = try Stream.fromRow(bytes);
        if (!contracts.eql(Stream.id(value.task, value.pair.toPair()), id))
            return error.CorruptState;
        return value;
    }

    fn putStream(self: *Owner, value: Stream) !void {
        try self.put(.adaptive_stream, &Stream.id(value.task, value.pair.toPair()), value);
    }

    pub fn adaptive(
        self: *Owner,
        subject: Subject,
        pair: Pair,
        prediction: u64,
        instant: u64,
    ) !?Key {
        return self.adaptiveFor(.of(subject, .work), pair, prediction, instant);
    }

    fn adaptiveFor(
        self: *Owner,
        publisher: request_stage.Publisher,
        pair: Pair,
        prediction: u64,
        instant: u64,
    ) !?Key {
        const estimate = @max(1, prediction);
        if (!(try self.budgetAuthority(publisher.task)).local()) return null;
        const held = try self.refreshAccount(publisher.task, instant) orelse return null;
        const value = &held.ledger;
        if (value.eligible == 0) {
            var seed: [8]u8 = undefined;
            try self.io.randomSecure(&seed);
            value.eligible = 1;
            value.seed = std.mem.readInt(u64, &seed, .little);
        }
        value.opportunities +|= 1;
        const active = try self.pruneStreams(held, .of(pair), instant) orelse return null;
        const window = try self.stream(active, pair);
        window.first_grant = firstGrant(estimate);
        window.observe(instant, active.clock);
        active.next_expiry = @min(active.next_expiry, window.row.observed_at +| window.horizon());
        if (window.row.target == 0)
            window.row.target = window.row.opportunities +|
                offset(active.ledger, window.*, estimate);
        if (window.row.opportunities < window.row.target) return null;
        if (active.ledger.unspent() < firstGrant(estimate)) return null;
        if (self.namespace.store.fenced) return error.StorageUnavailable;
        if (!self.quiescent()) return null;
        if (!active.prefers(window, instant)) return null;
        if ((try self.accessRight(active, window.row, estimate)) == .busy) return null;
        return self.acquire(publisher, pair, try self.lease(), estimate, instant);
    }

    fn acquire(
        self: *Owner,
        publisher: request_stage.Publisher,
        pair: Pair,
        key: Key,
        estimate: u64,
        instant: u64,
    ) !?Key {
        const subject = publisher.subject();
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        try self.namespace.refusals.flush(self.namespace);
        if (!(try self.budgetAuthority(subject.task)).local()) return null;
        const account_value = try self.refreshAccount(subject.task, instant) orelse return null;
        const value = account_value.ledger;
        if (value.unspent() < firstGrant(estimate)) return null;
        var next = value;
        next.outstanding = key;
        next.selections +|= 1;
        next.reserved = estimate;
        const window = try self.stream(account_value, pair);
        if (!account_value.prefers(window, instant)) return null;
        const access = try self.accessRight(account_value, window.row, estimate);
        switch (access) {
            .busy => return null,
            .exchange => |exchange| try self.surrenderJob(exchange),
            .replace => try self.dropSelection(subject.task),
            .free => {},
        }
        var chosen = window.row;
        chosen.creditServed(estimate);
        chosen.target = 0;
        chosen.selections +|= 1;
        try self.putStream(chosen);
        try self.put(.adaptive_selection, &subject.task, Selection{
            .key = next.outstanding,
            .has_work = @intFromBool(subject.work != null),
            .work = subject.work orelse @splat(0),
        });
        try self.putLedger(next);
        const custody = &self.namespace.custody;
        try custody.ensureUnusedCapacity(self.namespace.allocator, 1);
        try self.namespace.commit("certification.selection");
        custody.putAssumeCapacity(key, publisher.roleOf());
        const refreshed = self.namespace.accounts.tasks.getPtr(subject.task) orelse return key;
        if (access == .exchange) {
            const surrendered = access.exchange.stream;
            if (refreshed.streams.getPtr(surrendered.pair)) |former| {
                former.row = surrendered;
                former.persisted = store.validationStamp();
            }
        }
        if (refreshed.streams.getPtr(.of(pair))) |selected| {
            selected.row = chosen;
            selected.persisted = store.validationStamp();
        }
        return key;
    }

    fn releaseCustody(context: *anyopaque, key: Key) void {
        const self: *Owner = @ptrCast(@alignCast(context));
        _ = self.namespace.custody.remove(key);
    }

    fn custodyLive(
        self: *Owner,
        subject: Subject,
        role: request_stage.Role,
        key: Id,
    ) !bool {
        const store = &self.namespace.store;
        const a = self.allocator;
        if (subject.work == null) {
            if (store.decodedTask(a, subject.task)) |found_root| {
                var root = found_root;
                defer root.deinit();
                if (root.value.terminal()) return false;
            } else |err| if (err != error.UnknownTask) return err;
            const id = state.controllerExecutionIdentity(subject.task);
            var found = try parkRecord(
                state.RootOperation,
                "root_operation",
                store,
                a,
                id,
                subject.task,
            ) orelse return true;
            defer found.deinit();
            return !operationNamesKey(found.value.pending, key);
        }
        const item = subject.work.?;
        switch (role) {
            .work => {
                const Work = @import("workspace_state.zig").Work;
                var held = try parkRecord(
                    Work,
                    "workspace_work",
                    store,
                    a,
                    item,
                    subject.task,
                ) orelse return true;
                defer held.deinit();
                if (!try self.workTaskLive(subject.task, held.value)) return false;
                const guard = held.value.guard;
                return !operationNamesKey(held.value.outer_operation, key) and
                    !(guard != null and operationNamesKey(guard.?.reference_operation, key));
            },
            .residual => {
                var held = try parkRecord(
                    state.ControllerResidual,
                    "controller_residual",
                    store,
                    a,
                    item,
                    subject.task,
                ) orelse return true;
                defer held.deinit();
                if (residualTerminal(held.value)) return false;
                return !operationNamesKey(held.value.outer_operation, key);
            },
            .boot => return self.bootCustodyLive(subject.task, item),
        }
    }

    fn bootCustodyLive(self: *Owner, task: state.TaskId, item: state.Digest) !bool {
        const store = &self.namespace.store;
        const a = self.allocator;
        var root = store.decodedTask(a, task) catch |err|
            return if (err == error.UnknownTask) false else err;
        defer root.deinit();
        if (root.value.terminal() or root.value.cancellation != null or
            state.Blocker.certificationDecided(root.value.blocker)) return false;
        var held = try parkRecord(
            state.ControllerSuccession,
            "controller_succession",
            store,
            a,
            item,
            task,
        ) orelse return root.value.controller_succession == null or
            contracts.eql(root.value.controller_succession, @as(?state.Digest, item));
        defer held.deinit();
        return request_stage.bootMatches(root.value, held.value);
    }

    fn live(self: *Owner, task: state.TaskId, chosen: Selection) !bool {
        const subject: Subject = .{
            .task = task,
            .work = if (chosen.has_work != 0) chosen.work else null,
        };
        if (try self.parked(subject, chosen.key)) return true;
        const role = self.namespace.custody.get(chosen.key) orelse return false;
        return self.custodyLive(subject, role, chosen.key);
    }

    fn parked(self: *Owner, subject: Subject, key: Id) !bool {
        const store = &self.namespace.store;
        const a = self.allocator;
        const task = subject.task;
        if (subject.work == null) {
            const id = state.controllerExecutionIdentity(task);
            const Root = state.RootOperation;
            if (try parkRecord(Root, "root_operation", store, a, id, task)) |found| {
                var root = found;
                defer root.deinit();
                if (try self.opens(root.value.pending, key)) return true;
            }
            return self.stagedSelection(.{ .task = task }, key);
        }
        if (try self.controllerSelection(subject, key, null)) return true;
        return self.workSelection(subject, key);
    }

    fn workTaskLive(
        self: *Owner,
        task: state.TaskId,
        item: @import("workspace_state.zig").Work,
    ) !bool {
        if (item.terminal()) return false;
        var root = self.namespace.store.decodedTask(self.allocator, task) catch |err|
            return if (err == error.UnknownTask) false else err;
        defer root.deinit();
        return !root.value.terminal() or item.cancellation != null;
    }

    fn workLive(
        self: *Owner,
        task: state.TaskId,
        item: @import("workspace_state.zig").Work,
    ) !bool {
        if (state.Blocker.certificationDecided(item.blocker)) return false;
        return self.workTaskLive(task, item);
    }

    fn workSelection(self: *Owner, subject: Subject, key: Id) !bool {
        const store = &self.namespace.store;
        const a = self.allocator;
        const task = subject.task;
        const item = subject.work.?;
        const publisher = request_stage.Publisher.of(subject, .work);
        const Work = @import("workspace_state.zig").Work;
        var held = try parkRecord(Work, "workspace_work", store, a, item, task) orelse
            return self.stagedSelection(publisher, key);
        defer held.deinit();
        if (!try self.workTaskLive(task, held.value)) return false;
        const guard = held.value.guard;
        const open_attempt = try self.opens(held.value.outer_operation, key) or
            (guard != null and try self.opens(guard.?.reference_operation, key));
        if (!open_attempt and (state.Blocker.certificationDecided(held.value.blocker) or
            !try self.stagedSelection(publisher, key))) return false;
        var remote = try @import("placement_journal.zig").remoteWorkState(store, a, task, item);
        defer remote.deinit();
        const latest = remote.latest orelse return true;
        const observed = latest.value.report.?.value.work_state.?;
        return remoteHoldsSelection(observed, held.value.execution_revision, key);
    }

    fn remoteHoldsSelection(
        observed: @import("placement.zig").WorkState,
        held_revision: u64,
        key: Id,
    ) bool {
        if (observed.execution_revision > held_revision) return false;
        return switch (observed.observed_attempt) {
            .none => false,
            .open => |open| contracts.eql(open, key),
        };
    }

    fn controllerSelection(
        self: *Owner,
        subject: Subject,
        key: Id,
        retiring: ?request_stage.Role,
    ) !bool {
        if (retiring != .boot and try self.stagedSelection(.of(subject, .boot), key))
            return true;
        if (retiring == .residual) return false;
        const store = &self.namespace.store;
        const a = self.allocator;
        const task = subject.task;
        const item = subject.work.?;
        const Residual = state.ControllerResidual;
        if (try parkRecord(Residual, "controller_residual", store, a, item, task)) |found| {
            var residual = found;
            defer residual.deinit();
            if (try self.opens(residual.value.outer_operation, key)) return true;
            if (try self.stagedSelection(.of(subject, .residual), key)) return true;
        }
        return false;
    }

    fn residualTerminal(value: state.ControllerResidual) bool {
        return value.outcome_kind == .completed or value.outcome_kind == .failed or
            value.outcome_kind == .cancelled;
    }

    fn stagedSelection(self: *Owner, publisher: request_stage.Publisher, key: Id) !bool {
        const store = &self.namespace.store;
        const stage = request_stage.loadFor(self.allocator, store, publisher) catch |err| {
            if (err != error.PrivateStageUnavailable) return err;
            const saved = try request_stage.stagedKey(self.allocator, store, publisher);
            if (!contracts.eql(saved, @as(?Id, key))) return false;
            const raw = try self.body(.adaptive_arrival, &publisher.task, self.allocator) orelse
                return false;
            defer self.allocator.free(raw);
            if (!contracts.eql(try decode(Id, raw), key)) return false;
            return self.markerLive(publisher);
        };
        var held = stage orelse return false;
        defer held.deinit();
        if (!contracts.eql(held.value.key, @as(?Id, key))) return false;
        if (try self.fenced(held.value.pair.toPair())) return false;
        return self.stageLive(publisher, &held.value);
    }

    fn stageLive(
        self: *Owner,
        publisher: request_stage.Publisher,
        stage: *const request_stage.Stage,
    ) !bool {
        const store = &self.namespace.store;
        const a = self.allocator;
        var root = store.decodedTask(a, publisher.task) catch |err|
            return if (err == error.UnknownTask) false else err;
        defer root.deinit();
        const task = root.value;
        const child = publisher.child orelse return !task.terminal() and
            !state.Blocker.certificationDecided(task.blocker) and task.blocker != .denied and
            !stage.stale(task.revision) and stage.revision == task.execution_revision;
        switch (child.role) {
            .boot => {
                if (state.Blocker.certificationDecided(task.blocker) or
                    stage.stale(task.revision) or stage.revision != task.execution_revision)
                    return false;
                return request_stage.bootCurrent(a, store, task, child.work);
            },
            .residual => {
                const T = state.ControllerResidual;
                const id = child.work;
                var row = try parkRecord(T, "controller_residual", store, a, id, task.id) orelse
                    return false;
                defer row.deinit();
                return !residualTerminal(row.value) and
                    !state.Blocker.certificationDecided(row.value.blocker) and
                    !stage.stale(row.value.control_revision) and
                    stage.revision == row.value.execution_revision;
            },
            .work => {
                const T = @import("workspace_state.zig").Work;
                var row = try parkRecord(T, "workspace_work", store, a, child.work, task.id) orelse
                    return stage.initial() and !task.terminal() and task.cancellation == null;
                defer row.deinit();
                return !row.value.terminal() and
                    !state.Blocker.certificationDecided(row.value.blocker) and
                    !stage.stale(row.value.control_revision) and
                    stage.revision == row.value.execution_revision and
                    (!task.terminal() or row.value.cancellation != null);
            },
        }
    }

    fn markerLive(self: *Owner, publisher: request_stage.Publisher) !bool {
        const store = &self.namespace.store;
        const a = self.allocator;
        var root = store.decodedTask(a, publisher.task) catch |err|
            return if (err == error.UnknownTask) false else err;
        defer root.deinit();
        const task = root.value;
        const child = publisher.child orelse return !task.terminal() and
            !state.Blocker.certificationDecided(task.blocker) and task.blocker != .denied;
        switch (child.role) {
            .boot => {
                if (state.Blocker.certificationDecided(task.blocker)) return false;
                return request_stage.bootCurrent(a, store, task, child.work);
            },
            .residual => {
                const T = state.ControllerResidual;
                const id = child.work;
                var row = try parkRecord(T, "controller_residual", store, a, id, task.id) orelse
                    return false;
                defer row.deinit();
                return !residualTerminal(row.value) and
                    !state.Blocker.certificationDecided(row.value.blocker);
            },
            .work => {
                const T = @import("workspace_state.zig").Work;
                var row = try parkRecord(T, "workspace_work", store, a, child.work, task.id) orelse
                    return false;
                defer row.deinit();
                return !row.value.terminal() and
                    !state.Blocker.certificationDecided(row.value.blocker) and
                    (!task.terminal() or row.value.cancellation != null);
            },
        }
    }

    fn carriedRemoteWork(
        self: *Owner,
        subject: Subject,
        key: Id,
        item: @import("workspace_state.zig").Work,
    ) !bool {
        if (item.terminal() or state.Blocker.certificationDecided(item.blocker)) return false;
        if (!try self.carriedArrivalMatch(subject.task, key)) return false;
        if (try self.childKeyBacked(subject, key)) return false;
        const store = &self.namespace.store;
        if (try request_stage.present(store, .of(subject, .work))) return false;
        var root = store.decodedTask(self.allocator, subject.task) catch |err|
            return if (err == error.UnknownTask) false else err;
        defer root.deinit();
        return !root.value.terminal() or item.cancellation != null;
    }

    pub fn reconcileRemoteWork(
        self: *Owner,
        subject: Subject,
        observed: @import("placement.zig").WorkState,
    ) !void {
        const item = subject.work orelse return;
        const chosen = try self.selection(subject.task) orelse return;
        if (!chosen.forSubject(subject)) return;
        if (self.namespace.custody.get(chosen.key)) |resident| {
            if (try self.custodyLive(subject, resident, chosen.key)) return;
        }
        if (try self.controllerSelection(subject, chosen.key, null)) return;
        if (try self.siblingCarriedArrival(subject, chosen.key, .work)) return;
        const publisher = request_stage.Publisher.of(subject, .work);
        const store = &self.namespace.store;
        const Work = @import("workspace_state.zig").Work;
        var held = try parkRecord(
            Work,
            "workspace_work",
            store,
            self.allocator,
            item,
            subject.task,
        ) orelse {
            if (!try self.stagedSelection(publisher, chosen.key))
                try self.forfeit(subject.task, chosen.key);
            return;
        };
        defer held.deinit();
        if (!try self.workTaskLive(subject.task, held.value)) {
            try self.forfeit(subject.task, chosen.key);
            return;
        }
        const guard = held.value.guard;
        const open_attempt = try self.opens(held.value.outer_operation, chosen.key) or
            (guard != null and try self.opens(guard.?.reference_operation, chosen.key));
        const decided = state.Blocker.certificationDecided(held.value.blocker);
        const staged_or_carried = !decided and
            (try self.stagedSelection(publisher, chosen.key) or
                try self.carriedRemoteWork(subject, chosen.key, held.value));
        const held_here = open_attempt or staged_or_carried;
        const remote_ok = remoteHoldsSelection(observed, held.value.execution_revision, chosen.key);
        if (!held_here or !remote_ok)
            try self.forfeit(subject.task, chosen.key);
    }

    fn parkRecord(
        comptime T: type,
        comptime kind: []const u8,
        store: *@import("store.zig").Store,
        a: std.mem.Allocator,
        id: state.Digest,
        task: state.TaskId,
    ) !?@import("protean_contracts").Decoded(T) {
        const bytes = try store.recordBytes(a, kind, id, task) orelse return null;
        defer a.free(bytes);
        return try contracts.decodeOwned(T, a, bytes);
    }

    fn opens(self: *Owner, operation: ?state.OuterOperation, key: Id) !bool {
        const attempt = (operation orelse return false).attempt orelse return false;
        if (!contracts.eql(attempt.key, key)) return false;
        const pair: Pair = .{
            .artifact = attempt.artifact,
            .compiler = attempt.compiler,
            .code = attempt.code,
        };
        return !try self.fenced(pair);
    }

    const Exchange = struct { job: Job, stream: Stream };
    const Access = union(enum) { free, busy, replace, exchange: Exchange };

    fn accessRight(
        self: *Owner,
        account_value: *const Account,
        candidate: Stream,
        estimate: u64,
    ) !Access {
        const value = account_value.ledger;
        if (value.outstanding.empty()) return .free;
        const id = std.mem.asBytes(&value.outstanding);
        if (try self.body(.job, id, self.allocator)) |raw| {
            defer self.allocator.free(raw);
            const job = try decode(Job, raw);
            if (!contracts.eql(job.key, value.outstanding) or
                !contracts.eql(job.task, value.task) or
                job.obligation != .adaptive) return error.CorruptState;
            if (!job.unstarted() or self.namespace.replay_active.holds(job.key) or
                contracts.eql(candidate.pair, job.pair) or candidate.eligible == 0) return .busy;
            const pair = job.pair.toPair();
            var previous = if (account_value.streams.getPtr(job.pair)) |active|
                active.row
            else
                try self.storedStream(Stream.id(value.task, pair), value.task, pair);
            if (value.reserved != job.estimate or !previous.debitServed(job.estimate)) return .busy;
            var bid = candidate;
            if (bid.totalServed() != 0) bid.creditServed(estimate);
            if (bid.serviceOrder(&previous) != .lt) return .busy;
            return .{ .exchange = .{ .job = job, .stream = previous } };
        }
        const choice = try self.selection(value.task) orelse return error.CorruptState;
        if (!contracts.eql(choice.key, value.outstanding)) return error.CorruptState;
        const held_live = try self.live(value.task, choice) or
            try self.carriedRemoteWorkSelection(value.task, choice);
        return if (held_live) .busy else .replace;
    }

    fn carriedRemoteWorkSelection(
        self: *Owner,
        task: state.TaskId,
        chosen: Selection,
    ) !bool {
        if (chosen.has_work == 0 or !try self.carriedArrivalMatch(task, chosen.key))
            return false;
        const store = &self.namespace.store;
        const journal = @import("placement_journal.zig");
        var custody = try journal.custody(store, self.allocator, .{
            .task = task,
            .work = chosen.work,
        }) orelse return false;
        defer custody.deinit();
        const remote = custody.value.phase == .away or
            !contracts.eql(custody.value.owner.namespace, self.namespace.identity);
        if (!remote) return false;
        const subject: Subject = .{ .task = task, .work = chosen.work };
        if (try self.childKeyBacked(subject, chosen.key)) return false;
        var root = store.decodedTask(self.allocator, task) catch |err|
            return if (err == error.UnknownTask) false else err;
        defer root.deinit();
        return self.carriedWorkRole(root.value, subject, chosen.key);
    }

    fn surrenderJob(self: *Owner, exchange: Exchange) !void {
        const job = exchange.job;
        try self.put(.adaptive_surrender, std.mem.asBytes(&job.key), job);
        try self.relinquish(job, .surrendered);
        try self.putStream(exchange.stream);
    }

    fn enqueue(self: *Owner, value: *PairState, job: Job) !void {
        const totals = try self.namespace.store.insertJob(job);
        value.admit(job);
        var counters = try self.report();
        if (totals.retained <= counters.evidence_high_water) return;
        counters.evidence_high_water = std.math.lossyCast(u64, totals.retained);
        try self.put(.report, Report.id, counters);
    }

    fn transferService(self: *Owner, job: Job, direction: enum { arrive, leave }) !void {
        if (!job.unstarted()) return;
        const pair = job.pair.toPair();
        var row = try self.storedStream(Stream.id(job.task, pair), job.task, pair);
        switch (direction) {
            .arrive => row.creditServed(job.estimate),
            .leave => row.saturatingDebitServed(job.estimate),
        }
        try self.putStream(row);
    }

    pub fn adopt(self: *Owner, job: Job) !void {
        try self.transferService(job, .arrive);
        var value = try self.pairState(job.pair.toPair());
        try self.enqueue(&value, job);
        try self.put(.pair, std.mem.asBytes(&value.pair), value);
    }

    pub fn relinquish(self: *Owner, job: Job, disposition: enum { moved, surrendered }) !void {
        std.debug.assert(job.obligation == .adaptive);
        if (disposition == .moved) try self.transferService(job, .leave);
        var value = try self.pairState(job.pair.toPair());
        std.debug.assert(value.selected > 0);
        value.selected -= 1;
        if (disposition == .surrendered) {
            value.unchecked += 1;
            try self.releaseExposure(job, false);
        }
        try self.put(.pair, std.mem.asBytes(&value.pair), value);
        const id = std.mem.asBytes(&job.key);
        for ([_]Kind{ .job, .evidence, .adaptive_slice, .adaptive_cursor }) |kind|
            try self.namespace.store.deleteCertification(@backingInt(kind), id);
    }

    fn reclaimClosed(self: *Owner) !void {
        var rows = try self.namespace.store.database.prepare(
            "SELECT id FROM certification WHERE kind=?",
            &.{.{ .integer = @backingInt(Kind.adaptive_selection) }},
        );
        defer rows.deinit();
        var tasks: std.ArrayList(state.TaskId) = .empty;
        defer tasks.deinit(self.allocator);
        while (try rows.step() == .row) {
            const id = try rows.bytes(0);
            if (id.len != 16) return error.CorruptState;
            try tasks.append(self.allocator, id[0..16].*);
        }
        for (tasks.items) |task| {
            if ((try self.loadLedger(task)).closed != 0) _ = try self.reclaimClosedTask(task);
        }
    }

    fn reclaimClosedTask(self: *Owner, task: state.TaskId) !bool {
        const chosen = (try self.selection(task)) orelse return true;
        if (try self.selectionLive(task, chosen)) return false;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        const current = (try self.selection(task)) orelse return true;
        if (!contracts.eql(current, chosen)) return false;
        if ((try self.loadLedger(task)).closed == 0) return true;
        try self.forfeit(task, chosen.key);
        try self.namespace.commit("certification.reclaim");
        return true;
    }

    fn dropSelection(self: *Owner, task: state.TaskId) !void {
        const store = &self.namespace.store;
        try store.deleteCertification(@backingInt(Kind.adaptive_selection), &task);
        try store.deleteCertification(@backingInt(Kind.adaptive_arrival), &task);
    }

    fn forfeit(self: *Owner, task: state.TaskId, key: Key) !void {
        var value = try self.loadLedger(task);
        if (!contracts.eql(value.outstanding, key)) return error.CorruptState;
        try self.dropSelection(task);
        value.outstanding = .{};
        value.reserved = 0;
        try self.putLedger(value);
    }

    fn operationNamesKey(operation: ?state.OuterOperation, key: Id) bool {
        const attempt = (operation orelse return false).attempt orelse return false;
        return contracts.eql(attempt.key, key);
    }

    fn carriedArrivalMatch(self: *Owner, task: state.TaskId, key: Id) !bool {
        const raw = try self.body(.adaptive_arrival, &task, self.allocator) orelse return false;
        defer self.allocator.free(raw);
        return contracts.eql(try decode(Id, raw), key);
    }

    fn carriedRootArrival(self: *Owner, root: state.Task, key: Id) !bool {
        if (root.terminal() or state.Blocker.certificationDecided(root.blocker) or
            root.blocker == .denied) return false;
        const store = &self.namespace.store;
        if (try store.root_stages.contains(store, root.id)) return false;
        const id = state.controllerExecutionIdentity(root.id);
        const Root = state.RootOperation;
        if (try parkRecord(Root, "root_operation", store, self.allocator, id, root.id)) |found| {
            var op = found;
            defer op.deinit();
            if (operationNamesKey(op.value.pending, key)) return false;
        }
        return true;
    }

    fn carriedWorkRole(self: *Owner, root: state.Task, subject: Subject, key: Id) !bool {
        const store = &self.namespace.store;
        const a = self.allocator;
        const item = subject.work.?;
        const Work = @import("workspace_state.zig").Work;
        var held = try parkRecord(Work, "workspace_work", store, a, item, root.id) orelse
            return false;
        defer held.deinit();
        if (held.value.terminal() or state.Blocker.certificationDecided(held.value.blocker) or
            (root.terminal() and held.value.cancellation == null)) return false;
        if (try request_stage.present(store, .of(subject, .work))) return false;
        var remote = try @import("placement_journal.zig").remoteWorkState(store, a, root.id, item);
        defer remote.deinit();
        const latest = remote.latest orelse return true;
        const observed = latest.value.report.?.value.work_state.?;
        return remoteHoldsSelection(observed, held.value.execution_revision, key);
    }

    fn carriedResidualRole(self: *Owner, root: state.Task, subject: Subject) !bool {
        const store = &self.namespace.store;
        const a = self.allocator;
        const Res = state.ControllerResidual;
        var held = try parkRecord(
            Res,
            "controller_residual",
            store,
            a,
            subject.work.?,
            root.id,
        ) orelse return false;
        defer held.deinit();
        if (residualTerminal(held.value) or state.Blocker.certificationDecided(held.value.blocker))
            return false;
        return !try request_stage.present(store, .of(subject, .residual));
    }

    fn carriedBootRole(self: *Owner, root: state.Task, subject: Subject) !bool {
        if (state.Blocker.certificationDecided(root.blocker)) return false;
        const store = &self.namespace.store;
        if (!try request_stage.bootCurrent(self.allocator, store, root, subject.work.?))
            return false;
        return !try request_stage.present(store, .of(subject, .boot));
    }

    fn childKeyBacked(self: *Owner, subject: Subject, key: Id) !bool {
        const store = &self.namespace.store;
        const a = self.allocator;
        for ([_]request_stage.Role{ .work, .boot, .residual }) |role| {
            const staged = try request_stage.stagedKey(a, store, .of(subject, role));
            if (contracts.eql(staged, @as(?Id, key))) return true;
        }
        const item = subject.work.?;
        const Work = @import("workspace_state.zig").Work;
        if (try parkRecord(Work, "workspace_work", store, a, item, subject.task)) |w| {
            var held = w;
            defer held.deinit();
            const guard = held.value.guard;
            if (operationNamesKey(held.value.outer_operation, key) or
                (guard != null and operationNamesKey(guard.?.reference_operation, key)))
                return true;
        }
        const Res = state.ControllerResidual;
        if (try parkRecord(Res, "controller_residual", store, a, item, subject.task)) |r| {
            var held = r;
            defer held.deinit();
            if (operationNamesKey(held.value.outer_operation, key)) return true;
        }
        return false;
    }

    fn carriedChildArrival(
        self: *Owner,
        root: state.Task,
        subject: Subject,
        key: Id,
        retiring: ?request_stage.Role,
    ) !bool {
        if (try self.childKeyBacked(subject, key)) return false;
        if (retiring != .work and try self.carriedWorkRole(root, subject, key)) return true;
        if (retiring != .residual and try self.carriedResidualRole(root, subject)) return true;
        if (retiring != .boot and try self.carriedBootRole(root, subject)) return true;
        return false;
    }

    fn siblingCarriedArrival(
        self: *Owner,
        subject: Subject,
        key: Id,
        retiring: request_stage.Role,
    ) !bool {
        if (!try self.carriedArrivalMatch(subject.task, key)) return false;
        const store = &self.namespace.store;
        var root = store.decodedTask(self.allocator, subject.task) catch |err|
            return if (err == error.UnknownTask) false else err;
        defer root.deinit();
        return self.carriedChildArrival(root.value, subject, key, retiring);
    }

    fn carriedArrival(self: *Owner, task: state.TaskId, chosen: Selection) !bool {
        if (!try self.carriedArrivalMatch(task, chosen.key)) return false;
        const store = &self.namespace.store;
        var root = store.decodedTask(self.allocator, task) catch |err|
            return if (err == error.UnknownTask) false else err;
        defer root.deinit();
        const subject: Subject = .{
            .task = task,
            .work = if (chosen.has_work != 0) chosen.work else null,
        };
        if (subject.work == null) return self.carriedRootArrival(root.value, chosen.key);
        return self.carriedChildArrival(root.value, subject, chosen.key, null);
    }

    fn selectionLive(self: *Owner, task: state.TaskId, chosen: Selection) !bool {
        return try self.live(task, chosen) or try self.carriedArrival(task, chosen);
    }

    pub fn pruneSelection(self: *Owner, task: state.TaskId) !void {
        const choice = try self.selection(task) orelse return;
        if (try self.selectionLive(task, choice)) return;
        try self.forfeit(task, choice.key);
    }

    fn offset(value: Ledger, window: LiveStream, estimate: u64) u64 {
        const available = value.unspent();
        const rate = share(window.row.gap, sampling_permille);
        if (rate == 0) return @intFromBool(available < firstGrant(estimate));
        const threshold = firstGrant(estimate);
        const delay = @min(window_max, divCeil(threshold -| available, rate));
        const surplus = available -| threshold;
        const span = std.math.clamp(divCeil(estimate, rate +| surplus), 1, window_max);
        const stream_seed = std.hash.Wyhash.hash(value.seed, std.mem.asBytes(&window.row.pair));
        var random = std.Random.SplitMix64.init(stream_seed +% window.row.selections);
        return delay + random.next() % span;
    }

    pub fn selection(self: *Owner, task: state.TaskId) !?Selection {
        const bytes = try self.body(.adaptive_selection, &task, self.allocator) orelse return null;
        defer self.allocator.free(bytes);
        return try decode(Selection, bytes);
    }

    fn takeSelection(
        self: *Owner,
        publisher: request_stage.Publisher,
        key: ?Key,
        boundary: enum { attempt, publication },
        disposition: enum { queue, surrender },
    ) !?u64 {
        const subject = publisher.subject();
        const chosen = (try self.selection(subject.task)) orelse return null;
        if (!chosen.forSubject(subject)) return null;
        const matches = if (key) |k| contracts.eql(chosen.key, k) else false;
        if (!matches and boundary == .attempt) return null;
        if (!matches and publisher.child != null) {
            const role = publisher.roleOf();
            if (try self.controllerSelection(subject, chosen.key, role)) return null;
            if (self.namespace.custody.get(chosen.key)) |resident| {
                if (resident != role and try self.custodyLive(subject, resident, chosen.key))
                    return null;
            }
            if (role != .work and try self.workSelection(subject, chosen.key)) return null;
            if (try self.siblingCarriedArrival(subject, chosen.key, role)) return null;
        }
        var value = try self.loadLedger(subject.task);
        if (!contracts.eql(value.outstanding, chosen.key)) return error.CorruptState;
        const estimate = value.reserved;
        if (matches and disposition == .queue) {
            const store = &self.namespace.store;
            try store.deleteCertification(@backingInt(Kind.adaptive_selection), &subject.task);
        } else {
            try self.dropSelection(subject.task);
            value.reserved = 0;
            value.outstanding = .{};
            try self.putLedger(value);
        }
        return if (matches) estimate else null;
    }

    fn surrender(context: *anyopaque, subject: Subject, key: Key) !void {
        const self: *Owner = @ptrCast(@alignCast(context));
        const custody = &self.namespace.custody;
        if (!custody.contains(key)) return;
        const arrivals = &self.namespace.refusals;
        try arrivals.reserve(self.namespace.allocator);
        _ = custody.remove(key);
        arrivals.append(.{ .owner = self, .subject = subject, .key = key });
        evaluator.observeKey(key, .surrender);
    }

    pub fn close(self: *Owner, task: state.TaskId) !void {
        try self.namespace.store.writing();
        if (!(try self.budgetAuthority(task)).local()) return;
        var value = try self.freezeBalance(task);
        value.closed = 1;
        try self.closeResidual(&value);
        try self.putLedger(value);
        try self.namespace.stageAccountEvict(task);
    }

    fn closeResidual(self: *Owner, value: *Ledger) !void {
        if (value.outstanding.empty()) return;
        if (self.namespace.replay_active.holds(value.outstanding)) return;
        const id = std.mem.asBytes(&value.outstanding);
        if (try self.selection(value.task)) |chosen| {
            if (!contracts.eql(chosen.key, value.outstanding)) return error.CorruptState;
            if (try self.selectionLive(value.task, chosen)) return;
            try self.dropSelection(value.task);
            value.outstanding = .{};
            value.reserved = 0;
            return;
        }
        const bytes = try self.body(.job, id, self.allocator) orelse return error.CorruptState;
        defer self.allocator.free(bytes);
        var job = try decode(Job, bytes);
        const right = try self.slice(job);
        if (right.nanoseconds <= value.unspent()) return;
        interruptCharge(&job, value);
        job.phase = .residual;
        try self.put(.job, id, job);
        try self.put(.adaptive_slice, id, right);
        value.outstanding = .{};
        value.reserved = 0;
    }

    pub fn interruptCharge(job: *Job, value: *Ledger) void {
        if (job.phase != .running) return;
        value.lost +|= job.charged;
        job.spent +|= job.charged;
        job.lost +|= job.charged;
        job.phase = .pending;
        job.charged = 0;
    }

    pub fn gate(
        self: *Owner,
        subject: Subject,
        used: ?Certified,
        source: Source,
        requested: bool,
        head: ?request_stage.Head,
    ) !Gate {
        return self.gateFor(.of(subject, .work), used, source, requested, head);
    }

    pub fn gateFor(
        self: *Owner,
        publisher: request_stage.Publisher,
        used: ?Certified,
        source: Source,
        requested: bool,
        head: ?request_stage.Head,
    ) !Gate {
        const pending = self.foregroundOutcome(publisher, used, source, requested, head);
        const outcome = pending catch |err| {
            if (deferrable(err)) return .deferred;
            return err;
        };
        const done = switch (outcome) {
            .decided => |decided| return decided,
            .compared => |done| done,
        };
        const held = done.held;
        const verdict = done.verdict orelse return .incomplete;
        if (!matchesAttempt(verdict, held.key, held.pair)) return .incomplete;
        return switch (ruling(verdict)) {
            .agreement => .{ .release = held },
            .incomplete => .incomplete,
            .unpaired => unpaired: {
                try self.keepUnpaired(held, verdict);
                break :unpaired .incomplete;
            },
            .mismatch => mismatch: {
                try self.reject(held.key, held.pair, verdict);
                break :mismatch .mismatch;
            },
        };
    }

    fn keepUnpaired(self: *Owner, held: Held, verdict: Verdict) !void {
        try self.persistUnpaired(held.subject, held.key, held.pair, verdict);
    }

    fn persistUnpaired(
        self: *Owner,
        subject: Subject,
        key: Id,
        pair: Pair,
        verdict: Verdict,
    ) !void {
        if (!self.quiescent()) return error.InvalidState;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        try self.namespace.refusals.flush(self.namespace);
        try self.unpair(subject, key, pair, verdict);
        try self.namespace.commit("certification.unpaired");
    }

    fn unpair(self: *Owner, subject: Subject, key: Id, pair: Pair, verdict: Verdict) !void {
        const witness = witnessOf(verdict);
        try self.put(.unpaired, &Unpaired.id(subject.task, key), Unpaired{
            .task = subject.task,
            .has_work = @intFromBool(subject.work != null),
            .work = subject.work orelse @splat(0),
            .pair = .of(pair),
            .witness = witness,
        });
    }

    pub fn unpaired(self: *Owner, task: state.TaskId, key: Id) !?Unpaired {
        const id = Unpaired.id(task, key);
        const bytes = try self.body(.unpaired, &id, self.allocator) orelse return null;
        defer self.allocator.free(bytes);
        return try decode(Unpaired, bytes);
    }

    const Foreground = union(enum) {
        decided: Gate,
        compared: struct { held: Held, verdict: ?Verdict },
    };

    pub fn settledHoldMismatch(
        self: *Owner,
        publisher: request_stage.Publisher,
        saved: request_stage.Stage,
    ) bool {
        const key = saved.key orelse return false;
        const requests = &self.namespace.store.request_holds;
        if (requests.changes.get(publisher)) |change| if (change == null) return false;
        const held = requests.stages.get(publisher) orelse return false;
        if (!contracts.eql(held.key, key)) return false;
        const verdict = held.verdict orelse return false;
        return ruling(verdict) == .mismatch and
            matchesAttempt(verdict, key, saved.pair.toPair());
    }

    fn stagedMismatch(self: *Owner, publisher: request_stage.Publisher) !bool {
        const store = &self.namespace.store;
        if (publisher.child == null and !try store.root_stages.contains(store, publisher.task))
            return false;
        const raw = try request_stage.bytesFor(self.allocator, store, publisher) orelse
            return false;
        defer self.allocator.free(raw);
        if (request_stage.isMarker(raw))
            return (try request_stage.markerBlockerOf(raw)) == .certification_mismatch;
        var decoded = try contracts.decodeBorrowed(RequestStage, self.allocator, raw);
        defer decoded.deinit();
        return try self.fenced(decoded.value.pair.toPair()) or
            self.settledHoldMismatch(publisher, decoded.value);
    }

    fn foregroundOutcome(
        self: *Owner,
        publisher: request_stage.Publisher,
        used: ?Certified,
        source: Source,
        requested: bool,
        head: ?request_stage.Head,
    ) !Foreground {
        const subject = publisher.subject();
        const holding = requested and try self.currentHold(subject.task);
        if (holding and try self.suspected(subject)) return .{ .decided = .suspect };
        const certified = used orelse return .{ .decided = try self.baseGate(publisher, holding) };
        if (try self.fenced(certified.pair)) return .{ .decided = .fenced };
        if (!holding) return .{ .decided = .{ .release = null } };
        _ = self.namespace.sealedHead() catch return .{ .decided = if (try self.stagedMismatch(
            publisher,
        )) .mismatch else .incomplete };
        const stage = try self.matchingStage(publisher, certified, source.image.digest, head) orelse
            return .{ .decided = if (try self.stagedMismatch(publisher))
                .mismatch
            else
                .incomplete };
        defer self.allocator.free(stage.bytes);
        if (builtin.is_test) if (self.probe.comparing) |probe| try probe(self, subject, certified);
        const attempt = stage.attempt;
        const pending: HoldRun = .{
            .publisher = publisher,
            .key = attempt.key,
            .pair = attempt.pair,
            .record = @import("protean_content").digest(attempt.record),
            .binding = stage.binding,
        };
        const store = &self.namespace.store;
        const held = try store.request_holds.reserve(store.allocator, pending);
        if (held.verdict == null and subject.work == null) {
            if (self.verifying(subject.task)) return .{ .decided = .deferred };
            if (self.verifier.asynchronous() and try self.issueHold(pending, source, attempt, held))
                return .{ .decided = .deferred };
        }
        if (held.verdict == null) {
            const started = self.now();
            held.waiting = false;
            held.started = true;
            const replayed = try self.foreground(attempt.pair.artifact, source, attempt.record);
            held.wall +|= self.now() -| started;
            const compared: Compared = switch (replayed) {
                .replayed => |result| result,
                .unreplayable => |cost| .{ .verdict = null, .cost = cost },
                .deferred => |failure| {
                    held.cost +|= failure.cost;
                    return failure.err;
                },
            };
            held.cost +|= compared.cost;
            held.verdict = compared.verdict orelse
                .{ .incomplete = .{ .key = attempt.key.raw(), .reason = .capture } };
        }
        return .{ .compared = .{
            .held = .{
                .subject = subject,
                .key = attempt.key,
                .pair = attempt.pair,
                .record = pending.record,
                .cost = held.cost,
                .wall = held.wall,
                .stage = stage.binding,
            },
            .verdict = held.verdict,
        } };
    }

    fn issueHold(
        self: *Owner,
        pending: HoldRun,
        source: Source,
        attempt: Attempt,
        held: *RequestHolds.Progress,
    ) !bool {
        const started = self.cpu();
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const artifact = attempt.pair.artifact;
        const image = source.image.digest;
        held.waiting = !self.verifier.vacant();
        if (held.waiting) return true;
        const stored = try self.storedOrigin(scratch.allocator(), artifact, image) orelse
            return false;
        const launched = try self.verifier.start(.{
            .setup = 0,
            .issued = std.Io.Clock.awake.now(self.io),
            .run = .{ .hold = pending },
        }, self.wholeInput(
            attempt.key,
            artifact,
            stored,
            attempt.record,
            held.run,
        )) orelse {
            held.waiting = !self.verifier.vacant();
            return true;
        };
        held.started = true;
        held.run.live = true;
        launched.ticket.setup = self.cpu() -| started;
        return true;
    }

    fn wholeInput(
        self: *Owner,
        key: Key,
        artifact: state.Digest,
        stored: Stored,
        captured: []const u8,
        grant: Replays.Run,
    ) verification.Input {
        return .{
            .replay = .{
                .key = key,
                .artifact = artifact,
                .authorized = @splat(0),
                .runtime = stored.runtime,
                .image = stored.image,
                .record = captured,
                .cursor = &.{},
                .fuel = std.math.maxInt(u64),
                .burn = if (builtin.is_test) self.probe.burn else 0,
                .measure = replay_seam.measuring(self.observer),
            },
            .cpu_us = grant.cpu_us,
            .stalls = grant.stalls,
        };
    }

    pub fn verifying(self: *const Owner, task: state.TaskId) bool {
        const requests = &self.namespace.store.request_holds;
        const held = requests.stages.getPtr(.{ .task = task }) orelse return false;
        return held.run.live or
            (held.waiting and self.verifier.asynchronous() and !self.verifier.vacant());
    }

    fn backgroundVacant(self: *const Owner) bool {
        var background: usize = 0;
        for (self.verifier.active()) |slot| if (slot) |job| {
            background += @intFromBool(job.ticket.run != .hold);
        };
        return background == 0 and self.verifier.vacant();
    }

    pub fn serveVerifications(self: *Owner) !bool {
        const turn = try self.collectVerifications();
        return turn.progressed or turn.yield_adaptive;
    }

    pub fn collectVerifications(self: *Owner) !VerificationTurn {
        var turn: VerificationTurn = .{};
        if (!self.quiescent()) return turn;
        while (self.verifier.completed()) |index| {
            const job = self.verifier.active()[index].?;
            if (job.ticket.run == .hold) {
                const pending = job.ticket.run.hold;
                try self.rejectMismatch(pending.key, pending.pair, job.result.finished.output);
            }
            try self.settleRun(job.ticket, job.result);
            if (job.ticket.run == .adaptive and
                SliceProgress.of(job.result.finished.output) == .yielded)
            {
                turn.yield_adaptive = true;
            } else turn.progressed = true;
            self.verifier.release(index);
        }
        return turn;
    }

    pub fn drainVerifications(self: *Owner) !void {
        self.verifier.join();
        if (self.namespace.store.fenced) return self.discardVerifications();
        if (!self.quiescent()) return error.Busy;
        _ = try self.serveVerifications();
    }

    pub fn discardVerifications(self: *Owner) void {
        self.verifier.halt();
        for (self.verifier.active()) |slot| if (slot) |job| switch (job.ticket.run) {
            .adaptive => self.namespace.replay_active.vacate(),
            .probation => |run| self.namespace.replays.release(run.key),
            .hold => |pending| {
                const requests = &self.namespace.store.request_holds;
                if (requests.lookup(pending)) |held|
                    held.run.live = false;
            },
        };
        self.verifier.discard();
    }

    fn runCost(self: *Owner, setup: u64, result: verification.Result) u64 {
        if (builtin.is_test) if (self.probe.cost) |cost| return cost;
        return setup +| result.thread_cpu +| (result.finished.child_cpu orelse 0);
    }

    fn settleRun(self: *Owner, ticket: Ticket, result: verification.Result) !void {
        const finished = result.finished;
        switch (ticket.run) {
            .probation => |job| {
                try self.settleProbation(job, self.runCost(ticket.setup, result), finished);
            },
            .adaptive => |run| {
                try self.settleSlice(run, ticket.setup +| result.thread_cpu, finished);
            },
            .hold => |pending| try self.settleHold(
                pending,
                self.runCost(ticket.setup, result),
                instantOf(ticket.issued.durationTo(result.completed_at).nanoseconds),
                finished,
            ),
        }
    }

    fn settleHold(
        self: *Owner,
        pending: HoldRun,
        cost: u64,
        elapsed: u64,
        finished: runner.Finished,
    ) !void {
        const requests = &self.namespace.store.request_holds;
        const held = requests.lookup(pending) orelse {
            try self.forwardSlice(finished.measured);
            self.stale_holds += 1;
            return;
        };
        try self.forwardSlice(finished.measured);
        held.cost +|= cost;
        held.wall +|= elapsed;
        const next = held.run.decide(pending.key, pending.pair, finished.output);
        if (next == .decided) held.verdict = next.decided;
    }

    fn baseGate(self: *Owner, publisher: request_stage.Publisher, holding: bool) !Gate {
        const store = &self.namespace.store;
        if (!holding) return .{ .release = null };
        if (publisher.child == null and !try store.root_stages.contains(store, publisher.task))
            return .{ .release = null };
        const raw = try request_stage.bytesFor(self.allocator, store, publisher) orelse
            return .{ .release = null };
        defer self.allocator.free(raw);
        if (request_stage.isMarker(raw)) {
            if (try request_stage.markerBlockerOf(raw)) |blocker| {
                return switch (blocker) {
                    .certification_mismatch => .mismatch,
                    .certification_suspect => .suspect,
                    else => .incomplete,
                };
            }
            return .incomplete;
        }
        var decoded = try contracts.decodeBorrowed(RequestStage, self.allocator, raw);
        defer decoded.deinit();
        if (try self.fenced(decoded.value.pair.toPair()) or
            self.settledHoldMismatch(publisher, decoded.value)) return .mismatch;
        return .incomplete;
    }

    const StagedAttempt = struct { bytes: []u8, attempt: Attempt, binding: StageBinding };

    fn matchingStage(
        self: *Owner,
        publisher: request_stage.Publisher,
        candidate: Certified,
        image: state.Digest,
        expected: ?request_stage.Head,
    ) !?StagedAttempt {
        const subject = publisher.subject();
        const head = expected orelse return null;
        const attempt = candidate.evidence() orelse return null;
        const a = self.allocator;
        var owned = try request_stage.bytesFor(a, &self.namespace.store, publisher);
        defer if (owned) |bytes| a.free(bytes);
        const raw = owned orelse return null;
        if (request_stage.isMarker(raw)) return null;
        var decoded = try contracts.decodeBorrowed(RequestStage, a, raw);
        defer decoded.deinit();
        const saved = decoded.value;
        if (!contracts.eql(saved.task, subject.task) or
            !contracts.eql(saved.work, subject.work orelse @as(state.Digest, @splat(0))) or
            saved.revision != head.revision or !contracts.eql(saved.control, head.control) or
            saved.stale(head.control_revision) or !contracts.eql(saved.image, image) or
            !contracts.eql(saved.key, @as(?Id, attempt.key)) or
            !contracts.eql(saved.pair, Code.of(candidate.pair)) or
            !contracts.eql(candidate.pair, attempt.pair) or
            !std.mem.eql(u8, saved.record.bytes, attempt.record)) return null;
        const current = try request_stage.currentRevision(
            a,
            &self.namespace.store,
            publisher,
            head.revision,
        ) orelse return null;
        owned = null;
        return .{
            .bytes = raw,
            .attempt = saved.certified(null).attempt.?,
            .binding = .{
                .digest = @import("protean_content").digest(raw),
                .revision = current,
                .role = publisher.roleOf(),
            },
        };
    }

    fn foreground(
        self: *Owner,
        artifact: state.Digest,
        source: Source,
        captured: []const u8,
    ) !ReplayComparison {
        if (try self.register(artifact, source))
            return self.compare(self.program(artifact, source.image.digest).?, captured);
        const transient = try self.host.derive(source.prepared, .core);
        defer self.host.releasePrepared(transient) catch |err| {
            std.log.err("certification program release failed: {s}", .{@errorName(err)});
        };
        return self.compare(transient, captured);
    }

    pub fn checkRelease(
        self: *Owner,
        subject: Subject,
        used: ?Certified,
        requested: bool,
        compared: ?Held,
        image: state.Digest,
        head: ?request_stage.Head,
    ) !Gate {
        return self.checkReleaseFor(.of(subject, .work), used, requested, compared, image, head);
    }

    pub fn checkReleaseFor(
        self: *Owner,
        publisher: request_stage.Publisher,
        used: ?Certified,
        requested: bool,
        compared: ?Held,
        image: state.Digest,
        head: ?request_stage.Head,
    ) !Gate {
        const subject = publisher.subject();
        if (builtin.is_test) if (self.probe.releasing) |inject| try inject();
        const holding = requested and try self.currentHold(subject.task);
        if (holding and try self.suspected(subject)) return .suspect;
        const candidate = used orelse return self.baseGate(publisher, holding);
        if (try self.fenced(candidate.pair)) return .fenced;
        if (compared) |held| {
            if (!held.authorizes(subject, candidate)) return .incomplete;
            const stage = try self.matchingStage(publisher, candidate, image, head) orelse
                return .incomplete;
            defer self.allocator.free(stage.bytes);
            if (!contracts.eql(held.stage, stage.binding)) return .incomplete;
        } else if (holding) return .incomplete;
        return .{ .release = compared };
    }

    pub fn currentHold(self: *Owner, task: state.TaskId) !bool {
        if (self.hold) return true;
        const stored = try self.namespace.store.certification(
            self.allocator,
            @backingInt(Kind.policy),
            &task,
        ) orelse return false;
        defer self.allocator.free(stored);
        if (!contracts.eql((try decode(Policy, stored)).task, task)) return error.CorruptState;
        try self.rememberHold(task);
        return true;
    }

    fn compare(self: *Owner, prepared: kosmos.Prepared, captured: []const u8) !ReplayComparison {
        var bytes = captured;
        var tampered: ?[]u8 = null;
        defer if (tampered) |copy| self.allocator.free(copy);
        if (builtin.is_test) if (self.probe.tamper) |change| {
            const copy = try self.allocator.dupe(u8, captured);
            tampered = copy;
            change(copy);
            bytes = copy;
        };
        const started = self.cpu();
        const allocator = if (builtin.is_test) self.probe.replay_allocator else null;
        const measure = if (replay_seam.measuring(self.observer)) self.allocator else null;
        const replayed = Certification.replay(
            self.host,
            prepared,
            allocator orelse self.allocator,
            bytes,
            std.math.maxInt(u64),
            measure,
        ) catch |err| {
            const cost = self.measured(started);
            if (deferrable(err)) return .{ .deferred = .{ .err = err, .cost = cost } };
            return .{ .unreplayable = cost };
        };
        const cost = self.measured(started);
        if (replayed.measurement) |measurement| {
            var owned = measurement;
            defer owned.release(self.allocator);
            replay_seam.observe(self.observer, .{
                .binding = owned.binding,
                .from = 0,
                .next = owned.next,
                .end = owned.end,
                .records = owned.measured(),
            });
        }
        var verdict = replayed.verdict;
        if (builtin.is_test) if (self.probe.verdict) |change| {
            if (verdict) |known| verdict = change(known);
        };
        return .{ .replayed = .{ .verdict = verdict, .cost = cost } };
    }

    fn measured(self: *Owner, started: u64) u64 {
        if (builtin.is_test) if (self.probe.cost) |cost| return cost;
        return self.cpu() -| started;
    }

    fn validateMismatch(key: Key, pair: Pair, verdict: Verdict) !void {
        if (ruling(verdict) != .mismatch or !matchesAttempt(verdict, key, pair))
            return error.InvalidState;
    }

    pub fn fenceGuardMismatch(self: *Owner, pair: Pair) !void {
        if (!self.quiescent()) return error.InvalidState;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        try self.namespace.refusals.flush(self.namespace);
        var value = try self.pairState(pair);
        try self.fenceAndCover(&value, .{});
        try self.namespace.commit("certification.fence");
    }

    fn reject(self: *Owner, key: Key, pair: Pair, verdict: Verdict) !void {
        try validateMismatch(key, pair, verdict);
        if (!self.quiescent()) return error.InvalidState;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        try self.namespace.refusals.flush(self.namespace);
        var value = try self.pairState(pair);
        try self.suspect(&value, verdict);
        try self.namespace.commit("certification.fence");
    }

    pub fn settle(
        self: *Owner,
        subject: Subject,
        revision: u64,
        used: ?Certified,
        source: Source,
        held: ?Held,
    ) !void {
        try self.settlePublication(.of(subject, .work), revision, used, source, held);
    }

    pub fn settlePublication(
        self: *Owner,
        publisher: request_stage.Publisher,
        revision: u64,
        used: ?Certified,
        source: Source,
        held: ?Held,
    ) !void {
        try self.namespace.refusals.flush(self.namespace);
        const certified = used orelse {
            _ = try self.takeSelection(publisher, null, .publication, .surrender);
            try self.clearPendingDrop(publisher);
            var counters = try self.report();
            counters.base_publications +|= 1;
            return self.put(.report, Report.id, counters);
        };
        if (certified.evidence() != null and !try self.register(certified.pair.artifact, source))
            try self.bindOrigin(certified.pair.artifact, source);
        _ = try self.record(
            publisher,
            revision,
            certified.pair,
            .of(certified.executor),
            if (certified.evidence()) |attempt|
                .{ .capture = Capture.of(attempt) }
            else
                .{ .missing = .{ .reason = certified.missing, .dropped = certified.dropped } },
            source.image.digest,
            .publication,
            held,
        );
    }

    fn resolveArrival(
        self: *Owner,
        publisher: request_stage.Publisher,
        revision: u64,
        outcome: Outcome,
        arrival: Arrival,
    ) !Arrival {
        var resolved = arrival;
        if (resolved == .missing and resolved.missing.dropped == null) {
            if (try self.pendingDropSettling(publisher, revision, outcome)) |saved|
                resolved.missing.dropped = saved.dropped;
        }
        try self.clearPendingDrop(publisher);
        return resolved;
    }

    fn persistObservation(self: *Owner, task: state.TaskId, pair: Pair) !void {
        if (!self.namespace.accounts.tasks.contains(task)) return;
        const held = try self.refreshAccount(task, self.now()) orelse return;
        if (held.ledger.eligible != 0) try self.putLedger(held.ledger);
        if (held.streams.getPtr(Code.of(pair))) |stream_value| {
            try self.putStream(stream_value.row);
            stream_value.persisted = self.namespace.store.validationStamp();
        }
    }

    fn record(
        self: *Owner,
        publisher: request_stage.Publisher,
        revision: u64,
        pair: Pair,
        executor: Executor,
        arrival: Arrival,
        image: state.Digest,
        outcome: Outcome,
        held: ?Held,
    ) !?Key {
        const resolved = try self.resolveArrival(publisher, revision, outcome, arrival);
        const subject = publisher.subject();
        try self.persistObservation(subject.task, pair);
        var value = try self.pairState(pair);
        try value.observe(executor);
        const probationary = switch (outcome) {
            .publication => value.needsPublication(),
            .refusal => value.probationary(),
        };
        const capture = if (resolved == .capture) resolved.capture else null;
        if (capture) |attempt| try self.markSettled(attempt.key);
        const adaptive_capture = if (capture) |attempt|
            !probationary and held == null and attempt.record == .retained
        else
            false;
        const selected = try self.takeSelection(
            publisher,
            resolved.key(),
            if (outcome == .publication) .publication else .attempt,
            if (adaptive_capture) .queue else .surrender,
        );
        var queued = false;
        const first32 = value.advance(outcome);
        if (outcome == .publication) try self.countPublication(pair.artifact);
        if (held) |compared| {
            value.holds += 1;
            value.hold_nanoseconds +|= compared.cost;
            value.hold_wall_nanoseconds +|= compared.wall;
            value.agreements += 1;
            if (probationary) value.compared(outcome, @intFromBool(first32));
        } else if (capture) |attempt| {
            queued = try self.oblige(
                &value,
                subject,
                revision,
                attempt,
                image,
                outcome,
                probationary,
                if (adaptive_capture) selected else null,
            );
        } else if (probationary or resolved.missing.dropped != null) {
            const obligation: Obligation = if (probationary) .probation else .adaptive;
            try self.omitMissing(&value, subject, revision, outcome, obligation, resolved.missing);
        } else value.unchecked += 1;
        try self.put(.pair, std.mem.asBytes(&value.pair), value);
        if (outcome == .publication) {
            const key: ?Id = if (queued) capture.?.key else null;
            try self.expose(subject, revision, pair, held != null, key);
        }
        return resolved.key();
    }

    fn markSettled(self: *Owner, key: Key) !void {
        try self.namespace.settleCustody(key);
    }

    fn omitMissing(
        self: *Owner,
        value: *PairState,
        subject: Subject,
        revision: u64,
        outcome: Outcome,
        obligation: Obligation,
        missing: Missing,
    ) !void {
        const reason: @FieldType(Overflow, "boundary") = switch (missing.reason) {
            .no_program_slot => .no_program_slot,
            .key_lease_unavailable => .key_lease_unavailable,
            .evidence_unavailable, .unpaired_drop => .evidence_unavailable,
        };
        const dropped: ?Capture = if (missing.dropped) |lost| .{
            .key = lost.key,
            .pair = value.pair.toPair(),
            .bytes = lost.bytes,
            .record = .omitted,
        } else null;
        const estimate = value.estimate;
        try self.omit(value, subject, revision, outcome, obligation, dropped, estimate, reason);
    }

    fn oblige(
        self: *Owner,
        value: *PairState,
        subject: Subject,
        revision: u64,
        attempt: Capture,
        image: state.Digest,
        outcome: Outcome,
        probationary: bool,
        selected: ?u64,
    ) !bool {
        const obligation: Obligation = if (probationary) .probation else .adaptive;
        const estimate = selected orelse value.estimate;
        const full = probationary and outcome == .refusal and refusalFull(value.*);
        if (full) {
            const boundary: @FieldType(Overflow, "boundary") = .probation_refusal_envelope;
            try self.omit(
                value,
                subject,
                revision,
                outcome,
                obligation,
                attempt,
                estimate,
                boundary,
            );
            return false;
        }
        const job: Job = .{
            .key = attempt.key,
            .pair = .of(attempt.pair),
            .task = subject.task,
            .has_work = @intFromBool(subject.work != null),
            .work = subject.work orelse @splat(0),
            .image = image,
            .ordinal = value.ordinal,
            .revision = revision,
            .obligation = obligation,
            .outcome = outcome,
            .estimate = estimate,
            .bytes = attempt.bytes,
            .queued_at = self.wall(),
        };
        if (!probationary and selected == null) {
            value.unchecked += 1;
            return false;
        }
        return self.queue(value, job, attempt);
    }

    fn refusalFull(value: PairState) bool {
        return value.pending_refusals >= refusal_envelope;
    }

    fn omit(
        self: *Owner,
        value: *PairState,
        subject: Subject,
        revision: u64,
        outcome: Outcome,
        obligation: Obligation,
        capture: ?Capture,
        estimate: u64,
        boundary: @FieldType(Overflow, "boundary"),
    ) !void {
        const overflow: Overflow = .{
            .key = if (capture) |attempt| attempt.key else .{},
            .pair = value.pair,
            .task = subject.task,
            .has_work = @intFromBool(subject.work != null),
            .work = subject.work orelse @splat(0),
            .revision = revision,
            .ordinal = value.ordinal,
            .bytes = if (capture) |attempt| attempt.bytes else 0,
            .estimate = estimate,
            .obligation = obligation,
            .outcome = outcome,
            .boundary = boundary,
        };
        try self.put(.overflow, &Overflow.id(value.pair, value.ordinal), overflow);
        value.overflow += 1;
        if (obligation == .probation) switch (outcome) {
            .publication => value.omitted_publications += 1,
            .refusal => value.omitted_refusals += 1,
        };
    }

    fn hasArrival(self: *Owner, job: Job) !bool {
        if (job.obligation != .adaptive) return false;
        const raw = try self.body(.adaptive_arrival, &job.task, self.allocator) orelse return false;
        defer self.allocator.free(raw);
        if (!contracts.eql(try decode(Id, raw), job.key)) return error.CorruptState;
        return true;
    }

    fn creditArrival(self: *Owner, job: Job) !void {
        try self.transferService(job, .arrive);
        if (self.namespace.accounts.tasks.getPtr(job.task)) |account_value|
            account_value.reload_service = job.pair;
        try self.namespace.store.deleteCertification(@backingInt(Kind.adaptive_arrival), &job.task);
    }

    fn queue(self: *Owner, value: *PairState, job: Job, attempt: Capture) !bool {
        const captured = switch (attempt.record) {
            .retained => |bytes| bytes,
            .omitted => return error.CorruptState,
        };
        const arrival = try self.hasArrival(job);
        const store = &self.namespace.store;
        const id = std.mem.asBytes(&job.key);
        store.putSizedCertification(@backingInt(Kind.evidence), id, captured) catch |err| {
            if (err != error.RowTooLarge) return err;
            if (!store.database.inTransaction()) return error.StorageUnavailable;
            var prior = try store.database.prepare(
                "SELECT 1 FROM certification WHERE kind=? AND id=?",
                &.{ .{ .integer = @backingInt(Kind.job) }, .{ .blob = id } },
            );
            defer prior.deinit();
            if (try prior.step() == .row) return error.Constraint;
            if (job.obligation == .adaptive) try self.forfeit(job.task, job.key);
            try self.omit(
                value,
                job.subject(),
                job.revision,
                job.outcome,
                job.obligation,
                attempt,
                job.estimate,
                .evidence_unavailable,
            );
            return false;
        };
        if (arrival) try self.creditArrival(job);
        try self.recordOrigin(job.pair.artifact, job.image);
        try self.enqueue(value, job);
        return true;
    }

    fn report(self: *Owner) !Report {
        const bytes = try self.body(.report, Report.id, self.allocator) orelse return .{};
        defer self.allocator.free(bytes);
        return decode(Report, bytes);
    }

    fn wall(self: *Owner) u64 {
        return instantOf(std.Io.Clock.real.now(self.io).nanoseconds);
    }

    fn exposurePrefix(subject: Subject) [16 + 1 + 32]u8 {
        return subject.task ++
            [1]u8{@intFromBool(subject.work != null)} ++
            (subject.work orelse @as(state.Digest, @splat(0)));
    }

    fn exposureId(subject: Subject, pair: Pair) [16 + 1 + 32 + @sizeOf(Code)]u8 {
        const code: Code = .of(pair);
        return exposurePrefix(subject) ++ std.mem.asBytes(&code).*;
    }

    fn exposureMatches(value: Exposure, subject: Subject) bool {
        if (!contracts.eql(value.task, subject.task)) return false;
        const work_id = if (value.has_work != 0) @as(?state.Digest, value.work) else null;
        return contracts.eql(work_id, subject.work);
    }

    pub fn decodeExposure(id: []const u8, raw: []const u8) !Exposure {
        const value = try decode(Exposure, raw);
        if (value.has_work > 1 or value.suspect > 1 or
            (value.has_work == 0 and
                (value.shared != 0 or !std.mem.allEqual(u8, &value.work, 0))) or
            value.shared > value.unchecked or value.inherited > value.unchecked or
            value.unchecked > value.uses) return error.CorruptState;
        const expected = exposureId(value.subject(), value.pair.toPair());
        if (!std.mem.eql(u8, id, &expected)) return error.CorruptState;
        return value;
    }

    pub fn exposure(self: *Owner, subject: Subject, pair: Pair) !?Exposure {
        const id = exposureId(subject, pair);
        const bytes = try self.body(.exposure, &id, self.allocator) orelse return null;
        defer self.allocator.free(bytes);
        return try decodeExposure(&id, bytes);
    }

    fn readWindow(store: *@import("store.zig").Store, id: []const u8) !?ExposureWindow {
        const kind = @backingInt(Kind.exposure_window);
        const raw = try store.certification(store.allocator, kind, id) orelse return null;
        defer store.allocator.free(raw);
        return try decode(ExposureWindow, raw);
    }

    fn exposureWindow(self: *Owner, subject: Subject, pair: Pair) !?ExposureWindow {
        return readWindow(&self.namespace.store, &exposureId(subject, pair));
    }

    pub const Projection = struct {
        fixed: Unchecked,
        shared: u64,
        replay: ?ExposureWindow.Entry = null,
    };

    pub fn project(
        store: *@import("store.zig").Store,
        value: Exposure,
        selected: ?Job,
    ) !Projection {
        const pair = value.pair.toPair();
        const id = exposureId(value.subject(), pair);
        var result = Projection{ .fixed = value.range(), .shared = value.shared };
        var window = try readWindow(store, &id) orelse return result;
        if (!contracts.eql(window.range(), result.fixed) or value.shared > window.fixed.count)
            return error.CorruptState;
        if (selected) |job| {
            if (contracts.eql(value.pair, job.pair) and try window.release(job)) {
                result.replay = .{ .key = job.key, .revision = job.revision };
                result.fixed = window.range();
            }
        }
        if (value.has_work == 0 or !window.active()) return result;
        const root = exposureId(.{ .task = value.task }, pair);
        const other = try readWindow(store, &root) orelse return result;
        for (window.pending) |entry| {
            if (entry.key.empty()) continue;
            if (try other.contains(entry.key, entry.revision)) result.shared +|= 1;
        }
        return result;
    }

    fn storeWindowedExposure(
        self: *Owner,
        value: *Exposure,
        window: ExposureWindow,
    ) !void {
        const subject = value.subject();
        const pair = value.pair.toPair();
        value.update(window.range());
        const id = exposureId(subject, pair);
        if (window.active()) {
            try self.put(.exposure_window, &id, window);
        } else try self.namespace.store.deleteCertification(@backingInt(Kind.exposure_window), &id);
        try self.putExposure(subject, pair, value.*);
    }

    fn expose(
        self: *Owner,
        subject: Subject,
        revision: u64,
        pair: Pair,
        checked: bool,
        key: ?Id,
    ) !void {
        var value = (try self.exposure(subject, pair)) orelse Exposure{
            .task = subject.task,
            .has_work = @intFromBool(subject.work != null),
            .work = subject.work orelse @splat(0),
            .pair = .of(pair),
        };
        value.uses +|= 1;
        if (checked) return self.putExposure(subject, pair, value);
        var window = (try self.exposureWindow(subject, pair)) orelse ExposureWindow{
            .fixed = value.range(),
        };
        if (key) |selected| {
            try window.track(selected, revision);
        } else window.fixed.add(revision);
        try self.storeWindowedExposure(&value, window);
        if (value.suspect == 0 and
            (try self.fenced(pair) or (try self.pairState(pair)).fenced != 0 or
                self.namespace.fences.written.count() != 0 or
                self.namespace.fences.pending.count() != 0))
        {
            var buffer: [1]Exposure = undefined;
            var fresh = std.ArrayList(Exposure).initBuffer(&buffer);
            fresh.appendAssumeCapacity(value);
            try self.coverStored(&fresh);
        }
    }

    pub fn storedExposures(
        a: std.mem.Allocator,
        store: *@import("store.zig").Store,
        task: ?state.TaskId,
    ) !std.ArrayList(Exposure) {
        var query = try store.database.prepare(
            "SELECT id,body FROM certification WHERE kind=? ORDER BY id",
            &.{.{ .integer = @backingInt(Kind.exposure) }},
        );
        defer query.deinit();
        var list: std.ArrayList(Exposure) = .empty;
        errdefer list.deinit(a);
        while (try query.step() == .row) {
            const value = try decodeExposure(try query.bytes(0), try query.bytes(1));
            if (task) |only| if (!contracts.eql(only, value.task)) continue;
            try list.append(a, value);
        }
        return list;
    }

    fn taskExposures(self: *Owner, task: state.TaskId, requested: ?*const Job) ![]Exposure {
        const pending: ?Code = if (requested) |job| job.pair else null;
        const last = task ++ @as([1 + 32 + @sizeOf(Code)]u8, @splat(0xff));
        const index: Kind = if (pending == null) .exposure else .exposure_window;
        var query = try self.namespace.store.database.prepare(
            "SELECT e.body,w.id FROM certification w LEFT JOIN certification e " ++
                "ON e.id=w.id AND e.kind=? WHERE w.kind=? AND w.id BETWEEN ? AND ?",
            &.{
                .{ .integer = @backingInt(Kind.exposure) },
                .{ .integer = @backingInt(index) },
                .{ .blob = &task },
                .{ .blob = &last },
            },
        );
        defer query.deinit();
        var list: std.ArrayList(Exposure) = .empty;
        errdefer list.deinit(self.allocator);
        while (try query.step() == .row) {
            const id = try query.bytes(1);
            if (pending) |code| if (!std.mem.endsWith(u8, id, std.mem.asBytes(&code))) continue;
            if (query.isNull(0)) return error.CorruptState;
            const value = try decodeExposure(id, try query.bytes(0));
            if (!contracts.eql(value.task, task)) return error.CorruptState;
            try list.append(self.allocator, value);
        }
        return list.toOwnedSlice(self.allocator);
    }

    pub fn activateController(
        self: *Owner,
        task: state.TaskId,
        residual: state.Digest,
        boot: state.Digest,
    ) !void {
        const rows = try self.taskExposures(task, null);
        defer self.allocator.free(rows);
        const root: Subject = .{ .task = task };
        const predecessor: Subject = .{ .task = task, .work = residual };
        const successor: Subject = .{ .task = task, .work = boot };
        const reciprocal = contracts.eql(residual, boot);
        for (rows) |value| {
            if (!value.contributes() or !exposureMatches(value, root)) continue;
            try self.copyExposure(root, predecessor, value, reciprocal);
        }
        for (rows) |value| {
            if (!value.contributes() or !exposureMatches(value, successor)) continue;
            try self.copyExposure(successor, root, value, reciprocal);
        }
    }

    fn inheritCounts(value: *Exposure, source: Exposure, fixed: u64, common: u64) u64 {
        const added = if (fixed == std.math.maxInt(u64)) fixed else fixed - common;
        value.uses +|= source.uses;
        value.inherited +|= added;
        if (source.suspect != 0 and value.suspect == 0) {
            value.suspect = source.suspect;
            value.witness = source.witness;
        }
        return added;
    }

    fn copyExposure(
        self: *Owner,
        from: Subject,
        to: Subject,
        source: Exposure,
        reciprocal: bool,
    ) !void {
        const pair = source.pair.toPair();
        const target = try self.exposure(to, pair);
        const joined = reciprocal and target != null and target.?.contributes();
        if (joined and from.work == null) return;
        const carried = (try self.exposureWindow(from, pair)) orelse ExposureWindow{
            .fixed = source.range(),
        };
        var value = target orelse Exposure{
            .task = to.task,
            .has_work = @intFromBool(to.work != null),
            .work = to.work orelse @splat(0),
            .pair = source.pair,
        };
        var window = (try self.exposureWindow(to, pair)) orelse ExposureWindow{
            .fixed = value.range(),
        };
        const common = if (from.work == null) value.shared else source.shared;
        const before = window.fixed.count;
        if (common > before or common > carried.fixed.count) return error.CorruptState;
        var added = carried.fixed;
        added.count = inheritCounts(&value, source, added.count, common);
        window.fixed.include(added);
        for (carried.pending) |entry| {
            if (!entry.key.empty()) try window.track(entry.key, entry.revision);
        }
        if (to.work != null) value.shared = carried.fixed.count;
        try self.storeWindowedExposure(&value, window);
        if (from.work != null) {
            var child = source;
            if (joined) {
                _ = inheritCounts(&child, target.?, before, common);
                child.shared = window.fixed.count;
                try self.storeWindowedExposure(&child, window);
            } else if (child.shared != carried.fixed.count) {
                child.shared = carried.fixed.count;
                try self.putExposure(from, pair, child);
            }
        }
    }

    pub fn putExposure(self: *Owner, subject: Subject, pair: Pair, value: Exposure) !void {
        const id = exposureId(subject, pair);
        try self.put(.exposure, &id, value);
        if (value.suspect != 0) try self.put(.suspect, &id, value);
    }

    pub fn inheritExposure(
        self: *Owner,
        subject: Subject,
        pair: Pair,
        value: *Exposure,
        carried: Unchecked,
        adopted: ?Job,
    ) !void {
        var window = (try self.exposureWindow(subject, pair)) orelse ExposureWindow{
            .fixed = value.range(),
        };
        window.fixed.include(carried);
        if (adopted) |job|
            try window.track(job.key, job.revision);
        value.inherited +|= carried.count;
        try self.storeWindowedExposure(value, window);
    }

    pub fn releaseExposure(self: *Owner, job: Job, agreed: bool) !void {
        if (job.outcome != .publication) return;
        const rows = try self.taskExposures(job.task, &job);
        defer self.allocator.free(rows);
        const pair = job.pair.toPair();
        const root: Subject = .{ .task = job.task };
        const shared = if (!agreed) blk: {
            const window = try self.exposureWindow(root, pair) orelse break :blk false;
            break :blk try window.contains(job.key, job.revision);
        } else false;
        for (rows) |*value| {
            const subject = value.subject();
            var window = (try self.exposureWindow(subject, pair)) orelse return error.CorruptState;
            if (!try window.release(job)) continue;
            if (!agreed) {
                window.fixed.add(job.revision);
                if (shared and subject.work != null) value.shared +|= 1;
            }
            try self.storeWindowedExposure(value, window);
        }
    }

    fn fenceAndCover(self: *Owner, value: *PairState, witness: Witness) !void {
        try self.fenceRow(value, if (value.fenced != 0) value.witness else witness);
        try self.coverUncovered();
    }

    fn coverUncovered(self: *Owner) !void {
        var candidates = try self.uncovered(self.allocator);
        defer candidates.deinit(self.allocator);
        try self.coverStored(&candidates);
    }

    fn suspect(self: *Owner, value: *PairState, verdict: Verdict) !void {
        const witness: Witness = switch (verdict) {
            .mismatch => witnessOf(verdict),
            else => value.witness,
        };
        try self.fenceAndCover(value, witness);
    }

    fn fenceRow(self: *Owner, value: *PairState, witness: Witness) !void {
        if (value.fenced == 0)
            try self.namespace.fences.write(self.namespace.allocator, value.pair.toPair());
        value.fenced = 1;
        value.witness = witness;
        try self.put(.pair, std.mem.asBytes(&value.pair), value.*);
    }

    fn uncovered(self: *Owner, a: std.mem.Allocator) !std.ArrayList(Exposure) {
        var list = try storedExposures(a, &self.namespace.store, null);
        var kept: usize = 0;
        for (list.items) |value| {
            if (value.unchecked == 0 or value.suspect != 0) continue;
            list.items[kept] = value;
            kept += 1;
        }
        list.shrinkRetainingCapacity(kept);
        return list;
    }

    fn markCovered(
        self: *Owner,
        candidates: *std.ArrayList(Exposure),
        decider: FenceView,
        witness: Witness,
    ) !void {
        var index: usize = 0;
        while (index < candidates.items.len) {
            var exposed = candidates.items[index];
            const pair = exposed.pair.toPair();
            if (!try decider.fenced(pair)) {
                index += 1;
                continue;
            }
            exposed.suspect = 1;
            exposed.witness = witness;
            const subject: Subject = .{
                .task = exposed.task,
                .work = if (exposed.has_work != 0) exposed.work else null,
            };
            try self.putExposure(subject, pair, exposed);
            _ = candidates.swapRemove(index);
        }
    }

    pub const Notice = struct { pair: Pair, witness: Witness };

    pub fn importFence(self: *Owner, pair: Pair, witness: Witness) !void {
        try self.admitFences(&.{.{ .pair = pair, .witness = witness }});
    }

    pub fn admitFences(self: *Owner, notice: []const Notice) !void {
        if (!self.namespace.store.transaction) return error.InvalidState;
        for (notice) |carried| {
            var value = try self.pairState(carried.pair);
            if (value.fenced == 0) try self.fenceRow(&value, carried.witness);
        }
        try self.coverUncovered();
    }

    fn coverStored(self: *Owner, candidates: *std.ArrayList(Exposure)) !void {
        if (candidates.items.len == 0) return;
        const staged = try FenceView.init(self);
        defer staged.deinit();
        const fenced_pairs = try self.fences(self.allocator);
        defer self.allocator.free(fenced_pairs);
        for (fenced_pairs) |value| {
            try staged.add(value.pair.toPair());
            try self.markCovered(candidates, staged, value.witness);
            if (candidates.items.len == 0) return;
        }
    }

    pub const Turn = enum { idle, due };

    pub fn work(self: *Owner, turn: Turn) !bool {
        var verification_turn: VerificationTurn = .{};
        return try self.schedule(turn, &verification_turn) or verification_turn.yield_adaptive;
    }

    pub fn schedule(self: *Owner, turn: Turn, completed: *VerificationTurn) !bool {
        if (!self.quiescent()) return false;
        try self.reclaimClosed();
        if (self.verifier.asynchronous() and !self.backgroundVacant()) return false;
        if (try self.runnableJobs() == 0) return false;
        const pending = try self.jobs(self.allocator);
        defer self.allocator.free(pending);
        std.mem.sort(Job, pending, {}, earlier);
        for (pending) |job| {
            if (job.phase == .residual) continue;
            if (job.obligation == .adaptive) {
                if (completed.yield_adaptive) continue;
                const progress = try self.advanceAdaptive(job) orelse continue;
                if (progress != .yielded) return true;
                if (self.verifier.asynchronous() and job.unstarted()) completed.progressed = true;
                completed.yield_adaptive = true;
                return false;
            }
            const replays = &self.namespace.replays;
            if (replays.live(job.key) or (turn == .idle and replays.paced(job.key))) continue;
            if (self.verifier.asynchronous()) {
                if (try self.issueProbation(job)) return true;
                continue;
            }
            if (try self.probate(job)) return true;
        }
        return false;
    }

    fn probate(self: *Owner, job: Job) !bool {
        const resolved = try self.resolve(job);
        if (resolved == .unavailable) return false;
        const started = self.now();
        var selected = job;
        try self.start(&selected);
        try self.verifyReserved(selected, resolved, started);
        return true;
    }

    fn verifyReserved(self: *Owner, selected: Job, resolved: Resolved, started: u64) !void {
        const compared = switch (resolved) {
            .prepared => |prepared| try self.replayJob(prepared, selected),
            .lost => Compared{ .verdict = .{ .incomplete = .{
                .key = selected.key.raw(),
                .reason = .origin,
            } }, .cost = 0 },
            .unavailable => unreachable,
        };
        try self.finish(selected, compared);
        self.serve(@max(self.now() -| started, compared.cost));
    }

    fn issueProbation(self: *Owner, job: Job) !bool {
        if (!self.backgroundVacant()) return false;
        const started = self.cpu();
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const key = job.key;
        const stored = try self.storedOrigin(a, job.pair.artifact, job.image) orelse
            return self.closeUnreplayable(job, .{ .verdict = .{ .incomplete = .{
                .key = key.raw(),
                .reason = .origin,
            } }, .cost = 0 });
        const captured = try self.body(.evidence, std.mem.asBytes(&job.key), a) orelse
            return self.closeUnreplayable(job, .{ .verdict = null, .cost = 0 });
        const replays = &self.namespace.replays;
        const grant = try replays.reserve(self.namespace.allocator, job.key);
        errdefer replays.release(job.key);
        const input = self.wholeInput(key, job.pair.artifact, stored, captured, grant);
        var prepared = try self.verifier.prepare(input);
        defer prepared.deinit();
        var selected = job;
        try self.start(&selected);
        const launched = prepared.launch(.{
            .setup = 0,
            .run = .{ .probation = selected },
        }) orelse {
            replays.release(job.key);
            try self.restoreProbation(selected, 0);
            return false;
        };
        launched.ticket.setup = self.cpu() -| started;
        return true;
    }

    fn closeUnreplayable(self: *Owner, job: Job, compared: Compared) !bool {
        var selected = job;
        try self.start(&selected);
        try self.finish(selected, compared);
        return true;
    }

    fn settleProbation(self: *Owner, job: Job, cost: u64, finished: runner.Finished) !void {
        const replays = &self.namespace.replays;
        const a = self.namespace.allocator;
        var run = replays.grant(job.key);
        const next = run.decide(job.key, job.pair.toPair(), finished.output);
        switch (next) {
            .retry => {
                try replays.runs.ensureUnusedCapacity(a, 1);
                try self.restoreProbation(job, cost);
                replays.runs.putAssumeCapacity(job.key, run);
            },
            .decided => |verdict| {
                try self.finish(job, .{ .verdict = verdict, .cost = cost });
                self.serve(cost);
                try self.forwardSlice(finished.measured);
            },
        }
    }

    fn restoreProbation(self: *Owner, job: Job, cost: u64) !void {
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        var value = try self.pairState(job.pair.toPair());
        value.replay_nanoseconds +|= cost;
        try self.put(.pair, std.mem.asBytes(&value.pair), value);
        if (try self.reserved(job)) {
            var restored = job;
            restored.phase = .pending;
            restored.spent +|= cost;
            restored.charged = 0;
            try self.put(.job, std.mem.asBytes(&job.key), restored);
        }
        try self.namespace.commit("certification.retry");
        self.serve(cost);
    }

    fn reserved(self: *Owner, job: Job) !bool {
        if (job.phase != .running or !contracts.eql(job.epoch, self.epoch)) return false;
        const id = std.mem.asBytes(&job.key);
        const bytes = try self.body(.job, id, self.allocator) orelse return false;
        defer self.allocator.free(bytes);
        return std.mem.eql(u8, bytes, std.mem.asBytes(&job));
    }

    fn unreserved(self: *Owner, value: *PairState, compared: Compared) !void {
        if (compared.verdict) |known| if (ruling(known) == .mismatch)
            return self.suspect(value, known);
        try self.put(.pair, std.mem.asBytes(&value.pair), value.*);
    }

    fn earlier(_: void, job: Job, other: Job) bool {
        if (job.obligation != other.obligation) return job.obligation == .probation;
        if (job.key.issuer != other.key.issuer) return job.key.issuer < other.key.issuer;
        if (job.key.sequence != other.key.sequence) return job.key.sequence < other.key.sequence;
        return std.mem.order(u8, &job.key.origin, &other.key.origin) == .lt;
    }

    fn body(self: *Owner, kind: Kind, id: []const u8, a: std.mem.Allocator) !?[]u8 {
        return self.namespace.store.certification(a, @backingInt(kind), id);
    }

    pub fn slice(self: *Owner, job: Job) !Slice {
        const bytes = try self.body(.adaptive_slice, std.mem.asBytes(&job.key), self.allocator);
        const saved = bytes orelse return .{ .task = job.task, .key = job.key, .number = job.runs };
        defer self.allocator.free(saved);
        const value = try decode(Slice, saved);
        if (!contracts.eql(value.key, job.key) or !contracts.eql(value.task, job.task) or
            value.number != job.runs or value.fuel != 1 or !runner.validCharge(value.nanoseconds))
            return error.CorruptState;
        if (job.phase == .running and job.charged != value.nanoseconds) return error.CorruptState;
        return value;
    }

    const Reservation = union(enum) {
        waiting,
        recorded,
        issued: struct { closed: u64, started: u64, launch: Launch },
    };

    const Launch = union(enum) {
        local,
        finished: runner.Finished,
        ready: Verifier.Prepared,

        fn deinit(self: *Launch) void {
            if (self.* == .ready) self.ready.deinit();
        }
    };

    fn reserve(self: *Owner, job: *Job, right: *Slice) !Reservation {
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        if (!(try self.budgetAuthority(job.task)).local()) return .waiting;
        const id = std.mem.asBytes(&job.key);
        const current = try self.body(.job, id, self.allocator) orelse return .waiting;
        defer self.allocator.free(current);
        if (!std.mem.eql(u8, current, std.mem.asBytes(job))) return .waiting;
        var balance = try self.freezeBalance(job.task);
        const value = &balance;
        if (!contracts.eql(value.outstanding, job.key)) return error.CorruptState;
        const interrupted = job.phase == .running;
        interruptCharge(job, value);
        if (right.nanoseconds > value.unspent()) {
            if (value.closed != 0) {
                job.phase = .residual;
                value.outstanding = .{};
                value.reserved = 0;
            } else if (!interrupted) return .waiting;
            try self.put(.job, id, job.*);
            try self.put(.adaptive_slice, id, right.*);
            try self.putLedger(value.*);
            try self.namespace.commit("certification.suspension");
            return .recorded;
        }
        right.number = try std.math.add(u64, right.number, 1);
        try self.io.randomSecure(&right.worker_epoch);
        value.reserved -|= right.nanoseconds;
        value.spent += right.nanoseconds;
        job.charged = right.nanoseconds;
        job.runs = right.number;
        job.phase = .running;
        try self.put(.job, id, job.*);
        try self.put(.adaptive_slice, id, right.*);
        try self.putLedger(value.*);
        const started = self.cpu();
        var launch = try self.prepareSlice(job.*, right.*, started);
        errdefer launch.deinit();
        if (builtin.is_test and self.probe.crash == .start) return error.Crash;
        try self.namespace.commit("certification.slice");
        return .{ .issued = .{ .closed = value.closed, .started = started, .launch = launch } };
    }

    fn advanceAdaptive(self: *Owner, selected: Job) !?SliceProgress {
        const asynchronous = self.verifier.asynchronous();
        if (asynchronous and !self.backgroundVacant()) return null;
        if (self.namespace.services.waitingToFreeze(selected.task)) return null;
        const active = &self.namespace.replay_active;
        if (!active.claim(&selected)) return null;
        var issued = false;
        defer if (!issued) active.vacate();
        var job = selected;
        var right = try self.slice(job);
        var grant = switch (try self.reserve(&job, &right)) {
            .waiting => return null,
            .recorded => return .settled,
            .issued => |grant| grant,
        };
        defer grant.launch.deinit();
        if (builtin.is_test and self.probe.crash == .replay) return error.Crash;
        const run: Adaptive = .{ .job = job, .right = right, .closed = grant.closed };
        const progress = try self.issueSlice(run, grant.started, &grant.launch);
        issued = progress == .launched;
        return progress;
    }

    fn sliceOnOwner(self: *Owner, run: Adaptive, started: u64) !SliceProgress {
        var job = run.job;
        var right = run.right;
        const receiver = if (builtin.is_test)
            self.probe.response_allocator orelse self.allocator
        else
            self.allocator;
        var result = self.runSlice(receiver, job, right, started) catch |err| switch (err) {
            error.OutOfMemory, error.WorkerUnavailable => operational,
            else => return err,
        };
        defer if (result.output == .cursor) receiver.free(result.output.cursor.bytes);
        defer if (result.measured) |bytes| receiver.free(bytes);
        if (builtin.is_test) {
            if (self.probe.slice_verdict) |change| if (result.output == .verdict) {
                result.output.verdict = change(result.output.verdict);
            };
            self.probe.completed_cursor = result.output == .cursor;
            self.probe.child_cpu = result.child_cpu;
            self.probe.slice_cost = (result.child_cpu orelse 0) +| (self.cpu() -| started);
            if (self.probe.crash == .verdict and result.output != .retry) return error.Crash;
        }
        self.serve(try self.reconcile(&job, &right, result, self.cpu() -| started, run.closed));
        return .of(result.output);
    }

    fn runSlice(
        self: *Owner,
        receiver: std.mem.Allocator,
        job: Job,
        right: Slice,
        started: u64,
    ) !runner.Finished {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        return switch (try self.sliceInput(scratch.allocator(), job, right, started)) {
            .finished => |done| done,
            .ready => |ready| runner.runUntil(
                receiver,
                ready.replay,
                ready.cpu_us,
                ready.stalls,
                &self.verifier.stopping,
            ),
        };
    }

    fn prepareSlice(self: *Owner, job: Job, right: Slice, started: u64) !Launch {
        if (!self.verifier.asynchronous()) return .local;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        return switch (try self.sliceInput(scratch.allocator(), job, right, started)) {
            .finished => |done| .{ .finished = done },
            .ready => |input| .{ .ready = try self.verifier.prepare(input) },
        };
    }

    fn issueSlice(self: *Owner, run: Adaptive, started: u64, launch: *Launch) !SliceProgress {
        const done = switch (launch.*) {
            .local => return self.sliceOnOwner(run, self.cpu()),
            .finished => |finished| finished,
            .ready => |*prepared| issue: {
                prepared.input.cpu_us = self.sliceAllowance(run.right.nanoseconds, started);
                if (prepared.input.cpu_us == 0) break :issue exhausted;
                const launched = prepared.launch(.{
                    .setup = 0,
                    .run = .{ .adaptive = run },
                }) orelse break :issue operational;
                launched.ticket.setup = self.cpu() -| started;
                return .launched;
            },
        };
        var job = run.job;
        var right = run.right;
        const parent = self.cpu() -| started;
        self.serve(try self.reconcile(&job, &right, done, parent, run.closed));
        return .of(done.output);
    }

    const operational: runner.Finished = .{ .output = .{ .retry = .operational }, .child_cpu = 0 };
    const exhausted: runner.Finished = .{ .output = .{ .retry = .exhausted }, .child_cpu = 0 };

    fn sliceAllowance(self: *Owner, grant_ns: u64, started: u64) u64 {
        const setup_ns = self.cpu() -| started;
        return (grant_ns -| runner.accounting_margin -| setup_ns) / std.time.ns_per_us;
    }

    fn settleSlice(self: *Owner, run: Adaptive, parent: u64, finished: runner.Finished) !void {
        var job = run.job;
        var right = run.right;
        var done = finished;
        if (builtin.is_test) {
            if (self.probe.slice_verdict) |change| if (done.output == .verdict) {
                done.output.verdict = change(done.output.verdict);
            };
            self.probe.completed_cursor = done.output == .cursor;
            self.probe.child_cpu = done.child_cpu;
            self.probe.slice_cost = (done.child_cpu orelse 0) +| parent;
        }
        const cost = self.reconcile(&job, &right, done, parent, run.closed) catch |err| {
            if (err != error.StaleSlice) return err;
            try self.staleSlice(job, done);
            self.namespace.replay_active.vacate();
            return;
        };
        self.namespace.replay_active.vacate();
        self.serve(cost);
    }

    fn staleSlice(self: *Owner, job: Job, finished: runner.Finished) !void {
        try self.rejectMismatch(job.key, job.pair.toPair(), finished.output);
    }

    fn rejectMismatch(self: *Owner, key: Key, pair: Pair, output: runner.Output) !void {
        if (output != .verdict) return;
        const verdict = output.verdict;
        if (ruling(verdict) != .mismatch or !matchesAttempt(verdict, key, pair)) return;
        try self.reject(key, pair, verdict);
    }

    const SliceInput = union(enum) { finished: runner.Finished, ready: verification.Input };

    fn sliceInput(
        self: *Owner,
        a: std.mem.Allocator,
        job: Job,
        right: Slice,
        started: u64,
    ) !SliceInput {
        const id = std.mem.asBytes(&job.key);
        const key = job.key;
        const stored = try self.storedOrigin(a, job.pair.artifact, job.image) orelse
            return .{ .finished = incomplete(key, .origin) };
        const captured = try self.body(.evidence, id, a) orelse
            return .{ .finished = incomplete(key, .capture) };
        const cursor = try self.body(.adaptive_cursor, id, a) orelse "";
        if (cursor.len != right.cursor_bytes) return .{ .finished = incomplete(key, .restore) };
        if (builtin.is_test) self.burnCpu(started, self.probe.setup);
        const cpu_us = self.sliceAllowance(right.nanoseconds, started);
        if (cpu_us == 0) return .{ .finished = exhausted };
        return .{ .ready = .{ .replay = .{
            .key = job.key,
            .artifact = job.pair.artifact,
            .runtime = stored.runtime,
            .image = stored.image,
            .record = captured,
            .authorized = right.authorized_cursor,
            .cursor = cursor,
            .fuel = right.fuel,
            .burn = if (builtin.is_test and cursor.len == 0) self.probe.burn else 0,
            .spin = if (builtin.is_test) self.probe.spin else 0,
            .kill = builtin.is_test and self.probe.kill,
            .cpu_limit = if (builtin.is_test) self.probe.cpu_limit else null,
            .measure = replay_seam.measuring(self.observer),
        }, .cpu_us = cpu_us, .stalls = right.stalls } };
    }

    fn incomplete(key: Key, reason: anytype) runner.Finished {
        return .{
            .output = .{ .verdict = .{ .incomplete = .{ .key = key.raw(), .reason = reason } } },
            .child_cpu = 0,
        };
    }

    fn burnCpu(self: *Owner, started: u64, duration: u64) void {
        if (duration == 0) return;
        var spin: u64 = 0;
        while (self.cpu() -| started < duration) spin +%= 1;
        std.mem.doNotOptimizeAway(spin);
    }

    fn reconcile(
        self: *Owner,
        job: *Job,
        right: *Slice,
        result: runner.Finished,
        parent: u64,
        closed: u64,
    ) !u64 {
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        if (!(try self.budgetAuthority(job.task)).local()) return error.StaleSlice;
        const id = std.mem.asBytes(&job.key);
        const saved = try self.body(.adaptive_slice, id, self.allocator) orelse
            return error.StaleSlice;
        defer self.allocator.free(saved);
        if (!std.mem.eql(u8, saved, std.mem.asBytes(right))) return error.StaleSlice;
        const bytes = try self.body(.job, id, self.allocator) orelse return error.StaleSlice;
        defer self.allocator.free(bytes);
        if (!std.mem.eql(u8, bytes, std.mem.asBytes(job))) return error.StaleSlice;
        var balance = try self.freezeBalance(job.task);
        const value = &balance;
        if (!contracts.eql(value.outstanding, job.key) or job.phase != .running or
            value.spent < job.charged) return error.CorruptState;
        const key = job.key;
        const settled = restrictedIncomplete(result.output, key);
        var output: runner.Output = switch (settled) {
            .verdict => |verdict| if (matchesAttempt(verdict, key, job.pair.toPair()))
                settled
            else
                .{ .verdict = .{ .incomplete = .{ .key = key.raw(), .reason = .origin } } },
            .retry, .cursor => settled,
        };
        const storage = try self.storeOutput(id, key, right, &output);
        const cost = sliceCost(job.charged, result, parent +| storage);
        const overrun = cost -| job.charged;
        value.spent -= job.charged - (cost - overrun);
        const from_reserved = @min(overrun, value.reserved);
        value.reserved -= from_reserved;
        value.spent += from_reserved;
        const remaining = overrun - from_reserved;
        const covered = @min(remaining, value.available());
        value.spent += covered;
        value.overrun +|= remaining - covered;
        job.spent +|= cost;
        job.charged = 0;
        job.phase = .pending;
        var pair = try self.pairState(job.pair.toPair());
        pair.replay_nanoseconds +|= cost;
        switch (output) {
            .verdict => |verdict| {
                if (ruling(verdict) == .mismatch)
                    try validateMismatch(key, job.pair.toPair(), verdict);
                const credit = value.closed == closed;
                const compared: Compared = .{ .verdict = verdict, .cost = job.spent };
                try self.dispose(&pair, job.*, compared, credit);
                try store.deleteCertification(@backingInt(Kind.job), id);
                value.outstanding = .{};
                value.reserved = 0;
            },
            .retry, .cursor => {
                try self.put(.pair, std.mem.asBytes(&pair.pair), pair);
                try self.put(.job, id, job.*);
            },
        }
        try self.putLedger(value.*);
        try self.namespace.commit("certification.reconcile");
        try self.forwardSlice(result.measured);
        return cost;
    }

    fn forwardSlice(self: *Owner, answer: ?[]const u8) !void {
        if (comptime !replay_seam.enabled) return;
        const bytes = answer orelse return;
        var parsed = try std.json.parseFromSlice(runner.Measured, self.allocator, bytes, .{});
        defer parsed.deinit();
        replay_seam.observe(self.observer, .{
            .binding = parsed.value.binding,
            .from = parsed.value.from,
            .next = parsed.value.next,
            .end = parsed.value.end,
            .records = parsed.value.records,
        });
    }

    fn sliceCost(charged: u64, result: runner.Finished, parent: u64) u64 {
        const observed = if (result.child_cpu) |child| child +| parent else charged +| parent;
        const hung = result.output == .retry and result.output.retry == .hung;
        return if (hung) @max(charged, observed) else observed;
    }

    fn deleteAdaptive(self: *Owner, id: []const u8) !void {
        const store = &self.namespace.store;
        for ([_]Kind{ .evidence, .adaptive_cursor, .adaptive_slice }) |kind|
            try store.deleteCertification(@backingInt(kind), id);
    }

    fn closeAdaptiveIncomplete(
        self: *Owner,
        id: []const u8,
        key: Key,
        output: *runner.Output,
    ) !void {
        output.* = .{ .verdict = .{ .incomplete = .{
            .key = key.raw(),
            .reason = .capture,
        } } };
        try self.deleteAdaptive(id);
    }

    fn storeOutput(
        self: *Owner,
        id: []const u8,
        key: Key,
        right: *Slice,
        output: *runner.Output,
    ) !u64 {
        const started = self.cpu();
        const store = &self.namespace.store;
        switch (output.*) {
            .cursor => |cursor| {
                store.putSizedCertification(
                    @backingInt(Kind.adaptive_cursor),
                    id,
                    cursor.bytes,
                ) catch |err| switch (err) {
                    error.RowTooLarge => {
                        try self.closeAdaptiveIncomplete(id, key, output);
                        return self.cpu() -| started;
                    },
                    else => return err,
                };
                right.authorized_cursor = cursor.digest;
                right.cursor_bytes = cursor.bytes.len;
                if (builtin.is_test) self.burnCpu(started, self.probe.cursor_cpu);
                right.nanoseconds = runner.minimum_charge;
                right.stalls = 0;
            },
            .retry => |reason| switch (reason) {
                .operational, .restricted => {},
                .hung => right.stalls +|= 1,
                .exhausted => if (right.nanoseconds >= runner.maximum_charge) {
                    try self.closeAdaptiveIncomplete(id, key, output);
                } else {
                    right.nanoseconds = @min(runner.maximum_charge, right.nanoseconds *| 2);
                },
            },
            .verdict => try self.deleteAdaptive(id),
        }
        if (output.* != .verdict) try self.put(.adaptive_slice, id, right.*);
        return self.cpu() -| started;
    }

    fn start(self: *Owner, job: *Job) !void {
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        const interrupted = if (job.phase == .running) job.charged else 0;
        job.lost +|= interrupted;
        job.spent +|= interrupted;
        std.debug.assert(job.obligation == .probation);
        job.charged = job.estimate;
        job.phase = .running;
        job.runs += 1;
        job.epoch = self.epoch;
        try self.put(.job, std.mem.asBytes(&job.key), job.*);
        if (builtin.is_test) if (self.probe.crash == .start) return error.Crash;
        try self.namespace.commit("certification.start");
    }

    fn replayJob(self: *Owner, prepared: kosmos.Prepared, job: Job) !Compared {
        if (builtin.is_test) if (self.probe.crash == .replay) return error.Crash;
        const bytes = try self.namespace.store.certification(
            self.allocator,
            @backingInt(Kind.evidence),
            std.mem.asBytes(&job.key),
        ) orelse return .{ .verdict = null, .cost = 0 };
        defer self.allocator.free(bytes);
        const key = job.key;
        return switch (try self.compare(prepared, bytes)) {
            .deferred => |failure| return failure.err,
            .replayed => |result| .{
                .verdict = if (result.verdict) |verdict|
                    if (matchesAttempt(verdict, key, job.pair.toPair()))
                        verdict
                    else
                        .{ .incomplete = .{ .key = key.raw(), .reason = .origin } }
                else
                    null,
                .cost = result.cost,
            },
            .unreplayable => |cost| .{
                .verdict = .{ .incomplete = .{ .key = key.raw(), .reason = .capture } },
                .cost = cost,
            },
        };
    }

    fn finish(self: *Owner, job: Job, compared: Compared) !void {
        try self.commitProbation(job, compared);
        self.namespace.replays.forget(job.key);
    }

    fn commitProbation(self: *Owner, job: Job, compared: Compared) !void {
        if (compared.verdict) |known| if (ruling(known) == .mismatch)
            try validateMismatch(job.key, job.pair.toPair(), known);
        if (builtin.is_test) if (self.probe.crash == .verdict) return error.Crash;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        var value = try self.pairState(job.pair.toPair());
        value.replay_nanoseconds +|= compared.cost;
        if (!try self.reserved(job)) {
            try self.unreserved(&value, compared);
            return self.namespace.commit("certification.unreserved");
        }
        try self.dispose(&value, job, compared, true);
        std.debug.assert(job.obligation == .probation);
        if (job.lost != 0) {
            var counters = try self.report();
            counters.probation_lost +|= job.lost;
            try self.put(.report, Report.id, counters);
        }
        const id = std.mem.asBytes(&job.key);
        try store.deleteCertification(@backingInt(Kind.job), id);
        try store.deleteCertification(@backingInt(Kind.evidence), id);
        try self.namespace.commit("certification.verdict");
    }

    fn dispose(
        self: *Owner,
        value: *PairState,
        job: Job,
        compared: Compared,
        credit: bool,
    ) !void {
        const verdict = compared.verdict orelse Verdict{ .incomplete = .{
            .key = job.key.raw(),
            .reason = .capture,
        } };
        const ruled = ruling(verdict);
        try self.releaseExposure(job, credit and ruled == .agreement);
        if (job.obligation == .probation) {
            switch (job.outcome) {
                .publication => {
                    std.debug.assert(value.pending_publications > 0);
                    value.pending_publications -= 1;
                },
                .refusal => {
                    std.debug.assert(value.pending_refusals > 0);
                    value.pending_refusals -= 1;
                },
            }
            if (ruled == .incomplete or ruled == .unpaired) switch (job.outcome) {
                .publication => value.omitted_publications += 1,
                .refusal => value.omitted_refusals += 1,
            } else {
                const end = value.first32_end_ordinal;
                value.compared(job.outcome, @intFromBool(end == 0 or job.ordinal <= end));
            }
        }
        switch (ruled) {
            .agreement => {
                if (!credit) return self.put(.pair, std.mem.asBytes(&value.pair), value.*);
                value.agreements += 1;
                value.estimate = (value.estimate +| compared.cost) / 2;
                try self.put(.pair, std.mem.asBytes(&value.pair), value.*);
            },
            .incomplete => {
                value.incomplete += 1;
                try self.put(.pair, std.mem.asBytes(&value.pair), value.*);
            },
            .unpaired => {
                value.incomplete += 1;
                try self.put(.pair, std.mem.asBytes(&value.pair), value.*);
                try self.unpair(job.subject(), job.key, job.pair.toPair(), verdict);
            },
            .mismatch => {
                value.estimate = (value.estimate +| compared.cost) / 2;
                try self.suspect(value, verdict);
            },
        }
    }

    pub fn jobs(self: *Owner, a: std.mem.Allocator) ![]Job {
        const rows = try self.namespace.store.certifications(a, @backingInt(Kind.job));
        defer free(a, rows);
        const list = try a.alloc(Job, rows.len);
        errdefer a.free(list);
        for (rows, list) |row, *value| value.* = try decode(Job, row);
        return list;
    }

    pub fn evidence(self: *Owner, a: std.mem.Allocator, key: Id) !?[]u8 {
        const id = std.mem.asBytes(&key);
        return self.namespace.store.certification(a, @backingInt(Kind.evidence), id);
    }

    pub fn pairs(self: *Owner, a: std.mem.Allocator) ![]PairState {
        const rows = try self.namespace.store.certifications(a, @backingInt(Kind.pair));
        defer free(a, rows);
        const list = try a.alloc(PairState, rows.len);
        errdefer a.free(list);
        for (rows, list) |row, *value|
            value.* = try PairState.fromRow(row);
        return list;
    }

    pub fn fences(self: *Owner, a: std.mem.Allocator) ![]PairState {
        const all = try self.pairs(a);
        defer a.free(all);
        var list: std.ArrayList(PairState) = .empty;
        errdefer list.deinit(a);
        for (all) |value| if (value.fenced != 0) try list.append(a, value);
        return list.toOwnedSlice(a);
    }

    pub fn suspects(self: *Owner, a: std.mem.Allocator) ![]Exposure {
        var list: std.ArrayList(Exposure) = .empty;
        errdefer list.deinit(a);
        _ = try self.suspectRows(a, &list, std.math.maxInt(usize));
        return list.toOwnedSlice(a);
    }

    fn suspectRows(
        self: *Owner,
        a: std.mem.Allocator,
        samples: ?*std.ArrayList(Exposure),
        limit: usize,
    ) !u64 {
        const store = &self.namespace.store;
        var query = try store.database.prepare(
            "SELECT id,body FROM certification WHERE kind=? ORDER BY id",
            &.{.{ .integer = @backingInt(Kind.suspect) }},
        );
        defer query.deinit();
        var total: u64 = 0;
        while (try query.step() == .row) {
            const value = try decodeExposure(try query.bytes(0), try query.bytes(1));
            if (value.suspect == 0) return error.CorruptState;
            total += 1;
            if (samples) |list| if (list.items.len < limit) try list.append(a, value);
        }
        return total;
    }

    pub fn suspected(self: *Owner, subject: Subject) !bool {
        if (builtin.is_test) if (self.probe.suspect_read_failure) |err| return err;
        const prefix = exposurePrefix(subject);
        const first = prefix ++ @as([@sizeOf(Code)]u8, @splat(0));
        const last = prefix ++ @as([@sizeOf(Code)]u8, @splat(0xff));
        var query = try self.namespace.store.database.prepare(
            "SELECT id,body FROM certification WHERE kind=? AND id BETWEEN ? AND ? LIMIT 1",
            &.{
                .{ .integer = @backingInt(Kind.suspect) },
                .{ .blob = &first },
                .{ .blob = &last },
            },
        );
        defer query.deinit();
        if (try query.step() != .row) return false;
        const value = try decodeExposure(try query.bytes(0), try query.bytes(1));
        if (value.suspect == 0) return error.CorruptState;
        return true;
    }

    pub const Samples = struct {
        fences: std.ArrayList(PairState) = .empty,
        suspects: std.ArrayList(Exposure) = .empty,
    };

    pub fn statistics(self: *Owner, a: std.mem.Allocator) !Statistics {
        return self.summary(a, null);
    }

    pub fn summary(self: *Owner, a: std.mem.Allocator, samples: ?*Samples) !Statistics {
        var result: Statistics = .{};
        if (samples) |out| {
            out.fences.clearRetainingCapacity();
            out.suspects.clearRetainingCapacity();
        }
        const store = &self.namespace.store;
        var all = try store.certificationRows(@backingInt(Kind.pair));
        defer all.deinit();
        var publications: u128 = 0;
        while (try all.step() == .row) {
            const value = try PairState.fromRow(try all.bytes(0));
            result.pairs += 1;
            publications += value.publications;
            inline for (.{
                "refusals",           "mandatory", "selected",
                "overflow",           "unchecked", "agreements",
                "incomplete",         "holds",     "hold_nanoseconds",
                "replay_nanoseconds", "fenced",
            }) |name| @field(result, name) +|= @field(value, name);
            coverage(&result, value);
            if (samples) |out| if (value.fenced != 0 and out.fences.items.len < report_limit)
                try out.fences.append(a, value);
        }
        var queued = try store.certificationRows(@backingInt(Kind.job));
        defer queued.deinit();
        const instant = self.wall();
        var oldest: u64 = instant;
        while (try queued.step() == .row) {
            const job = try decode(Job, try queued.bytes(0));
            switch (job.phase) {
                .pending => result.pending += 1,
                .running => {
                    const active_run = switch (job.obligation) {
                        .probation => self.namespace.replays.live(job.key),
                        .adaptive => self.namespace.replay_active.holds(job.key),
                    };
                    if (active_run) result.pending += 1 else result.interrupted += 1;
                },
                .residual => result.residual += 1,
            }
            if (job.obligation == .probation) result.lost +|= job.lost;
            result.evidence_retained_bytes +|= job.bytes;
            if (job.phase != .residual and job.queued_at != 0) oldest = @min(oldest, job.queued_at);
        }
        result.oldest_pending_age_nanoseconds = instant -| oldest;
        const reported = try self.report();
        result.lost +|= reported.probation_lost;
        const retained = result.evidence_retained_bytes;
        result.evidence_high_water_bytes = @max(reported.evidence_high_water, retained);
        result.base_publications = reported.base_publications;
        result.publications = reportedCounter(publications);
        const total = publications + result.base_publications;
        result.t_share_permille = scaledRatio(publications, total, 1000);
        try self.rights(&result);
        const list = if (samples) |out| &out.suspects else null;
        result.suspects = try self.suspectRows(a, list, report_limit);
        return result;
    }

    fn coverage(result: *Statistics, value: PairState) void {
        result.first32_publications +|= @min(value.publications, probation);
        result.first32_publications_compared +|= value.first32_publications_compared;
        result.first32_refusals +|= value.first32_refusals;
        result.first32_refusals_compared +|= value.first32_refusals_compared;
        result.probation_publications +|= value.compared_publications +|
            value.omitted_publications +| value.pending_publications;
        result.probation_publications_omitted +|= value.omitted_publications;
        result.probation_publications_compared +|= value.compared_publications;
        result.probation_refusals +|= value.compared_refusals +|
            value.omitted_refusals +| value.pending_refusals;
        result.probation_refusals_omitted +|= value.omitted_refusals;
        result.probation_refusals_compared +|= value.compared_refusals;
        result.hold_wall_nanoseconds +|= value.hold_wall_nanoseconds;
    }

    fn rights(self: *Owner, result: *Statistics) !void {
        var ledgers = try self.namespace.store.certificationRows(@backingInt(Kind.ledger));
        defer ledgers.deinit();
        var earned: u128 = 0;
        var spent: u128 = 0;
        while (try ledgers.step() == .row) {
            const value = try decode(Ledger, try ledgers.bytes(0));
            earned += value.earned;
            spent += @as(u128, value.spent) + value.overrun;
            result.lost +|= value.lost;
            result.adaptive_opportunities +|= value.opportunities;
            result.adaptive_selections +|= value.selections;
            result.unreconciled_reserved_nanoseconds +|= value.reserved;
            result.overrun_nanoseconds +|= value.overrun;
        }
        result.adaptive_earned_nanoseconds = reportedCounter(earned);
        result.adaptive_spent_nanoseconds = reportedCounter(spent);
        result.adaptive_rate_permille = scaledRatio(spent, earned, sampling_permille);
        result.unreconciled_selections = try self.count(.adaptive_selection);
        result.escrowed_rights = try self.count(.adaptive_transfer);
    }
};

fn reportedCounter(total: u128) u64 {
    return @intCast(@min(total, std.math.maxInt(u64)));
}

fn scaledRatio(numerator: u128, denominator: u128, comptime scale: u64) u64 {
    comptime std.debug.assert(scale <= 1000);
    if (denominator == 0) return 0;
    return reportedCounter(numerator * scale / denominator);
}

fn divCeil(numerator: u64, denominator: u64) u64 {
    std.debug.assert(denominator != 0);
    return numerator / denominator + @intFromBool(numerator % denominator != 0);
}

fn instantOf(nanoseconds: anytype) u64 {
    return std.math.cast(u64, @max(0, nanoseconds)) orelse std.math.maxInt(u64);
}

fn decode(comptime T: type, bytes: []const u8) !T {
    if (bytes.len != @sizeOf(T)) return error.CorruptState;
    return std.mem.bytesToValue(T, bytes);
}

fn free(a: std.mem.Allocator, rows: []const []u8) void {
    for (rows) |row| a.free(row);
    a.free(rows);
}

test "E7 F4 RequestHolds.comparingRoot blocks children while root waits for verifier" {
    const a = std.testing.allocator;
    var holds: RequestHolds = .{};
    defer holds.deinit(a);
    const task: state.TaskId = @splat(0x74);
    try std.testing.expect(!holds.comparingRoot(task));
    const held = try holds.reserve(a, .{
        .publisher = .{ .task = task },
        .key = .{ .origin = @splat(1), .issuer = 1, .sequence = 1 },
        .pair = .{ .artifact = @splat(3), .compiler = @splat(4), .code = @splat(5) },
        .record = @splat(6),
        .binding = .{ .digest = @splat(2), .revision = 1 },
    });
    try std.testing.expect(!holds.comparingRoot(task));
    held.waiting = true;
    try std.testing.expect(holds.comparingRoot(task));
    held.waiting = false;
    held.started = true;
    try std.testing.expect(holds.comparingRoot(task));
    held.started = false;
    try std.testing.expect(!holds.comparingRoot(task));
}
