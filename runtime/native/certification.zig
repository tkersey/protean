//! Owner of rewritten-execution certification for one native namespace.
const std = @import("std");
const builtin = @import("builtin");
const kosmos = @import("kosmos");
const evaluator = @import("protean_evaluator");
const state = @import("state.zig");
const Namespace = @import("namespace.zig").Namespace;

const Certification = kosmos.Diagnostics.Certification;
pub const Key = Certification.Key;
pub const Pair = Certification.Pair;
pub const Verdict = Certification.Verdict;
pub const Subject = evaluator.Subject;
pub const Attempt = evaluator.Attempt;

pub const probation: u64 = 32;
pub const sampling_permille: u64 = 100;
pub const estimate_default: u64 = 1_000_000;
pub const pending_capacity = 16;

comptime {
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

const Kind = enum(u8) { lease = 0, pair = 1, exposure = 3, ledger = 4 };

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

pub const Witness = extern struct {
    issuer: u64 = 0,
    sequence: u64 = 0,
    step: u64 = 0,
    field: u64 = 0,
};

pub const PairState = extern struct {
    pair: Code,
    ordinal: u64 = 0,
    publications: u64 = 0,
    refusals: u64 = 0,
    agreements: u64 = 0,
    incomplete: u64 = 0,
    estimate: u64 = estimate_default,
    fenced: u64 = 0,
    witness: Witness = .{},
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
};

pub const Ledger = extern struct {
    task: state.TaskId,
    earned: u64 = 0,
    spent: u64 = 0,
    accrued_at: u64 = 0,
    selections: u64 = 0,
};

const Lease = extern struct { high_water: u64 };

pub const Disposition = enum { agreement, mismatch, incomplete, unchecked };

pub const Statistics = struct {
    pairs: u64 = 0,
    publications: u64 = 0,
    refusals: u64 = 0,
    agreements: u64 = 0,
    incomplete: u64 = 0,
    fenced: u64 = 0,
    suspects: u64 = 0,
    lost: u64 = 0,
};

const Pending = struct {
    subject: Subject,
    attempt: Attempt,
    disposition: Disposition,
    cost: u64,
};

pub const Owner = struct {
    allocator: std.mem.Allocator,
    namespace: *Namespace,
    host: *kosmos.Host,
    io: std.Io,
    issuer: u64,
    hold: bool,
    next: u64 = 1,
    durable: u64 = 0,
    lost: u64 = 0,
    selected: ?Key = null,
    ledgers: std.AutoHashMapUnmanaged(state.TaskId, Ledger) = .empty,
    pending: [pending_capacity]?Pending = @splat(null),

    pub fn init(
        a: std.mem.Allocator,
        namespace: *Namespace,
        host: *kosmos.Host,
        io: std.Io,
        hold: bool,
    ) !Owner {
        const issuer = std.mem.readInt(u64, namespace.identity[0..8], .little) | 1;
        try Certification.attach(host, issuer);
        var self: Owner = .{
            .allocator = a,
            .namespace = namespace,
            .host = host,
            .io = io,
            .issuer = issuer,
            .hold = hold,
        };
        try self.importFences();
        self.durable = try self.leased();
        self.next = self.durable + 1;
        return self;
    }

    pub fn deinit(self: *Owner) void {
        if (self.quiescent()) self.flushNow() catch |err| {
            std.log.err("certification refusal settlement failed: {s}", .{@errorName(err)});
        };
        self.ledgers.deinit(self.allocator);
        for (&self.pending) |*slot| if (slot.*) |held| {
            self.allocator.free(held.attempt.record);
            slot.* = null;
        };
        Certification.detach(self.host) catch |err| {
            std.log.err("certification detach failed: {s}", .{@errorName(err)});
        };
    }

    pub fn certifier(self: *Owner) evaluator.Certifier {
        return .{ .context = self, .select = selectAttempt, .refuse = refuseAttempt };
    }

    fn importFences(self: *Owner) !void {
        const store = &self.namespace.store;
        const rows = try store.certifications(self.allocator, @backingInt(Kind.pair));
        defer free(self.allocator, rows);
        for (rows) |row| {
            const value = try decode(PairState, row);
            if (value.fenced != 0) try Certification.importFence(self.host, value.pair.toPair());
        }
    }

    pub fn pairState(self: *Owner, pair: Pair) !PairState {
        const code: Code = .of(pair);
        const bytes = try self.namespace.store.certification(
            self.allocator,
            @backingInt(Kind.pair),
            std.mem.asBytes(&code),
        ) orelse return .{ .pair = code };
        defer self.allocator.free(bytes);
        return decode(PairState, bytes);
    }

    fn put(self: *Owner, kind: Kind, id: []const u8, value: anytype) !void {
        try self.namespace.store.putCertification(@backingInt(kind), id, std.mem.asBytes(&value));
    }

    fn quiescent(self: *Owner) bool {
        const store = &self.namespace.store;
        return !store.transaction and !store.projecting and !store.fenced;
    }

    fn leased(self: *Owner) !u64 {
        const id = std.mem.asBytes(&self.issuer);
        const store = &self.namespace.store;
        const prior = try store.certification(self.allocator, @backingInt(Kind.lease), id);
        const bytes = prior orelse return 0;
        defer self.allocator.free(bytes);
        return (try decode(Lease, bytes)).high_water;
    }

    pub fn lease(self: *Owner) !Key {
        std.debug.assert(self.durable < self.next);
        const sequence = self.next;
        self.next += 1;
        return .{ .issuer = self.issuer, .sequence = sequence };
    }

    fn persistLease(self: *Owner) !void {
        const used = self.next - 1;
        if (used == self.durable) return;
        try self.put(.lease, std.mem.asBytes(&self.issuer), Lease{ .high_water = used });
        self.durable = used;
    }

    pub fn persist(self: *Owner) !void {
        try self.persistLease();
    }

    fn selectAttempt(context: *anyopaque, subject: Subject, pair: Pair) anyerror!?Key {
        const self: *Owner = @ptrCast(@alignCast(context));
        const value = try self.pairState(pair);
        if (value.fenced != 0) return null;
        if (value.publications < probation or self.hold) return try self.lease();
        if (!try self.admit(subject.task, value.estimate, self.now())) return null;
        const key = try self.lease();
        self.selected = key;
        return key;
    }

    fn now(self: *Owner) u64 {
        const instant = std.Io.Clock.awake.now(self.io).nanoseconds;
        return std.math.cast(u64, @max(0, instant)) orelse std.math.maxInt(u64);
    }

    pub fn ledger(self: *Owner, task: state.TaskId) !Ledger {
        if (self.ledgers.get(task)) |value| return value;
        const bytes = try self.namespace.store.certification(
            self.allocator,
            @backingInt(Kind.ledger),
            &task,
        ) orelse return .{ .task = task };
        defer self.allocator.free(bytes);
        return decode(Ledger, bytes);
    }

    pub fn admit(self: *Owner, task: state.TaskId, estimate: u64, instant: u64) !bool {
        var value = try self.ledger(task);
        if (value.accrued_at != 0 and instant > value.accrued_at) {
            const accrued = (instant - value.accrued_at) / 1000 * sampling_permille;
            value.earned +|= accrued;
        }
        value.accrued_at = instant;
        const chosen = value.earned >= value.spent and value.earned - value.spent >= estimate;
        if (chosen) value.selections += 1;
        try self.ledgers.put(self.allocator, task, value);
        return chosen;
    }

    pub fn charge(self: *Owner, task: state.TaskId, cost: u64) !void {
        var value = try self.ledger(task);
        if (value.accrued_at == 0) return;
        value.spent +|= cost;
        try self.put(.ledger, &task, value);
        try self.ledgers.put(self.allocator, task, value);
    }

    pub fn close(self: *Owner, task: state.TaskId) !void {
        var value = try self.ledger(task);
        if (value.accrued_at == 0) return;
        const instant = self.now();
        if (instant > value.accrued_at)
            value.earned +|= (instant - value.accrued_at) / 1000 * sampling_permille;
        value.accrued_at = 0;
        try self.put(.ledger, &task, value);
        _ = self.ledgers.remove(task);
    }

    pub fn compare(
        self: *Owner,
        prepared: kosmos.Prepared,
        attempt: Attempt,
    ) !struct { disposition: Disposition, verdict: ?Verdict, cost: u64 } {
        const started = self.now();
        const replayed = try Certification.replay(
            self.host,
            prepared,
            self.allocator,
            attempt.record,
            std.math.maxInt(u64),
        );
        const cost = self.now() -| started;
        const verdict = replayed.verdict orelse return .{
            .disposition = .incomplete,
            .verdict = null,
            .cost = cost,
        };
        return .{ .disposition = switch (verdict) {
            .agreement => .agreement,
            .mismatch => .mismatch,
            .incomplete => .incomplete,
        }, .verdict = verdict, .cost = cost };
    }

    fn refuseAttempt(
        context: *anyopaque,
        subject: Subject,
        attempt: Attempt,
        prepared: kosmos.Prepared,
    ) void {
        const self: *Owner = @ptrCast(@alignCast(context));
        self.refuse(subject, attempt, prepared) catch {
            self.lost += 1;
        };
    }

    fn vacancy(self: *Owner) ?*?Pending {
        for (&self.pending) |*slot| if (slot.* == null) return slot;
        return null;
    }

    fn refuse(self: *Owner, subject: Subject, attempt: Attempt, prepared: kosmos.Prepared) !void {
        const compared = self.compare(prepared, attempt) catch |err| {
            self.allocator.free(attempt.record);
            return err;
        };
        const slot = self.vacancy() orelse {
            self.allocator.free(attempt.record);
            return error.Capacity;
        };
        slot.* = .{
            .subject = subject,
            .attempt = attempt,
            .disposition = compared.disposition,
            .cost = compared.cost,
        };
        const verdict = compared.verdict orelse return;
        if (verdict != .mismatch) return;
        try self.reject(.{
            .pair = attempt.pair,
            .key = attempt.key,
            .disposition = .mismatch,
            .verdict = verdict,
            .cost = compared.cost,
        });
    }

    fn fenceNow(self: *Owner, verdict: Verdict) !void {
        try Certification.fence(self.host, verdict);
    }

    fn flushNow(self: *Owner) !void {
        for (self.pending) |slot| {
            if (slot != null) break;
        } else return;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        try self.flush();
        try self.namespace.commit("certification.refusal");
    }

    pub fn flush(self: *Owner) !void {
        try self.persistLease();
        for (&self.pending) |*slot| if (slot.*) |held| {
            const pair = held.attempt.pair;
            const cost = self.funded(held.attempt.key, held.cost);
            try self.record(held.subject, null, pair, .refusal, held.disposition, cost);
            if (held.disposition == .mismatch) try self.suspect(held.attempt.pair, null);
            self.allocator.free(held.attempt.record);
            slot.* = null;
        };
    }

    pub const Settled = struct {
        pair: Pair,
        key: ?Key = null,
        disposition: Disposition,
        verdict: ?Verdict = null,
        cost: ?u64 = null,
    };

    pub fn certify(
        self: *Owner,
        prepared: kosmos.Prepared,
        certified: ?evaluator.Certified,
    ) !?Settled {
        const used = certified orelse return null;
        const armed = used.attempt orelse
            return .{ .pair = used.pair, .disposition = .unchecked };
        const compared = try self.compare(prepared, armed);
        const settled: Settled = .{
            .pair = used.pair,
            .key = armed.key,
            .disposition = compared.disposition,
            .verdict = compared.verdict,
            .cost = compared.cost,
        };
        if (settled.disposition == .mismatch) try self.reject(settled);
        return settled;
    }

    fn reject(self: *Owner, settled: Settled) !void {
        try self.fenceNow(settled.verdict.?);
        if (!self.quiescent()) return error.InvalidState;
        const store = &self.namespace.store;
        try store.begin();
        defer store.rollback();
        try self.flush();
        try self.suspect(settled.pair, settled.verdict);
        try self.namespace.commit("certification.fence");
    }

    pub fn settle(self: *Owner, subject: Subject, revision: u64, settled: Settled) !void {
        std.debug.assert(settled.disposition != .mismatch);
        try self.flush();
        try self.record(
            subject,
            revision,
            settled.pair,
            .publication,
            settled.disposition,
            self.funded(settled.key, settled.cost),
        );
    }

    fn funded(self: *Owner, key: ?Key, cost: ?u64) ?u64 {
        const used = key orelse return null;
        const chosen = self.selected orelse return null;
        if (!std.meta.eql(used, chosen)) return null;
        self.selected = null;
        return cost;
    }

    const Outcome = enum { publication, refusal };

    fn record(
        self: *Owner,
        subject: Subject,
        revision: ?u64,
        pair: Pair,
        outcome: Outcome,
        disposition: Disposition,
        cost: ?u64,
    ) !void {
        var value = try self.pairState(pair);
        value.ordinal += 1;
        switch (outcome) {
            .publication => value.publications += 1,
            .refusal => value.refusals += 1,
        }
        switch (disposition) {
            .agreement => value.agreements += 1,
            .incomplete => value.incomplete += 1,
            .unchecked => if (outcome == .publication and value.publications <= probation) {
                value.incomplete += 1;
            },
            .mismatch => {},
        }
        if (cost) |spent| value.estimate = (value.estimate + spent) / 2;
        try self.put(.pair, std.mem.asBytes(&value.pair), value);
        if (cost) |spent| try self.charge(subject.task, spent);
        const used = revision orelse return;
        try self.expose(subject, used, pair, disposition == .agreement);
    }

    fn exposureId(subject: Subject, pair: Pair) [16 + 32 + @sizeOf(Code)]u8 {
        var id: [16 + 32 + @sizeOf(Code)]u8 = undefined;
        @memcpy(id[0..16], &subject.task);
        @memcpy(id[16..48], &(subject.work orelse @as(state.Digest, @splat(0))));
        const code: Code = .of(pair);
        @memcpy(id[48..], std.mem.asBytes(&code));
        return id;
    }

    fn expose(self: *Owner, subject: Subject, revision: u64, pair: Pair, checked: bool) !void {
        const id = exposureId(subject, pair);
        const store = &self.namespace.store;
        const prior = try store.certification(self.allocator, @backingInt(Kind.exposure), &id);
        var value: Exposure = if (prior) |bytes| blk: {
            defer self.allocator.free(bytes);
            break :blk try decode(Exposure, bytes);
        } else .{
            .task = subject.task,
            .has_work = @intFromBool(subject.work != null),
            .work = subject.work orelse @splat(0),
            .pair = .of(pair),
        };
        value.uses += 1;
        value.last = revision;
        if (!checked) {
            if (value.unchecked == 0) value.first = revision;
            value.unchecked += 1;
        }
        try self.put(.exposure, &id, value);
    }

    fn suspect(self: *Owner, pair: Pair, verdict: ?Verdict) !void {
        var value = try self.pairState(pair);
        const witness: Witness = if (verdict) |known| switch (known) {
            .mismatch => |m| .{
                .issuer = m.key.issuer,
                .sequence = m.key.sequence,
                .step = m.step,
                .field = @backingInt(m.field),
            },
            else => .{},
        } else value.witness;
        value.fenced = 1;
        value.witness = witness;
        try self.put(.pair, std.mem.asBytes(&value.pair), value);
        const store = &self.namespace.store;
        const rows = try store.certifications(self.allocator, @backingInt(Kind.exposure));
        defer free(self.allocator, rows);
        for (rows) |row| {
            var exposure = try decode(Exposure, row);
            if (!std.meta.eql(exposure.pair, Code.of(pair)) or exposure.unchecked == 0) continue;
            if (exposure.suspect != 0) continue;
            exposure.suspect = 1;
            exposure.witness = witness;
            const subject: Subject = .{
                .task = exposure.task,
                .work = if (exposure.has_work != 0) exposure.work else null,
            };
            try self.put(.exposure, &exposureId(subject, pair), exposure);
        }
    }

    pub fn importFence(self: *Owner, pair: Pair, witness: Witness) !void {
        var value = try self.pairState(pair);
        if (value.fenced != 0) return;
        value.witness = witness;
        try self.put(.pair, std.mem.asBytes(&value.pair), value);
        try Certification.importFence(self.host, pair);
        try self.suspect(pair, null);
    }

    pub fn pairs(self: *Owner, a: std.mem.Allocator) ![]PairState {
        const rows = try self.namespace.store.certifications(a, @backingInt(Kind.pair));
        defer free(a, rows);
        const list = try a.alloc(PairState, rows.len);
        errdefer a.free(list);
        for (rows, list) |row, *value| value.* = try decode(PairState, row);
        return list;
    }

    pub fn fences(self: *Owner, a: std.mem.Allocator) ![]PairState {
        const rows = try self.namespace.store.certifications(a, @backingInt(Kind.pair));
        defer free(a, rows);
        var list: std.ArrayList(PairState) = .empty;
        errdefer list.deinit(a);
        for (rows) |row| {
            const value = try decode(PairState, row);
            if (value.fenced != 0) try list.append(a, value);
        }
        return list.toOwnedSlice(a);
    }

    pub fn suspects(self: *Owner, a: std.mem.Allocator) ![]Exposure {
        const rows = try self.namespace.store.certifications(a, @backingInt(Kind.exposure));
        defer free(a, rows);
        var list: std.ArrayList(Exposure) = .empty;
        errdefer list.deinit(a);
        for (rows) |row| {
            const value = try decode(Exposure, row);
            if (value.suspect != 0) try list.append(a, value);
        }
        return list.toOwnedSlice(a);
    }

    pub fn suspected(self: *Owner, subject: Subject) !bool {
        const exposed = try self.suspects(self.allocator);
        defer self.allocator.free(exposed);
        for (exposed) |value| {
            if (!std.meta.eql(value.task, subject.task)) continue;
            const work = if (value.has_work != 0) @as(?state.Digest, value.work) else null;
            if (std.meta.eql(work, subject.work)) return true;
        }
        return false;
    }

    pub fn statistics(self: *Owner, a: std.mem.Allocator) !Statistics {
        var result: Statistics = .{ .lost = self.lost };
        const rows = try self.namespace.store.certifications(a, @backingInt(Kind.pair));
        defer free(a, rows);
        for (rows) |row| {
            const value = try decode(PairState, row);
            result.pairs += 1;
            result.publications += value.publications;
            result.refusals += value.refusals;
            result.agreements += value.agreements;
            result.incomplete += value.incomplete;
            result.fenced += value.fenced;
        }
        const exposed = try self.suspects(a);
        defer a.free(exposed);
        result.suspects = exposed.len;
        return result;
    }
};

fn decode(comptime T: type, bytes: []const u8) !T {
    if (bytes.len != @sizeOf(T)) return error.CorruptState;
    return std.mem.bytesToValue(T, bytes);
}

fn free(a: std.mem.Allocator, rows: []const []u8) void {
    for (rows) |row| a.free(row);
    a.free(rows);
}
