const std = @import("std");
const contracts = @import("protean_contracts");
const evaluator = @import("protean_evaluator");
const kosmos = @import("kosmos");
const cert = @import("../certification.zig");
const state = @import("../state.zig");
const storage = @import("../store.zig");
const Namespace = @import("../namespace.zig").Namespace;

pub const Basis = struct {
    revision: u64,
    control: state.Digest,
    control_revision: ?u64,
    blocker: ?state.Blocker = null,
    cancel: bool = false,
    foundation: bool = false,
};

pub const Head = struct {
    revision: u64,
    control: state.Digest,
    control_revision: ?u64,
};

pub const Roots = struct {
    ids: std.AutoHashMapUnmanaged(state.TaskId, void) = .empty,
    known: bool = false,
    changed_at: ?u64 = null,
    reads: if (@import("builtin").is_test) usize else void =
        if (@import("builtin").is_test) 0 else {},

    pub fn load(self: *Roots, store: *storage.Store) !void {
        self.known = false;
        self.ids.clearRetainingCapacity();
        var rows = try store.database.prepare(
            "SELECT id FROM certification WHERE kind=? AND length(id)=16",
            &.{.{ .integer = @backingInt(cert.Kind.request_stage) }},
        );
        defer rows.deinit();
        while (try rows.step() == .row) {
            const id = try rows.bytes(0);
            if (id.len != 16) return error.CorruptState;
            try self.ids.put(store.allocator, id[0..16].*, {});
        }
        self.changed_at = if (store.transaction or store.batch != null)
            store.head.generation
        else
            null;
        self.known = true;
    }

    pub fn contains(self: *Roots, store: *storage.Store, task: state.TaskId) !bool {
        if (!self.known) try self.load(store);
        return self.ids.contains(task);
    }

    pub fn put(self: *Roots, store: *storage.Store, task: state.TaskId) !void {
        if (!self.known) return;
        self.changed_at = store.head.generation;
        try self.ids.put(store.allocator, task, {});
    }

    pub fn remove(self: *Roots, store: *storage.Store, task: state.TaskId) void {
        if (!self.known) return;
        self.changed_at = store.head.generation;
        _ = self.ids.remove(task);
    }
};

pub fn subjectOf(id: []const u8) !cert.Subject {
    return switch (id.len) {
        16 => .{ .task = id[0..16].* },
        48 => .{ .task = id[0..16].*, .work = id[16..48].* },
        else => error.CorruptState,
    };
}

const Address = struct {
    bytes: [48]u8,
    len: usize,

    fn of(subject: cert.Subject) Address {
        return .{
            .bytes = subject.task ++ (subject.work orelse @as(state.Digest, @splat(0))),
            .len = if (subject.work == null) 16 else 48,
        };
    }

    fn slice(self: *const Address) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Outer = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,

    pub fn capture(
        a: std.mem.Allocator,
        driver: *evaluator.Driver,
        subject: cert.Subject,
        value: evaluator.Driver.Publication,
    ) !evaluator.Outcome(?Outer) {
        if (value.trace == null) return .{ .ok = null };
        const checkpoint = value.checkpoint;
        const receipt = switch (try driver.publishCapsule(a, .outer_execution, .{
            .execution = subject.work.?,
            .custody = storage.digest(&subject.task),
            .publication = .{ .digest = storage.digest(checkpoint), .bytes = checkpoint.len },
        })) {
            .ok => |published| published,
            .refused => |why| return .{ .refused = why },
        };
        return .{ .ok = .{ .allocator = a, .bytes = receipt.capsule } };
    }

    pub fn identity(self: ?Outer) ?state.Digest {
        return if (self) |outer| storage.digest(outer.bytes) else null;
    }

    pub fn deinit(self: Outer) void {
        self.allocator.free(self.bytes);
    }
};

