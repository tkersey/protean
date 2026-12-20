//! Bilateral execution custody. Signatures identify conforming native owners;
//! they do not prove peer honesty or grant environmental adapter authority.
//! No deadline or transport failure releases a frozen source.
const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("state.zig");
const Sha256 = @import("protean_content").Sha256;
const Ed25519 = @import("crypto.zig").Ed25519;
pub const Digest = state.Digest;
pub const Site = struct { key: [32]u8, namespace: Digest };
pub const Subject = struct { task: state.TaskId, work: ?Digest = null };
pub const StagingLimits = struct { bytes: u64, files: usize };
pub const Configuration = struct {
    /// Launch-owned secret; it is never part of a persisted protocol record.
    signing_key: Ed25519.KeyPair,
    peers: []const Peer,
    /// Operator-owned private directory outside the execution namespace.
    transport_directory: ?[]const u8 = null,
    staging_limits: ?StagingLimits = null,
};
pub const Channel = struct {
    argv: []const []const u8,
    remote_name: []const u8,
    timeout_ms: u32 = 30000,
};
pub const Peer = struct {
    name: []const u8,
    site: Site,
    native_build: Digest,
    compatibility: Compatibility,
    resource_binding: Digest,
    disclosure_policy: Digest,
    archive_limit: ?u64 = null,
    channel: ?Channel = null,
    context: *anyopaque,
    /// Called over the exact authenticated transport closure. The operator
    /// owns classification and policy; generated values cannot supply this
    /// function or bypass it with claimed labels.
    disclose: *const fn (*anyopaque, Subject, []const state.Reference) anyerror!void,

    pub fn admitArchive(self: *const Peer, bytes: u64) !void {
        if (self.archive_limit) |limit| if (bytes > limit) return error.ArchiveLimitExceeded;
    }
};
pub const Compatibility = struct {
    base: Digest,
    admission: Digest,
    bridge: Digest,
    semantics: Digest,
    private_state: Digest,
    semantic_root: ?Digest = null,
    semantic_checker: ?Digest = null,
};
/// A signed observation may name an object that exists only at another site.
/// Its identity is not a local retention edge or authority to import that object.
pub const ObjectIdentity = struct {
    digest: Digest,
    bytes: u64,

    pub fn from(value: state.Reference) ObjectIdentity {
        return .{ .digest = value.digest, .bytes = value.bytes };
    }
    pub fn optional(value: ?state.Reference) ?ObjectIdentity {
        return if (value) |reference| from(reference) else null;
    }
};
pub const Cut = struct {
    execution: u64,
    control: u64,
    realization: u64,
    checkpoint: ObjectIdentity,
    outer: ?ObjectIdentity = null,
    runtime: ?ObjectIdentity = null,
};
/// The full closure is admitted for disclosure, including literals, private
/// reconstruction state and traces. This digest names that exact decision.
pub const Intent = struct {
    transfer: Digest,
    subject: Subject,
    source: Site,
    destination: Site,
    source_native: Digest,
    destination_native: Digest,
    epoch: u64,
    cut: Cut,
    compatibility: Compatibility,
    resources: Digest,
    disclosure: Digest,
};
pub const Offer = struct {
    intent: Intent,
    // Archive files are transport objects, not nominal Store references.
    archive_digest: Digest,
    archive_bytes: u64,
};
pub const Refusal = enum { incompatible, disclosure, resources, capacity, withdrawn };
pub const Decision = struct {
    transfer: Digest,
    offer_digest: Digest,
    source: Site,
    destination: Site,
    epoch: u64,
    verdict: union(enum) { accepted: void, refused: Refusal },
};
pub const Control = struct {
    subject: Subject,
    controller: Site,
    controller_epoch: u64,
    executor: Site,
    custody_epoch: u64,
    operation: state.Name,
    command: contracts.workspace.Work,
    expansion: ?struct {
        reference: contracts.workspace.Ref,
        page: contracts.workspace.Page,
    } = null,
    /// The controller's durable cancellation event revision. It orders repeated
    /// cleanup requests without comparing clocks across namespaces.
    cleanup_request: ?u64 = null,
    parent_stopped: bool = false,
};
pub const ObservedAttempt = union(enum) {
    none,
    open: struct { issuer: u64, sequence: u64 },
};
/// Signed lifecycle facts from the current executor. These are observations;
/// they carry no local continuation, value reference, or environmental grant.
pub const WorkState = struct {
    observed_at: u64,
    execution_revision: u64,
    control_revision: u64,
    outcome: state.Outcome,
    cleanup_complete: bool,
    cancellation: ?state.Reason,
    explicitly_parked: bool = false,
    park_complete: bool = false,
    observer_active: bool = false,
    observed_attempt: ?ObservedAttempt = null,

    pub fn parkSettled(self: WorkState) bool {
        return !self.observer_active and self.cancellation == null and
            self.explicitly_parked and self.park_complete;
    }
};
pub const Report = struct {
    control: Digest,
    executor: Site,
    custody_epoch: u64,
    reply: contracts.workspace.Reply,
    work_state: ?WorkState = null,
};
pub const ControlRecord = struct {
    id: Digest,
    task: state.TaskId,
    control: Signed(Control),
    route: contracts.Vector(Succession, null) = .{ .items = &.{} },
    report: ?Signed(Report) = null,
    last_error: ?state.Name = null,
    last_error_reason: ?contracts.Utf8 = null,
};
pub const Hello = struct { site: Site, native_build: Digest, challenge: Digest };
pub const notice_chunk_bytes: usize = 32768;
pub const inline_notice_fences_max: usize = 256;
pub const Notice = struct { site: Site, fences: contracts.Vector(state.ArchiveFence, null) };
pub const NoticeTransfer = struct { site: Site, digest: Digest, bytes: u64 };
pub const NoticeStageReply = union(enum) {
    staged: u64,
    notice: Signed(Notice),
    transfer: Signed(NoticeTransfer),
};
pub const PreparedNotice = struct {
    notice: Signed(Notice),
    transfer: ?Signed(NoticeTransfer) = null,
};
pub const Action = struct {
    id: Digest,
    task: state.TaskId,
    owner: Site,
    operation: state.Name,
    request: contracts.workspace.Placement,
    reply: contracts.workspace.Reply,
};
pub const ActionRecord = struct { id: Digest, task: state.TaskId, action: Signed(Action) };
pub const Succession = struct {
    id: Digest,
    task: state.TaskId,
    offer: Signed(Offer),
    decision: Signed(Decision),
};
pub const Behavior = struct {
    operation: Digest,
    task: state.TaskId,
    owner: Site,
    previous_epoch: u64,
    epoch: u64,
    predecessor: Digest,
    successor: Digest,
    event_cut: u64,
};
pub const BehaviorRecord = struct { id: Digest, task: state.TaskId, decision: Signed(Behavior) };
pub const ControllerTransition = union(enum) {
    move: Succession,
    behavior: Signed(Behavior),

    pub fn epoch(self: ControllerTransition) u64 {
        return switch (self) {
            .move => |value| value.decision.value.epoch,
            .behavior => |value| value.value.epoch,
        };
    }
};
pub const Executor = struct { site: Site, epoch: u64 };
pub const ControlResolution = union(enum) { report: Signed(Report), next: Succession };

