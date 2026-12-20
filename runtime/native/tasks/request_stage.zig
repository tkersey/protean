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

const stage_kind = @backingInt(cert.Kind.request_stage);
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

const Address = struct {
    bytes: [49]u8,
    len: usize,

    fn of(publisher: Publisher) Address {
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

    fn slice(self: *const Address) []const u8 {
        return self.bytes[0..self.len];
    }
};

const Roles = std.EnumSet(Role);

fn recordRoles(store: *storage.Store, task: state.TaskId, id: state.Digest) !Roles {
    var query = try store.database.prepare(
        "SELECT kind FROM records WHERE task=? AND id=? AND " ++
            "kind IN ('workspace_work','controller_residual','controller_succession')",
        &.{ .{ .blob = &task }, .{ .blob = &id } },
    );
    defer query.deinit();
    var roles: Roles = .empty;
    while (try query.step() == .row) {
        const kind = try query.bytes(0);
        if (std.mem.eql(u8, kind, "workspace_work"))
            roles.insert(.work)
        else if (std.mem.eql(u8, kind, "controller_residual"))
            roles.insert(.residual)
        else
            roles.insert(.boot);
    }
    return roles;
}

fn legacyRecord(
    store: *storage.Store,
    comptime kind: []const u8,
    task: state.TaskId,
    id: state.Digest,
) !contracts.Decoded(storage.Record(kind)) {
    const a = store.allocator;
    const raw = try store.recordBytes(a, kind, id, task) orelse return error.CorruptState;
    defer a.free(raw);
    return contracts.decodeOwned(storage.Record(kind), a, raw);
}

fn programImage(store: *storage.Store, task: state.TaskId, program: state.Digest) !state.Digest {
    const id = try @import("../workspace_state.zig").custodyId(store.allocator, task, program);
    var saved = try legacyRecord(store, "workspace_program", task, id);
    defer saved.deinit();
    return saved.value.description.image.digest;
}

fn legacyWriter(store: *storage.Store, saved: *const Stage, role: Role) !bool {
    const task = saved.task;
    const work = saved.work;
    const control = saved.control_revision orelse return false;
    if (control == 0) return false;
    switch (role) {
        .boot => {
            if (!contracts.eql(saved.control, work)) return false;
            if (saved.segment) |segment| if (!segment.initial) return false;
            var root = try store.decodedTask(store.allocator, task);
            defer root.deinit();
            if (root.value.execution_revision != saved.revision or control > root.value.revision or
                !contracts.eql(root.value.controller_succession, @as(?state.Digest, work)))
                return false;
            var row = try legacyRecord(store, "controller_succession", task, work);
            defer row.deinit();
            if (row.value.phase != .preparing or row.value.conversion_work == null) return false;
            const successor = row.value.successor orelse return false;
            return contracts.eql(saved.image, try programImage(store, task, successor));
        },
        inline .work, .residual => |kind| {
            const name = if (kind == .work) "workspace_work" else "controller_residual";
            var row = try legacyRecord(store, name, task, work);
            defer row.deinit();
            const value = row.value;
            if (value.execution_revision != saved.revision) return false;
            if (saved.segment) |segment| {
                if (segment.initial or !contracts.eql(segment.control, saved.control) or
                    !contracts.eql(segment.input.digest, value.checkpoint.digest) or
                    segment.input.bytes != value.checkpoint.bytes) return false;
            }
            if (kind == .work) {
                if (value.terminal() or control > value.control_revision +| 1) return false;
                return contracts.eql(saved.image, try programImage(store, task, value.program));
            } else {
                if (control > value.control_revision) return false;
                var binding = try legacyRecord(store, "controller_binding", task, value.controller);
                defer binding.deinit();
                return contracts.eql(saved.image, binding.value.image.digest);
            }
        },
    }
}

fn previousRole(
    store: *storage.Store,
    task: state.TaskId,
    work: state.Digest,
    raw: []const u8,
) !Role {
    var saved = try Stage.legacy(store, task, work, raw);
    defer saved.deinit();
    const stage = &saved.value;
    if (stage.initial()) return .work;
    const roles = try recordRoles(store, task, work);
    var iterator = roles.iterator();
    if (roles.count() == 1) return iterator.next().?;
    var found: ?Role = null;
    while (iterator.next()) |role| {
        if (!try legacyWriter(store, stage, role)) continue;
        if (found != null) return error.CorruptState;
        found = role;
    }
    return found orelse error.CorruptState;
}

const Publishers = struct {
    subject: cert.Subject,
    roles: Roles,

    pub fn next(self: *Publishers) ?Publisher {
        var iterator = self.roles.iterator();
        const role = iterator.next() orelse return null;
        self.roles.remove(role);
        return .of(self.subject, role);
    }

    fn held(self: Publishers, a: std.mem.Allocator, store: *storage.Store) !Publishers {
        var result = self;
        var roles = self.roles.iterator();
        while (roles.next()) |role| {
            if (!try publisherHeld(a, store, .of(self.subject, role))) result.roles.remove(role);
        }
        return result;
    }
};

pub fn publishersOf(store: *storage.Store, id: []const u8, raw: []const u8) !Publishers {
    return resolvePublishers(store, id, raw, .stored);
}

pub fn resolvePublishers(
    store: *storage.Store,
    id: []const u8,
    raw: []const u8,
    source: enum { stored, incoming },
) !Publishers {
    if (id.len == 16) return .{
        .subject = .{ .task = id[0..16].* },
        .roles = .initOne(.work),
    };
    if (id.len != 48 and id.len != 49) return error.CorruptState;
    const task = id[0..16].*;
    const work = id[16..48].*;
    const subject: cert.Subject = .{ .task = task, .work = work };
    if (id.len == 48 and raw.len == 0) {
        const aliases: Publishers = .{
            .subject = subject,
            .roles = try recordRoles(store, task, work),
        };
        const held = try aliases.held(store.allocator, store);
        if (held.roles.count() != 0) return held;
        if (source == .incoming or aliases.roles.count() == 0) return error.CorruptState;
        return aliases;
    }
    const role: Role = if (id.len == 48)
        try previousRole(store, task, work, raw)
    else switch (id[48]) {
        1 => .work,
        2 => .boot,
        3 => .residual,
        else => return error.CorruptState,
    };
    return .{ .subject = subject, .roles = .initOne(role) };
}

pub fn publisherOf(store: *storage.Store, id: []const u8, raw: []const u8) !Publisher {
    var publishers = try publishersOf(store, id, raw);
    if (publishers.roles.count() != 1) return error.CorruptState;
    return publishers.next().?;
}

pub fn preserveLegacy(store: *storage.Store, task: state.TaskId, work: state.Digest) !void {
    try store.writing();
    const old = task ++ work;
    const raw = try store.certification(store.allocator, stage_kind, &old) orelse return;
    defer store.allocator.free(raw);
    var publishers = try publishersOf(store, &old, raw);
    const id = Address.of(publishers.next().?);
    try store.database.run(
        "UPDATE certification SET id=? WHERE kind=? AND id=?",
        &.{ .{ .blob = id.slice() }, .{ .integer = stage_kind }, .{ .blob = &old } },
    );
    errdefer store.rollback();
    while (publishers.next()) |publisher| {
        std.debug.assert(raw.len == 0);
        const marker = Address.of(publisher);
        try store.database.run(
            "INSERT INTO certification VALUES(?,?,x'')",
            &.{ .{ .integer = stage_kind }, .{ .blob = marker.slice() } },
        );
    }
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

    fn legacy(
        store: *storage.Store,
        task: state.TaskId,
        work: state.Digest,
        raw: []const u8,
    ) !contracts.Decoded(Stage) {
        var saved = try contracts.decodeBorrowed(Stage, store.allocator, raw);
        errdefer saved.deinit();
        if (!contracts.eql(saved.value.task, task) or !contracts.eql(saved.value.work, work))
            return error.CorruptState;
        return saved;
    }

    fn initial(self: *const Stage) bool {
        return self.revision == 0 and self.control_revision == null;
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

    fn put(self: Stage, a: std.mem.Allocator, store: *storage.Store, publisher: Publisher) !void {
        const raw = try contracts.encodeOwned(Stage, a, self);
        defer a.free(raw);
        if (publisher.child) |child| try preserveLegacy(store, publisher.task, child.work);
        const id = Address.of(publisher);
        try store.putCertification(stage_kind, id.slice(), raw);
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
    return loadFor(a, store, .of(subject, .work));
}

pub fn loadFor(
    a: std.mem.Allocator,
    store: *storage.Store,
    publisher: Publisher,
) !?contracts.Decoded(Stage) {
    const raw = try bytesFor(a, store, publisher) orelse return null;
    defer a.free(raw);
    if (raw.len == 0) return error.PrivateStageUnavailable;
    const subject = publisher.subject();
    var decoded = try contracts.decodeOwned(Stage, a, raw);
    errdefer decoded.deinit();
    if (!contracts.eql(decoded.value.task, subject.task) or
        !contracts.eql(decoded.value.work, subject.work orelse @as(state.Digest, @splat(0))))
        return error.CorruptState;
    return decoded;
}

pub fn bytes(a: std.mem.Allocator, store: *storage.Store, subject: cert.Subject) !?[]u8 {
    return bytesFor(a, store, .of(subject, .work));
}

pub fn bytesFor(a: std.mem.Allocator, store: *storage.Store, publisher: Publisher) !?[]u8 {
    if (@import("builtin").is_test and publisher.child == null) store.root_stages.reads += 1;
    const id = Address.of(publisher);
    if (try store.certification(a, stage_kind, id.slice())) |raw| return raw;
    if (publisher.child == null) return null;
    const old = id.bytes[0..48];
    const raw = try store.certification(a, stage_kind, old) orelse return null;
    errdefer a.free(raw);
    const publishers = try publishersOf(store, old, raw);
    if (publishers.roles.contains(publisher.roleOf())) return raw;
    a.free(raw);
    return null;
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
    try capture.put(owner.allocator, &namespace.store, publisher);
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
    if (owner) |held| {
        try retireStaged(held, publisher.subject(), prior, null);
        if (publisher.child == null) held.clearWaiting(publisher.task);
    }
}

pub fn consumeSettled(store: *storage.Store, publisher: Publisher, key: cert.Id) !void {
    if (publisher.child == null and !try store.root_stages.contains(store, publisher.task)) return;
    const saved = try stagedKey(store.allocator, store, publisher) orelse return;
    if (contracts.eql(saved, key)) try consumeFor(store, publisher);
}

fn stagedKey(a: std.mem.Allocator, store: *storage.Store, publisher: Publisher) !?cert.Id {
    const loaded = loadFor(a, store, publisher) catch |err|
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
    const last = task ++ @as([33]u8, @splat(255));
    var query = try store.database.prepare(
        "SELECT c.id,c.body FROM certification c WHERE c.kind=? AND c.id BETWEEN ? AND ? " ++
            "AND length(c.id) IN (48,49) AND length(c.body)>0 AND NOT EXISTS (" ++
            "SELECT 1 FROM records r WHERE r.task=? AND r.id=substr(c.id,17,32) " ++
            "AND r.kind='workspace_work')",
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
        const raw = try query.bytes(1);
        if (id.len == 48) {
            const work = id[16..48].*;
            var stage = try Stage.legacy(store, task, work, raw);
            defer stage.deinit();
            if (stage.value.initial()) try starts.append(a, work);
        } else {
            const publisher = try publisherOf(store, id, raw);
            if (publisher.roleOf() == .work) try starts.append(a, publisher.child.?.work);
        }
    }
    if (starts.items.len == 0) return;
    if (at == .recovery) try store.begin();
    defer if (at == .recovery) store.rollback();
    var retired = false;
    for (starts.items) |work| {
        const subject: cert.Subject = .{ .task = task, .work = work };
        var saved = try load(a, store, subject) orelse return error.CorruptState;
        defer saved.deinit();
        if (!saved.value.initial()) continue;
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
    try value.put(a, store, .of(.{ .task = work.task, .work = work.id }, .work));
}

pub fn consume(store: *storage.Store, subject: cert.Subject) !void {
    try consumeFor(store, .of(subject, .work));
}

pub fn consumeFor(store: *storage.Store, publisher: Publisher) !void {
    if (publisher.child) |child| try preserveLegacy(store, publisher.task, child.work);
    const id = Address.of(publisher);
    try store.deleteCertification(stage_kind, id.slice());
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

fn publisherHeld(
    a: std.mem.Allocator,
    store: *storage.Store,
    publisher: Publisher,
) !bool {
    const task = publisher.task;
    const child = publisher.child orelse return parkedRoot(a, store, task);
    return switch (child.role) {
        .work => parked(a, store, task, child.work, "workspace_work"),
        .residual => parked(a, store, task, child.work, "controller_residual"),
        .boot => parkedBoot(a, store, task, child.work),
    };
}

pub fn parkedStages(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
) ![]Publisher {
    var stages: std.ArrayList(Publisher) = .empty;
    errdefer stages.deinit(a);
    var query = try store.database.prepare(
        "SELECT id,body FROM certification WHERE kind=? AND substr(id,1,16)=? ORDER BY id",
        &.{ .{ .integer = stage_kind }, .{ .blob = &task } },
    );
    defer query.deinit();
    while (try query.step() == .row) {
        const id = try query.bytes(0);
        const raw = try query.bytes(1);
        var publishers = try publishersOf(store, id, raw);
        while (publishers.next()) |publisher| {
            if (!try publisherHeld(a, store, publisher)) return error.UnsettledOccurrence;
            try stages.append(a, publisher);
        }
    }
    return stages.toOwnedSlice(a);
}

pub fn requireParked(a: std.mem.Allocator, store: *storage.Store, task: state.TaskId) !void {
    a.free(try parkedStages(a, store, task));
}

pub fn archiveStages(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
) !struct { stages: []state.ArchiveStage, publishers: []state.ArchivePublisher } {
    const held = try parkedStages(a, store, task);
    defer a.free(held);
    var stages: std.ArrayList(state.ArchiveStage) = .empty;
    defer stages.deinit(a);
    var publishers: std.ArrayList(state.ArchivePublisher) = .empty;
    defer publishers.deinit(a);
    for (held) |publisher| {
        if (publisher.child) |child| {
            const roles = try recordRoles(store, task, child.work);
            if (!roles.contains(child.role)) return error.UnsettledOccurrence;
            if (roles.count() > 1) {
                try publishers.append(a, child);
                continue;
            }
        }
        try stages.append(a, .{ .work = publisher.subject().work });
    }
    const listed = try stages.toOwnedSlice(a);
    errdefer a.free(listed);
    return .{ .stages = listed, .publishers = try publishers.toOwnedSlice(a) };
}

fn importPublishers(a: std.mem.Allocator, store: *storage.Store, candidates: Publishers) !void {
    var publishers = try candidates.held(a, store);
    if (publishers.roles.count() == 0) return error.InvalidArchive;
    while (publishers.next()) |publisher| {
        const id = Address.of(publisher);
        try store.putCertification(stage_kind, id.slice(), &.{});
    }
}

pub fn importParked(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
    stages: []const state.ArchiveStage,
    publishers: []const state.ArchivePublisher,
) !void {
    for (stages, 0..) |carried, index| {
        for (stages[0..index]) |prior|
            if (contracts.eql(prior.work, carried.work)) return error.InvalidArchive;
        const roles = if (carried.work) |work|
            try recordRoles(store, task, work)
        else
            Roles.initOne(.work);
        if (publishers.len != 0 and roles.count() != 1) return error.InvalidArchive;
        try importPublishers(a, store, .{
            .subject = .{ .task = task, .work = carried.work },
            .roles = roles,
        });
    }
    for (publishers, 0..) |child, index| {
        for (stages) |stage| {
            if (contracts.eql(stage.work, @as(?state.Digest, child.work)))
                return error.InvalidArchive;
        }
        for (publishers[0..index]) |prior|
            if (contracts.eql(prior, child)) return error.InvalidArchive;
        const roles = try recordRoles(store, task, child.work);
        if (roles.count() < 2 or !roles.contains(child.role)) return error.InvalidArchive;
        try importPublishers(a, store, .{
            .subject = .{ .task = task, .work = child.work },
            .roles = .initOne(child.role),
        });
    }
}