pub const Stage = struct {
    task: state.TaskId,
    work: state.Digest,
    revision: u64,
    control: state.Digest,
    control_revision: ?u64,
    image: state.Digest,
    checkpoint: contracts.Bytes(null),
    outcome: contracts.Bytes(null),
    trace: ?kosmos.Instrumentation.Output,
    outer: ?state.Digest,
    guest_work: u64,
    segment: ?evaluator.Driver.Segment,
    pair: cert.Code,
    key: ?cert.Id,
    missing: evaluator.MissingCapture = .evidence_unavailable,
    record: contracts.Bytes(null),

    fn capture(
        subject: cert.Subject,
        basis: Basis,
        image: state.Digest,
        value: evaluator.Driver.Publication,
        outer: ?Outer,
    ) Stage {
        const used = value.certified.?;
        return .{
            .task = subject.task,
            .work = subject.work orelse @splat(0),
            .revision = basis.revision,
            .control = basis.control,
            .control_revision = basis.control_revision,
            .image = image,
            .checkpoint = .{ .bytes = value.checkpoint },
            .outcome = .{ .bytes = value.outcome },
            .trace = value.trace,
            .outer = Outer.identity(outer),
            .guest_work = value.guest_work,
            .segment = value.segment,
            .pair = .of(used.pair),
            .key = if (used.evidence()) |attempt| .of(attempt.key) else null,
            .missing = used.missing,
            .record = .{ .bytes = if (used.evidence()) |attempt| attempt.record else &.{} },
        };
    }

    pub fn stale(self: Stage, control_revision: ?u64) bool {
        return !contracts.eql(self.control_revision, control_revision);
    }

    pub fn matches(
        self: Stage,
        basis: Basis,
        image: state.Digest,
        value: evaluator.Driver.Publication,
        outer: ?Outer,
    ) bool {
        if (self.stale(basis.control_revision)) return false;
        if (self.revision != basis.revision or !contracts.eql(self.control, basis.control) or
            !contracts.eql(self.image, image) or self.guest_work != value.guest_work or
            !contracts.eql(self.segment, value.segment) or !contracts.eql(self.trace, value.trace))
            return false;
        if (!contracts.eql(self.outer, Outer.identity(outer))) return false;
        return std.mem.eql(u8, self.checkpoint.bytes, value.checkpoint) and
            std.mem.eql(u8, self.outcome.bytes, value.outcome);
    }

    fn put(self: Stage, a: std.mem.Allocator, store: *storage.Store, subject: cert.Subject) !void {
        const raw = try contracts.encodeOwned(Stage, a, self);
        defer a.free(raw);
        const id = Address.of(subject);
        try store.putCertification(@backingInt(cert.Kind.request_stage), id.slice(), raw);
    }

    pub fn certified(self: Stage, observed: ?cert.Certified) cert.Certified {
        const pair = self.pair.toPair();
        const executor = if (observed) |fresh|
            if (contracts.eql(fresh.pair, pair)) fresh.executor else null
        else
            null;
        return .{ .pair = pair, .attempt = if (self.key) |key| .{
            .key = key.toKey(),
            .pair = pair,
            .record = @constCast(self.record.bytes),
        } else null, .executor = executor, .missing = self.missing };
    }
};

pub fn load(a: std.mem.Allocator, store: *storage.Store, subject: cert.Subject) !?contracts.Decoded(
    Stage,
) {
    const raw = try bytes(a, store, subject) orelse
        return null;
    defer a.free(raw);
    if (raw.len == 0) return error.PrivateStageUnavailable;
    var decoded = try contracts.decodeOwned(Stage, a, raw);
    errdefer decoded.deinit();
    if (!contracts.eql(decoded.value.task, subject.task) or
        !contracts.eql(decoded.value.work, subject.work orelse @as(state.Digest, @splat(0))))
        return error.CorruptState;
    return decoded;
}

pub fn bytes(a: std.mem.Allocator, store: *storage.Store, subject: cert.Subject) !?[]u8 {
    if (@import("builtin").is_test and subject.work == null) store.root_stages.reads += 1;
    const id = Address.of(subject);
    return store.certification(a, @backingInt(cert.Kind.request_stage), id.slice());
}

pub fn save(
    owner: *cert.Owner,
    subject: cert.Subject,
    basis: Basis,
    source: evaluator.Source,
    value: evaluator.Driver.Publication,
    outer: ?Outer,
) !void {
    const capture = Stage.capture(subject, basis, source.image.digest, value, outer);
    const namespace = owner.namespace;
    try namespace.store.begin();
    defer namespace.store.rollback();
    try owner.adoptHold(subject.task);
    if (value.certified.?.evidence()) |attempt| try owner.bindOrigin(attempt.pair.artifact, source);
    const prior = try stagedKey(owner.allocator, &namespace.store, subject);
    try capture.put(owner.allocator, &namespace.store, subject);
    try retireStaged(owner, subject, prior, capture.key);
    try namespace.commit("certification.request-staged");
}

pub fn discard(namespace: *Namespace, owner: ?*cert.Owner, subject: cert.Subject) !void {
    try namespace.store.begin();
    defer namespace.store.rollback();
    try discardStaged(namespace, owner, subject);
    try namespace.commit("certification.request-stale");
}

pub fn discardStaged(namespace: *Namespace, owner: ?*cert.Owner, subject: cert.Subject) !void {
    std.debug.assert(namespace.store.transaction);
    const prior = try stagedKey(namespace.allocator, &namespace.store, subject);
    try consume(&namespace.store, subject);
    if (owner) |held| {
        try retireStaged(held, subject, prior, null);
        if (subject.work == null) held.clearWaiting(subject.task);
    }
}