/// A route extends the original signed command without changing its identity.
/// Every edge is an accepted bilateral transfer of that exact work subject.
pub fn routeNext(
    a: std.mem.Allocator,
    subject: Subject,
    current: Executor,
    next: Succession,
) !Executor {
    const intent = next.offer.value.intent;
    try verify(Offer, a, next.offer, current.site);
    try matchDecision(a, next.offer.value, next.decision);
    if (!std.meta.eql(subject, intent.subject) or subject.work == null or
        !std.meta.eql(next.task, subject.task) or !std.meta.eql(next.id, intent.transfer) or
        intent.epoch != current.epoch or
        next.decision.value.verdict != .accepted) return error.InvalidRemoteCommand;
    return .{ .site = next.decision.value.destination, .epoch = next.decision.value.epoch };
}
pub fn routeHead(a: std.mem.Allocator, control: Control, route: []const Succession) !Executor {
    var current: Executor = .{ .site = control.executor, .epoch = control.custody_epoch };
    for (route) |next| current = try routeNext(a, control.subject, current, next);
    return current;
}
pub fn matchReport(
    a: std.mem.Allocator,
    control: Control,
    route: []const Succession,
    report: Signed(Report),
) !void {
    try matchReportRoute(a, control, route, report);
    try verify(Report, a, report, report.value.executor);
}

