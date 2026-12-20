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
pub const Key = Certification.Key;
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
    lease = 0,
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
    exposure_overlap = 26,
    adaptive_arrival = 27,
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

pub const Id = extern struct {
    issuer: u64 = 0,
    sequence: u64 = 0,

    pub fn of(key: Key) Id {
        return .{ .issuer = key.issuer, .sequence = key.sequence };
    }
    pub fn toKey(self: Id) Key {
        return .{ .issuer = self.issuer, .sequence = self.sequence };
    }
    pub fn empty(self: Id) bool {
        return self.sequence == 0;
    }
};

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

    pub fn fromRow(
        _: std.mem.Allocator,
        store: *@import("store.zig").Store,
        bytes: []const u8,
    ) !PairState {
        if (bytes.len == @sizeOf(PairState)) return std.mem.bytesToValue(PairState, bytes);
        const uncounted_refusals = @offsetOf(PairState, "pending_refusals");
        const unobserved_size = @offsetOf(PairState, "executor");
        const legacy_size = @offsetOf(PairState, "pending_publications");
        if (bytes.len != uncounted_refusals and bytes.len != unobserved_size and
            bytes.len != legacy_size) return error.CorruptState;
        var value: PairState = std.mem.zeroes(PairState);
        @memcpy(std.mem.asBytes(&value)[0..bytes.len], bytes);
        if (bytes.len <= unobserved_size) value.executor = .unobserved;
        const need_publications = bytes.len == legacy_size and value.mandatory != 0;
        const need_refusals = value.probation_refusals != 0;
        if (!need_publications and !need_refusals) return value;
        var jobs = try store.certificationRows(@backingInt(Kind.job));
        defer jobs.deinit();
        while (try jobs.step() == .row) {
            const job = try decode(Job, try jobs.bytes(0));
            if (job.obligation != .probation or !contracts.eql(job.pair, value.pair)) continue;
            if (need_publications and job.outcome == .publication) value.pending_publications += 1;
            if (need_refusals and job.outcome == .refusal) value.pending_refusals += 1;
        }
        return value;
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

    fn add(self: *JobTotals, bytes: []const u8) !void {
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

    fn extendsRange(self: Unchecked, previous: Unchecked) bool {
        if (previous.count == 0 or previous.first > previous.last) return false;
        if (self.first > previous.first or self.last < previous.last) return false;
        if (self.count == std.math.maxInt(u64)) return true;
        if (self.count <= previous.count) return false;
        const added = self.count - previous.count;
        return added >= 2 or self.first == previous.first or self.last == previous.last;
    }

    pub fn add(self: *Unchecked, revision: u64) void {
        self.include(.{ .count = 1, .first = revision, .last = revision });
    }
};

pub const ExposureLink = struct { work: ?state.Digest, rest: Unchecked };
pub const ExposureLinks = contracts.Vector(ExposureLink, null);

pub const ExposureWindow = extern struct {
    const Entry = extern struct { key: Id = .{}, revision: u64 = 0 };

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
    const legacy_size = @offsetOf(Stream, "served_high");

    pub fn fromRow(raw: []const u8) !Stream {
        if (raw.len == @sizeOf(Stream)) return decode(Stream, raw);
        if (raw.len != legacy_size) return error.CorruptState;
        var out: Stream = std.mem.zeroes(Stream);
        @memcpy(std.mem.asBytes(&out)[0..legacy_size], raw);
        return out;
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

const Lease = extern struct { high_water: u64 };

pub const Report = extern struct {
    base_publications: u64 = 0,
    evidence_high_water: u64 = 0,
    probation_lost: u64 = 0,

    const id = "report";
};
pub const AttemptKeys = struct {
    issued: u64 = 0,
    durable: u64 = 0,

    fn issuer(namespace: *const Namespace) u64 {
        return std.mem.readInt(u64, namespace.identity[0..8], .little) | 1;
    }

    fn highWater(namespace: *Namespace) !u64 {
        const id = issuer(namespace);
        const prior = try namespace.store.certification(
            namespace.allocator,
            @backingInt(Kind.lease),
            std.mem.asBytes(&id),
        ) orelse return namespace.keyClaim();
        defer namespace.allocator.free(prior);
        return @max((try decode(Lease, prior)).high_water, try namespace.keyClaim());
    }

    pub fn claim(namespace: *Namespace) !void {
        const keys = &namespace.attempt_keys;
        if (keys.durable != 0) return;
        const prior = try highWater(namespace);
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
        return .{ .issuer = issuer(namespace), .sequence = keys.issued };
    }

    pub fn cover(namespace: *Namespace) !void {
        const store = &namespace.store;
        const keys = &namespace.attempt_keys;
        std.debug.assert(!store.fenced and !store.transaction and !store.projecting);
        std.debug.assert(keys.issued <= keys.durable);
        if (keys.durable == 0 or keys.durable - keys.issued >= lease_reserve) return;
        const prior = try highWater(namespace);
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
            if ((try PairState.fromRow(a, store, row)).fenced != 0) {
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
            const value = try PairState.fromRow(a, store, row);
            if (value.fenced == 0 or self.written.contains(value.pair) or
                self.pending.contains(value.pair)) continue;
            committed.commit(value.pair.toPair());
        }
        self.committed = committed;
        return committed;
    }
};

pub const Occupancy = struct {
    sequence: std.atomic.Value(u64) = .init(0),
    issuer: std.atomic.Value(u64) = .init(0),

    fn claim(self: *Occupancy, key: Id) bool {
        if (self.sequence.cmpxchgStrong(0, key.sequence, .acq_rel, .acquire) != null) return false;
        self.issuer.store(key.issuer, .release);
        return true;
    }

    pub fn holds(self: *const Occupancy, key: Id) bool {
        return self.sequence.load(.acquire) == key.sequence and
            self.issuer.load(.acquire) == key.issuer;
    }

    fn vacate(self: *Occupancy) void {
        self.issuer.store(0, .release);
        self.sequence.store(0, .release);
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
                    return .{ .decided = .{ .incomplete = .{ .key = key, .reason = .origin } } };
                },
                .cursor => .operational,
                .retry => |reason| reason,
            };
            self.* = self.next(reason) orelse
                return .{ .decided = .{ .incomplete = .{ .key = key, .reason = .capture } } };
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
        const id: Id = .of(key);
        var run = self.grant(id);
        const result = run.decide(key, pair, output);
        if (result == .retry) try self.runs.put(a, id, run) else self.forget(id);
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
    return .{ .verdict = .{ .incomplete = .{ .key = key, .reason = .capture } } };
}

pub fn matchesAttempt(verdict: Verdict, key: Key, pair: Pair) bool {
    return switch (verdict) {
        .agreement => |v| contracts.eql(key, v.key) and contracts.eql(@as(?Pair, pair), v.pair),
        .mismatch => |v| contracts.eql(key, v.key) and
            (v.pair == null or contracts.eql(@as(?Pair, pair), v.pair)),
        .incomplete => |v| contracts.eql(key, v.key),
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
            .key = .of(entry.key),
        };
    }

    fn decodeEntry(row: ArrivalRow, owner: *Owner) !Pending {
        if (row.has_work > 1 or owner.arrivals.id != row.owner) return error.CorruptState;
        return .{
            .owner = owner,
            .subject = .{ .task = row.task, .work = if (row.has_work == 1) row.work else null },
            .key = row.key.toKey(),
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

pub const RequestHolds = struct {
    stages: std.AutoHashMapUnmanaged(request_stage.Publisher, Progress) = .empty,
    retired: std.ArrayList(request_stage.Publisher) = .empty,

    const Progress = struct {
        key: Key,
        binding: StageBinding,
        waiting: bool = false,
        run: Replays.Run = .{},
        verdict: ?Verdict = null,
        cost: u64 = 0,
        wall: u64 = 0,
    };

    pub fn deinit(self: *RequestHolds, a: std.mem.Allocator) void {
        self.stages.deinit(a);
        self.retired.deinit(a);
    }

    pub fn retire(
        self: *RequestHolds,
        a: std.mem.Allocator,
        subject: request_stage.Publisher,
        raw: ?[]const u8,
    ) !void {
        const held = self.stages.getPtr(subject) orelse return;
        if (raw) |bytes| {
            const digest = @import("protean_content").digest(bytes);
            if (contracts.eql(digest, held.binding.digest)) return;
        }
        try self.retired.append(a, subject);
    }

    pub fn retireTask(self: *RequestHolds, a: std.mem.Allocator, task: state.TaskId) !void {
        var subjects = self.stages.keyIterator();
        while (subjects.next()) |subject| {
            if (contracts.eql(subject.task, task)) try self.retired.append(a, subject.*);
        }
    }

    pub fn finish(self: *RequestHolds, accepted: bool) void {
        if (accepted) for (self.retired.items) |subject| {
            _ = self.stages.remove(subject);
        };
        self.retired.clearRetainingCapacity();
    }

    fn lookup(self: *RequestHolds, pending: HoldRun) ?*Progress {
        const held = self.stages.getPtr(pending.publisher) orelse return null;
        if (!contracts.eql(held.key, pending.key) or
            !contracts.eql(held.binding.digest, pending.binding.digest)) return null;
        if (pending.publisher.child == null and
            held.binding.revision != pending.binding.revision) return null;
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
        _ = try AttemptKeys.highWater(namespace);
        _ = try self.runnableJobs();
        try LegacyCoverage.restore(&self);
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
        return .{
            .context = self,
            .select = selectAttempt,
            .surrender = surrender,
            .release = releaseCustody,
        };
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
        try self.record(publisher, revision, pair, .unobserved, arrival, image, .refusal, null);
        if (arrival.key()) |key|
            try request_stage.consumeSettled(&self.namespace.store, publisher, .of(key));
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
        return PairState.fromRow(self.allocator, &self.namespace.store, bytes);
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
            .issuer = attempt.key.issuer,
            .sequence = attempt.key.sequence,
            .artifact = attempt.pair.artifact,
            .compiler = attempt.pair.compiler,
            .code = attempt.pair.code,
            .record = try self.namespace.store.putObject(attempt.record),
        };
    }

    pub fn reopen(self: *Owner, a: std.mem.Allocator, saved: state.OpenAttempt) !Attempt {
        if (try self.fencedAttempt(saved)) return error.AttemptFenced;
        const key: Key = .{ .issuer = saved.issuer, .sequence = saved.sequence };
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
                if (value.issuer == attempt.issuer and value.sequence == attempt.sequence)
                    break true;
            } else false;
            if (!kept) try self.retireAttempt(subject, .{
                .issuer = attempt.issuer,
                .sequence = attempt.sequence,
            });
        }
    }

    fn decide(self: *Owner, subject: Subject, key: Key) !void {
        if (self.namespace.custody.contains(custodyId(key))) return;
        const chosen = (try self.selection(subject.task)) orelse return;
        if (!chosen.forSubject(subject) or !contracts.eql(chosen.key, Id.of(key))) return;
        if (try self.parked(subject, chosen.key)) return;
        _ = try self.takeSelection(.of(subject, .work), key, .attempt, .surrender);
    }

    fn retainedPair(saved: state.OpenAttempt) Pair {
        return .{ .artifact = saved.artifact, .compiler = saved.compiler, .code = saved.code };
    }

    fn selectAttempt(
        context: *anyopaque,
        subject: Subject,
        pair: Pair,
        source: Source,
    ) anyerror!evaluator.CaptureSelection {
        const self: *Owner = @ptrCast(@alignCast(context));
        if (try self.fenced(pair)) return .skipped;
        const value = try self.pairState(pair);
        const registered = try self.register(pair.artifact, source);
        if (value.needsPublication() and registered) return self.selectMandatory();
        const held = try self.currentHold(subject.task);
        if (!registered and !held) return .{ .omitted = .no_program_slot };
        if (held and value.probationary()) return self.selectMandatory();
        if (try self.adaptive(subject, pair, value.estimate, self.now())) |key|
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
        const estimate = @max(1, prediction);
        if (!(try self.budgetAuthority(subject.task)).local()) return null;
        const held = try self.refreshAccount(subject.task, instant) orelse return null;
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
        return self.acquire(subject, pair, try self.lease(), estimate, instant);
    }

    fn acquire(
        self: *Owner,
        subject: Subject,
        pair: Pair,
        key: Key,
        estimate: u64,
        instant: u64,
    ) !?Key {
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        try self.namespace.refusals.flush(self.namespace);
        if (!(try self.budgetAuthority(subject.task)).local()) return null;
        const account_value = try self.refreshAccount(subject.task, instant) orelse return null;
        const value = account_value.ledger;
        if (value.unspent() < firstGrant(estimate)) return null;
        var next = value;
        next.outstanding = .of(key);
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
        custody.putAssumeCapacity(custodyId(key), {});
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

    fn custodyId(key: Key) [2]u64 {
        return .{ key.issuer, key.sequence };
    }

    fn releaseCustody(context: *anyopaque, key: Key) void {
        const self: *Owner = @ptrCast(@alignCast(context));
        _ = self.namespace.custody.remove(custodyId(key));
    }

    fn live(self: *Owner, task: state.TaskId, chosen: Selection) !bool {
        if (self.namespace.custody.contains(custodyId(chosen.key.toKey()))) return true;
        const subject: Subject = .{
            .task = task,
            .work = if (chosen.has_work != 0) chosen.work else null,
        };
        return self.parked(subject, chosen.key);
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
        const guard = held.value.guard;
        if (!try self.opens(held.value.outer_operation, key) and
            !(guard != null and try self.opens(guard.?.reference_operation, key)) and
            !try self.stagedSelection(publisher, key)) return false;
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
        const status = observed.observed_attempt orelse return true;
        return switch (status) {
            .none => false,
            .open => |open| open.issuer == key.issuer and open.sequence == key.sequence,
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

    fn stagedSelection(self: *Owner, publisher: request_stage.Publisher, key: Id) !bool {
        const store = &self.namespace.store;
        const stage = request_stage.loadFor(self.allocator, store, publisher) catch |err| {
            if (err != error.PrivateStageUnavailable) return err;
            const raw = try self.body(.adaptive_arrival, &publisher.task, self.allocator) orelse
                return false;
            defer self.allocator.free(raw);
            return contracts.eql(try decode(Id, raw), key);
        };
        var held = stage orelse return false;
        defer held.deinit();
        if (!contracts.eql(held.value.key, @as(?Id, key))) return false;
        return !try self.fenced(held.value.pair.toPair());
    }

    pub fn reconcileRemoteWork(
        self: *Owner,
        subject: Subject,
        observed: @import("placement.zig").WorkState,
    ) !void {
        const item = subject.work orelse return;
        const chosen = try self.selection(subject.task) orelse return;
        if (!chosen.forSubject(subject)) return;
        if (self.namespace.custody.contains(custodyId(chosen.key.toKey()))) return;
        if (try self.controllerSelection(subject, chosen.key, null)) return;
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
                try self.forfeit(subject.task, chosen);
            return;
        };
        defer held.deinit();
        const guard = held.value.guard;
        const local = try self.opens(held.value.outer_operation, chosen.key) or
            (guard != null and try self.opens(guard.?.reference_operation, chosen.key)) or
            try self.stagedSelection(publisher, chosen.key);
        if (!local or !remoteHoldsSelection(observed, held.value.execution_revision, chosen.key))
            try self.forfeit(subject.task, chosen);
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
        return try state.decodeRetained(T, a, bytes);
    }

    fn opens(self: *Owner, operation: ?state.OuterOperation, key: Id) !bool {
        const attempt = (operation orelse return false).attempt orelse return false;
        if (attempt.issuer != key.issuer or attempt.sequence != key.sequence) return false;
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
        return if (try self.live(value.task, choice)) .busy else .replace;
    }

    fn surrenderJob(self: *Owner, exchange: Exchange) !void {
        const job = exchange.job;
        try self.put(.adaptive_surrender, std.mem.asBytes(&job.key), job);
        try self.relinquish(job, .surrendered);
        try self.putStream(exchange.stream);
    }

    fn enqueue(self: *Owner, value: *PairState, job: Job) !void {
        value.admit(job);
        try self.put(.job, std.mem.asBytes(&job.key), job);
        const totals = try JobTotals.current(&self.namespace.store);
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
        if (try self.live(task, chosen)) return false;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        const current = (try self.selection(task)) orelse return true;
        if (!contracts.eql(current, chosen)) return false;
        if ((try self.loadLedger(task)).closed == 0) return true;
        try self.forfeit(task, chosen);
        try self.namespace.commit("certification.reclaim");
        return true;
    }

    fn dropSelection(self: *Owner, task: state.TaskId) !void {
        const store = &self.namespace.store;
        try store.deleteCertification(@backingInt(Kind.adaptive_selection), &task);
        try store.deleteCertification(@backingInt(Kind.adaptive_arrival), &task);
    }

    fn forfeit(self: *Owner, task: state.TaskId, chosen: Selection) !void {
        var value = try self.loadLedger(task);
        if (!contracts.eql(value.outstanding, chosen.key)) return error.CorruptState;
        try self.dropSelection(task);
        value.outstanding = .{};
        value.reserved = 0;
        try self.putLedger(value);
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
        const matches = if (key) |k| contracts.eql(chosen.key, Id.of(k)) else false;
        if (!matches and boundary == .attempt) return null;
        if (!matches and publisher.child != null) {
            const role = publisher.roleOf();
            if (try self.controllerSelection(subject, chosen.key, role)) return null;
            if (role != .work) {
                if (self.namespace.custody.contains(custodyId(chosen.key.toKey()))) return null;
                if (try self.workSelection(subject, chosen.key)) return null;
            }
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
        if (!custody.contains(custodyId(key))) return;
        const arrivals = &self.namespace.refusals;
        try arrivals.reserve(self.namespace.allocator);
        _ = custody.remove(custodyId(key));
        arrivals.append(.{ .owner = self, .subject = subject, .key = key });
        evaluator.observeKey(key, .surrender);
    }

    pub fn close(self: *Owner, task: state.TaskId) !void {
        self.clearWaiting(task);
        if (!(try self.budgetAuthority(task)).local()) return;
        var value = try self.freezeBalance(task);
        try self.namespace.stageAccountEvict(task);
        value.closed = 1;
        try self.closeResidual(&value);
        try self.putLedger(value);
    }

    fn closeResidual(self: *Owner, value: *Ledger) !void {
        if (value.outstanding.empty()) return;
        if (self.namespace.replay_active.holds(value.outstanding)) return;
        const id = std.mem.asBytes(&value.outstanding);
        if (try self.selection(value.task)) |chosen| {
            if (!contracts.eql(chosen.key, value.outstanding)) return error.CorruptState;
            if (try self.live(value.task, chosen)) return;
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
                try self.keepUnpaired(held.subject, held.pair, verdict);
                break :unpaired .incomplete;
            },
            .mismatch => mismatch: {
                try self.reject(held.key, held.pair, verdict);
                break :mismatch .mismatch;
            },
        };
    }

    fn keepUnpaired(self: *Owner, subject: Subject, pair: Pair, verdict: Verdict) !void {
        if (!self.quiescent()) return error.InvalidState;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        try self.namespace.refusals.flush(self.namespace);
        try self.unpair(subject, pair, verdict);
        try self.namespace.commit("certification.unpaired");
    }

    fn unpair(self: *Owner, subject: Subject, pair: Pair, verdict: Verdict) !void {
        const witness = witnessOf(verdict);
        const key: Id = .{ .issuer = witness.issuer, .sequence = witness.sequence };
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
        _ = self.namespace.sealedHead() catch return .{ .decided = .incomplete };
        const stage = try self.matchingStage(publisher, certified, source.image.digest, head) orelse
            return .{ .decided = .incomplete };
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
                .{ .incomplete = .{ .key = attempt.key, .reason = .capture } };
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

    pub fn clearWaiting(self: *Owner, task: state.TaskId) void {
        const requests = &self.namespace.store.request_holds;
        if (requests.stages.getPtr(.{ .task = task })) |held| held.waiting = false;
    }

    fn wakeWaiting(self: *Owner) void {
        var stages = self.namespace.store.request_holds.stages.valueIterator();
        while (stages.next()) |held| held.waiting = false;
    }

    pub fn verifying(self: *const Owner, task: state.TaskId) bool {
        const requests = &self.namespace.store.request_holds;
        const held = requests.stages.getPtr(.{ .task = task }) orelse return false;
        return held.run.live or (held.waiting and !self.verifier.vacant());
    }

    fn backgroundVacant(self: *const Owner) bool {
        var background: usize = 0;
        for (self.verifier.active()) |slot| if (slot) |job| {
            background += @intFromBool(job.ticket.run != .hold);
        };
        return background == 0 and self.verifier.vacant();
    }

    pub fn serveVerifications(self: *Owner) !bool {
        if (!self.quiescent()) return false;
        var served = false;
        while (self.verifier.completed()) |index| {
            const job = self.verifier.active()[index].?;
            if (job.ticket.run == .hold) {
                const pending = job.ticket.run.hold;
                try self.rejectMismatch(pending.key, pending.pair, job.result.finished.output);
            }
            try self.settleRun(job.ticket, job.result);
            self.verifier.release(index);
            self.wakeWaiting();
            served = true;
        }
        return served;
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
        self.wakeWaiting();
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
        if (try request_stage.bytesFor(self.allocator, store, publisher)) |saved| {
            self.allocator.free(saved);
            return .incomplete;
        }
        return .{ .release = null };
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
        if (raw.len == 0) return null;
        var decoded = try @import("protean_contracts").decodeBorrowed(RequestStage, a, raw);
        defer decoded.deinit();
        const saved = decoded.value;
        if (!contracts.eql(saved.task, subject.task) or
            !contracts.eql(saved.work, subject.work orelse @as(state.Digest, @splat(0))) or
            saved.revision != head.revision or !contracts.eql(saved.control, head.control) or
            saved.stale(head.control_revision) or !contracts.eql(saved.image, image) or
            !contracts.eql(saved.key, @as(?Id, .of(attempt.key))) or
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
        const subject = publisher.subject();
        if (subject.work == null) self.clearWaiting(subject.task);
        try self.namespace.refusals.flush(self.namespace);
        const certified = used orelse {
            _ = try self.takeSelection(publisher, null, .publication, .surrender);
            var counters = try self.report();
            counters.base_publications +|= 1;
            return self.put(.report, Report.id, counters);
        };
        if (certified.evidence() != null and !try self.register(certified.pair.artifact, source))
            try self.bindOrigin(certified.pair.artifact, source);
        try self.record(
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
    ) !void {
        const subject = publisher.subject();
        try self.persistObservation(subject.task, pair);
        var value = try self.pairState(pair);
        try value.observe(executor);
        const probationary = switch (outcome) {
            .publication => value.needsPublication(),
            .refusal => value.probationary(),
        };
        const capture = if (arrival == .capture) arrival.capture else null;
        if (capture) |attempt| try self.markSettled(attempt.key);
        const adaptive_capture = if (capture) |attempt|
            !probationary and held == null and attempt.record == .retained
        else
            false;
        const selected = try self.takeSelection(
            publisher,
            arrival.key(),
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
        } else if (probationary or arrival.missing.dropped != null) {
            const obligation: Obligation = if (probationary) .probation else .adaptive;
            try self.omitMissing(&value, subject, revision, outcome, obligation, arrival.missing);
        } else value.unchecked += 1;
        try self.put(.pair, std.mem.asBytes(&value.pair), value);
        if (outcome == .publication) {
            const key: ?Id = if (queued) .of(capture.?.key) else null;
            try self.expose(subject, revision, pair, held != null, key);
        }
    }

    fn markSettled(self: *Owner, key: Key) !void {
        try self.namespace.settleCustody(custodyId(key));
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
            .key = .of(attempt.key),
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
        switch (attempt.record) {
            .retained => |bytes| try self.queue(value, job, bytes),
            .omitted => return error.CorruptState,
        }
        return true;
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
            .key = if (capture) |attempt| .of(attempt.key) else .{},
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

    fn creditArrival(self: *Owner, job: Job) !void {
        const raw = try self.body(.adaptive_arrival, &job.task, self.allocator) orelse return;
        defer self.allocator.free(raw);
        if (!contracts.eql(try decode(Id, raw), job.key)) return error.CorruptState;
        try self.transferService(job, .arrive);
        if (self.namespace.accounts.tasks.getPtr(job.task)) |account_value|
            account_value.reload_service = job.pair;
        try self.namespace.store.deleteCertification(@backingInt(Kind.adaptive_arrival), &job.task);
    }

    fn queue(self: *Owner, value: *PairState, job: Job, captured: []const u8) !void {
        if (job.obligation == .adaptive) try self.creditArrival(job);
        try self.recordOrigin(job.pair.artifact, job.image);
        const id = std.mem.asBytes(&job.key);
        try self.enqueue(value, job);
        try self.namespace.store.putCertification(@backingInt(Kind.evidence), id, captured);
    }

    fn report(self: *Owner) !Report {
        const bytes = try self.body(.report, Report.id, self.allocator) orelse return .{};
        defer self.allocator.free(bytes);
        if (bytes.len == @offsetOf(Report, "probation_lost")) {
            var legacy: Report = .{};
            @memcpy(std.mem.asBytes(&legacy)[0..bytes.len], bytes);
            return legacy;
        }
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

    fn legacyExposurePrefix(subject: Subject) [16 + 32]u8 {
        return subject.task ++ (subject.work orelse @as(state.Digest, @splat(0)));
    }

    fn exposureId(subject: Subject, pair: Pair) [16 + 1 + 32 + @sizeOf(Code)]u8 {
        const code: Code = .of(pair);
        return exposurePrefix(subject) ++ std.mem.asBytes(&code).*;
    }

    fn legacyExposureId(subject: Subject, pair: Pair) [16 + 32 + @sizeOf(Code)]u8 {
        const code: Code = .of(pair);
        return legacyExposurePrefix(subject) ++ std.mem.asBytes(&code).*;
    }

    fn exposureMatches(value: Exposure, subject: Subject) bool {
        if (!contracts.eql(value.task, subject.task)) return false;
        const work_id = if (value.has_work != 0) @as(?state.Digest, value.work) else null;
        return contracts.eql(work_id, subject.work);
    }

    const LegacyCoverage = struct {
        const Store = @import("store.zig").Store;
        const Row = struct {
            value: Exposure,
            window: ExposureWindow,
        };

        rows: [2]Row,
        single: bool = false,
        promoted: bool = false,
        common_fixed: u64 = 0,

        fn owns(self: *const LegacyCoverage, id: []const u8) bool {
            const value = self.rows[0].value;
            const pair = value.pair.toPair();
            if (self.promoted) return std.mem.eql(u8, id, &exposureId(value.subject(), pair));
            return std.mem.eql(u8, id, &legacyExposureId(value.subject(), pair));
        }

        fn entries(self: *const LegacyCoverage) []const Row {
            return if (self.single) self.rows[0..1] else &self.rows;
        }

        fn read(store: *Store, comptime T: type, kind: Kind, id: []const u8) !?T {
            const a = store.allocator;
            const bytes = try store.certification(a, @backingInt(kind), id) orelse return null;
            defer a.free(bytes);
            return try decode(T, bytes);
        }

        fn escrow(store: *Store, task: state.TaskId) !?Job {
            const authority = try read(store, Authority, .adaptive_authority, &task) orelse
                return null;
            if (authority.local()) return null;
            const transfer = @import("adaptive_transfer.zig");
            const grant = try transfer.read(store.allocator, store, authority.epoch) orelse
                return null;
            return if (grant.selected) |held| held.job else null;
        }

        fn recorded(
            store: *Store,
            value: Exposure,
            entry: ExposureWindow.Entry,
        ) !?Job {
            const key = std.mem.asBytes(&entry.key);
            const job = try read(store, Job, .job, key) orelse blk: {
                const held = try escrow(store, value.task) orelse return null;
                if (!contracts.eql(held.key, entry.key)) return null;
                break :blk held;
            };
            if (!contracts.eql(job.key, entry.key) or !contracts.eql(job.task, value.task) or
                !contracts.eql(job.pair, value.pair) or job.outcome != .publication or
                job.revision != entry.revision) return error.CorruptState;
            return job;
        }

        const Assignment = struct {
            owner: Exposure,
            copy: ?Exposure = null,
            replaced: bool = false,
        };

        fn replacedRoot(
            store: *Store,
            copy: Exposure,
            saved: *const ExposureWindow,
            legacy: bool,
        ) !?Exposure {
            if (copy.has_work != 1 or !sharedKey(copy.subject()) or
                copy.inherited == 0 or copy.inherited != copy.unchecked) return null;
            const id = exposureId(.{ .task = copy.task }, copy.pair.toPair());
            const root = try read(store, Exposure, .exposure, &id) orelse return null;
            if (root.has_work != 0 or !contracts.eql(root.task, copy.task) or
                !contracts.eql(root.pair, copy.pair)) return error.CorruptState;
            if (copy.uses > copy.unchecked and contracts.eql(saved.range(), copy.range()))
                return null;
            if (root.uses < copy.unchecked) return null;
            if (root.uses == root.unchecked and !contracts.eql(root.range(), copy.range()) and
                !root.range().extendsRange(copy.range())) return null;
            var own = false;
            var foreign = false;
            for (saved.pending) |entry| {
                if (entry.key.empty()) continue;
                const job = try recorded(store, copy, entry) orelse continue;
                if (exposureMatches(copy, job.subject())) own = true else foreign = true;
            }
            if (foreign and contracts.eql(saved.range(), copy.range())) return null;
            if (own or (legacy and foreign and !covers(root.range(), saved.range()) and
                !covers(copy.range(), saved.range()))) return root;
            return null;
        }

        const Inheritance = struct { window: ExposureWindow, shared: u64 };

        fn inheritedWindow(
            source: ExposureWindow,
            prefix: Unchecked,
            retired: u64,
        ) !Inheritance {
            var copy = ExposureWindow{ .fixed = .{}, .pending = source.pending };
            for (&copy.pending) |*entry| {
                if (entry.revision < prefix.first or entry.revision > prefix.last) entry.* = .{};
            }
            const keyed = copy.range();
            if (keyed.count > prefix.count) return error.CorruptState;
            const remaining = prefix.count - keyed.count;
            const fixed = source.fixed;
            if (remaining == 1 and (keyed.count == 0 or keyed.first != prefix.first or
                keyed.last != prefix.last))
            {
                const edge = if (keyed.count == 0 or keyed.first != prefix.first)
                    prefix.first
                else
                    prefix.last;
                copy.fixed.add(edge);
                if (!contracts.eql(copy.range(), prefix)) return error.CorruptState;
                const present = fixed.count != 0 and (fixed.first == edge or fixed.last == edge);
                return .{ .window = copy, .shared = @intFromBool(present) };
            }
            var shared: u64 = 0;
            if (remaining != 0 and fixed.count != 0 and
                fixed.first >= prefix.first and fixed.first <= prefix.last)
            {
                shared = if (fixed.last <= prefix.last)
                    @min(remaining, fixed.count)
                else
                    @max(1, remaining -| retired);
                var missing: u64 = 0;
                if (fixed.first > prefix.first and
                    (keyed.count == 0 or keyed.first > prefix.first)) missing += 1;
                if (fixed.last < prefix.last and
                    (keyed.count == 0 or keyed.last < prefix.last)) missing += 1;
                shared = @min(shared, remaining -| missing);
                if (shared > fixed.count) return error.CorruptState;
                copy.fixed = .{
                    .count = shared,
                    .first = fixed.first,
                    .last = if (shared == 1) fixed.first else @min(prefix.last, fixed.last),
                };
            }
            if (remaining > shared) {
                copy.fixed = prefix;
                copy.fixed.count = remaining;
            }
            if (!contracts.eql(copy.range(), prefix)) return error.CorruptState;
            return .{ .window = copy, .shared = shared };
        }

        fn restoreTarget(
            store: *Store,
            root: Exposure,
            copy: Exposure,
            saved: ExposureWindow,
            legacy: bool,
        ) !LegacyCoverage {
            const window = try taggedWindow(store, root);
            var source = window;
            if (try activationRevision(store, copy)) |cut| {
                for (&source.pending) |*entry| {
                    if (entry.revision > cut) entry.* = .{};
                }
            }
            const carried = try inheritedWindow(source, copy.range(), root.uses -| root.unchecked);
            var shared = LegacyCoverage{
                .rows = .{
                    .{ .value = root, .window = window },
                    .{ .value = copy, .window = carried.window },
                },
                .promoted = true,
                .common_fixed = carried.shared,
            };
            shared.rows[1].value.inherited = carried.window.fixed.count;
            try shared.restoreWindow(store, saved, legacy);
            if (shared.rows[0].value.unchecked > root.unchecked) shared.restoreWitness(false);
            return shared;
        }

        fn restoreWindow(
            shared: *LegacyCoverage,
            store: *Store,
            saved: ExposureWindow,
            legacy: bool,
        ) !void {
            if (legacy) shared.common_fixed +|= saved.fixed.count;
            for (&shared.rows, 0..) |*row, index| {
                if (index == 1 or legacy) {
                    row.window.fixed.include(saved.fixed);
                    row.value.uses +|= saved.fixed.count;
                }
                for (saved.pending) |entry| {
                    if (entry.key.empty()) continue;
                    if (try recorded(store, row.value, entry)) |job| {
                        if (!exposureMatches(row.value, job.subject())) continue;
                    } else if (index == 0 and !legacy) continue;
                    if (try row.window.contains(entry.key, entry.revision)) continue;
                    shared.common_fixed +|= try track(
                        store,
                        row.value,
                        &row.window,
                        entry.key,
                        entry.revision,
                        &shared.rows[1 - index].window,
                    );
                    row.value.uses +|= 1;
                }
                row.value.update(row.window.range());
            }
        }

        const Candidates = struct {
            exact: ?Exposure = null,
            covering: bool = false,
            shadowed: bool = false,
            competing: bool = false,
            promoted: ?Exposure = null,
            competitor: ?Exposure = null,
            root: ?Exposure = null,
            inherited: ?Exposure = null,

            fn include(self: *Candidates, value: Exposure, fixed: Unchecked, folded: bool) void {
                if (folded) {
                    self.covering = true;
                } else {
                    if (self.exact != null) self.competing = true;
                    self.exact = value;
                }
                if (value.has_work != 0 and value.inherited != 0 and value.inherited <= fixed.count)
                    self.inherited = value;
                if (value.suspect == 0 and value.uses == value.unchecked) return;
                if (value.has_work == 0) self.root = value;
                self.competitor = self.promoted;
                self.promoted = value;
            }

            fn resolve(
                self: Candidates,
                store: *Store,
                window: *const ExposureWindow,
                intent: WindowIntent,
            ) !?Assignment {
                const pending = window.range();
                if (self.root) |root| if (self.inherited) |copy| {
                    if (copy.inherited >= pending.count)
                        return .{ .owner = root, .copy = copy };
                };
                if (self.promoted) |value| {
                    if (self.competitor) |other| {
                        for (window.pending) |entry| {
                            if (entry.key.empty()) continue;
                            const job = try recorded(store, value, entry) orelse continue;
                            if (exposureMatches(value, job.subject())) return .{ .owner = value };
                            if (exposureMatches(other, job.subject())) return .{ .owner = other };
                            return error.CorruptState;
                        }
                        return null;
                    }
                    if (self.exact) |v| if (self.covering and v.has_work != value.has_work) {
                        var disputed = false;
                        for (window.pending) |entry| {
                            if (entry.key.empty()) continue;
                            if (try recorded(store, value, entry) != null) break;
                            if (intent == .replay and contracts.eql(intent.replay, entry.key))
                                disputed = true;
                        } else {
                            if (disputed) return error.CorruptState;
                            return null;
                        }
                    };
                    return .{ .owner = value };
                }
                if (self.competing or (self.exact != null and self.covering))
                    return error.CorruptState;
                if (self.exact) |value| return .{ .owner = value };
                if (!self.shadowed and !self.covering) return error.CorruptState;
                return null;
            }
        };

        fn displaced(
            store: *Store,
            value: Exposure,
            window: *const ExposureWindow,
            location: enum { legacy, tagged },
        ) !?ExposureWindow {
            if (value.has_work == 1 and value.inherited > window.fixed.count) return window.*;
            const other: Subject = .{
                .task = value.task,
                .work = if (value.has_work == 0) @splat(0) else null,
            };
            const id = exposureId(other, value.pair.toPair());
            const origin = try read(store, ExposureWindow, .exposure_window, &id);
            var missing = ExposureWindow{ .fixed = .{} };
            for (window.pending) |entry| {
                if (entry.key.empty()) continue;
                if (try recorded(store, value, entry)) |job| {
                    if (!contracts.eql(job.subject().work, other.work)) continue;
                } else if (location == .legacy or value.uses < 2) continue;
                if (origin) |kept| if (try kept.contains(entry.key, entry.revision)) continue;
                try missing.track(entry.key, entry.revision);
            }
            return if (missing.active()) missing else null;
        }

        fn representsCopy(window: ExposureWindow, copy: Exposure) bool {
            return copy.inherited <= window.fixed.count and
                contracts.eql(window.range(), copy.range());
        }

        fn movedFork(
            store: *Store,
            value: Exposure,
            window: ExposureWindow,
            prior: ExposureWindow,
        ) !?LegacyCoverage {
            if (value.has_work != 0) return null;
            const zero: Subject = .{ .task = value.task, .work = @splat(0) };
            const id = exposureId(zero, value.pair.toPair());
            const copy = try read(store, Exposure, .exposure, &id) orelse return null;
            if (!exposureMatches(copy, zero) or !contracts.eql(copy.pair, value.pair))
                return error.CorruptState;
            const pending = prior.range();
            if (copy.inherited < pending.count) return null;
            const later = try read(store, ExposureWindow, .exposure_window, &id) orelse
                ExposureWindow{ .fixed = copy.range() };
            if (representsCopy(later, copy)) {
                if (!covers(later.fixed, pending)) return null;
            } else if (copy.inherited != copy.unchecked or
                (!covers(value.range(), copy.range()) and
                    try replacedRoot(store, copy, &later, false) == null)) return null;
            var shared = LegacyCoverage{
                .rows = .{ .{ .value = value, .window = window }, undefined },
                .promoted = true,
            };
            try shared.link(store, copy, prior, later);
            return shared;
        }

        fn covers(current: Unchecked, prior: Unchecked) bool {
            return contracts.eql(current, prior) or current.extendsRange(prior);
        }

        const ImportKind = enum { local, offline, placement };

        fn arrivalSince(store: *Store, task: state.TaskId, revision: u64) !ImportKind {
            var result: ImportKind = .local;
            var query = try store.database.prepare(
                "SELECT id FROM records WHERE task=? AND kind='origin'",
                &.{.{ .blob = &task }},
            );
            defer query.deinit();
            while (try query.step() == .row) {
                const bytes = try query.bytes(0);
                if (bytes.len != 32) return error.CorruptState;
                const id = bytes[0..32].*;
                var origin = try parkRecord(
                    state.Origin,
                    "origin",
                    store,
                    store.allocator,
                    id,
                    task,
                ) orelse return error.CorruptState;
                defer origin.deinit();
                if (!contracts.eql(origin.value.task, task) or !contracts.eql(origin.value.id, id))
                    return error.CorruptState;
                if (origin.value.source_revision < revision) continue;
                if (origin.value.transfer != null) return .placement;
                result = .offline;
            }
            return result;
        }

        const Publisher = struct {
            revision: u64,
            realization: u64,
            epoch: u64 = 0,
        };

        fn workClock(store: *Store, task: state.TaskId) !?Publisher {
            const Work = @import("workspace_state.zig").Work;
            var workspace_record = try parkRecord(
                Work,
                "workspace_work",
                store,
                store.allocator,
                @splat(0),
                task,
            ) orelse return null;
            defer workspace_record.deinit();
            if (!contracts.eql(workspace_record.value.task, task) or
                !std.mem.allEqual(u8, &workspace_record.value.id, 0)) return error.CorruptState;
            return .{
                .revision = workspace_record.value.execution_revision,
                .realization = workspace_record.value.realization_revision,
            };
        }

        const Boot = struct {
            epoch: ?u64,
            earliest: u64,
            work: union(enum) { unknown, converter, observed: u64 },

            fn atAdmission(change: *const state.ControllerSuccession) @FieldType(Boot, "work") {
                const converter = change.conversion_work orelse return .unknown;
                if (std.mem.allEqual(u8, &converter, 0)) return .converter;
                for (change.view_works.items) |*entry| {
                    if (std.mem.allEqual(u8, &entry.work.id, 0))
                        return .{ .observed = entry.work.execution_revision };
                }
                return .{ .observed = 0 };
            }
        };

        fn bootClock(store: *Store, task: state.TaskId) !?Boot {
            var change = try parkRecord(
                state.ControllerSuccession,
                "controller_succession",
                store,
                store.allocator,
                @splat(0),
                task,
            ) orelse return null;
            defer change.deinit();
            const value = change.value;
            if (!contracts.eql(value.task, task) or !std.mem.allEqual(u8, &value.id, 0))
                return error.CorruptState;
            const activated = value.phase == .activated;
            if (!activated and value.boot == null) return null;
            return .{
                .epoch = if (activated) value.activated_epoch else null,
                .work = Boot.atAdmission(&value),
                .earliest = if (value.operator_admission) |prior| prior.revision +| 2 else 1,
            };
        }

        fn otherClock(store: *Store, task: state.TaskId, fixed: Unchecked) !bool {
            if (try workClock(store, task)) |clock| {
                if (clock.revision >= @max(1, fixed.first)) return true;
            }
            const boot = try bootClock(store, task) orelse return false;
            return boot.earliest <= fixed.last;
        }

        const RootClock = struct {
            publisher: Publisher,
            arrival: ImportKind,
        };

        fn rootClock(store: *Store, task: state.TaskId) !?RootClock {
            var parent = store.decodedTask(store.allocator, task) catch |err| switch (err) {
                error.UnknownTask => return null,
                else => return err,
            };
            defer parent.deinit();
            return .{
                .publisher = .{
                    .revision = parent.value.execution_revision,
                    .realization = parent.value.realization_revision,
                    .epoch = parent.value.controller_epoch,
                },
                .arrival = try arrivalSince(store, task, 0),
            };
        }

        fn omissions(store: *Store, value: Exposure, fixed: Unchecked) !Unchecked {
            var found: Unchecked = .{};
            if (value.uses < 2 or fixed.first > fixed.last) return found;
            const code = value.pair;
            const first = Overflow.id(code, 0);
            const last = Overflow.id(code, std.math.maxInt(u64));
            var query = try store.database.prepare(
                "SELECT body FROM certification WHERE kind=? AND id BETWEEN ? AND ?",
                &.{
                    .{ .integer = @backingInt(Kind.overflow) },
                    .{ .blob = &first },
                    .{ .blob = &last },
                },
            );
            defer query.deinit();
            while (try query.step() == .row) {
                const miss = try decode(Overflow, try query.bytes(0));
                if (miss.outcome != .publication or !contracts.eql(miss.task, value.task) or
                    miss.has_work == value.has_work or !std.mem.allEqual(u8, &miss.work, 0) or
                    miss.revision < fixed.first or miss.revision > fixed.last) continue;
                const peer: Subject = .{
                    .task = value.task,
                    .work = if (miss.has_work == 0) null else miss.work,
                };
                const id = exposureId(peer, code.toPair());
                if (try read(store, Exposure, .exposure, &id)) |row| {
                    const other = (try targetWindow(store, row)).fixed;
                    if (other.count != 0 and miss.revision >= other.first and
                        miss.revision <= other.last) continue;
                }
                found.add(miss.revision);
                if (found.count == fixed.count) break;
            }
            return found;
        }

        const Revisions = struct {
            first: u64,
            last: u64,

            fn size(self: Revisions) u64 {
                if (self.last < self.first) return 0;
                return (self.last - self.first) +| 1;
            }

            fn within(self: Revisions, interval: Unchecked) u64 {
                const common: Revisions = .{
                    .first = @max(self.first, interval.first),
                    .last = @min(self.last, interval.last),
                };
                return common.size();
            }

            fn excludes(self: Revisions, revision: u64) bool {
                return revision < self.first or self.last < revision;
            }
        };

        const Slots = struct {
            offline: bool,
            fixed: Unchecked,
            peer: ?Revisions,
            available: u64,
            occupied: u64 = 0,
            competing: u64 = 0,

            fn reserve(self: *Slots, revision: u64) u64 {
                if (revision < self.fixed.first or revision > self.fixed.last) return 0;
                if (revision == self.fixed.first or revision == self.fixed.last) {
                    self.available = 0;
                } else self.available -|= 1;
                return 1;
            }

            fn reserveJobs(
                self: *Slots,
                store: *Store,
                value: Exposure,
                window: *const ExposureWindow,
            ) !?u64 {
                var possible_creator = false;
                var own: u64 = 0;
                for (&window.pending) |entry| {
                    if (entry.key.empty()) continue;
                    if (try recorded(store, value, entry)) |job| {
                        if (!exposureMatches(value, job.subject())) continue;
                    } else {
                        possible_creator = true;
                        const peer = self.peer orelse continue;
                        if (!peer.excludes(entry.revision)) continue;
                    }
                    possible_creator = true;
                    own += 1;
                    _ = self.reserve(entry.revision);
                }
                return if (possible_creator) own else null;
            }

            fn reserveFixed(
                self: *Slots,
                publisher: Publisher,
                fixed: Unchecked,
                creator: bool,
            ) u64 {
                if (fixed.count == 0 or fixed.first > fixed.last) return 0;
                const first_only = creator and fixed.first <= publisher.revision and
                    (fixed.first == fixed.last or fixed.first == publisher.revision or
                        (fixed.count == 2 and fixed.last > publisher.revision));
                const peer = self.peer orelse {
                    if (first_only) _ = self.reserve(fixed.first);
                    return 0;
                };
                const first = first_only or peer.excludes(fixed.first);
                const last = fixed.last != fixed.first and peer.excludes(fixed.last);
                var pinned: u64 = 0;
                if (first) pinned += self.reserve(fixed.first);
                if (last) pinned += self.reserve(fixed.last);
                const endpoints = @as(u64, @intFromBool(first)) + @intFromBool(last);
                const required = @max(endpoints, fixed.count -| peer.within(fixed));
                const span: Revisions = .{ .first = fixed.first, .last = fixed.last };
                const outside = span.size() - span.within(self.fixed);
                self.available -|= required -| outside -| pinned;
                return required;
            }

            fn reserveOthers(
                self: *Slots,
                store: *Store,
                value: Exposure,
                publisher: Publisher,
            ) !void {
                const task = value.task;
                const last = task ++ @as([1 + 32 + @sizeOf(Code)]u8, @splat(0xff));
                var query = try store.database.prepare(
                    "SELECT body,id FROM certification WHERE kind=? AND id BETWEEN ? AND ?",
                    &.{
                        .{ .integer = @backingInt(Kind.exposure) },
                        .{ .blob = &task },
                        .{ .blob = &last },
                    },
                );
                defer query.deinit();
                while (try query.step() == .row) {
                    const other = try decode(Exposure, try query.bytes(0));
                    if (!exposureMatches(other, value.subject()) or
                        contracts.eql(other.pair, value.pair)) continue;
                    if (other.inherited != 0 and
                        (!self.offline or other.inherited != other.unchecked)) continue;
                    if (publisher.realization == 0 and
                        !contracts.eql(other.pair.artifact, value.pair.artifact)) continue;
                    if (other.uses == 0) continue;
                    const id = try query.bytes(1);
                    const saved = try read(store, ExposureWindow, .exposure_window, id);
                    const pending_uses = if (saved) |*window|
                        try self.reserveJobs(store, other, window)
                    else
                        null;
                    const fixed = if (saved) |*window| window.fixed else other.range();
                    const creator = pending_uses == null and other.uses == other.unchecked and
                        other.uses != std.math.maxInt(u64);
                    const copied = creator and publisher.epoch != 0 and fixed.count != 0 and
                        fixed.first != 0 and
                        try bootCopies(store, other, fixed, publisher.epoch, 0);
                    const settled = self.reserveFixed(publisher, fixed, creator and !copied);
                    self.occupied +|= @max(1, (pending_uses orelse 0) +| settled);
                    self.competing +|= other.uses;
                }
                if (self.peer) |peer|
                    self.occupied = @max(self.occupied, self.competing -| peer.size());
            }
        };

        fn fitsPublisher(
            store: *Store,
            value: Exposure,
            window: *const ExposureWindow,
            publisher: Publisher,
            offline: bool,
            peer: ?Revisions,
        ) !bool {
            const fixed = window.fixed;
            const capacity = publisher.revision +| @intFromBool(value.has_work == 0);
            if (value.uses > capacity or fixed.first < value.has_work) return false;
            var slots: Slots = .{
                .offline = offline,
                .peer = peer,
                .fixed = fixed,
                .available = (fixed.last - fixed.first) +| 1,
            };
            _ = try slots.reserveJobs(store, value, window);
            if (value.uses > 1) try slots.reserveOthers(store, value, publisher);
            return slots.occupied <= capacity - value.uses and fixed.count <= slots.available;
        }

        fn reachesPeer(fixed: Unchecked, root_peer: bool, clock: u64) bool {
            if (root_peer or fixed.first > 0) return fixed.first <= clock;
            if (fixed.last == 0 or clock == 0) return false;
            return fixed.last <= clock or fixed.count > 2;
        }

        fn mixedWorkspace(store: *Store, value: Exposure, window: *const ExposureWindow) !bool {
            const fixed = window.fixed;
            if (fixed.count == 0 or fixed.first > fixed.last) return false;
            const crowded = fixed.count > (fixed.last - fixed.first) +| 1;
            const writing = store.transaction and !store.read_only;
            if (!crowded and value.suspect == 0 and writing) return false;
            const workspace = try workClock(store, value.task) orelse return false;
            const root = try rootClock(store, value.task) orelse return false;
            switch (root.arrival) {
                .local => if (value.inherited != 0) return false,
                .offline => if (value.inherited != value.unchecked) return false,
                .placement => return false,
            }
            const tagged = if (value.has_work == 0) root.publisher else workspace;
            const peer = if (value.has_work == 0) workspace else root.publisher;
            if (fixed.last > @max(tagged.revision, peer.revision)) return false;
            if (fixed.first > @min(tagged.revision, peer.revision) and
                (crowded or value.uses <= fixed.count)) return false;
            const boot = try bootClock(store, value.task);
            if (boot) |change| {
                if (value.has_work != 0 and change.earliest <= fixed.last) return false;
            }
            if (root.publisher.epoch != 0) {
                var zero = value;
                zero.has_work = 1;
                if (try activationBoundary(store, zero)) |boundary| {
                    if (boundary.residual > boundary.execution and
                        fixed.last > boundary.execution and fixed.first <= boundary.residual)
                        return false;
                }
            }
            if (crowded) return true;
            if (fixed.last > tagged.revision) {
                if (value.has_work != 0 or root.arrival != .local or tagged.epoch == 0 or
                    (try omissions(store, value, fixed)).count != 0 or
                    !try bootCopies(store, value, fixed, tagged.epoch, tagged.revision))
                    return true;
                return !try fitsPublisher(store, value, window, tagged, false, null);
            }
            if (writing or !reachesPeer(fixed, value.has_work != 0, peer.revision)) return false;
            const offline = root.arrival == .offline and root.publisher.epoch == 0 and boot == null;
            const ordinary = root.arrival == .local and root.publisher.epoch == 0 and boot == null;
            const limits: ?Revisions = if (ordinary)
                .{ .first = 1 - value.has_work, .last = peer.revision }
            else
                null;
            return !try fitsPublisher(store, value, window, tagged, offline, limits) or
                (try omissions(store, value, fixed)).count != 0;
        }

        const Prefix = struct {
            limit: ?u64,
            later: Unchecked = .{},
        };

        fn retiredPrefix(
            shared: *LegacyCoverage,
            store: *Store,
            prefix: Prefix,
            missing: bool,
            carried: ExposureWindow,
        ) !?LegacyCoverage {
            const root = &shared.rows[0];
            const copy = &shared.rows[1];
            const keys = carried.range().count;
            var fixed = copy.window.fixed;
            const available = copy.value.inherited -| keys;
            copy.value.inherited = @min(available, fixed.count);
            if (prefix.limit) |cut| {
                if (fixed.first > cut) fixed = .{};
                if (fixed.last > cut) {
                    const later = @max(1, prefix.later.count);
                    fixed.count = @min(available, fixed.count -| later);
                    const span = (cut - fixed.first) +| 1;
                    if (fixed.count > span and !try otherClock(store, copy.value.task, fixed))
                        fixed.count = span;
                    fixed.last = if (fixed.count == 1) fixed.first else cut;
                } else fixed.count = @min(available, fixed.count);
                fixed.include(prefix.later);
            }
            if (fixed.count == 0 and keys == 0) return if (missing) null else shared.*;
            root.window.fixed.include(fixed);
            root.value.uses +|= fixed.count +| keys;
            root.value.inherited +|= fixed.count;
            shared.common_fixed = fixed.count;
            for (carried.pending) |entry| {
                if (entry.key.empty()) continue;
                shared.common_fixed +|= try track(
                    store,
                    root.value,
                    &root.window,
                    entry.key,
                    entry.revision,
                    &copy.window,
                );
            }
            root.value.update(root.window.range());
            shared.restoreWitness(missing);
            return shared.*;
        }

        fn restoreWitness(shared: *LegacyCoverage, missing: bool) void {
            const root = &shared.rows[0];
            const copy = &shared.rows[1];
            if (!missing and (root.value.suspect != 0 or copy.value.suspect == 0)) return;
            root.value.suspect = copy.value.suspect;
            root.value.witness = copy.value.witness;
            std.mem.swap(Row, root, copy);
        }

        fn prefixWindow(
            store: *Store,
            root: Exposure,
            source: ExposureWindow,
            cut: u64,
        ) !?ExposureWindow {
            var prefix = ExposureWindow{ .fixed = .{}, .pending = source.pending };
            for (&prefix.pending) |*entry| {
                if (entry.key.empty()) continue;
                if (entry.revision > cut) {
                    entry.* = .{};
                    continue;
                }
                if (try recorded(store, root, entry.*)) |job| {
                    if (!exposureMatches(root, job.subject())) return null;
                }
            }
            return prefix;
        }

        fn earlierFixed(fixed: Unchecked, remaining: u64, cut: u64) Unchecked {
            if (remaining == 0) return .{};
            if (fixed.count <= remaining) return fixed;
            var prior = fixed;
            prior.count = remaining;
            if (fixed.first <= cut)
                prior.last = if (remaining == 1) fixed.first else @min(cut, fixed.last);
            return prior;
        }

        fn sharedPrefix(source: Unchecked, copy: Unchecked, inherited: u64) u64 {
            if (source.first > copy.last or copy.first > source.last) return 0;
            return @min(inherited, source.count, copy.count);
        }

        fn importedPrefix(
            shared: *LegacyCoverage,
            store: *Store,
            cut: u64,
            missing: bool,
        ) !?LegacyCoverage {
            const root = shared.rows[0].value;
            const fixed = shared.rows[1].window.fixed;
            if (fixed.count == 0 or fixed.first > cut or root.uses != root.unchecked or
                root.uses == std.math.maxInt(u64) or (root.unchecked != 0 and root.first <= cut) or
                try otherClock(store, root.task, fixed)) return null;
            return shared.retiredPrefix(store, .{ .limit = cut }, missing, .{ .fixed = .{} });
        }

        fn rootPrefix(
            store: *Store,
            copy: Exposure,
            fixed: Unchecked,
            boundary: Activation,
        ) !Prefix {
            const prior = Prefix{ .limit = boundary.execution };
            if (fixed.count == 0 or fixed.last <= boundary.execution) return prior;
            const root = try rootClock(store, copy.task) orelse return prior;
            if (root.arrival != .local or root.publisher.epoch == 0) return prior;
            if (fixed.last > boundary.residual and fixed.last <= root.publisher.revision and
                !try otherClock(store, copy.task, fixed)) return .{ .limit = null };
            var later = fixed;
            later.first = @max(fixed.first, boundary.execution + 1);
            later.last = @min(fixed.last, root.publisher.revision);
            return .{ .limit = boundary.execution, .later = try omissions(store, copy, later) };
        }

        fn settledPrefix(
            store: *Store,
            shared: *LegacyCoverage,
            boundary: Activation,
        ) !bool {
            const root = &shared.rows[0];
            const copy = &shared.rows[1];
            const fixed = copy.window.fixed;
            if (fixed.count <= copy.value.inherited or boundary.residual != boundary.execution or
                fixed.last > boundary.execution or root.value.uses < copy.value.uses or
                !covers(root.window.fixed, fixed)) return false;
            const task = copy.value.task;
            if (try workClock(store, task) != null or try bootClock(store, task) != null or
                try arrivalSince(store, task, 0) != .local) return false;
            for (copy.window.pending) |entry| {
                if (!entry.key.empty() and
                    !try root.window.contains(entry.key, entry.revision)) return false;
            }
            shared.common_fixed = fixed.count;
            return true;
        }

        fn overwrittenPrefix(
            store: *Store,
            copy: Exposure,
            window: ExposureWindow,
        ) !?LegacyCoverage {
            if (copy.has_work != 1 or !contracts.eql(copy.range(), window.range())) return null;
            const subject: Subject = .{ .task = copy.task };
            const id = exposureId(subject, copy.pair.toPair());
            const stored = try read(store, Exposure, .exposure, &id);
            const root = stored orelse Exposure{ .task = copy.task, .pair = copy.pair };
            if (!exposureMatches(root, subject) or !contracts.eql(root.pair, copy.pair))
                return error.CorruptState;
            const boundary = try activationBoundary(store, copy) orelse return null;
            const cut = boundary.execution;
            const source = try taggedWindow(store, root);
            var shared = LegacyCoverage{
                .rows = .{
                    .{ .value = root, .window = source },
                    .{ .value = copy, .window = window },
                },
                .promoted = true,
            };
            if (try settledPrefix(store, &shared, boundary)) return shared;
            if (copy.inherited == 0) return null;
            if (try arrivalSince(store, copy.task, boundary.task) != .local)
                return shared.importedPrefix(store, cut, stored == null);
            var carried = ExposureWindow{ .fixed = .{} };
            for (window.pending) |entry| {
                if (entry.key.empty()) continue;
                if (try source.contains(entry.key, entry.revision)) {
                    shared.common_fixed = sharedPrefix(source.fixed, window.fixed, copy.inherited);
                    return shared;
                }
                if (try recorded(store, copy, entry)) |job| {
                    if (exposureMatches(copy, job.subject())) continue;
                    if (entry.revision > cut) return null;
                }
                try carried.track(entry.key, entry.revision);
            }
            var prefix = try prefixWindow(store, root, source, cut) orelse return null;
            const keyed = prefix.range();
            if (keyed.count > copy.inherited) return null;
            if (keyed.count == 0 and (root.uses < copy.inherited or
                source.fixed.count == 0 or source.fixed.first > cut))
            {
                const prior = try rootPrefix(store, copy, window.fixed, boundary);
                return shared.retiredPrefix(store, prior, stored == null, carried);
            }
            if (carried.active()) return null;
            if (window.fixed.count >= copy.inherited and covers(window.fixed, keyed) and
                keyed.count != 0)
            {
                try shared.link(store, copy, prefix, window);
                return shared;
            }
            prefix.fixed = earlierFixed(source.fixed, copy.inherited - keyed.count, cut);
            shared.rows[1].window = prefix;
            shared.common_fixed = prefix.fixed.count;
            if (copy.inherited <= window.fixed.count and covers(window.fixed, prefix.range())) {
                try shared.unfold(store, 1, copy, prefix.range(), window);
                return shared;
            }
            const target = &shared.rows[1].value;
            target.inherited = prefix.fixed.count;
            target.uses = copy.inherited;
            try shared.restoreWindow(store, window, false);
            target.uses = @max(copy.uses, target.uses);
            return shared;
        }

        fn copiedBoot(store: *Store, root: Row, source: Row) !u64 {
            const fixed = source.window.fixed;
            const target = root.window.fixed;
            if (fixed.count == 0 or source.value.inherited != 0 or target.count == 0 or
                fixed.last < target.first or fixed.first > target.last) return 0;
            const task = root.value.task;
            const boot = try bootClock(store, task) orelse return 0;
            const epoch = boot.epoch orelse return 0;
            const parent = try rootClock(store, task) orelse return 0;
            if (parent.arrival != .local or parent.publisher.epoch < epoch) return 0;
            const workspace = try workClock(store, task);
            const limit = if (workspace) |clock| clock.revision else 0;
            if (try activationBoundary(store, source.value) != null) return 0;
            const inherited = root.value.inherited;
            const sole_activation = epoch == 1 and parent.publisher.epoch == epoch;
            const requires_boot = fixed.last >= boot.earliest and fixed.last > limit;
            const covered = covers(target, fixed);
            switch (boot.work) {
                .converter => if (covered) return fixed.count,
                .observed => |prior| {
                    if (covered and (fixed.last <= prior or prior >= limit)) return fixed.count;
                    if (requires_boot and target.first <= fixed.first and
                        fixed.last <= target.last)
                    {
                        const observed = fixed.first <= prior;
                        const capacity = if (observed) prior - fixed.first +| 1 else 0;
                        const later = limit -| @max(prior, fixed.first -| 1);
                        const known: u64 = if (observed) 2 else 1;
                        const least = @max(known, fixed.count -| later);
                        var room = target.count;
                        if (target.first < fixed.first) room -|= 1;
                        if (target.last > fixed.last) room -|= 1;
                        const most = @min(fixed.count, capacity +| 1, room);
                        if (least <= most) return @min(most, @max(least, inherited));
                    }
                },
                .unknown => {},
            }
            if (inherited != 0 and (sole_activation or requires_boot) and covered)
                return @min(inherited, fixed.count);
            if (!requires_boot or fixed.last > target.last) return 0;
            if (inherited == 0 and fixed.last <= parent.publisher.revision) return 0;
            return 1;
        }

        fn relocated(store: *Store, task: state.TaskId, pair: Pair) !?LegacyCoverage {
            var root_row: ?Row = null;
            for ([_]?state.Digest{ null, @splat(0) }) |item| {
                const subject: Subject = .{ .task = task, .work = item };
                const id = exposureId(subject, pair);
                const active = try read(store, ExposureWindow, .exposure_window, &id);
                const value = try read(store, Exposure, .exposure, &id) orelse continue;
                const window = active orelse ExposureWindow{ .fixed = value.range() };
                if (!exposureMatches(value, subject) or !contracts.eql(value.pair, Code.of(pair)))
                    return error.CorruptState;
                if (try overwrittenPrefix(store, value, window)) |shared| return shared;
                const consistent = contracts.eql(window.range(), value.range());
                if (consistent and try mixedWorkspace(store, value, &window)) {
                    var mixed = try split(store, value, window, false) orelse return null;
                    mixed.promoted = true;
                    return mixed;
                }
                if (consistent) {
                    const row = Row{ .value = value, .window = window };
                    if (item == null) {
                        root_row = row;
                    } else if (root_row) |root| {
                        const common = try copiedBoot(store, root, row);
                        if (common != 0) return .{
                            .rows = .{ root, row },
                            .promoted = true,
                            .common_fixed = common,
                        };
                    }
                }
                if (active == null and value.inherited <= value.unchecked) continue;
                if (active != null and item != null) {
                    if (try replacedRoot(store, value, &window, false)) |root|
                        return try restoreTarget(store, root, value, window, false);
                }
                if (!consistent) continue;
                const prior = try displaced(store, value, &window, .tagged) orelse continue;
                if (try movedFork(store, value, window, prior)) |shared| return shared;
                var shared = try split(store, value, window, false) orelse continue;
                shared.promoted = true;
                return shared;
            }
            return null;
        }

        fn sharedKey(subject: Subject) bool {
            const digest = subject.work orelse return true;
            return std.mem.allEqual(u8, &digest, 0);
        }

        fn promotedWindow(
            store: *Store,
            subject: Subject,
            pair: Pair,
            saved: ExposureWindow,
        ) !?LegacyCoverage {
            const old = legacyExposureId(subject, pair);
            if (!saved.active()) return null;
            const match = try splitWindowOwner(store, subject.task, &old, saved, .project) orelse
                return null;
            const value = match.owner;
            if (match.replaced) return try restoreTarget(store, value, match.copy.?, saved, true);
            const checked = value.suspect == 0 and value.uses > value.unchecked;
            if (!checked and value.suspect == 0 and value.inherited == 0 and
                (!sharedKey(subject) or try displaced(store, value, &saved, .legacy) == null))
                return null;
            const prior = saved.range();
            var window = saved;
            if (checked or value.suspect != 0) for (&window.pending) |*entry| {
                if (entry.key.empty() or try recorded(store, value, entry.*) != null) continue;
                window.fixed.add(entry.revision);
                entry.* = .{};
            };
            const added = value.unchecked -| prior.count;
            var original = value;
            if (original.uses != std.math.maxInt(u64)) original.uses -|= added;
            original.update(prior);
            var shared = LegacyCoverage{
                .rows = .{ .{ .value = original, .window = window }, undefined },
                .single = true,
            };
            if (match.copy == null and sharedKey(subject)) {
                shared = try split(store, original, window, checked) orelse shared;
            }
            shared.rows[0].value.uses +|= added;
            const current = try taggedWindow(store, value);
            var folded = prior;
            if (match.copy) |copy| {
                if (copy.inherited == copy.unchecked and copy.inherited > prior.count and
                    covers(copy.range(), prior) and current.fixed.extendsRange(copy.range()))
                {
                    folded = copy.range();
                    try shared.unfold(store, 0, value, prior, .{ .fixed = folded });
                }
            }
            try shared.unfold(store, 0, value, folded, current);
            if (match.copy) |copy|
                try shared.link(store, copy, window, try targetWindow(store, copy));
            shared.promoted = true;
            return shared;
        }

        const Activation = struct { task: u64, execution: u64, residual: u64 };

        fn activationRevision(store: *Store, copy: Exposure) !?u64 {
            return (try activationBoundary(store, copy) orelse return null).execution;
        }

        fn activationBoundary(store: *Store, copy: Exposure) !?Activation {
            var arena = std.heap.ArenaAllocator.init(store.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const current = (try parkRecord(
                state.ControllerResidual,
                "controller_residual",
                store,
                a,
                copy.work,
                copy.task,
            ) orelse return null).value;
            if (!exposureMatches(copy, .{ .task = current.task, .work = current.id }))
                return error.CorruptState;
            const change = (try parkRecord(
                state.ControllerSuccession,
                "controller_succession",
                store,
                a,
                current.succession,
                copy.task,
            ) orelse return null).value;
            if (change.phase != .activated or !contracts.eql(change.id, current.succession) or
                !contracts.eql(change.task, copy.task) or
                !contracts.eql(change.residual, copy.work))
                return error.CorruptState;
            const seq = change.activation_event orelse return null;
            if (seq == 0) return error.CorruptState;
            const events = try store.eventsAfter(a, copy.task, seq - 1, 1);
            if (events.len == 0) return null;
            const event = (try contracts.decodeOwned(state.Event, a, events[0])).value;
            if (event.seq != seq) return null;
            if (event.kind != .controller or !contracts.eql(event.task, copy.task))
                return error.CorruptState;
            for (event.subject_publications.items) |publication| {
                const item = publication.residualOf() orelse continue;
                if (!contracts.eql(item.value.id, copy.work)) continue;
                if (!contracts.eql(item.value.task, copy.task) or
                    !contracts.eql(item.value.succession, change.id) or
                    item.value.control_revision != 1 or item.cut != null or
                    item.value.execution_revision > current.execution_revision)
                    return error.CorruptState;
                return .{
                    .task = event.revision,
                    .execution = item.value.execution_revision,
                    .residual = current.execution_revision,
                };
            }
            return null;
        }

        fn copiedWindow(
            self: *const LegacyCoverage,
            store: *Store,
            later: ExposureWindow,
            copy: Exposure,
            prior: ExposureWindow,
        ) !Inheritance {
            const inherited = copy.inherited;
            const fallback = Inheritance{ .window = prior, .shared = prior.fixed.count };
            if (inherited == prior.range().count) return fallback;
            const fixed = later.fixed;
            const extra = fixed.count -| inherited;
            var last = fixed.last -| extra;
            const root = self.rows[0].value;
            const activation = try activationRevision(store, copy);
            if (activation) |cut| {
                last = @min(fixed.last, cut);
            } else if (extra != 0 and root.uses -| root.unchecked > 1 and
                copy.uses -| copy.unchecked > 1) return fallback;
            for (later.pending) |entry| {
                if (!entry.key.empty()) last = @min(last, entry.revision -| 1);
            }
            var candidate = self.rows[0].window;
            for (&candidate.pending) |*entry| {
                if (entry.key.empty() or try prior.contains(entry.key, entry.revision)) continue;
                if (entry.revision < fixed.first or entry.revision > last) entry.* = .{};
            }
            if (extra == 0 and (activation != null or
                (root.uses == inherited and inherited != std.math.maxInt(u64))))
            {
                if (candidate.fixed.first > last and candidate.fixed.last != fixed.last)
                    candidate.fixed = prior.fixed;
                return inheritedWindow(candidate, fixed, root.uses -| root.unchecked);
            }
            var shared = candidate.fixed.count;
            if (candidate.fixed.first < fixed.first or candidate.fixed.first > last) {
                candidate.fixed = prior.fixed;
                shared = prior.fixed.count;
            } else if (candidate.fixed.last > last) {
                const original = candidate.fixed;
                candidate.fixed = .{};
                const remaining = inherited -| candidate.range().count;
                const minimum = remaining -| (root.uses -| root.unchecked);
                shared = @max(1, prior.fixed.count, minimum);
                if (activation != null and shared <= remaining and shared < original.count) {
                    candidate.fixed = .{
                        .count = remaining,
                        .first = original.first,
                        .last = if (remaining == 1) original.first else last,
                    };
                } else {
                    candidate.fixed = prior.fixed;
                    shared = prior.fixed.count;
                }
            }
            const range = candidate.range();
            if (range.count != inherited or !covers(fixed, range)) return fallback;
            return .{ .window = candidate, .shared = shared };
        }

        fn link(
            self: *LegacyCoverage,
            store: *Store,
            copy: Exposure,
            prior: ExposureWindow,
            target: ExposureWindow,
        ) !void {
            const replaced = !representsCopy(target, copy);
            if (replaced and copy.inherited != copy.unchecked) return error.CorruptState;
            const later = if (replaced) ExposureWindow{ .fixed = copy.range() } else target;
            const carried = try self.copiedWindow(store, later, copy, prior);
            const window = carried.window;
            const inherited = window.range();
            if (copy.inherited < inherited.count or !covers(later.fixed, inherited))
                return error.CorruptState;
            const root = &self.rows[0];
            for (prior.pending) |entry| {
                if (entry.key.empty()) continue;
                const job = try recorded(store, copy, entry) orelse continue;
                if (!exposureMatches(copy, job.subject())) continue;
                if (!try root.window.remove(entry)) return error.CorruptState;
                if (root.value.uses != std.math.maxInt(u64))
                    root.value.uses = try std.math.sub(u64, root.value.uses, 1);
            }
            root.value.update(root.window.range());
            self.rows[1] = .{ .value = copy, .window = window };
            self.single = false;
            self.common_fixed = carried.shared;
            try self.unfold(store, 1, copy, inherited, later);
            if (replaced) try self.restoreWindow(store, target, false);
        }

        fn projectedWindow(
            projection: *const ?LegacyCoverage,
            subject: Subject,
        ) ?ExposureWindow {
            const shared = &(projection.* orelse return null);
            for (shared.entries()) |row|
                if (exposureMatches(row.value, subject)) return row.window;
            return null;
        }

        fn targetWindow(store: *Store, current: Exposure) !ExposureWindow {
            const id = exposureId(current.subject(), current.pair.toPair());
            return try read(store, ExposureWindow, .exposure_window, &id) orelse
                ExposureWindow{ .fixed = current.range() };
        }

        fn taggedWindow(store: *Store, current: Exposure) !ExposureWindow {
            const later = try targetWindow(store, current);
            if (!contracts.eql(later.range(), current.range())) return error.CorruptState;
            return later;
        }

        fn unfold(
            self: *LegacyCoverage,
            store: *Store,
            index: u1,
            current: Exposure,
            prior: Unchecked,
            later: ExposureWindow,
        ) !void {
            const row = &self.rows[index];
            const peer = if (self.single) null else &self.rows[1 - index].window;
            row.value.inherited = @min(current.inherited, row.window.fixed.count);
            const added = later.fixed.count -| prior.count;
            if (added == 1 and
                (later.fixed.first < prior.first or later.fixed.last > prior.last))
            {
                const next = if (later.fixed.first < prior.first)
                    later.fixed.first
                else
                    later.fixed.last;
                row.window.fixed.add(next);
            } else if (added != 0) {
                const total = row.window.fixed.count +| added;
                row.window.fixed = later.fixed;
                row.window.fixed.count = total;
            }
            for (later.pending) |entry| {
                if (entry.key.empty()) continue;
                self.common_fixed +|= try track(
                    store,
                    current,
                    &row.window,
                    entry.key,
                    entry.revision,
                    peer,
                );
            }
            row.value.update(row.window.range());
        }

        fn get(store: *Store, subject: Subject, pair: Pair) !?LegacyCoverage {
            const shared = try resolveCoverage(store, subject, pair) orelse return null;
            if (shared.single and !exposureMatches(shared.rows[0].value, subject)) return null;
            return shared;
        }

        fn separatePublishers(
            store: *Store,
            task: *const state.TaskId,
            kind: enum { controller_residual, controller_succession },
        ) !@import("sqlite.zig").Statement {
            return store.database.prepare(
                "SELECT r.id FROM records r WHERE r.task=? AND r.kind=? " ++
                    "AND r.id!=zeroblob(32) AND NOT EXISTS (SELECT 1 FROM records other " ++
                    "WHERE other.task=r.task AND other.id=r.id AND other.kind!=r.kind " ++
                    "AND other.kind IN ('workspace_work','controller_succession'," ++
                    "'controller_residual'))",
                &.{ .{ .blob = task }, .{ .text = @tagName(kind) } },
            );
        }

        fn childExposure(store: *Store, value: Exposure, id: []const u8) !?Exposure {
            if (id.len != 32) return error.CorruptState;
            const subject: Subject = .{ .task = value.task, .work = id[0..32].* };
            const pair = value.pair.toPair();
            const current = exposureId(subject, pair);
            const old = legacyExposureId(subject, pair);
            const child = try read(store, Exposure, .exposure, &current) orelse
                try read(store, Exposure, .exposure, &old) orelse return null;
            if (!exposureMatches(child, subject) or !contracts.eql(child.pair, value.pair))
                return error.CorruptState;
            return child;
        }

        fn bootCopies(
            store: *Store,
            value: Exposure,
            fixed: Unchecked,
            epoch: u64,
            execution: u64,
        ) !bool {
            var copies: Unchecked = .{};
            var rows = try separatePublishers(store, &value.task, .controller_succession);
            defer rows.deinit();
            while (try rows.step() == .row) {
                const boot = try childExposure(store, value, try rows.bytes(0)) orelse continue;
                if (boot.uses != 1 or boot.unchecked != 1 or boot.inherited != 0 or
                    boot.first != boot.last or boot.first < fixed.first or
                    boot.first <= execution or boot.last > fixed.last) continue;
                const old = legacyExposureId(boot.subject(), boot.pair.toPair());
                if (try read(store, ExposureWindow, .exposure_window, &old)) |window| {
                    if (window.active()) continue;
                }
                if ((try taggedWindow(store, boot)).fixed.count != 1) continue;
                var saved = try parkRecord(
                    state.ControllerSuccession,
                    "controller_succession",
                    store,
                    store.allocator,
                    boot.work,
                    value.task,
                ) orelse return error.CorruptState;
                defer saved.deinit();
                const change = &saved.value;
                if (!contracts.eql(change.id, boot.work) or !contracts.eql(change.task, value.task))
                    return error.CorruptState;
                if (change.phase != .activated or change.boot == null) continue;
                const activated = change.activated_epoch orelse continue;
                if (activated <= epoch) copies.add(boot.first);
            }
            if (fixed.first > execution) return contracts.eql(copies, fixed);
            const ordinary = (execution - fixed.first) +| 1;
            return copies.count != 0 and copies.last == fixed.last and
                fixed.count -| copies.count <= ordinary;
        }

        fn earlierWitness(store: *Store, value: Exposure, boundary: Activation) !bool {
            var rows = try separatePublishers(store, &value.task, .controller_residual);
            defer rows.deinit();
            while (try rows.step() == .row) {
                const copy = try childExposure(store, value, try rows.bytes(0)) orelse continue;
                if (copy.suspect == 0 or copy.unchecked != 0 or copy.uses != value.uses or
                    !contracts.eql(copy.witness, value.witness)) continue;
                const first = try activationBoundary(store, copy) orelse continue;
                if (first.task < boundary.task and first.execution == first.residual) return true;
            }
            return false;
        }

        fn resolveCoverage(store: *Store, subject: Subject, pair: Pair) !?LegacyCoverage {
            const old = legacyExposureId(subject, pair);
            const legacy = try read(store, Exposure, .exposure, &old);
            if (legacy == null) {
                if (try read(store, ExposureWindow, .exposure_window, &old)) |saved|
                    return promotedWindow(store, subject, pair, saved);
                if (!sharedKey(subject)) return null;
                if (try savedOverlap(store, subject.task, Code.of(pair)) != null) return null;
                return relocated(store, subject.task, pair);
            }
            if (!sharedKey(subject)) return null;
            const value = legacy.?;
            if (value.has_work > 1 or !std.mem.allEqual(u8, &value.work, 0) or
                !contracts.eql(value.task, subject.task) or
                !contracts.eql(value.pair, Code.of(pair)))
                return error.CorruptState;
            if (value.unchecked == 0 and value.suspect == 0 and value.inherited == 0) return null;
            const id = exposureId(value.subject(), pair);
            const window = try read(store, ExposureWindow, .exposure_window, &id) orelse
                try read(store, ExposureWindow, .exposure_window, &old) orelse
                ExposureWindow{ .fixed = value.range() };
            if (!contracts.eql(window.range(), value.range())) return error.CorruptState;
            if (value.has_work == 0 and value.unchecked != 0) {
                const zero: Subject = .{ .task = value.task, .work = @splat(0) };
                const key = exposureId(zero, pair);
                if (try read(store, Exposure, .exposure, &key)) |copy| {
                    if (!exposureMatches(copy, zero) or !contracts.eql(copy.pair, value.pair))
                        return error.CorruptState;
                    if (copy.inherited == value.unchecked and covers(copy.range(), value.range())) {
                        var shared = LegacyCoverage{
                            .rows = .{ .{ .value = value, .window = window }, undefined },
                        };
                        try shared.link(store, copy, window, try targetWindow(store, copy));
                        return shared;
                    }
                }
            }
            if (value.uses >= 2 or value.inherited != 0) {
                if (try split(store, value, window, false)) |shared| return shared;
            } else if (value.has_work == 1 and value.unchecked == 0 and value.suspect != 0) {
                if (try activationBoundary(store, value)) |boundary| {
                    if (try workClock(store, value.task) == null and
                        try bootClock(store, value.task) == null and
                        try arrivalSince(store, value.task, 0) == .local and
                        (boundary.execution == boundary.residual or
                            try earlierWitness(store, value, boundary)))
                    {
                        var root = value;
                        root.has_work = 0;
                        return .{ .rows = .{
                            .{ .value = value, .window = window },
                            .{ .value = root, .window = window },
                        } };
                    }
                }
            }
            return .{
                .rows = .{ .{ .value = value, .window = window }, undefined },
                .single = true,
            };
        }

        fn priorRootSlots(value: Exposure, checked: bool) u64 {
            if (value.has_work == 0 or value.inherited == 0) return 0;
            if (value.uses == std.math.maxInt(u64)) return value.uses;
            const later = @intFromBool(checked);
            return value.inherited +| (value.uses -| value.unchecked -| later);
        }

        fn split(
            store: *Store,
            value: Exposure,
            window: ExposureWindow,
            checked: bool,
        ) !?LegacyCoverage {
            var original = Row{ .value = value, .window = window };
            var copy = Row{ .value = value, .window = .{ .fixed = window.fixed } };
            copy.value.has_work = 1 - value.has_work;
            original.value.inherited = @min(value.inherited, window.fixed.count);
            const possible = priorRootSlots(value, checked);
            var assigned: u64 = 0;
            for (&original.window.pending, 0..) |*entry, slot| {
                if (entry.key.empty()) continue;
                if (try recorded(store, value, entry.*)) |job| {
                    if (exposureMatches(value, job.subject())) continue;
                    if (exposureMatches(copy.value, job.subject())) {
                        try copy.window.track(entry.key, entry.revision);
                        if (slot < possible) continue;
                        entry.* = .{};
                        assigned += 1;
                        continue;
                    }
                }
                try copy.window.track(entry.key, entry.revision);
            }
            if (value.uses < assigned) return error.CorruptState;
            if (value.uses != std.math.maxInt(u64)) original.value.uses -= assigned;
            const retained = original.value.uses -| @intFromBool(checked);
            if (value.inherited == 0 and retained == 1) {
                copy.window.fixed = .{};
                for (&copy.window.pending) |*slot| {
                    if (slot.key.empty()) continue;
                    for (original.window.pending) |entry| {
                        if (contracts.eql(entry.key, slot.key)) slot.* = .{};
                    }
                }
            }
            original.value.update(original.window.range());
            copy.value.update(copy.window.range());
            if (copy.value.unchecked == 0 and
                (value.suspect == 0 or value.uses == value.unchecked))
            {
                if (original.value.inherited == value.inherited) return null;
                return .{ .rows = .{ original, copy }, .single = true };
            }
            copy.value.inherited = copy.window.fixed.count;
            copy.value.uses = copy.value.unchecked;
            var common = copy.window.fixed.count;
            common +|= try mergeTagged(store, &copy, &original.window);
            return .{ .rows = .{ original, copy }, .common_fixed = common };
        }

        fn track(
            store: *Store,
            value: Exposure,
            window: *ExposureWindow,
            key: Id,
            revision: u64,
            peer: ?*ExposureWindow,
        ) !u64 {
            if (try window.append(key, revision)) return 0;
            var common: u64 = 0;
            for (&window.pending) |*entry| {
                if (try recorded(store, value, entry.*) != null) continue;
                if (peer) |other| if (try other.remove(entry.*)) {
                    other.fixed.add(entry.revision);
                    common += 1;
                };
                window.fixed.add(entry.revision);
                entry.* = .{};
            }
            try window.track(key, revision);
            return common;
        }

        fn mergeTagged(store: *Store, row: *Row, peer: *ExposureWindow) !u64 {
            const value = &row.value;
            const id = exposureId(value.subject(), value.pair.toPair());
            const local = try read(store, Exposure, .exposure, &id) orelse return 0;
            if (!exposureMatches(local, value.subject()) or !contracts.eql(local.pair, value.pair))
                return error.CorruptState;
            const window = try read(store, ExposureWindow, .exposure_window, &id) orelse
                ExposureWindow{ .fixed = local.range() };
            var linked = false;
            for (window.pending) |entry| {
                if (entry.key.empty()) continue;
                if (try peer.contains(entry.key, entry.revision)) linked = true;
            }
            var distinct: u64 = 0;
            for (row.window.pending) |entry| {
                if (entry.key.empty()) continue;
                if (try window.contains(entry.key, entry.revision)) {
                    linked = true;
                } else distinct += 1;
            }
            if (linked and local.inherited >= row.window.fixed.count and
                covers(window.fixed, row.window.fixed))
            {
                row.window.fixed = .{};
                value.inherited = 0;
            }
            value.uses = local.uses +| distinct +| row.window.fixed.count;
            row.window.fixed.include(window.fixed);
            var common: u64 = 0;
            for (window.pending) |entry| {
                if (entry.key.empty()) continue;
                common += try track(store, value.*, &row.window, entry.key, entry.revision, peer);
            }
            value.inherited +|= local.inherited;
            if (local.suspect != 0) {
                value.suspect = local.suspect;
                value.witness = local.witness;
            }
            value.update(row.window.range());
            return common;
        }

        fn select(self: *const LegacyCoverage, subject: Subject) Row {
            return self.rows[@intFromBool(!exposureMatches(self.rows[0].value, subject))];
        }

        fn savedOverlap(store: *Store, task: state.TaskId, code: Code) !?u64 {
            const key = task ++ std.mem.asBytes(&code).*;
            return read(store, u64, .exposure_overlap, &key);
        }

        fn overlap(store: *Store, task: state.TaskId, code: Code) !u64 {
            return try savedOverlap(store, task, code) orelse 0;
        }

        fn remember(owner: *Owner, task: state.TaskId, code: Code, common: u64) !void {
            const key = task ++ std.mem.asBytes(&code).*;
            try owner.put(.exposure_overlap, &key, common);
        }

        fn preserveOverlap(owner: *Owner, subject: Subject, code: Code) !void {
            if (!sharedKey(subject)) return;
            if (try savedOverlap(&owner.namespace.store, subject.task, code) == null)
                try remember(owner, subject.task, code, 0);
        }

        fn restore(owner: *Owner) !void {
            const store = &owner.namespace.store;
            var pending: std.ArrayList(LegacyCoverage) = .empty;
            defer pending.deinit(owner.allocator);
            {
                var query = try store.database.prepare(
                    "SELECT DISTINCT task FROM records WHERE id=zeroblob(32) AND " ++
                        "kind IN ('workspace_work','controller_residual','controller_succession')",
                    &.{},
                );
                defer query.deinit();
                while (try query.step() == .row) {
                    const bytes = try query.bytes(0);
                    if (bytes.len != 16) return error.CorruptState;
                    const task = bytes[0..16].*;
                    const rows = try owner.taskExposures(task, null);
                    defer owner.allocator.free(rows);
                    for (rows) |value| {
                        if (value.has_work != 0) continue;
                        const pair = value.pair.toPair();
                        const shared = try resolveCoverage(store, value.subject(), pair) orelse
                            continue;
                        if (shared.promoted and !shared.single)
                            try pending.append(owner.allocator, shared);
                    }
                }
            }
            if (pending.items.len == 0) return;
            try store.begin();
            defer store.rollback();
            for (pending.items) |*shared| try shared.persist(owner);
            try owner.namespace.commit("certification.restore-coverage");
        }

        fn migrate(owner: *Owner, subject: Subject, pair: Pair, incoming: ?Exposure) !void {
            const store = &owner.namespace.store;
            const shared = try resolveCoverage(store, subject, pair) orelse return;
            if (incoming) |value| {
                if (shared.promoted and !shared.single and
                    exposureMatches(shared.rows[1].value, subject) and
                    value.inherited < shared.rows[1].value.inherited) return;
            }
            try shared.persist(owner);
        }

        fn persist(shared: *const LegacyCoverage, owner: *Owner) !void {
            const store = &owner.namespace.store;
            const value = shared.rows[0].value;
            const subject = value.subject();
            const pair = value.pair.toPair();
            for (shared.entries()) |row| {
                const id = exposureId(row.value.subject(), pair);
                try owner.put(.exposure, &id, row.value);
                if (row.value.suspect != 0) try owner.put(.suspect, &id, row.value);
                if (row.window.active()) {
                    try owner.put(.exposure_window, &id, row.window);
                } else try store.deleteCertification(@backingInt(Kind.exposure_window), &id);
            }
            if (sharedKey(subject))
                try remember(owner, subject.task, Code.of(pair), shared.common_fixed);
            const old = legacyExposureId(subject, pair);
            for ([_]Kind{ .exposure, .exposure_window, .suspect }) |kind|
                try store.deleteCertification(@backingInt(kind), &old);
        }
    };

    fn legacyExposure(self: *Owner, subject: Subject, pair: Pair) !?Exposure {
        const id = legacyExposureId(subject, pair);
        const store = &self.namespace.store;
        const kind = @backingInt(Kind.exposure);
        const bytes = try store.certification(self.allocator, kind, &id) orelse return null;
        defer self.allocator.free(bytes);
        const value = try decode(Exposure, bytes);
        return if (exposureMatches(value, subject)) value else null;
    }

    pub fn exposure(self: *Owner, subject: Subject, pair: Pair) !?Exposure {
        if (try LegacyCoverage.get(&self.namespace.store, subject, pair)) |projected|
            return projected.select(subject).value;
        const id = exposureId(subject, pair);
        const store = &self.namespace.store;
        const kind = @backingInt(Kind.exposure);
        if (try store.certification(self.allocator, kind, &id)) |bytes| {
            defer self.allocator.free(bytes);
            return try decode(Exposure, bytes);
        }
        return self.legacyExposure(subject, pair);
    }

    fn exposureWindow(self: *Owner, subject: Subject, pair: Pair) !?ExposureWindow {
        if (try LegacyCoverage.get(&self.namespace.store, subject, pair)) |projected|
            return projected.select(subject).window;
        const id = exposureId(subject, pair);
        if (try self.body(.exposure_window, &id, self.allocator)) |bytes| {
            defer self.allocator.free(bytes);
            return try decode(ExposureWindow, bytes);
        }
        return self.legacyWindow(subject, pair, .read);
    }

    fn legacyWindow(
        self: *Owner,
        subject: Subject,
        pair: Pair,
        action: enum { read, retire },
    ) !?ExposureWindow {
        const legacy = legacyExposureId(subject, pair);
        const bytes = try self.body(.exposure_window, &legacy, self.allocator) orelse return null;
        defer self.allocator.free(bytes);
        const window = try decode(ExposureWindow, bytes);
        const value = if (try self.body(.exposure, &legacy, self.allocator)) |body_bytes| blk: {
            defer self.allocator.free(body_bytes);
            break :blk try decode(Exposure, body_bytes);
        } else blk: {
            const store = &self.namespace.store;
            const match = try splitWindowOwner(store, subject.task, &legacy, window, .require);
            const assignment = match orelse
                return if (action == .retire) window else null;
            const owner = assignment.owner;
            if (action == .retire and !exposureMatches(owner, subject)) {
                const key = owner.task ++ [1]u8{@intCast(owner.has_work)} ++ owner.work ++
                    std.mem.asBytes(&owner.pair).*;
                try self.put(.exposure_window, &key, window);
                return window;
            }
            break :blk owner;
        };
        return if (exposureMatches(value, subject)) window else null;
    }

    const WindowIntent = union(enum) { project, require, replay: Id };

    fn splitWindowOwner(
        store: *LegacyCoverage.Store,
        task: state.TaskId,
        id: []const u8,
        window: ExposureWindow,
        intent: WindowIntent,
    ) !?LegacyCoverage.Assignment {
        const suffix = @sizeOf(state.Digest) + @sizeOf(Code);
        if (id.len != task.len + suffix) return error.CorruptState;
        const pending = window.range();
        if (!window.active()) return error.CorruptState;
        var candidates: LegacyCoverage.Candidates = .{};
        for (0..2) |tag| {
            const key = task ++ [1]u8{@intCast(tag)} ++ id[task.len..][0..suffix].*;
            const value = try LegacyCoverage.read(store, Exposure, .exposure, &key) orelse
                continue;
            const subject: Subject = .{
                .task = value.task,
                .work = if (value.has_work == 0) null else value.work,
            };
            const expected = exposureId(subject, value.pair.toPair());
            if (value.has_work != tag or !contracts.eql(expected, key)) return error.CorruptState;
            const tagged = try LegacyCoverage.read(store, ExposureWindow, .exposure_window, &key);
            if (tag == 1 and candidates.root != null and value.inherited == value.unchecked and
                value.inherited >= pending.count and LegacyCoverage.covers(value.range(), pending))
                candidates.inherited = value;
            if (tag == 1 and tagged == null and
                !(value.suspect != 0 and contracts.eql(value.range(), pending)) and
                !(candidates.root != null and value.inherited >= pending.count and
                    LegacyCoverage.covers(value.range(), pending)))
            {
                if (try LegacyCoverage.replacedRoot(store, value, &window, true)) |root|
                    return .{ .owner = root, .copy = value, .replaced = true };
            }
            if (tagged != null) candidates.shadowed = true;
            const fixed = if (tagged) |current| current.fixed else value.range();
            if (contracts.eql(fixed, pending) or fixed.extendsRange(pending))
                candidates.include(value, fixed, tagged != null or fixed.count != pending.count);
        }
        return candidates.resolve(store, &window, intent) catch |err| {
            if (err == error.CorruptState and intent == .project) return null;
            return err;
        };
    }

    pub fn archiveOverlap(store: *@import("store.zig").Store, root: Exposure) !u64 {
        if (root.has_work != 0 or root.unchecked == 0) return 0;
        const pair = root.pair.toPair();
        const zero: Subject = .{ .task = root.task, .work = @splat(0) };
        const projection = try LegacyCoverage.resolveCoverage(store, root.subject(), pair);
        var common = if (projection) |*shared|
            shared.common_fixed
        else
            try LegacyCoverage.overlap(store, root.task, root.pair);
        const pending_work = LegacyCoverage.projectedWindow(&projection, zero);
        var right = pending_work orelse blk: {
            const id = exposureId(zero, pair);
            const peer = try LegacyCoverage.read(store, Exposure, .exposure, &id) orelse
                return if (common == 0) 0 else error.CorruptState;
            if (!exposureMatches(peer, zero) or !contracts.eql(peer.pair, root.pair))
                return error.CorruptState;
            break :blk try LegacyCoverage.taggedWindow(store, peer);
        };
        const left = LegacyCoverage.projectedWindow(&projection, root.subject()) orelse
            try LegacyCoverage.taggedWindow(store, root);
        if (common > left.fixed.count or common > right.fixed.count) return error.CorruptState;
        for (left.pending) |entry| {
            if (!entry.key.empty() and try right.remove(entry)) common +|= 1;
        }
        return common;
    }

    pub fn inheritOverlap(self: *Owner, task: state.TaskId, pair: Code, shared: u64) !void {
        if (shared == 0) return;
        const old = try LegacyCoverage.overlap(&self.namespace.store, task, pair);
        try LegacyCoverage.remember(self, task, pair, old +| shared);
    }

    fn trackExposure(
        self: *Owner,
        value: Exposure,
        window: *ExposureWindow,
        key: Id,
        revision: u64,
    ) !void {
        if (try window.append(key, revision)) return;
        const store = &self.namespace.store;
        const pair = value.pair.toPair();
        const other: Subject = .{
            .task = value.task,
            .work = if (value.has_work == 0) @splat(0) else null,
        };
        var peer = if (LegacyCoverage.sharedKey(value.subject()))
            try self.exposureWindow(other, pair)
        else
            null;
        const shared = try LegacyCoverage.track(
            store,
            value,
            window,
            key,
            revision,
            if (peer) |*w| w else null,
        );
        if (shared == 0) return;
        try self.syncExposureWindow(other, pair, peer.?);
        try self.inheritOverlap(value.task, value.pair, shared);
    }

    fn syncExposureWindow(
        self: *Owner,
        subject: Subject,
        pair: Pair,
        window: ExposureWindow,
    ) !void {
        try LegacyCoverage.migrate(self, subject, pair, null);
        if (try self.legacyExposure(subject, pair)) |prior|
            try self.storeExposure(subject, pair, prior);
        const id = exposureId(subject, pair);
        const migrate = try self.legacyWindow(subject, pair, .retire) != null;
        if (window.active()) {
            try self.put(.exposure_window, &id, window);
        } else try self.namespace.store.deleteCertification(@backingInt(Kind.exposure_window), &id);
        if (migrate) {
            try LegacyCoverage.preserveOverlap(self, subject, .of(pair));
            const legacy = legacyExposureId(subject, pair);
            try self.namespace.store.deleteCertification(
                @backingInt(Kind.exposure_window),
                &legacy,
            );
        }
    }

    fn storeWindowedExposure(
        self: *Owner,
        value: *Exposure,
        window: ExposureWindow,
    ) !void {
        const subject = value.subject();
        const pair = value.pair.toPair();
        value.update(window.range());
        try self.syncExposureWindow(subject, pair, window);
        try self.storeExposure(subject, pair, value.*);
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
            try self.trackExposure(value, &window, selected, revision);
        } else window.fixed.add(revision);
        try self.storeWindowedExposure(&value, window);
        if (key == null) try LegacyCoverage.preserveOverlap(self, subject, value.pair);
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

    fn splitExposure(self: *Owner, task: state.TaskId, id: []const u8, key: Id) !?Exposure {
        const suffix = @sizeOf(state.Digest) + @sizeOf(Code);
        if (id.len == task.len + suffix) {
            const bytes = try self.body(.exposure_window, id, self.allocator) orelse
                return error.CorruptState;
            defer self.allocator.free(bytes);
            const window = try decode(ExposureWindow, bytes);
            const store = &self.namespace.store;
            const intent: WindowIntent = .{ .replay = key };
            const assignment = try splitWindowOwner(store, task, id, window, intent) orelse
                return null;
            return assignment.owner;
        }
        if (id.len != task.len + 1 + suffix) return error.CorruptState;
        const legacy = task ++ id[task.len + 1 ..][0..suffix].*;
        const bytes = try self.body(.exposure, &legacy, self.allocator) orelse
            return error.CorruptState;
        defer self.allocator.free(bytes);
        const value = try decode(Exposure, bytes);
        const subject: Subject = .{
            .task = value.task,
            .work = if (value.has_work == 0) null else value.work,
        };
        const expected = exposureId(subject, value.pair.toPair());
        if (!std.mem.eql(u8, id, &expected)) return error.CorruptState;
        return value;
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
            const value = try decode(Exposure, try query.bytes(1));
            if (task) |only| if (!contracts.eql(only, value.task)) continue;
            try appendExposure(a, store, &list, try query.bytes(0), value);
        }
        return list;
    }

    fn appendExposure(
        a: std.mem.Allocator,
        store: *@import("store.zig").Store,
        list: *std.ArrayList(Exposure),
        id: []const u8,
        value: Exposure,
    ) !void {
        const pair = value.pair.toPair();
        if (try LegacyCoverage.get(store, value.subject(), pair)) |projected| {
            if (projected.owns(id)) {
                for (projected.entries()) |row| try list.append(a, row.value);
            }
        } else try list.append(a, value);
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
        var shared = false;
        while (try query.step() == .row) {
            const id = try query.bytes(1);
            if (pending) |code| if (!std.mem.endsWith(u8, id, std.mem.asBytes(&code))) continue;
            const value = if (query.isNull(0))
                try self.splitExposure(task, id, requested.?.key) orelse continue
            else
                try decode(Exposure, try query.bytes(0));
            if (!contracts.eql(value.task, task)) return error.CorruptState;
            const store = &self.namespace.store;
            if (pending) |code| {
                if (!contracts.eql(value.pair, code)) continue;
                if (try LegacyCoverage.get(store, value.subject(), code.toPair())) |projected| {
                    if (LegacyCoverage.sharedKey(value.subject())) {
                        if (shared) continue;
                        shared = true;
                    } else if (id.len != task.len + @sizeOf(state.Digest) + @sizeOf(Code)) {
                        continue;
                    }
                    for (projected.entries()) |row| {
                        if (row.window.active()) try list.append(self.allocator, row.value);
                    }
                } else if (value.contributes()) {
                    try list.append(self.allocator, value);
                }
            } else {
                try appendExposure(self.allocator, store, &list, id, value);
            }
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
        var carried = (try self.exposureWindow(from, pair)) orelse ExposureWindow{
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
        const before = window;
        var added = carried.fixed;
        const siblings = LegacyCoverage.sharedKey(from) and LegacyCoverage.sharedKey(to);
        var common: u64 = 0;
        if (siblings) {
            const store = &self.namespace.store;
            common = if (try LegacyCoverage.get(store, from, pair)) |shared|
                shared.common_fixed
            else
                try LegacyCoverage.overlap(store, from.task, source.pair);
            if (common > added.count or common > window.fixed.count) return error.CorruptState;
        }
        added.count = inheritCounts(&value, source, added.count, common);
        window.fixed.include(added);
        var compacted: u64 = 0;
        for (carried.pending) |entry| {
            if (entry.key.empty() or try before.contains(entry.key, entry.revision)) continue;
            if (siblings) {
                compacted += try LegacyCoverage.track(
                    &self.namespace.store,
                    value,
                    &window,
                    entry.key,
                    entry.revision,
                    &carried,
                );
            } else try self.trackExposure(value, &window, entry.key, entry.revision);
        }
        if (!joined and compacted != 0) try self.syncExposureWindow(from, pair, carried);
        try self.storeWindowedExposure(&value, window);
        if (joined) {
            var other = source;
            _ = inheritCounts(&other, target.?, before.fixed.count, common);
            try self.storeWindowedExposure(&other, window);
        }
        if (siblings) {
            const shared = if (joined) window.fixed.count else carried.fixed.count;
            try LegacyCoverage.remember(self, from.task, source.pair, shared);
        } else try LegacyCoverage.preserveOverlap(self, to, source.pair);
    }

    pub fn putExposure(self: *Owner, subject: Subject, pair: Pair, value: Exposure) !void {
        try LegacyCoverage.migrate(self, subject, pair, value);
        try self.storeExposure(subject, pair, value);
    }

    fn storeExposure(self: *Owner, subject: Subject, pair: Pair, value: Exposure) !void {
        const id = exposureId(subject, pair);
        try self.put(.exposure, &id, value);
        if (value.suspect != 0) try self.put(.suspect, &id, value);
        if (try self.legacyExposure(subject, pair) != null) {
            const legacy = legacyExposureId(subject, pair);
            if (try self.body(.exposure_window, &id, self.allocator)) |current| {
                self.allocator.free(current);
            } else if (try self.body(.exposure_window, &legacy, self.allocator)) |bytes| {
                defer self.allocator.free(bytes);
                try self.put(.exposure_window, &id, try decode(ExposureWindow, bytes));
            }
            try self.namespace.store.deleteCertification(
                @backingInt(Kind.exposure_window),
                &legacy,
            );
            try self.namespace.store.deleteCertification(@backingInt(Kind.exposure), &legacy);
            try self.namespace.store.deleteCertification(@backingInt(Kind.suspect), &legacy);
        }
    }

    fn withoutReplay(self: *Owner, subject: Subject, job: Job) !?Unchecked {
        var window = (try self.exposureWindow(subject, job.pair.toPair())) orelse return null;
        if (!try window.release(job)) return null;
        return window.range();
    }

    pub fn otherUnchecked(self: *Owner, job: Job) !?Unchecked {
        if (job.outcome != .publication) return null;
        const rest = try self.withoutReplay(job.subject(), job) orelse return null;
        return if (rest.count == 0) null else rest;
    }

    pub fn replayCopies(self: *Owner, job: Job) !?state.Reference {
        if (job.outcome != .publication) return null;
        const rows = try self.taskExposures(job.task, &job);
        defer self.allocator.free(rows);
        var copies: std.ArrayList(ExposureLink) = .empty;
        defer copies.deinit(self.allocator);
        for (rows) |row| {
            const item = if (row.has_work == 0) null else row.work;
            if (contracts.eql(item, job.subject().work)) continue;
            const subject: Subject = .{ .task = job.task, .work = item };
            const rest = try self.withoutReplay(subject, job) orelse continue;
            try copies.append(self.allocator, .{ .work = item, .rest = rest });
        }
        if (copies.items.len == 0) return null;
        const data = try contracts.encodeOwned(ExposureLinks, self.allocator, .{
            .items = copies.items,
        });
        defer self.allocator.free(data);
        return try self.namespace.store.putObject(data);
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
            try self.trackExposure(value.*, &window, job.key, job.revision);
        value.inherited +|= carried.count;
        try self.storeWindowedExposure(value, window);
        try LegacyCoverage.preserveOverlap(self, subject, value.pair);
    }

    pub fn releaseExposure(self: *Owner, job: Job, agreed: bool) !void {
        if (job.outcome != .publication) return;
        const rows = try self.taskExposures(job.task, &job);
        defer self.allocator.free(rows);
        const pair = job.pair.toPair();
        for (rows) |*value| {
            if (!exposureMatches(value.*, job.subject())) continue;
            std.mem.swap(Exposure, value, &rows[rows.len - 1]);
            break;
        }
        var fixed_siblings: u8 = 0;
        for (rows) |*value| {
            const subject = value.subject();
            var window = (try self.exposureWindow(subject, pair)) orelse return error.CorruptState;
            if (!try window.release(job)) continue;
            if (!agreed) {
                window.fixed.add(job.revision);
                if (LegacyCoverage.sharedKey(subject)) fixed_siblings += 1;
            }
            try self.storeWindowedExposure(value, window);
        }
        if (fixed_siblings == 2) try self.inheritOverlap(job.task, job.pair, 1);
    }

    fn suspect(self: *Owner, value: *PairState, verdict: Verdict) !void {
        const witness: Witness = if (value.fenced != 0) value.witness else switch (verdict) {
            .mismatch => witnessOf(verdict),
            else => value.witness,
        };
        try self.fenceRow(value, witness);
        var candidates = try self.uncovered(self.allocator);
        defer candidates.deinit(self.allocator);
        try self.coverStored(&candidates);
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
        var candidates = try self.uncovered(self.allocator);
        defer candidates.deinit(self.allocator);
        try self.coverStored(&candidates);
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
                if (try self.advanceAdaptive(job)) return true;
                continue;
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
                .key = selected.key.toKey(),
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
        const key = job.key.toKey();
        const stored = try self.storedOrigin(a, job.pair.artifact, job.image) orelse
            return self.closeUnreplayable(job, .{ .verdict = .{ .incomplete = .{
                .key = key,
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
        const next = run.decide(job.key.toKey(), job.pair.toPair(), finished.output);
        switch (next) {
            .retry => {
                try replays.runs.ensureUnusedCapacity(a, 1);
                try self.restoreProbation(job, cost);
                replays.runs.putAssumeCapacity(job.key, run);
            },
            .decided => |verdict| {
                try self.finish(job, .{ .verdict = verdict, .cost = cost });
                replays.forget(job.key);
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
        return job.key.sequence < other.key.sequence;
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

    fn advanceAdaptive(self: *Owner, selected: Job) !bool {
        const asynchronous = self.verifier.asynchronous();
        if (asynchronous and !self.backgroundVacant()) return false;
        const active = &self.namespace.replay_active;
        if (!active.claim(selected.key)) return false;
        var issued = false;
        defer if (!issued) active.vacate();
        var job = selected;
        var right = try self.slice(job);
        var grant = switch (try self.reserve(&job, &right)) {
            .waiting => return false,
            .recorded => return true,
            .issued => |grant| grant,
        };
        defer grant.launch.deinit();
        if (builtin.is_test and self.probe.crash == .replay) return error.Crash;
        const run: Adaptive = .{ .job = job, .right = right, .closed = grant.closed };
        issued = try self.issueSlice(run, grant.started, &grant.launch);
        return true;
    }

    fn sliceOnOwner(self: *Owner, run: Adaptive, started: u64) !void {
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

    fn issueSlice(self: *Owner, run: Adaptive, started: u64, launch: *Launch) !bool {
        const done = switch (launch.*) {
            .local => {
                try self.sliceOnOwner(run, self.cpu());
                return false;
            },
            .finished => |finished| finished,
            .ready => |*prepared| if (prepared.launch(.{
                .setup = 0,
                .run = .{ .adaptive = run },
            })) |launched| {
                launched.ticket.setup = self.cpu() -| started;
                return true;
            } else operational,
        };
        var job = run.job;
        var right = run.right;
        const parent = self.cpu() -| started;
        self.serve(try self.reconcile(&job, &right, done, parent, run.closed));
        return false;
    }

    const operational: runner.Finished = .{ .output = .{ .retry = .operational }, .child_cpu = 0 };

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
        try self.rejectMismatch(job.key.toKey(), job.pair.toPair(), finished.output);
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
        const key = job.key.toKey();
        const stored = try self.storedOrigin(a, job.pair.artifact, job.image) orelse
            return .{ .finished = incomplete(key, .origin) };
        const captured = try self.body(.evidence, id, a) orelse
            return .{ .finished = incomplete(key, .capture) };
        const cursor = try self.body(.adaptive_cursor, id, a) orelse "";
        if (cursor.len != right.cursor_bytes) return .{ .finished = incomplete(key, .restore) };
        if (builtin.is_test) self.burnCpu(started, self.probe.setup);
        const setup = self.cpu() -| started;
        const execution_ns = right.nanoseconds -| runner.accounting_margin -| setup;
        const cpu_us = execution_ns / std.time.ns_per_us;
        if (cpu_us == 0)
            return .{ .finished = .{ .output = .{ .retry = .exhausted }, .child_cpu = 0 } };
        return .{ .ready = .{ .replay = .{
            .key = job.key.toKey(),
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
            .output = .{ .verdict = .{ .incomplete = .{ .key = key, .reason = reason } } },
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
        const key = job.key.toKey();
        const settled = restrictedIncomplete(result.output, key);
        const output: runner.Output = switch (settled) {
            .verdict => |verdict| if (matchesAttempt(verdict, key, job.pair.toPair()))
                settled
            else
                .{ .verdict = .{ .incomplete = .{ .key = key, .reason = .origin } } },
            .retry, .cursor => settled,
        };
        const storage = try self.storeOutput(id, right, output);
        const cost = sliceCost(job.charged, result, parent +| storage);
        const overrun = cost -| job.charged;
        value.spent -= job.charged - (cost - overrun);
        const covered = @min(overrun, value.available());
        value.spent += covered;
        value.overrun +|= overrun - covered;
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

    fn storeOutput(self: *Owner, id: []const u8, right: *Slice, output: runner.Output) !u64 {
        const started = self.cpu();
        const store = &self.namespace.store;
        switch (output) {
            .cursor => |cursor| {
                right.authorized_cursor = cursor.digest;
                right.cursor_bytes = cursor.bytes.len;
                try store.putCertification(@backingInt(Kind.adaptive_cursor), id, cursor.bytes);
                if (builtin.is_test) self.burnCpu(started, self.probe.cursor_cpu);
                right.nanoseconds = runner.minimum_charge;
                right.stalls = 0;
            },
            .retry => |reason| switch (reason) {
                .operational, .restricted => {},
                .hung => right.stalls +|= 1,
                .exhausted => right.nanoseconds = std.math.mul(u64, right.nanoseconds, 2) catch
                    runner.maximum_charge,
            },
            .verdict => {
                for ([_]Kind{ .evidence, .adaptive_cursor, .adaptive_slice }) |kind|
                    try store.deleteCertification(@backingInt(kind), id);
            },
        }
        if (output != .verdict) try self.put(.adaptive_slice, id, right.*);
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
        const key = job.key.toKey();
        return switch (try self.compare(prepared, bytes)) {
            .deferred => |failure| return failure.err,
            .replayed => |result| .{
                .verdict = if (result.verdict) |verdict|
                    if (matchesAttempt(verdict, key, job.pair.toPair()))
                        verdict
                    else
                        .{ .incomplete = .{ .key = key, .reason = .origin } }
                else
                    null,
                .cost = result.cost,
            },
            .unreplayable => |cost| .{
                .verdict = .{ .incomplete = .{ .key = key, .reason = .capture } },
                .cost = cost,
            },
        };
    }

    fn finish(self: *Owner, job: Job, compared: Compared) !void {
        if (compared.verdict) |known| if (ruling(known) == .mismatch)
            try validateMismatch(job.key.toKey(), job.pair.toPair(), known);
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
            .key = job.key.toKey(),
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
                try self.unpair(job.subject(), job.pair.toPair(), verdict);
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
            value.* = try PairState.fromRow(a, &self.namespace.store, row);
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
            const value = try decode(Exposure, try query.bytes(1));
            const pair = value.pair.toPair();
            if (try LegacyCoverage.get(store, value.subject(), pair)) |shared| {
                if (!shared.owns(try query.bytes(0)) and shared.rows[0].value.suspect != 0)
                    continue;
                for (shared.entries()) |row| {
                    if (row.value.suspect == 0) continue;
                    total += 1;
                    if (samples) |list| if (list.items.len < limit) try list.append(a, row.value);
                }
            } else {
                total += 1;
                if (samples) |list| if (list.items.len < limit) try list.append(a, value);
            }
        }
        return total;
    }

    pub fn suspected(self: *Owner, subject: Subject) !bool {
        if (builtin.is_test) if (self.probe.suspect_read_failure) |err| return err;
        if (try self.suspectedPrefix(subject, &exposurePrefix(subject))) return true;
        if (try self.suspectedPrefix(subject, &legacyExposurePrefix(subject))) return true;
        if (subject.work) |digest| if (!std.mem.allEqual(u8, &digest, 0)) return false;
        const other: Subject = .{
            .task = subject.task,
            .work = if (subject.work == null) @splat(0) else null,
        };
        return self.suspectedPrefix(subject, &exposurePrefix(other));
    }

    fn suspectedPrefix(self: *Owner, subject: Subject, prefix: []const u8) !bool {
        var first: [16 + 1 + 32 + @sizeOf(Code)]u8 = undefined;
        var last: [16 + 1 + 32 + @sizeOf(Code)]u8 = undefined;
        const total = prefix.len + @sizeOf(Code);
        @memcpy(first[0..prefix.len], prefix);
        @memset(first[prefix.len..total], 0);
        @memcpy(last[0..prefix.len], prefix);
        @memset(last[prefix.len..total], 0xff);
        var query = try self.namespace.store.database.prepare(
            "SELECT body,id FROM certification WHERE kind=? AND id BETWEEN ? AND ?",
            &.{
                .{ .integer = @backingInt(Kind.suspect) },
                .{ .blob = first[0..total] },
                .{ .blob = last[0..total] },
            },
        );
        defer query.deinit();
        while (try query.step() == .row) {
            const value = try decode(Exposure, try query.bytes(0));
            if (exposureMatches(value, subject)) return true;
            const pair = value.pair.toPair();
            if (try LegacyCoverage.get(&self.namespace.store, subject, pair)) |projected| {
                if (projected.owns(try query.bytes(1)) and
                    projected.select(subject).value.suspect != 0) return true;
            }
        }
        return false;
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
        while (try all.step() == .row) {
            const value = try PairState.fromRow(a, store, try all.bytes(0));
            result.pairs += 1;
            inline for (.{
                "publications", "refusals",         "mandatory",          "selected",
                "overflow",     "unchecked",        "agreements",         "incomplete",
                "holds",        "hold_nanoseconds", "replay_nanoseconds", "fenced",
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
        const total = result.publications +| result.base_publications;
        result.t_share_permille = if (total == 0) 0 else result.publications *| 1000 / total;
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
        while (try ledgers.step() == .row) {
            const value = try decode(Ledger, try ledgers.bytes(0));
            result.adaptive_earned_nanoseconds +|= value.earned;
            result.adaptive_spent_nanoseconds +|= value.spent +| value.overrun;
            result.lost +|= value.lost;
            result.adaptive_opportunities +|= value.opportunities;
            result.adaptive_selections +|= value.selections;
            result.unreconciled_reserved_nanoseconds +|= value.reserved;
            result.overrun_nanoseconds +|= value.overrun;
        }
        const earned = result.adaptive_earned_nanoseconds;
        if (earned != 0) result.adaptive_rate_permille =
            result.adaptive_spent_nanoseconds *| sampling_permille / earned;
        result.unreconciled_selections = try self.count(.adaptive_selection);
        result.escrowed_rights = try self.count(.adaptive_transfer);
    }
};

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
