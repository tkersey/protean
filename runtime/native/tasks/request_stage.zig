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
    cancelling_reply_quantum: ?u64 = null,

    pub fn forWork(
        work: @import("../workspace_state.zig").Work,
        control: @import("horos_data").invocation.Control,
    ) Basis {
        const cancelling = work.cancellation != null and !work.cancellation_applied;
        const fresh = @import("../root_turns.zig").cancellingReplyQuantum(control, cancelling);
        return .{
            .revision = work.execution_revision,
            .control = evaluator.recordDigest(@import("horos_data").invocation.Control, control),
            .control_revision = work.control_revision,
            .blocker = work.blocker,
            .cancel = control == .cancel or work.cancellation_applied,
            .cancelling_reply_quantum = if (fresh != null and work.outer_operation != null)
                work.outer_operation.?.guest_quantum
            else
                fresh,
        };
    }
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
            "SELECT id FROM certification WHERE kind=?",
            &.{.{ .integer = @backingInt(cert.Kind.request_stage) }},
        );
        defer rows.deinit();
        while (try rows.step() == .row) {
            const publisher = try publisherOf(try rows.bytes(0));
            if (publisher.child == null) try self.ids.put(store.allocator, publisher.task, {});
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

const stage_kind = @backingInt(cert.Kind.request_stage);
const outer_kind = @backingInt(cert.Kind.request_outer);
pub const Role = @FieldType(state.ArchivePublisher, "role");

pub const Publisher = struct {
    task: state.TaskId,
    child: ?state.ArchivePublisher = null,

    pub fn of(execution: cert.Subject, role: Role) Publisher {
        const work = execution.work orelse {
            std.debug.assert(role == .work);
            return .{ .task = execution.task };
        };
        return .{ .task = execution.task, .child = .{ .work = work, .role = role } };
    }

    pub fn subject(self: Publisher) cert.Subject {
        return .{ .task = self.task, .work = if (self.child) |child| child.work else null };
    }

    pub fn roleOf(self: Publisher) Role {
        return if (self.child) |child| child.role else .work;
    }
};

pub const Address = struct {
    bytes: [49]u8,
    len: usize,

    pub fn of(publisher: Publisher) Address {
        const subject = publisher.subject();
        const work = subject.work orelse @as(state.Digest, @splat(0));
        const tag: u8 = switch (publisher.roleOf()) {
            .work => 1,
            .boot => 2,
            .residual => 3,
        };
        return .{
            .bytes = subject.task ++ work ++ [1]u8{tag},
            .len = if (subject.work == null) 16 else 49,
        };
    }

    pub fn slice(self: *const Address) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub fn publisherOf(id: []const u8) !Publisher {
    if (id.len == 16) return .{ .task = id[0..16].* };
    if (id.len != 49) return error.CorruptState;
    return .{
        .task = id[0..16].*,
        .child = .{
            .work = id[16..48].*,
            .role = switch (id[48]) {
                1 => .work,
                2 => .boot,
                3 => .residual,
                else => return error.CorruptState,
            },
        },
    };
}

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

    fn sameCut(
        self: Outer,
        trace: kosmos.Instrumentation.Output,
        current: Outer,
        observed: kosmos.Instrumentation.Output,
    ) !bool {
        var expected = observed;
        expected.guest_revision = trace.guest_revision;
        if (!contracts.eql(trace, expected)) return false;
        const read = @import("types.zig").readCapsule;
        var saved = try read(self.allocator, self.bytes);
        defer saved.deinit();
        var fresh = try read(self.allocator, current.bytes);
        defer fresh.deinit();
        const original = saved.value.record;
        const replay = &fresh.value.record;
        if (original.guest_revision != trace.guest_revision or
            replay.guest_revision != observed.guest_revision) return false;
        replay.guest_revision = original.guest_revision;
        replay.outer_revision = original.outer_revision;
        return contracts.eql(saved.value, fresh.value);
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
            .key = if (used.evidence()) |attempt| attempt.key else null,
            .missing = used.missing,
            .record = .{ .bytes = if (used.evidence()) |attempt| attempt.record else &.{} },
        };
    }

    pub fn initial(self: *const Stage) bool {
        return self.revision == 0 and self.control_revision == null;
    }

    pub fn stale(self: Stage, control_revision: ?u64) bool {
        return !contracts.eql(self.control_revision, control_revision);
    }

    pub fn workQuantum(
        self: *const Stage,
        work: *const @import("../workspace_state.zig").Work,
        control: state.Digest,
    ) ?u64 {
        if (self.stale(work.control_revision) or self.revision != work.execution_revision or
            !contracts.eql(self.control, control)) return null;
        const segment = self.segment orelse return null;
        if (segment.initial or !contracts.eql(segment.control, self.control) or
            !contracts.eql(segment.input.digest, work.checkpoint.digest) or
            segment.input.bytes != work.checkpoint.bytes) return null;
        return segment.quantum;
    }

    pub fn superseded(self: *const Stage, publisher: Publisher, basis: Basis) bool {
        if (self.stale(basis.control_revision)) return true;
        if (publisher.child == null or publisher.roleOf() != .work)
            return state.Blocker.certification(basis.blocker);
        if (!contracts.eql(self.control, basis.control)) return true;
        if (basis.cancelling_reply_quantum) |quantum| {
            const segment = self.segment orelse return true;
            return segment.quantum != quantum;
        }
        return false;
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

    pub fn recover(
        self: Stage,
        store: *storage.Store,
        publisher: Publisher,
        basis: Basis,
        image: state.Digest,
        value: *evaluator.Driver.Publication,
        outer: *?Outer,
    ) !bool {
        if (self.matches(basis, image, value.*, outer.*)) return true;
        const current = outer.* orelse return false;
        const observed = value.trace orelse return false;
        const trace = self.trace orelse return false;
        const a = current.allocator;
        const id = Address.of(publisher);
        const saved: Outer = .{
            .allocator = a,
            .bytes = try store.certification(a, outer_kind, id.slice()) orelse return false,
        };
        var adopted = false;
        defer if (!adopted) saved.deinit();
        var candidate = value.*;
        candidate.trace = trace;
        if (!self.matches(basis, image, candidate, saved)) return false;
        if (!try saved.sameCut(trace, current, observed)) return false;
        current.deinit();
        outer.* = saved;
        value.trace = trace;
        adopted = true;
        return true;
    }

    fn put(self: Stage, a: std.mem.Allocator, store: *storage.Store, publisher: Publisher) !void {
        self.putSized(a, store, publisher) catch |err| switch (err) {
            error.RowTooLarge => return error.Capacity,
            else => return err,
        };
    }

    fn putSized(
        self: Stage,
        a: std.mem.Allocator,
        store: *storage.Store,
        publisher: Publisher,
    ) !void {
        const raw = try contracts.encodeOwned(Stage, a, self);
        defer a.free(raw);
        const id = Address.of(publisher);
        try store.putSizedCertification(stage_kind, id.slice(), raw);
    }

    pub fn certified(self: Stage, observed: ?cert.Certified) cert.Certified {
        const pair = self.pair.toPair();
        const executor = if (observed) |fresh|
            if (contracts.eql(fresh.pair, pair)) fresh.executor else null
        else
            null;
        return .{ .pair = pair, .attempt = if (self.key) |key| .{
            .key = key,
            .pair = pair,
            .record = @constCast(self.record.bytes),
        } else null, .executor = executor, .missing = self.missing };
    }
};

pub fn load(a: std.mem.Allocator, store: *storage.Store, subject: cert.Subject) !?contracts.Decoded(
    Stage,
) {
    return loadFor(a, store, .of(subject, .work));
}

pub fn loadFor(
    a: std.mem.Allocator,
    store: *storage.Store,
    publisher: Publisher,
) !?contracts.Decoded(Stage) {
    const raw = try bytesFor(a, store, publisher) orelse return null;
    defer a.free(raw);
    if (isMarker(raw)) return error.PrivateStageUnavailable;
    var decoded = try contracts.decodeOwned(Stage, a, raw);
    errdefer decoded.deinit();
    try checkSubject(&decoded.value, publisher);
    return decoded;
}

fn checkSubject(value: *const Stage, publisher: Publisher) !void {
    const subject = publisher.subject();
    if (!contracts.eql(value.task, subject.task) or
        !contracts.eql(value.work, subject.work orelse @as(state.Digest, @splat(0))))
        return error.CorruptState;
}

const marker_bytes_max = @sizeOf(cert.Id) + 1;

pub fn isMarker(raw: []const u8) bool {
    return raw.len == 0 or raw.len == 1 or raw.len == @sizeOf(cert.Id) or
        raw.len == marker_bytes_max;
}

fn decidedTag(blocker: state.Blocker) ?u8 {
    return switch (blocker) {
        .certification_incomplete => 1,
        .certification_mismatch => 2,
        .certification_suspect => 3,
        else => null,
    };
}

fn decidedFromTag(tag: u8) !state.Blocker {
    return switch (tag) {
        1 => .certification_incomplete,
        2 => .certification_mismatch,
        3 => .certification_suspect,
        else => error.CorruptState,
    };
}

pub fn markerBlockerOf(raw: []const u8) !?state.Blocker {
    if (raw.len == 1) return try decidedFromTag(raw[0]);
    if (raw.len == @sizeOf(cert.Id) + 1) return try decidedFromTag(raw[@sizeOf(cert.Id)]);
    return null;
}

pub fn markerBlocker(
    a: std.mem.Allocator,
    store: *storage.Store,
    publisher: Publisher,
) !?state.Blocker {
    const raw = try bytesFor(a, store, publisher) orelse return null;
    defer a.free(raw);
    return markerBlockerOf(raw);
}

fn rowKey(a: std.mem.Allocator, publisher: Publisher, raw: []const u8) !?cert.Id {
    if (raw.len == 0) return null;
    if (raw.len == 1) {
        _ = try decidedFromTag(raw[0]);
        return null;
    }
    if (raw.len == @sizeOf(cert.Id) or raw.len == @sizeOf(cert.Id) + 1) {
        if (raw.len == @sizeOf(cert.Id) + 1) _ = try decidedFromTag(raw[@sizeOf(cert.Id)]);
        const key = std.mem.bytesToValue(cert.Id, raw[0..@sizeOf(cert.Id)]);
        if (key.issuer == 0 or key.empty()) return error.CorruptState;
        return key;
    }
    var decoded = try contracts.decodeBorrowed(Stage, a, raw);
    defer decoded.deinit();
    try checkSubject(&decoded.value, publisher);
    return decoded.value.key;
}

pub fn bytes(a: std.mem.Allocator, store: *storage.Store, subject: cert.Subject) !?[]u8 {
    return bytesFor(a, store, .of(subject, .work));
}

pub fn bytesFor(a: std.mem.Allocator, store: *storage.Store, publisher: Publisher) !?[]u8 {
    if (@import("builtin").is_test and publisher.child == null) store.root_stages.reads += 1;
    const id = Address.of(publisher);
    return store.certification(a, stage_kind, id.slice());
}

pub fn present(store: *storage.Store, publisher: Publisher) !bool {
    const raw = try bytesFor(store.allocator, store, publisher) orelse return false;
    store.allocator.free(raw);
    return true;
}

pub fn save(
    owner: *cert.Owner,
    subject: cert.Subject,
    basis: Basis,
    source: evaluator.Source,
    value: evaluator.Driver.Publication,
    outer: ?Outer,
) !void {
    try saveFor(owner, .of(subject, .work), basis, source, value, outer);
}

pub fn saveFor(
    owner: *cert.Owner,
    publisher: Publisher,
    basis: Basis,
    source: evaluator.Source,
    value: evaluator.Driver.Publication,
    outer: ?Outer,
) !void {
    const subject = publisher.subject();
    const capture = Stage.capture(subject, basis, source.image.digest, value, outer);
    const namespace = owner.namespace;
    try namespace.store.begin();
    defer namespace.store.rollback();
    try owner.adoptHold(subject.task);
    if (value.certified.?.evidence()) |attempt| try owner.bindOrigin(attempt.pair.artifact, source);
    const prior = try stagedKey(owner.allocator, &namespace.store, publisher);
    try capture.putSized(owner.allocator, &namespace.store, publisher);
    try replaceOuter(&namespace.store, publisher, outer);
    try retireStaged(owner, subject, prior, capture.key);
    try namespace.commit("certification.request-staged");
}

pub fn discard(namespace: *Namespace, owner: ?*cert.Owner, subject: cert.Subject) !void {
    try discardFor(namespace, owner, .of(subject, .work));
}

pub fn discardFor(namespace: *Namespace, owner: ?*cert.Owner, publisher: Publisher) !void {
    try namespace.store.begin();
    defer namespace.store.rollback();
    try discardStaged(namespace, owner, publisher);
    try namespace.commit("certification.request-stale");
}

pub fn discardStaged(namespace: *Namespace, owner: ?*cert.Owner, publisher: Publisher) !void {
    std.debug.assert(namespace.store.transaction);
    const prior = try stagedKey(namespace.allocator, &namespace.store, publisher);
    try consumeFor(&namespace.store, publisher);
    if (owner) |held| try retireStaged(held, publisher.subject(), prior, null);
}

fn detachedMarker(raw: []const u8) []const u8 {
    const key_len = @sizeOf(cert.Id);
    return if (raw.len == key_len + 1) raw[key_len .. key_len + 1] else &.{};
}

fn detachMarker(
    namespace: *Namespace,
    owner: ?*cert.Owner,
    publisher: Publisher,
    raw: []const u8,
) !void {
    const a = namespace.allocator;
    const store = &namespace.store;
    if (try rowKey(a, publisher, raw)) |key| {
        const id = Address.of(publisher);
        try store.putCertification(stage_kind, id.slice(), detachedMarker(raw));
        if (owner) |held| try retireStaged(held, publisher.subject(), key, null);
    } else if (owner) |held| try held.pruneSelection(publisher.task);
}

pub fn supersedeStaged(namespace: *Namespace, owner: ?*cert.Owner, publisher: Publisher) !void {
    const raw = try bytesFor(namespace.allocator, &namespace.store, publisher) orelse return;
    defer namespace.allocator.free(raw);
    if (isMarker(raw)) return detachMarker(namespace, owner, publisher, raw);
    try discardStaged(namespace, owner, publisher);
}

pub fn abandonStaged(
    namespace: *Namespace,
    owner: ?*cert.Owner,
    publisher: Publisher,
    had_refusal: bool,
) !void {
    const a = namespace.allocator;
    const raw = try bytesFor(a, &namespace.store, publisher) orelse return;
    defer a.free(raw);
    if (!isMarker(raw)) return discardStaged(namespace, owner, publisher);
    if (!had_refusal or (try markerBlockerOf(raw)) != null)
        return detachMarker(namespace, owner, publisher, raw);
    return discardStaged(namespace, owner, publisher);
}

pub fn supersedeHeld(
    namespace: *Namespace,
    owner: ?*cert.Owner,
    publisher: Publisher,
    blocker: ?state.Blocker,
) !void {
    if (!state.Blocker.certification(blocker))
        return supersedeStaged(namespace, owner, publisher);
    const store = &namespace.store;
    const a = namespace.allocator;
    const raw = try bytesFor(a, store, publisher) orelse return;
    defer a.free(raw);
    if (isMarker(raw)) return detachMarker(namespace, owner, publisher, raw);
    var saved = try contracts.decodeOwned(Stage, a, raw);
    defer saved.deinit();
    try checkSubject(&saved.value, publisher);
    const prior = saved.value.key;
    if (saved.value.control_revision != null) {
        saved.value.control_revision = null;
        try saved.value.put(a, store, publisher);
    }
    if (owner) |held| try retireStaged(held, publisher.subject(), prior, null);
}

pub fn supersedeWork(
    namespace: *Namespace,
    owner: ?*cert.Owner,
    work: @import("../workspace_state.zig").Work,
) !void {
    const subject: cert.Subject = .{ .task = work.task, .work = work.id };
    const publisher: Publisher = .of(subject, .work);
    if (work.terminal()) return discardStaged(namespace, owner, publisher);
    return supersedeHeld(namespace, owner, publisher, work.blocker);
}

pub fn retainWork(
    namespace: *Namespace,
    owner: ?*cert.Owner,
    work: *const @import("../workspace_state.zig").Work,
    advanced: bool,
) !void {
    if (!namespace.hasHold(work.task)) return;
    if (!advanced and state.Blocker.certification(work.blocker)) return;
    const publisher: Publisher = .of(.{ .task = work.task, .work = work.id }, .work);
    const a = namespace.allocator;
    const raw = try bytesFor(a, &namespace.store, publisher) orelse return;
    defer a.free(raw);
    if (isMarker(raw)) {
        if (advanced) try detachMarker(namespace, owner, publisher, raw);
        return;
    }
    const operation = work.outer_operation orelse
        if (work.guard) |guard| guard.reference_operation else null;
    if (operation) |pending| {
        var saved = try contracts.decodeBorrowed(Stage, a, raw);
        defer saved.deinit();
        try checkSubject(&saved.value, publisher);
        if (saved.value.workQuantum(work, pending.control.digest) == pending.guest_quantum) return;
    }
    try supersedeWork(namespace, owner, work.*);
}

pub fn supersedeStale(
    namespace: *Namespace,
    owner: ?*cert.Owner,
    publisher: Publisher,
    control_revision: u64,
    execution: ?Basis,
) !void {
    const a = namespace.allocator;
    const raw = try bytesFor(a, &namespace.store, publisher) orelse return;
    defer a.free(raw);
    if (isMarker(raw)) return detachMarker(namespace, owner, publisher, raw);
    var saved = try contracts.decodeBorrowed(Stage, a, raw);
    defer saved.deinit();
    try checkSubject(&saved.value, publisher);
    if (saved.value.stale(control_revision) or
        (execution != null and saved.value.superseded(publisher, execution.?)))
        try discardStaged(namespace, owner, publisher);
}

pub fn reconcileTask(
    namespace: *Namespace,
    owner: ?*cert.Owner,
    task: state.Task,
) !void {
    std.debug.assert(namespace.store.transaction);
    try reconcileRootStage(namespace, owner, task);
    try reconcileBootStages(namespace, owner, task);
}

fn reconcileRootStage(
    namespace: *Namespace,
    owner: ?*cert.Owner,
    task: state.Task,
) !void {
    const store = &namespace.store;
    if (!try store.root_stages.contains(store, task.id)) return;
    const a = namespace.allocator;
    if (try parkedRoot(a, store, task.id)) return;
    const publisher: Publisher = .{ .task = task.id };
    const raw = try bytesFor(a, store, publisher) orelse return;
    defer a.free(raw);
    if (isMarker(raw)) {
        if (task.terminal()) return discardStaged(namespace, owner, publisher);
        return detachMarker(namespace, owner, publisher, raw);
    }
    var saved = try contracts.decodeBorrowed(Stage, a, raw);
    defer saved.deinit();
    try checkSubject(&saved.value, publisher);
    if (task.terminal() or saved.value.stale(task.revision) or
        saved.value.revision != task.execution_revision)
        try discardStaged(namespace, owner, publisher);
}

pub fn bootMatches(task: state.Task, row: state.ControllerSuccession) bool {
    return !task.terminal() and task.cancellation == null and
        contracts.eql(task.controller_succession, @as(?state.Digest, row.id)) and
        row.phase == .preparing and
        row.next_message == task.next_message and
        contracts.eql(@as(?state.Digest, row.predecessor), task.controller) and
        contracts.eql(@as(?state.Digest, row.handoff), task.current_occurrence) and
        contracts.eql(row.checkpoint, task.checkpoint) and
        contracts.eql(row.policy, task.profile);
}

pub fn bootCurrent(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.Task,
    id: state.Digest,
) !bool {
    if (task.terminal() or task.cancellation != null or
        !contracts.eql(task.controller_succession, @as(?state.Digest, id))) return false;
    const raw = try store.recordBytes(a, "controller_succession", id, task.id) orelse return false;
    defer a.free(raw);
    var decoded = try contracts.decodeOwned(state.ControllerSuccession, a, raw);
    defer decoded.deinit();
    return bootMatches(task, decoded.value);
}

fn reconcileBootStages(
    namespace: *Namespace,
    owner: ?*cert.Owner,
    task: state.Task,
) !void {
    const store = &namespace.store;
    const a = namespace.allocator;
    const last = task.id ++ @as([33]u8, @splat(255));
    var query = try store.database.prepare(
        "SELECT id FROM certification WHERE kind=? AND id BETWEEN ? AND ? AND length(id)=49",
        &.{ .{ .integer = stage_kind }, .{ .blob = &task.id }, .{ .blob = &last } },
    );
    defer query.deinit();
    var boots: std.ArrayList(state.Digest) = .empty;
    defer boots.deinit(a);
    while (try query.step() == .row) {
        const publisher = try publisherOf(try query.bytes(0));
        if (publisher.roleOf() == .boot) try boots.append(a, publisher.child.?.work);
    }
    for (boots.items) |boot_id| {
        if (try parkedBootBlocker(a, store, task.id, boot_id) != null) continue;
        const publisher: Publisher = .{
            .task = task.id,
            .child = .{ .work = boot_id, .role = .boot },
        };
        const raw = try bytesFor(a, store, publisher) orelse continue;
        defer a.free(raw);
        if (task.blocker == .incompatible_profile) {
            if (isMarker(raw)) try detachMarker(namespace, owner, publisher, raw);
            continue;
        }
        const active = try bootCurrent(a, store, task, boot_id);
        if (isMarker(raw)) {
            if (!active)
                try discardStaged(namespace, owner, publisher)
            else
                try detachMarker(namespace, owner, publisher, raw);
            continue;
        }
        var saved = try contracts.decodeBorrowed(Stage, a, raw);
        defer saved.deinit();
        try checkSubject(&saved.value, publisher);
        if (!active or saved.value.stale(task.revision) or
            saved.value.revision != task.execution_revision)
            try discardStaged(namespace, owner, publisher);
    }
}

pub fn consumeSettled(store: *storage.Store, publisher: Publisher, key: cert.Id) !void {
    try settleKey(store, publisher, key, .release);
}

pub const LocalStage = enum { release, hold };

pub fn settleKey(
    store: *storage.Store,
    publisher: Publisher,
    key: cert.Id,
    local: LocalStage,
) !void {
    if (publisher.child == null and !try store.root_stages.contains(store, publisher.task)) return;
    const a = store.allocator;
    const raw = try bytesFor(a, store, publisher) orelse return;
    defer a.free(raw);
    if (isMarker(raw)) {
        const saved = try rowKey(a, publisher, raw) orelse return;
        if (!contracts.eql(saved, key)) return;
        const id = Address.of(publisher);
        return store.putCertification(stage_kind, id.slice(), detachedMarker(raw));
    }
    var saved = try contracts.decodeBorrowed(Stage, a, raw);
    defer saved.deinit();
    try checkSubject(&saved.value, publisher);
    if (!contracts.eql(saved.value.key, @as(?cert.Id, key))) return;
    if (local == .release) return consumeFor(store, publisher);
    saved.value.key = null;
    try saved.value.put(a, store, publisher);
}

pub fn stagedKey(a: std.mem.Allocator, store: *storage.Store, publisher: Publisher) !?cert.Id {
    const raw = try bytesFor(a, store, publisher) orelse return null;
    defer a.free(raw);
    return rowKey(a, publisher, raw);
}

fn retireStaged(owner: *cert.Owner, subject: cert.Subject, prior: ?cert.Id, kept: ?cert.Id) !void {
    const held = prior orelse return;
    if (contracts.eql(@as(?cert.Id, held), kept)) return;
    try owner.retireAttempt(subject, held);
}

fn closedWork(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
    id: state.Digest,
) !bool {
    const raw = try store.recordBytes(a, "workspace_work", id, task) orelse return false;
    defer a.free(raw);
    var row = try contracts.decodeBorrowed(storage.Record("workspace_work"), a, raw);
    defer row.deinit();
    return row.value.cancellation == null and !state.Blocker.certification(row.value.blocker);
}

pub fn retireStopped(
    owner: *cert.Owner,
    task: state.TaskId,
    at: enum { stop, terminal, recovery },
) !void {
    if (!owner.holds(task)) return;
    const store = &owner.namespace.store;
    std.debug.assert(store.transaction == (at != .recovery));
    const a = owner.allocator;
    const last = task ++ @as([33]u8, @splat(255));
    var query = try store.database.prepare(
        "SELECT c.id FROM certification c WHERE c.kind=? AND c.id BETWEEN ? AND ? " ++
            "AND length(c.id)=49 AND length(c.body)>? AND (? OR NOT EXISTS (" ++
            "SELECT 1 FROM records r WHERE r.task=? AND r.id=substr(c.id,17,32) " ++
            "AND r.kind='workspace_work'))",
        &.{
            .{ .integer = @backingInt(cert.Kind.request_stage) },
            .{ .blob = &task },
            .{ .blob = &last },
            .{ .integer = marker_bytes_max },
            .{ .integer = @intFromBool(at == .terminal) },
            .{ .blob = &task },
        },
    );
    defer query.deinit();
    var starts: std.ArrayList(state.Digest) = .empty;
    defer starts.deinit(a);
    while (try query.step() == .row) {
        const publisher = try publisherOf(try query.bytes(0));
        if (publisher.roleOf() == .work) try starts.append(a, publisher.child.?.work);
    }
    if (starts.items.len == 0) return;
    if (at == .recovery) try store.begin();
    defer if (at == .recovery) store.rollback();
    var retired = false;
    for (starts.items) |work| {
        const subject: cert.Subject = .{ .task = task, .work = work };
        var saved = try load(a, store, subject) orelse return error.CorruptState;
        defer saved.deinit();
        if (!saved.value.initial() and
            (at != .terminal or !try closedWork(a, store, task, work))) continue;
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
    const publisher = Publisher.of(.{ .task = work.task, .work = work.id }, .work);
    const initial = try bytesFor(a, store, publisher) orelse return;
    defer a.free(initial);
    if (isMarker(initial)) return error.PrivateStageUnavailable;
    var held = try contracts.decodeBorrowed(Stage, a, initial);
    defer held.deinit();
    const value = &held.value;
    try checkSubject(value, publisher);
    if (!value.initial() or !contracts.eql(value.control, request))
        return error.CorruptState;
    const key = value.key;
    value.revision = work.execution_revision;
    if (!state.Blocker.certificationDecided(blocker))
        value.control_revision = work.control_revision;
    value.control = evaluator.recordDigest(@import("horos_data").invocation.Control, .none);
    if (value.segment) |*segment| {
        if (!segment.initial or !contracts.eql(segment.control, value.control))
            return error.CorruptState;
        segment.initial = false;
        segment.input = .{ .digest = work.checkpoint.digest, .bytes = work.checkpoint.bytes };
    }
    std.debug.assert(contracts.eql(key, value.key));
    const checkpoint = try contracts.encodeOwned(Stage, a, value.*);
    defer a.free(checkpoint);
    if (blocker == .certification_deferred) if (key) |attempt| {
        try store.writing();
        try store.request_holds.bindInitial(
            store.allocator,
            publisher,
            attempt,
            initial,
            checkpoint,
        );
    };
    const id = Address.of(publisher);
    try store.putCertification(stage_kind, id.slice(), checkpoint);
}

pub fn consume(store: *storage.Store, subject: cert.Subject) !void {
    try consumeFor(store, .of(subject, .work));
}

pub fn consumeFor(store: *storage.Store, publisher: Publisher) !void {
    const id = Address.of(publisher);
    try store.deleteCertification(stage_kind, id.slice());
    try replaceOuter(store, publisher, null);
}

fn replaceOuter(store: *storage.Store, publisher: Publisher, outer: ?Outer) !void {
    if (publisher.child == null) {
        std.debug.assert(outer == null);
        return;
    }
    const id = Address.of(publisher);
    if (outer) |held|
        try store.putSizedCertification(outer_kind, id.slice(), held.bytes)
    else
        try store.deleteCertification(outer_kind, id.slice());
}

fn parkedRootBlocker(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
) !?state.Blocker {
    var root = try store.decodedTask(a, task);
    defer root.deinit();
    if (root.value.schedule != .parked or root.value.blocker != .denied) return null;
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
        if (event.root_publication != null or event.kind == .resumed) return null;
        if (event.kind == .blocked) switch (try event.block(a)) {
            .root => return rootHoldBlocker(event.data.bytes),
            .refusal => {
                const detail = storage.digest(event.data.bytes);
                if (!ChildBlock.matches(child, event.revision, detail)) return null;
            },
            .cleanup => |cleanup| {
                const id = cleanup.residual;
                const body = try store.recordBytes(a, "controller_residual", id, task) orelse
                    return null;
                a.free(body);
            },
        };
        child = try ChildBlock.read(a, store, event.*);
    }
    return null;
}

fn parkedRoot(a: std.mem.Allocator, store: *storage.Store, task: state.TaskId) !bool {
    return (try parkedRootBlocker(a, store, task)) != null;
}

pub fn rootHoldReason(blocker: state.Blocker) []const u8 {
    return switch (blocker) {
        .certification_mismatch => "CertificationMismatch",
        .certification_suspect => "CertificationSuspect",
        else => "CertificationIncomplete",
    };
}

fn rootHoldBlocker(detail: []const u8) ?state.Blocker {
    const holds = [_]state.Blocker{
        .certification_incomplete, .certification_mismatch, .certification_suspect,
    };
    inline for (holds) |blocker| {
        const expected = "{\"reason\":\"" ++ comptime rootHoldReason(blocker) ++ "\"}";
        if (std.mem.eql(u8, detail, expected)) return blocker;
    }
    return null;
}

fn parkedBootBlocker(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
    id: state.Digest,
) !?state.Blocker {
    var root = try store.decodedTask(a, task);
    defer root.deinit();
    if (root.value.schedule != .parked or !state.Blocker.certification(root.value.blocker) or
        !try bootCurrent(a, store, root.value, id)) return null;
    return root.value.blocker;
}

pub fn currentRevision(
    a: std.mem.Allocator,
    store: *storage.Store,
    publisher: Publisher,
    revision: u64,
) !?u64 {
    var parent = try store.decodedTask(a, publisher.task);
    defer parent.deinit();
    const root = parent.value;
    if (publisher.child) |child| switch (child.role) {
        .boot => if (!contracts.eql(root.controller_succession, @as(?state.Digest, child.work)))
            return null,
        inline .work, .residual => |role| {
            const kind = if (role == .work) "workspace_work" else "controller_residual";
            const raw = try store.recordBytes(a, kind, child.work, publisher.task) orelse
                return if (role == .work and revision == 0) root.revision else null;
            defer a.free(raw);
            var row = try contracts.decodeBorrowed(storage.Record(kind), a, raw);
            defer row.deinit();
            return if (row.value.execution_revision == revision) root.revision else null;
        },
    };
    return if (root.execution_revision == revision) root.revision else null;
}

const HeldPublisher = struct {
    blocker: state.Blocker,
    execution_revision: u64,
    control_revision: ?u64,
};

fn parkedChild(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
    id: state.Digest,
    comptime name: []const u8,
) !?HeldPublisher {
    const raw = try store.recordBytes(a, name, id, task) orelse return null;
    defer a.free(raw);
    var decoded = try contracts.decodeOwned(storage.Record(name), a, raw);
    defer decoded.deinit();
    if (decoded.value.schedule != .parked or
        !state.Blocker.certification(decoded.value.blocker)) return null;
    return .{
        .blocker = decoded.value.blocker.?,
        .execution_revision = decoded.value.execution_revision,
        .control_revision = decoded.value.control_revision,
    };
}

fn publisherHeld(
    a: std.mem.Allocator,
    store: *storage.Store,
    publisher: Publisher,
) !?HeldPublisher {
    const task = publisher.task;
    const child = publisher.child orelse {
        const blocker = try parkedRootBlocker(a, store, task) orelse return null;
        var root = try store.decodedTask(a, task);
        defer root.deinit();
        return .{
            .blocker = blocker,
            .execution_revision = root.value.execution_revision,
            .control_revision = root.value.revision,
        };
    };
    return switch (child.role) {
        .work => parkedChild(a, store, task, child.work, "workspace_work"),
        .residual => parkedChild(a, store, task, child.work, "controller_residual"),
        .boot => blk: {
            const blocker = try parkedBootBlocker(a, store, task, child.work) orelse
                break :blk null;
            var root = try store.decodedTask(a, task);
            defer root.deinit();
            break :blk .{
                .blocker = blocker,
                .execution_revision = root.value.execution_revision,
                .control_revision = root.value.revision,
            };
        },
    };
}

fn exportedKey(
    a: std.mem.Allocator,
    publisher: Publisher,
    held: HeldPublisher,
    raw: []const u8,
) !?cert.Id {
    if (isMarker(raw)) return rowKey(a, publisher, raw);
    if (state.Blocker.certificationDecided(held.blocker)) return null;
    var decoded = try contracts.decodeBorrowed(Stage, a, raw);
    defer decoded.deinit();
    try checkSubject(&decoded.value, publisher);
    if (decoded.value.revision != held.execution_revision) return null;
    if (held.control_revision) |control| {
        if (decoded.value.stale(control)) return null;
    }
    return decoded.value.key;
}

pub fn parkedStages(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
) ![]state.ArchiveStage {
    var stages: std.ArrayList(state.ArchiveStage) = .empty;
    errdefer stages.deinit(a);
    var query = try store.database.prepare(
        "SELECT id,body FROM certification WHERE kind=? AND substr(id,1,16)=? ORDER BY id",
        &.{ .{ .integer = stage_kind }, .{ .blob = &task } },
    );
    defer query.deinit();
    while (try query.step() == .row) {
        const publisher = try publisherOf(try query.bytes(0));
        const held = try publisherHeld(a, store, publisher) orelse
            return error.UnsettledOccurrence;
        try stages.append(a, .{
            .child = publisher.child,
            .key = try exportedKey(a, publisher, held, try query.bytes(1)),
        });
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
    var previous: ?Address = null;
    var keys: std.AutoHashMapUnmanaged(cert.Id, void) = .empty;
    defer keys.deinit(a);
    var blockers = try a.alloc(state.Blocker, stages.len);
    defer a.free(blockers);
    for (stages, 0..) |stage, i| {
        const publisher: Publisher = .{ .task = task, .child = stage.child };
        const id = Address.of(publisher);
        if (previous) |prior| {
            if (std.mem.order(u8, prior.slice(), id.slice()) != .lt) return error.InvalidArchive;
        }
        if (stage.key) |key| {
            if (key.issuer == 0 or key.empty()) return error.InvalidArchive;
            if ((try keys.getOrPut(a, key)).found_existing) return error.InvalidArchive;
        }
        const held = try publisherHeld(a, store, publisher) orelse return error.InvalidArchive;
        blockers[i] = held.blocker;
        previous = id;
    }
    for (stages, 0..) |stage, i| {
        const publisher: Publisher = .{ .task = task, .child = stage.child };
        const id = Address.of(publisher);
        const tag = decidedTag(blockers[i]);
        var buf: [@sizeOf(cert.Id) + 1]u8 = undefined;
        const marker: []const u8 = if (stage.key) |*key| blk: {
            @memcpy(buf[0..@sizeOf(cert.Id)], std.mem.asBytes(key));
            if (tag) |t| {
                buf[@sizeOf(cert.Id)] = t;
                break :blk &buf;
            }
            break :blk buf[0..@sizeOf(cert.Id)];
        } else if (tag) |t| blk: {
            buf[0] = t;
            break :blk buf[0..1];
        } else &.{};
        try store.putCertification(stage_kind, id.slice(), marker);
        try replaceOuter(store, publisher, null);
    }
}