fn matchReportRoute(
    a: std.mem.Allocator,
    control: Control,
    route: []const Succession,
    report: Signed(Report),
) !void {
    var current: Executor = .{ .site = control.executor, .epoch = control.custody_epoch };
    var matches = std.meta.eql(
        current.site,
        report.value.executor,
    ) and current.epoch == report.value.custody_epoch;
    for (route) |next| {
        current = try routeNext(a, control.subject, current, next);
        matches = matches or (std.meta.eql(
            current.site,
            report.value.executor,
        ) and current.epoch == report.value.custody_epoch);
    }
    if (!matches or !std.meta.eql(
        report.value.control,
        try digest(Control, a, control),
    )) return error.InvalidRemoteCommand;
}

pub const RetainedControl = struct {
    decoded: contracts.Decoded(ControlRecord),
    format: enum { current, before_attempts },

    pub fn read(a: std.mem.Allocator, bytes: []const u8) !RetainedControl {
        const current = contracts.decodeOwned(ControlRecord, a, bytes) catch |err| {
            if (err == error.OutOfMemory) return err;
            const previous = contracts.decodeBeforeTrailingOptional(
                ControlRecord,
                WorkState,
                "observed_attempt",
                a,
                bytes,
            ) catch |prior| return if (prior == error.OutOfMemory) prior else err;
            return .{ .decoded = previous, .format = .before_attempts };
        };
        return .{ .decoded = current, .format = .current };
    }

    pub fn match(self: *const RetainedControl, a: std.mem.Allocator) !void {
        const row = &self.decoded.value;
        const report = row.report orelse return error.InvalidRemoteCommand;
        if (self.format == .current)
            return matchReport(a, row.control.value, row.route.items, report);
        try matchReportRoute(a, row.control.value, row.route.items, report);
        const work = report.value.work_state orelse return error.InvalidRemoteCommand;
        if (work.observed_attempt != null) return error.InvalidRemoteCommand;
        const encoded = try contracts.encodeOwned(Report, a, report.value);
        defer a.free(encoded);
        const original = encoded[0 .. encoded.len - 1];
        try verifySignature(report.value.executor, report.signature, digestBytes(Report, original));
    }
};
/// Source-local retained export. It is never part of another transfer's
/// archive: copied custody cannot acquire the source's publication obligation.
pub const Snapshot = SnapshotFormat(state.Archive);

fn SnapshotFormat(comptime Manifest: type) type {
    return struct {
        id: Digest,
        task: state.TaskId,
        work: ?Digest,
        frozen: ?struct { intent: Intent, manifest: Manifest },

        fn convert(old: anytype) !@This() {
            return .{
                .id = old.id,
                .task = old.task,
                .work = old.work,
                .frozen = if (old.frozen) |held| .{
                    .intent = held.intent,
                    .manifest = try Manifest.convert(held.manifest),
                } else null,
            };
        }
    };
}

pub fn encodeSnapshot(a: std.mem.Allocator, value: Snapshot) ![]u8 {
    if (value.frozen) |held| {
        const manifest = held.manifest;
        if (!manifest.certification.validFor(manifest.version)) return error.CorruptState;
        if (manifest.version < 6) {
            const Prior = SnapshotFormat(state.ArchiveV5);
            return contracts.encodeOwned(Prior, a, try Prior.convert(value));
        }
    }
    return contracts.encodeOwned(Snapshot, a, value);
}

pub fn decodeSnapshot(a: std.mem.Allocator, bytes: []const u8) !contracts.Decoded(Snapshot) {
    inline for (.{ state.ArchiveV5, state.Archive, state.ArchiveV4 }) |Manifest| {
        if (contracts.decodeOwned(SnapshotFormat(Manifest), a, bytes)) |decoded| {
            var stored = decoded;
            errdefer stored.deinit();
            const value = try Snapshot.convert(stored.value);
            if (value.frozen) |held| {
                const manifest = held.manifest;
                const prior = Manifest == state.ArchiveV5 and manifest.version == 4;
                if (!prior and manifest.version != Manifest.wire_version) return error.CorruptState;
                if (!manifest.certification.validFor(manifest.version)) return error.CorruptState;
            }
            return .{ .arena = stored.arena, .value = value };
        } else |err| {
            if (err == error.OutOfMemory or Manifest == state.ArchiveV4) return err;
        }
    }
    return error.CorruptState;
}

