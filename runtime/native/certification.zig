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