pub fn consumeSettled(store: *storage.Store, subject: cert.Subject, key: cert.Id) !void {
    if (subject.work == null and !try store.root_stages.contains(store, subject.task)) return;
    const saved = try stagedKey(store.allocator, store, subject) orelse return;
    if (contracts.eql(saved, key)) try consume(store, subject);
}

fn stagedKey(a: std.mem.Allocator, store: *storage.Store, subject: cert.Subject) !?cert.Id {
    const loaded = load(a, store, subject) catch |err|
        return if (err == error.PrivateStageUnavailable) null else err;
    var held = loaded orelse return null;
    defer held.deinit();
    return held.value.key;
}

fn retireStaged(owner: *cert.Owner, subject: cert.Subject, prior: ?cert.Id, kept: ?cert.Id) !void {
    const held = prior orelse return;
    if (contracts.eql(@as(?cert.Id, held), kept)) return;
    try owner.retireAttempt(subject, held.toKey());
}

pub fn retireStarts(
    owner: *cert.Owner,
    task: state.TaskId,
    at: enum { stop, recovery },
) !void {
    if (!owner.holds(task)) return;
    const store = &owner.namespace.store;
    std.debug.assert(store.transaction == (at == .stop));
    const a = owner.allocator;
    const last = task ++ @as(state.Digest, @splat(255));
    var query = try store.database.prepare(
        "SELECT c.id FROM certification c WHERE c.kind=? AND c.id BETWEEN ? AND ? " ++
            "AND length(c.id)=48 AND length(c.body)>0 AND NOT EXISTS (" ++
            "SELECT 1 FROM records r WHERE r.task=? AND r.id=substr(c.id,17) " ++
            "AND r.kind IN ('workspace_work','controller_residual','controller_succession'))",
        &.{
            .{ .integer = @backingInt(cert.Kind.request_stage) },
            .{ .blob = &task },
            .{ .blob = &last },
            .{ .blob = &task },
        },
    );
    defer query.deinit();
    var starts: std.ArrayList(state.Digest) = .empty;
    defer starts.deinit(a);
    while (try query.step() == .row) {
        const id = try query.bytes(0);
        if (id.len != 48) return error.CorruptState;
        try starts.append(a, id[16..48].*);
    }
    if (starts.items.len == 0) return;
    if (at == .recovery) try store.begin();
    defer if (at == .recovery) store.rollback();
    var retired = false;
    for (starts.items) |work| {
        const subject: cert.Subject = .{ .task = task, .work = work };
        var saved = try load(a, store, subject) orelse return error.CorruptState;
        defer saved.deinit();
        if (saved.value.revision != 0 or saved.value.control_revision != null) continue;
        try consume(store, subject);
        try retireStaged(owner, subject, saved.value.key, null);
        retired = true;
    }
    if (retired and at == .recovery) try owner.namespace.commit("certification.request-stale");
}

pub fn bindInitialCheckpoint(
    a: std.mem.Allocator,
    store: *storage.Store,
    request: state.Digest,
    work: *@import("../workspace_state.zig").Work,
    blocker: state.Blocker,
) !void {
    if (work.outcome_kind != .progressed or work.guest_work != 0 or work.execution_revision != 1)
        return error.InvalidInitialCheckpoint;
    work.blocker = blocker;
    work.schedule = .parked;
    var held = try load(a, store, .{ .task = work.task, .work = work.id }) orelse return;
    defer held.deinit();
    const value = &held.value;
    if (value.revision != 0 or !contracts.eql(value.control, request) or
        value.control_revision != null)
        return error.CorruptState;
    const key = value.key;
    value.revision = work.execution_revision;
    value.control_revision = work.control_revision;
    value.control = evaluator.recordDigest(@import("horos_data").invocation.Control, .none);
    if (value.segment) |*segment| {
        if (!segment.initial or !contracts.eql(segment.control, value.control))
            return error.CorruptState;
        segment.initial = false;
        segment.input = .{ .digest = work.checkpoint.digest, .bytes = work.checkpoint.bytes };
    }
    std.debug.assert(contracts.eql(key, value.key));
    try value.put(a, store, .{ .task = work.task, .work = work.id });
}

pub fn consume(store: *storage.Store, subject: cert.Subject) !void {
    const id = Address.of(subject);
    try store.deleteCertification(@backingInt(cert.Kind.request_stage), id.slice());
}