pub const Move = struct {
    id: Digest,
    task: state.TaskId,
    owner: Site,
    action: state.Reference,
    request: @FieldType(contracts.workspace.Placement, "move"),
    subject: Subject,
    expected: ?Cut,
    decision: ?Signed(Decision) = null,
    withdraw_requested: bool = false,
    cancelled: bool = false,
    last_error: ?state.Name = null,
    last_error_reason: ?contracts.Utf8 = null,

    pub fn matchesOrigin(self: Move, intent: Intent) bool {
        return contracts.eql(self.id, intent.transfer) and
            contracts.eql(self.owner, intent.source) and
            contracts.eql(self.subject, intent.subject) and
            self.request.custody_epoch == intent.epoch;
    }
};
/// Native stdio requests. Paths and signed peer messages never enter the
/// authored guest or the model's placement action schema.
pub const Request = union(enum) {
    identify: struct {},
    challenge: Digest,
    status: Subject,
    cut: Subject,
    compatibility: Subject,
    freeze: struct { subject: Subject, peer: state.Name, expected: Cut, transfer: Digest },
    move: struct { subject: Subject, peer: state.Name, expected: Cut, transfer: Digest },
    offer: struct { subject: Subject, peer: state.Name, path: contracts.Utf8 },
    accept: struct {
        operation: state.Name,
        peer: state.Name,
        offer: Signed(Offer),
        path: contracts.Utf8,
    },
    stage: struct {
        peer: state.Name,
        offer: Signed(Offer),
        offset: u64,
        bytes: contracts.Bytes(32768),
    },
    accept_staged: struct { operation: state.Name, peer: state.Name, offer: Signed(Offer) },
    refuse: struct { peer: state.Name, offer: Signed(Offer), reason: Refusal },
    decision: struct { subject: Subject, decision: Signed(Decision) },
    abort_unsent: struct { subject: Subject, transfer: Digest },
    withdraw: struct { task: state.TaskId, transfer: Digest },
    control: struct {
        operation: state.Name,
        task: state.TaskId,
        command: contracts.workspace.Work,
    },
    execute_control: struct { peer: state.Name, control: Signed(Control) },
    resolve_control: struct {
        peer: state.Name,
        control: Signed(Control),
        route: contracts.Vector(Succession, null),
    },
    report: struct { task: state.TaskId, control: Digest, report: Signed(Report) },
    follow_controller: struct {
        source: state.Name,
        destination: state.Name,
        offer: Signed(Offer),
        decision: Signed(Decision),
    },
    follow_controller_proof: struct { offer: Signed(Offer), decision: Signed(Decision) },
    follow_controller_behavior: Signed(Behavior),
    notice: Signed(Notice),
    notice_stage: struct {
        transfer: Signed(NoticeTransfer),
        offset: u64,
        bytes: contracts.Bytes(notice_chunk_bytes),
    },
    notice_chunk: struct {
        site: Site,
        digest: Digest,
        offset: u64,
    },
};
pub fn Signed(comptime T: type) type {
    return struct { value: T, signature: [64]u8 };
}
fn domain(comptime T: type) []const u8 {
    if (T == Offer) return "protean-placement/1/offer\x00";
    if (T == Decision) return "protean-placement/1/decision\x00";
    if (T == Control) return "protean-placement/1/control\x00";
    if (T == Report) return "protean-placement/1/report\x00";
    if (T == Hello) return "protean-placement/1/hello\x00";
    if (T == Notice) return "protean-placement/1/notice\x00";
    if (T == NoticeTransfer) return "protean-placement/1/notice-transfer\x00";
    if (T == Action) return "protean-placement/1/action\x00";
    if (T == Behavior) return "protean-placement/1/behavior\x00";
    @compileError("not a signed placement message");
}
fn signerOf(comptime T: type, value: T) Site {
    if (T == Offer) return value.intent.source;
    if (T == Decision) return value.destination;
    if (T == Control) return value.controller;
    if (T == Hello or T == Notice or T == NoticeTransfer) return value.site;
    if (T == Action or T == Behavior) return value.owner;
    return value.executor;
}
pub fn noticeFitsInline(notice: Notice) bool {
    return notice.fences.items.len <= inline_notice_fences_max;
}
pub fn noticePayloadDigest(bytes: []const u8) Digest {
    var hash = Sha256.init(.{});
    hash.update("protean-placement/1/notice-payload\x00");
    hash.update(bytes);
    return hash.finalResult();
}
pub fn prepareNotice(
    a: std.mem.Allocator,
    key: Ed25519.KeyPair,
    site: Site,
    fences: []const state.ArchiveFence,
) !PreparedNotice {
    const signed = try sign(Notice, a, key, .{ .site = site, .fences = .{ .items = fences } });
    if (noticeFitsInline(signed.value)) return .{ .notice = signed };
    const encoded = try contracts.encodeOwned(Signed(Notice), a, signed);
    defer a.free(encoded);
    return .{
        .notice = signed,
        .transfer = try sign(NoticeTransfer, a, key, .{
            .site = site,
            .digest = noticePayloadDigest(encoded),
            .bytes = encoded.len,
        }),
    };
}
pub fn operationId(site: Site, task: state.TaskId, operation_name: []const u8, kind: enum {
    action,
    move,
}) Digest {
    var hash = Sha256.init(.{});
    hash.update("protean-placement/1/operation\x00");
    hash.update(@tagName(kind));
    hash.update(&site.key);
    hash.update(&site.namespace);
    hash.update(&task);
    hash.update(operation_name);
    return hash.finalResult();
}
pub fn digest(comptime T: type, a: std.mem.Allocator, value: T) !Digest {
    const bytes = try contracts.encodeOwned(T, a, value);
    defer a.free(bytes);
    return digestBytes(T, bytes);
}
fn digestBytes(comptime T: type, bytes: []const u8) Digest {
    var hash = Sha256.init(.{});
    hash.update(domain(T));
    hash.update(bytes);
    return hash.finalResult();
}
pub fn sign(comptime T: type, a: std.mem.Allocator, key: Ed25519.KeyPair, value: T) !Signed(T) {
    const signer = signerOf(T, value);
    if (!std.meta.eql(signer.key, key.public_key.toBytes())) return error.KeyOwnerMismatch;
    return .{
        .value = value,
        .signature = (try key.sign(&try digest(T, a, value), null)).toBytes(),
    };
}
pub fn verify(comptime T: type, a: std.mem.Allocator, signed: Signed(T), expected: Site) !void {
    const signer = signerOf(T, signed.value);
    if (!std.meta.eql(signer, expected)) return error.KeyOwnerMismatch;
    try verifySignature(expected, signed.signature, try digest(T, a, signed.value));
}
fn verifySignature(expected: Site, signature: [64]u8, message: Digest) !void {
    const public = try Ed25519.PublicKey.fromBytes(expected.key);
    try Ed25519.Signature.fromBytes(signature).verifyStrict(&message, public);
}
pub fn subjectId(subject: Subject) Digest {
    var hash = Sha256.init(.{});
    hash.update("protean-placement/1/subject\x00");
    hash.update(&subject.task);
    hash.update(&.{@intFromBool(subject.work != null)});
    if (subject.work) |work| hash.update(&work);
    return hash.finalResult();
}
pub fn controlId(control: Control) Digest {
    var hash = Sha256.init(.{});
    hash.update("protean-placement/1/controller-operation\x00");
    hash.update(&control.subject.task);
    hash.update(&control.controller.key);
    hash.update(&control.controller.namespace);
    var epoch: [8]u8 = undefined;
    std.mem.writeInt(u64, &epoch, control.controller_epoch, .little);
    hash.update(&epoch);
    hash.update(control.operation.bytes);
    return hash.finalResult();
}
pub fn commandWork(command: contracts.workspace.Work) !contracts.workspace.Ref {
    return switch (command) {
        .inspect => |value| value.work,
        .advance, .park, .stop_observing => |value| value.work,
        inline .pump,
        .delegate,
        .interact,
        .cancel,
        .realize,
        .request_cut,
        .guard,
        .unguard,
        => |value| value.expected.work,
        .start, .observe, .wait, .collect, .realize_controller => error.InvalidRemoteCommand,
    };
}
pub const Custody = struct {
    id: Digest,
    task: state.TaskId,
    work: ?Digest,
    owner: Site,
    epoch: u64 = 0,
    phase: enum { local, frozen, away },
    intent: ?Intent = null,
    offer: ?Signed(Offer) = null,
    decision: ?Signed(Decision) = null,

    pub fn initial(subject: Subject, site: Site) Custody {
        return .{
            .id = subjectId(subject),
            .task = subject.task,
            .work = subject.work,
            .owner = site,
            .phase = .local,
        };
    }
    pub fn succession(self: Custody) !?Succession {
        const signed = self.decision orelse return null;
        if (signed.value.verdict != .accepted) return null;
        return .{
            .id = signed.value.transfer,
            .task = self.task,
            .offer = self.offer orelse return error.InvalidTransfer,
            .decision = signed,
        };
    }
    pub fn requireLocal(self: Custody, site: Site) !void {
        if (self.phase != .local or !std.meta.eql(self.owner, site)) return error.CustodyNotLocal;
    }
    /// Caller must durably publish this frozen value and retire its resident
    /// before producing or disclosing a signed offer.
    pub fn freeze(self: Custody, site: Site, intent: Intent) !Custody {
        try self.requireLocal(site);
        if (!std.meta.eql(intent.source, site) or std.meta.eql(intent.destination, site) or
            !std.meta.eql(intent.subject, Subject{
                .task = self.task,
                .work = self.work,
            }) or intent.epoch != self.epoch or
            self.epoch == std.math.maxInt(u64)) return error.InvalidTransfer;
        var result = self;
        result.phase = .frozen;
        result.intent = intent;
        result.offer = null;
        result.decision = null;
        return result;
    }
    pub fn offered(self: Custody, a: std.mem.Allocator, signed: Signed(Offer)) !Custody {
        if (self.phase != .frozen or self.intent == null or !std.meta.eql(
            self.intent.?,
            signed.value.intent,
        )) return error.InvalidTransfer;
        try verify(Offer, a, signed, self.owner);
        if (self.offer) |prior| if (!std.meta.eql(prior, signed)) return error.OperationConflict;
        var result = self;
        result.offer = signed;
        return result;
    }
    pub fn decided(self: Custody, a: std.mem.Allocator, signed: Signed(Decision)) !Custody {
        const offered_value = self.offer orelse return error.InvalidTransfer;
        try matchDecision(a, offered_value.value, signed);
        if (self.decision) |prior| {
            if (!std.meta.eql(prior, signed)) return error.OperationConflict;
            return self;
        }
        if (self.phase != .frozen) return error.CustodyNotLocal;
        var result = self;
        result.decision = signed;
        switch (signed.value.verdict) {
            .accepted => {
                result.phase = .away;
                result.owner = signed.value.destination;
                result.epoch = signed.value.epoch;
            },
            .refused => result.phase = .local,
        }
        return result;
    }
};
pub fn matchDecision(a: std.mem.Allocator, offer: Offer, signed: Signed(Decision)) !void {
    try verify(Decision, a, signed, offer.intent.destination);
    const value = signed.value;
    if (offer.intent.epoch == std.math.maxInt(u64) or value.epoch != offer.intent.epoch + 1 or
        !std.meta.eql(value.transfer, offer.intent.transfer) or
        !std.meta.eql(value.source, offer.intent.source) or
        !std.meta.eql(
            value.offer_digest,
            try digest(Offer, a, offer),
        )) return error.InvalidTransfer;
}
/// This candidate is not executable until the enclosing native transaction
/// commits both its independently validated objects and this exact decision.
pub fn accept(
    a: std.mem.Allocator,
    site: Site,
    imported: Custody,
    offer: Signed(Offer),
    decision: Signed(Decision),
) !Custody {
    try verify(Offer, a, offer, offer.value.intent.source);
    try matchDecision(a, offer.value, decision);
    if (!std.meta.eql(
        site,
        offer.value.intent.destination,
    ) or decision.value.verdict != .accepted or
        imported.phase != .frozen or imported.intent == null or
        !std.meta.eql(imported.intent.?, offer.value.intent) or
        !std.meta.eql(
            imported.owner,
            offer.value.intent.source,
        ) or imported.epoch != offer.value.intent.epoch or
        !std.meta.eql(imported.id, subjectId(offer.value.intent.subject)) or
        !std.meta.eql(imported.task, offer.value.intent.subject.task) or !std.meta.eql(
        imported.work,
        offer.value.intent.subject.work,
    )) return error.InvalidTransfer;
    var result = imported;
    result.phase = .local;
    result.owner = site;
    result.epoch = decision.value.epoch;
    result.offer = offer;
    result.decision = decision;
    return result;
}

fn expectParkSettled() !void {
    for ([_]bool{ false, true }) |cancelled| {
        for ([_]bool{ false, true }) |parked| {
            for ([_]bool{ false, true }) |settled| {
                const observed: WorkState = .{
                    .observed_at = 1,
                    .execution_revision = 1,
                    .control_revision = 1,
                    .outcome = .requested,
                    .cleanup_complete = false,
                    .cancellation = if (cancelled) .{ .bytes = "stop" } else null,
                    .explicitly_parked = parked,
                    .park_complete = settled,
                };
                try std.testing.expectEqual(
                    !cancelled and parked and settled,
                    observed.parkSettled(),
                );
            }
        }
    }
}

fn placementIntent(source: Site, destination: Site) Intent {
    return .{
        .transfer = @splat(5),
        .subject = .{ .task = @splat(6), .work = @splat(7) },
        .source = source,
        .destination = destination,
        .source_native = @splat(21),
        .destination_native = @splat(22),
        .epoch = 0,
        .cut = .{ .execution = 8, .control = 9, .realization = 2, .checkpoint = .{
            .digest = @splat(10),
            .bytes = 11,
        } },
        .compatibility = .{
            .base = @splat(12),
            .admission = @splat(13),
            .bridge = @splat(14),
            .semantics = @splat(15),
            .private_state = @splat(16),
        },
        .resources = @splat(17),
        .disclosure = @splat(18),
    };
}