fn parkedRoot(a: std.mem.Allocator, store: *storage.Store, task: state.TaskId) !bool {
    var root = try store.decodedTask(a, task);
    defer root.deinit();
    if (root.value.schedule != .parked or root.value.blocker != .denied) return false;
    var query = try store.database.prepare(
        "SELECT o.body FROM events e JOIN objects o ON e.body=o.digest " ++
            "WHERE e.task=? ORDER BY e.seq DESC",
        &.{.{ .blob = &task }},
    );
    defer query.deinit();
    const ChildBlock = @import("turn_verdict.zig").ChildBlock;
    var child: ?ChildBlock = null;
    while (try query.step() == .row) {
        var row = try contracts.decodeBorrowed(state.Event, a, try query.bytes(0));
        defer row.deinit();
        const event = &row.value;
        if (event.root_publication != null or event.kind == .resumed) return false;
        if (event.kind == .blocked) switch (try event.block(a)) {
            .root => return rootHeld(event.data.bytes),
            .refusal => {
                const detail = storage.digest(event.data.bytes);
                if (!ChildBlock.matches(child, event.revision, detail)) return false;
            },
            .cleanup => |id| {
                const body = try store.recordBytes(a, "controller_residual", id, task) orelse
                    return false;
                a.free(body);
            },
        };
        child = try ChildBlock.read(a, store, event.*);
    }
    return false;
}

pub fn rootHoldReason(blocker: state.Blocker) []const u8 {
    return switch (blocker) {
        .certification_mismatch => "CertificationMismatch",
        .certification_suspect => "CertificationSuspect",
        else => "CertificationIncomplete",
    };
}

fn rootHeld(detail: []const u8) bool {
    const holds = [_]state.Blocker{
        .certification_incomplete, .certification_mismatch, .certification_suspect,
    };
    inline for (holds) |blocker| {
        const expected = "{\"reason\":\"" ++ comptime rootHoldReason(blocker) ++ "\"}";
        if (std.mem.eql(u8, detail, expected)) return true;
    }
    return false;
}

fn parkedBoot(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
    id: state.Digest,
) !bool {
    var root = try store.decodedTask(a, task);
    defer root.deinit();
    return root.value.schedule == .parked and state.Blocker.certification(root.value.blocker) and
        contracts.eql(root.value.controller_succession, @as(?state.Digest, id));
}

pub fn currentRevision(
    a: std.mem.Allocator,
    store: *storage.Store,
    subject: cert.Subject,
    revision: u64,
) !?u64 {
    var parent = try store.decodedTask(a, subject.task);
    defer parent.deinit();
    const root = parent.value;
    if (subject.work) |work| {
        inline for (.{ "workspace_work", "controller_residual" }) |kind| {
            if (try store.recordBytes(a, kind, work, subject.task)) |raw| {
                defer a.free(raw);
                var row = try contracts.decodeBorrowed(storage.Record(kind), a, raw);
                defer row.deinit();
                return if (row.value.execution_revision == revision) root.revision else null;
            }
        }
        if (!contracts.eql(root.controller_succession, subject.work))
            return if (revision == 0) root.revision else null;
    }
    return if (root.execution_revision == revision) root.revision else null;
}

fn parked(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
    id: state.Digest,
    comptime name: []const u8,
) !bool {
    const raw = try store.recordBytes(a, name, id, task) orelse return false;
    defer a.free(raw);
    var decoded = try contracts.decodeOwned(storage.Record(name), a, raw);
    defer decoded.deinit();
    return decoded.value.schedule == .parked and state.Blocker.certification(decoded.value.blocker);
}

pub fn subjectHeld(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
    work: ?state.Digest,
) !bool {
    const id = work orelse return parkedRoot(a, store, task);
    return try parked(a, store, task, id, "workspace_work") or
        try parked(a, store, task, id, "controller_residual") or
        try parkedBoot(a, store, task, id);
}

pub fn parkedStages(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
) ![]state.ArchiveStage {
    var stages: std.ArrayList(state.ArchiveStage) = .empty;
    errdefer stages.deinit(a);
    var query = try store.database.prepare(
        "SELECT id FROM certification WHERE kind=? AND substr(id,1,16)=? ORDER BY id",
        &.{ .{ .integer = @backingInt(cert.Kind.request_stage) }, .{ .blob = &task } },
    );
    defer query.deinit();
    while (try query.step() == .row) {
        const id = try query.bytes(0);
        const work: ?state.Digest = switch (id.len) {
            16 => null,
            48 => id[16..48].*,
            else => return error.CorruptState,
        };
        if (!try subjectHeld(a, store, task, work)) return error.UnsettledOccurrence;
        try stages.append(a, .{ .work = work });
    }
    return stages.toOwnedSlice(a);
}

pub fn requireParked(a: std.mem.Allocator, store: *storage.Store, task: state.TaskId) !void {
    a.free(try parkedStages(a, store, task));
}

pub fn importParked(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
    stages: []const state.ArchiveStage,
) !void {
    for (stages, 0..) |carried, index| {
        for (stages[0..index]) |prior|
            if (contracts.eql(prior.work, carried.work)) return error.InvalidArchive;
        if (!try subjectHeld(a, store, task, carried.work)) return error.InvalidArchive;
        const id = Address.of(.{ .task = task, .work = carried.work });
        try store.putCertification(@backingInt(cert.Kind.request_stage), id.slice(), &.{});
    }
}