test "bilateral placement freezes across lost acceptance and binds namespace, cut and disposition" {
    const a = std.testing.allocator;
    try expectParkSettled();
    const source_key = try Ed25519.KeyPair.generateDeterministic(@splat(1));
    const destination_key = try Ed25519.KeyPair.generateDeterministic(@splat(2));
    const source: Site = .{ .key = source_key.public_key.toBytes(), .namespace = @splat(3) };
    const destination: Site = .{
        .key = destination_key.public_key.toBytes(),
        .namespace = @splat(4),
    };
    const intent = placementIntent(source, destination);
    const initial = Custody.initial(intent.subject, source);
    const frozen = try initial.freeze(source, intent);
    const offer = try sign(Offer, a, source_key, .{
        .intent = intent,
        .archive_digest = @splat(19),
        .archive_bytes = 20,
    });
    const offered_value = try frozen.offered(a, offer);
    try std.testing.expectError(error.CustodyNotLocal, offered_value.requireLocal(source));
    const decision = try sign(Decision, a, destination_key, .{
        .transfer = intent.transfer,
        .offer_digest = try digest(Offer, a, offer.value),
        .source = source,
        .destination = destination,
        .epoch = 1,
        .verdict = .accepted,
    });
    const accepted = try accept(a, destination, frozen, offer, decision);
    try accepted.requireLocal(destination);
    // Destination acceptance does not release a source whose reply was lost.
    try std.testing.expectError(error.CustodyNotLocal, offered_value.requireLocal(source));
    const departed = try offered_value.decided(a, decision);
    try std.testing.expectError(error.CustodyNotLocal, departed.requireLocal(source));
    try std.testing.expectEqualDeep(departed, try departed.decided(a, decision));
    var another_namespace = destination;
    another_namespace.namespace[0] ^= 1;
    try std.testing.expectError(
        error.InvalidTransfer,
        accept(a, another_namespace, frozen, offer, decision),
    );
    var changed_offer = offer;
    changed_offer.value.intent.cut.execution += 1;
    try std.testing.expectError(
        error.SignatureVerificationFailed,
        verify(Offer, a, changed_offer, source),
    );
    var refusal_value = decision.value;
    refusal_value.verdict = .{ .refused = .capacity };
    const refusal = try sign(Decision, a, destination_key, refusal_value);
    try std.testing.expectError(error.OperationConflict, departed.decided(a, refusal));
    const returned = try offered_value.decided(a, refusal);
    try returned.requireLocal(source);
    try std.testing.expectError(error.OperationConflict, returned.decided(a, decision));
    var stale = decision.value;
    stale.epoch += 1;
    try std.testing.expectError(
        error.InvalidTransfer,
        matchDecision(a, offer.value, try sign(Decision, a, destination_key, stale)),
    );
}

test "placement recovers a version four snapshot and rejects truncated version five" {
    const a = std.testing.allocator;
    const ref: state.Reference = .{ .digest = @splat(1), .bytes = 3 };
    const site: Site = .{ .key = @splat(4), .namespace = @splat(5) };
    const intent = placementIntent(site, .{ .key = @splat(6), .namespace = @splat(7) });
    const Legacy = SnapshotFormat(state.ArchiveV4);
    const old: Legacy = .{
        .id = @splat(8),
        .task = intent.subject.task,
        .work = intent.subject.work,
        .frozen = .{ .intent = intent, .manifest = .{
            .version = 4,
            .classification = .private,
            .profile = .offline_copy,
            .task = ref,
            .build = ref,
            .schemas = .{ .items = &.{} },
            .records = .{ .items = &.{} },
            .events = .{ .items = &.{} },
            .operations = .{ .items = &.{} },
            .objects = .{ .items = &.{ref} },
            .certification = .{
                .hold = true,
                .stages = .{ .items = &.{} },
                .fences = .{ .items = &.{} },
                .exposures = .{ .items = &.{} },
            },
        } },
    };
    const bytes = try contracts.encodeOwned(Legacy, a, old);
    defer a.free(bytes);
    var recovered = try decodeSnapshot(a, bytes);
    defer recovered.deinit();
    const frozen = &recovered.value.frozen.?;
    try std.testing.expectEqualDeep(intent, frozen.intent);
    try std.testing.expectEqual(0, frozen.manifest.certification.overlaps.items.len);
    const legacy = try state.ArchiveV4.convert(frozen.manifest);
    try std.testing.expectEqualDeep(old.frozen.?.manifest, legacy);
    try expectPriorSnapshot(recovered.value);
    frozen.manifest.version = 5;
    const pair: state.ArchivePair = .{
        .artifact = @splat(1),
        .compiler = @splat(2),
        .code = @splat(3),
    };
    frozen.manifest.certification.overlaps.items = &.{.{ .pair = pair, .count = 2 }};
    try expectPriorSnapshot(recovered.value);
    const encoded = try encodeSnapshot(a, recovered.value);
    defer a.free(encoded);
    var current = try decodeSnapshot(a, encoded);
    defer current.deinit();
    try std.testing.expectEqualDeep(recovered.value, current.value);
    try std.testing.expectError(error.CorruptState, decodeSnapshot(a, encoded[0..bytes.len]));
    try expectPublisherSnapshot(recovered.value, bytes.len, encoded.len);
}

fn expectPriorSnapshot(snapshot: Snapshot) !void {
    const a = std.testing.allocator;
    const Prior = SnapshotFormat(state.ArchiveV5);
    const expected = try contracts.encodeOwned(Prior, a, try Prior.convert(snapshot));
    defer a.free(expected);
    const bytes = try encodeSnapshot(a, snapshot);
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, expected, bytes);
    var restored = try decodeSnapshot(a, expected);
    defer restored.deinit();
    try std.testing.expectEqualDeep(snapshot, restored.value);
    const padded = try contracts.encodeOwned(Snapshot, a, snapshot);
    defer a.free(padded);
    try std.testing.expectError(error.CorruptState, decodeSnapshot(a, padded));
}

fn expectPublisherSnapshot(snapshot: Snapshot, v4_len: usize, v5_len: usize) !void {
    const a = std.testing.allocator;
    var current = snapshot;
    const manifest = &current.frozen.?.manifest;
    manifest.certification.publishers.items = &.{
        .{ .work = @splat(0), .role = .work },
        .{ .work = @splat(0), .role = .boot },
        .{ .work = @splat(0), .role = .residual },
    };
    try std.testing.expectError(error.InvalidArchive, state.ArchiveV5.convert(manifest.*));
    try std.testing.expectError(error.CorruptState, encodeSnapshot(a, current));
    manifest.version = manifest.certification.requiredVersion();
    try std.testing.expectEqual(6, manifest.version);
    const bytes = try encodeSnapshot(a, current);
    defer a.free(bytes);
    var restored = try decodeSnapshot(a, bytes);
    defer restored.deinit();
    try std.testing.expectEqualDeep(current, restored.value);
    try std.testing.expectError(error.CorruptState, decodeSnapshot(a, bytes[0..v4_len]));
    try std.testing.expectError(error.CorruptState, decodeSnapshot(a, bytes[0..v5_len]));
    manifest.certification.hold = false;
    try std.testing.expectError(error.CorruptState, encodeSnapshot(a, current));
    const unheld = try contracts.encodeOwned(Snapshot, a, current);
    defer a.free(unheld);
    try std.testing.expectError(error.CorruptState, decodeSnapshot(a, unheld));
}
