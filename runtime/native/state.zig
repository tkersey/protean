//! Ordinary, versioned environmental records. Kosmos continuations remain the
//! existing BPI3/PST3/PKO3 artifacts, never native pointers or application phases.
const contracts = @import("protean_contracts");
const std = @import("std");
const json = @import("json.zig");
const occurrence = @import("occurrence.zig");
const Sha256 = @import("protean_content").Sha256;
pub const Digest = occurrence.Digest;
pub const TaskId = occurrence.TaskId;
pub const Name = contracts.Text(128);
pub const Reason = contracts.Text(256);
pub const Reference = @import("protean_content").Reference;
/// Declared host references are the shared source for archive closure and
/// Store retention. Opaque payloads need their registered application codec;
/// byte arrays and JSON never acquire reference meaning from their shape.
pub fn visitReferences(
    a: std.mem.Allocator,
    comptime T: type,
    value: T,
    collector: anytype,
) anyerror!void {
    const workspace = @import("workspace_state.zig");
    if (T == workspace.Runtime) try collector.add(try workspace.runtimeSelection(a, value));
    return visitReferencesAs(T, Reference, value, collector);
}
/// Application codecs supply their exact nominal reference type. Matching
/// field names alone never makes an unrelated application value a reference.
pub inline fn visitReferencesAs(
    comptime T: type,
    comptime Ref: type,
    value: T,
    collector: anytype,
) anyerror!void {
    if (comptime !Referencing(T, Ref).reaches) return;
    if (T == Ref) return collector.add(.{ .digest = value.digest, .bytes = value.bytes });
    if (T == occurrence.Acquired) try collector.reply(value);
    if (T == @import("workspace_state.zig").Observer.Incomplete)
        try collector.observerSource(value.source);
    switch (@typeInfo(T)) {
        .@"struct" => try visitProduct(T, Ref, value, collector),
        .@"union" => try visitSum(T, Ref, value, collector),
        .optional => |info| if (value) |child| try visitReferencesAs(
            info.child,
            Ref,
            child,
            collector,
        ),
        .pointer => |info| if (info.size == .slice and info.child != u8) {
            try visitElements(T, Ref, value, collector);
        },
        .array => |info| if (info.child != u8) {
            try visitElements([]const info.child, Ref, &value, collector);
        },
        else => {},
    }
}

fn visitProduct(comptime T: type, comptime Ref: type, value: T, collector: anytype) anyerror!void {
    @setEvalBranchQuota(100_000);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        try visitReferencesAs(Field, Ref, @field(value, name), collector);
    }
}

fn visitSum(comptime T: type, comptime Ref: type, value: T, collector: anytype) anyerror!void {
    switch (value) {
        inline else => |payload| try visitReferencesAs(@TypeOf(payload), Ref, payload, collector),
    }
}

fn visitElements(
    comptime Slice: type,
    comptime Ref: type,
    elements: Slice,
    collector: anytype,
) anyerror!void {
    const Element = @typeInfo(Slice).pointer.child;
    for (elements) |element| try visitReferencesAs(Element, Ref, element, collector);
}

fn Referencing(comptime T: type, comptime Ref: type) type {
    return struct {
        const reaches: bool = referencing(T, Ref);
    };
}

fn referencing(comptime T: type, comptime Ref: type) bool {
    @setEvalBranchQuota(100_000);
    if (T == Ref) return true;
    const own = T == occurrence.Acquired or T == @import("workspace_state.zig").Observer.Incomplete;
    return switch (@typeInfo(T)) {
        .optional => |info| Referencing(info.child, Ref).reaches or own,
        .pointer => |info| (info.size == .slice and info.child != u8 and
            Referencing(info.child, Ref).reaches) or own,
        .array => |info| (info.child != u8 and Referencing(info.child, Ref).reaches) or own,
        inline .@"struct", .@"union" => |info| blk: {
            var reaches = own;
            for (info.field_types) |Field| reaches = Referencing(Field, Ref).reaches or reaches;
            break :blk reaches;
        },
        else => own,
    };
}

pub fn visitObserverSource(
    a: std.mem.Allocator,
    store: anytype,
    ref: Reference,
    collector: anytype,
) anyerror!void {
    const bytes = try store.object(a, ref, null);
    defer a.free(bytes);
    const T = @import("workspace_state.zig").WorkObservation;
    var decoded = try contracts.decodeOwned(T, a, bytes);
    defer decoded.deinit();
    try collector.typed(T, ref, decoded.value);
}
pub const Outcome = enum { progressed, yielded, requested, completed, failed, cancelled };
pub const Schedule = enum { queued, active, parked };
pub const Status = enum {
    queued,
    running,
    waiting_input,
    parked,
    cancelling,
    blocked,
    unknown,
    completed,
    failed,
    cancelled,
};
/// Portable task records. Source-local retention records are not archive kinds.
pub const RecordKind = enum {
    occurrence,
    question,
    message,
    artifact,
    capture,
    attempt,
    origin,
    reconciliation,
    workspace_program,
    workspace_work,
    workspace_value,
    workspace_view,
    workspace_port,
    workspace_port_reply,
    execution_route,
    workspace_wait,
    workspace_delegation,
    workspace_reply,
    workspace_runtime,
    placement_custody,
    placement_control,
    placement_action,
    placement_move,
    placement_succession,
    root_operation,
    controller_binding,
    controller_interaction,
    controller_succession,
    controller_residual,
    placement_behavior,
    workspace_trial,
    workspace_candidate,
};
pub const Blocker = enum {
    missing_capability,
    denied,
    capacity,
    missing_artifact,
    incompatible_profile,
    unavailable_environment,
    waiting_workspace,
    observation_blocked,
    helper_unavailable,
    credential_unavailable,
    credential_binding_mismatch,
    model_unavailable,
    unsupported_inference_capability,
    chatgpt_sign_in_required,
    chatgpt_plan_usage_disabled,
    certification_suspect,
    certification_mismatch,
    certification_incomplete,
    certification_deferred,
    publication_refused,

    pub fn certification(blocker: ?Blocker) bool {
        return blocker == .certification_deferred or certificationDecided(blocker);
    }

    pub fn held(blocker: ?Blocker) bool {
        return certification(blocker) or blocker == .publication_refused;
    }

    pub fn certificationDecided(blocker: ?Blocker) bool {
        return switch (blocker orelse return false) {
            .certification_suspect,
            .certification_mismatch,
            .certification_incomplete,
            => true,
            else => false,
        };
    }
};

/// Physical controller progress is independent of the last published guest cut.
/// This row is replaced on suspension and cleared atomically with the next cut.
pub const OpenAttempt = struct {
    key: @import("protean_evaluator").AttemptKey,
    artifact: Digest,
    compiler: Digest,
    code: Digest,
    record: Reference,
};
pub const OuterOperation = struct {
    capsule: Reference,
    origin: u64 = 1,
    dependencies: contracts.Vector(Reference, null),
    control: Reference,
    guest_quantum: u64,
    attempt: ?OpenAttempt = null,
    omission: ?@import("protean_evaluator").Omission = null,
    pair: ?CutPair = null,

    pub fn droppedOmission(self: *const OuterOperation) ?@import("protean_evaluator").Omission {
        const held = self.omission orelse return null;
        return held.carried();
    }

    pub fn resumeOmission(self: *const OuterOperation) ?@import("protean_evaluator").Omission {
        if (self.omission) |missing| return missing;
        if (self.attempt != null) return null;
        const prior = self.pair orelse return null;
        return .{
            .pair = .{ .artifact = prior.artifact, .compiler = prior.compiler, .code = prior.code },
            .reason = .evidence_unavailable,
        };
    }

    pub fn validateOrigin(self: *const OuterOperation, revision: u64) error{InvalidArchive}!void {
        if (self.origin == 0 or self.origin >= revision) return error.InvalidArchive;
    }
};
pub const CutClass = enum { transient, deterministic, unclassified };
pub const CutName = struct {
    len: u8 = 0,
    bytes: [64]u8 = @splat(0),

    pub fn of(bytes: []const u8) CutName {
        var name: CutName = .{ .len = @intCast(@min(bytes.len, 64)) };
        @memcpy(name.bytes[0..name.len], bytes[0..name.len]);
        return name;
    }
    pub fn text(self: *const CutName) error{InvalidArchive}![]const u8 {
        if (self.len > self.bytes.len) return error.InvalidArchive;
        const bytes = self.bytes[0..self.len];
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidArchive;
        return bytes;
    }
};
pub const CutPair = struct { artifact: Digest, compiler: Digest, code: Digest };
pub const CutRecord = struct {
    premises: Digest,
    executable: Digest = @splat(0),
    pair: ?CutPair = null,
    refusals: u32 = 0,
    reopens: u32 = 0,
    class: ?CutClass = null,
    cancel: bool = false,
    @"error": CutName = .{},
    reason: CutName = .{},
    at: ?CutAt = null,

    pub fn validateNames(self: *const CutRecord) error{InvalidArchive}!void {
        if (self.at) |position| try position.validate();
        _ = try self.@"error".text();
        _ = try self.reason.text();
    }
};
pub const CutAt = struct {
    capsule: ?Reference = null,
    revision: u64,
    origin: u64 = 1,

    pub fn validate(self: CutAt) error{InvalidArchive}!void {
        if (self.origin == 0 or self.origin > self.revision or
            (self.origin == self.revision and self.capsule != null)) return error.InvalidArchive;
    }

    pub fn advances(self: CutAt, before: CutAt) error{InvalidArchive}!bool {
        try self.validate();
        try before.validate();
        return self.revision > before.revision and
            self.revision - self.origin > before.revision - before.origin;
    }
};
pub const RootOperation = struct {
    id: Digest,
    task: TaskId,
    execution_revision: u64,
    pending: ?OuterOperation,
    cut: ?CutRecord = null,
    floor: ?u64 = null,
};

/// Growing task metadata retains immutable object identities without a count quota.
pub const ControllerBinding = struct {
    id: Digest,
    task: TaskId,
    epoch: u64,
    activated_at: u64 = 1,
    program: Digest,
    image: Reference,
    program_identity: Digest,
    predecessor: ?Digest,
};

pub const ControllerInteraction = struct {
    id: Digest,
    task: TaskId,
    controller: Digest,
    epoch: u64,
    offered: Reference,
    carry: Reference,
    carry_schema: Reference,
    overlay: Reference,
    event_cut: u64,
    next_message: u64,
    policy: Reference,
    model: ?Digest = null,
    handoff: ?Digest = null,
};
pub const ControllerSuccession = struct {
    id: Digest,
    task: TaskId,
    command: Reference,
    predecessor: Digest,
    handoff: Digest,
    checkpoint: Reference,
    outcome: Reference,
    event_cut: u64,
    next_message: u64,
    policy: Reference,
    successor: ?Digest = null,
    converter: ?Digest = null,
    conversion_input: ?Reference = null,
    view_works: contracts.Vector(
        @import("workspace_state.zig").WorkObservation,
        null,
    ) = .{ .items = &.{} },
    conversion_work: ?Digest = null,
    converted: ?Reference = null,
    boot: ?struct { checkpoint: Reference, outcome: Reference } = null,
    phase: enum { preparing, ready, activated, rejected, aborted, blocked, failed },
    diagnostic: ?contracts.controller.Diagnostic = null,
    activation_event: ?u64 = null,
    activated_epoch: ?u64 = null,
    residual: ?Digest = null,
    operator_admission: ?struct {
        revision: u64,
        event: u64,
        occurrence: @import("occurrence.zig").Occurrence,
    } = null,
    cut: ?CutRecord = null,
};
pub const ControllerAdoptionRequest = struct {
    method: Method = .adopt,
    task: TaskId,
    revision: u64,
    command: contracts.workspace.Adoption,
};
pub const ControllerResidual = struct {
    id: Digest,
    task: TaskId,
    controller: Digest,
    succession: Digest,
    initial_checkpoint: Reference,
    checkpoint: Reference,
    outcome: Reference,
    outcome_kind: Outcome,
    current_occurrence: ?Digest,
    execution_revision: u64,
    control_revision: u64 = 1,
    cancellation_applied: bool = false,
    schedule: Schedule = .queued,
    blocker: ?Blocker = null,
    outer_operation: ?OuterOperation = null,
    runtime: ?Reference = null,
    cut: ?CutRecord = null,
    floor: ?u64 = null,
};

pub const ControllerResidualObservation = struct {
    id: Digest,
    task: TaskId,
    controller: Digest,
    succession: Digest,
    initial_checkpoint: Reference,
    checkpoint: Reference,
    outcome: Reference,
    outcome_kind: Outcome,
    current_occurrence: ?Digest,
    execution_revision: u64,
    control_revision: u64,
    cancellation_applied: bool,
    schedule: Schedule,
    blocker: ?Blocker,

    runtime: ?Reference = null,

    pub fn from(value: ControllerResidual) ControllerResidualObservation {
        var result: ControllerResidualObservation = undefined;
        inline for (@typeInfo(
            ControllerResidualObservation,
        ).@"struct".field_names) |field| @field(result, field) = @field(value, field);
        return result;
    }

    pub fn retained(value: ControllerResidualObservation) ControllerResidual {
        var result: ControllerResidual = undefined;
        const fields = @typeInfo(ControllerResidual).@"struct";
        inline for (fields.field_names, fields.field_types, fields.field_attrs) |name, T, attr| {
            @field(result, name) = if (@hasField(ControllerResidualObservation, name))
                @field(value, name)
            else
                comptime attr.defaultValue(T).?;
        }
        return result;
    }
};

pub const ResidualPublication = struct {
    value: ControllerResidualObservation,
    occurrence: ?@import("occurrence.zig").Occurrence,
    cut: ?CutRecord = null,
};

pub const CutPublication = struct { id: Digest, observation: Reference };

pub const SubjectPublication = union(enum) {
    residual: ResidualPublication,
    succession: CutPublication,
    root: CutPublication,

    pub fn residualOf(self: SubjectPublication) ?ResidualPublication {
        return switch (self) {
            .residual => |item| item,
            .succession, .root => null,
        };
    }
};

pub const Task = struct {
    id: TaskId,
    application_id: Name,
    input_schema_id: Name,
    output_schema_id: Name,
    failure_schema_id: Name,
    message_schema_id: Name,
    principal: Name,
    tenant: Name,
    profile_id: Name,
    profile: Reference,
    resources: contracts.Vector(Reference, null) = .{ .items = &.{} },
    image: Reference,
    controller: ?Digest = null,
    controller_epoch: u64 = 0,
    controller_interaction: ?Digest = null,
    controller_succession: ?Digest = null,
    runtime_identity: Digest,
    input: Reference,
    checkpoint: Reference,
    outcome: Reference,
    outcome_kind: Outcome,
    current_occurrence: ?Digest,
    revision: u64,
    execution_revision: u64,
    schedule: Schedule,
    cancellation: ?Reason,
    cancellation_applied: bool,
    blocker: ?Blocker,
    result: ?Reference,
    client_result: ?Reference,
    result_artifact: ?Digest,
    event_floor: u64,
    event_high: u64,
    next_message: u64,
    messages: contracts.Vector(Digest, null),
    inference_attempts: u64,
    inference_request_bytes: u64,
    inference_output_tokens: u64,
    evidence_bytes: u64,
    controller_runtime: ?Reference = null,
    realization_revision: u64 = 0,
    observers_present: bool = false,
    observer_heads: contracts.Vector(Digest, null) = .{ .items = &.{} },

    pub fn terminal(task: @This()) bool {
        return switch (task.outcome_kind) {
            .completed, .failed, .cancelled => true,
            else => false,
        };
    }
};

pub const Method = enum {
    submit,
    message,
    respond,
    cancel,
    @"resume",
    import_checkpoint,
    reconcile,
    workspace,
    adopt,
};
pub const Disposition = enum {
    accepted,
    queued,
    answer_acquired,
    cancellation_requested,
    resumed,
    imported,
    reconciled,
};
pub const Receipt = struct {
    id: Digest,
    client_operation_id: Name,
    method: Method,
    request_digest: Digest,
    task: TaskId,
    revision: u64,
    disposition: Disposition,
    message: ?Digest = null,
    question: ?Digest = null,
    reconciliation: ?Digest = null,
    workspace: ?Digest = null,
    workspace_kind: ?@FieldType(contracts.workspace.Ref, "kind") = null,
    workspace_observation: ?Reference = null,

    // A child move can make cleanup necessary after a terminal cancel did nothing.
    // Only the receipt installing that late intent records acceptance.
    pub fn startsTerminalCancellation(self: Receipt) bool {
        return self.method == .cancel and self.disposition == .accepted;
    }

    pub fn publicDisposition(self: Receipt) Disposition {
        return if (self.startsTerminalCancellation()) .cancellation_requested else self.disposition;
    }
};

pub const Question = struct {
    id: Digest,
    task: TaskId,
    occurrence: Digest,
    revision: u64,
    request_digest: Digest,
    pending_digest: Digest,
    answer_schema_id: Name,
    answer_schema_digest: Digest,
    request: Reference,
    prompt: Reference,
    answer: ?Reference,
    receipt: ?Receipt,
    retired: bool,
};

pub const MessageDisposition = enum { queued, acquired, consumed, not_consumed };
pub const Message = struct {
    id: Digest,
    task: TaskId,
    ordinal: u64,
    schema_id: Name,
    value: Reference,
    disposition: MessageDisposition,
    occurrence: ?Digest,
};

/// The immutable part of a question's public projection survives retirement.
/// The caller supplies the retained prompt object, never a current pending slot.
pub fn questionPromptReference(a: std.mem.Allocator, question: Question) !json.Value {
    var ref = json.object();
    const digest = try a.dupe(u8, &std.fmt.bytesToHex(question.prompt.digest, .lower));
    try json.put(a, &ref, "artifact_id", json.string(digest));
    try json.put(a, &ref, "sha256", json.string(digest));
    try json.put(
        a,
        &ref,
        "bytes",
        json.string(try std.fmt.allocPrint(a, "{d}", .{question.prompt.bytes})),
    );
    try json.put(a, &ref, "media_type", json.string("application/json"));
    try json.put(a, &ref, "schema_id", json.string("agent-native-question-prompt.v1"));
    try json.put(a, &ref, "retention", json.string("state-namespace"));
    try json.put(
        a,
        &ref,
        "question_id",
        json.string(try a.dupe(u8, &std.fmt.bytesToHex(question.id, .lower))),
    );
    return ref;
}

pub fn questionData(a: std.mem.Allocator, question: Question, prompt: []const u8) !json.Value {
    var result = json.object();
    try json.put(
        a,
        &result,
        "question_id",
        json.string(try a.dupe(u8, &std.fmt.bytesToHex(question.id, .lower))),
    );
    try json.put(
        a,
        &result,
        "question_revision",
        json.string(try std.fmt.allocPrint(a, "{d}", .{question.revision})),
    );
    try json.put(
        a,
        &result,
        "request_digest",
        json.string(try a.dupe(u8, &std.fmt.bytesToHex(question.request_digest, .lower))),
    );
    try json.put(
        a,
        &result,
        "answer_schema_id",
        json.string(try a.dupe(u8, question.answer_schema_id.bytes)),
    );
    // Prompt bytes come from the owner's canonical JSON presentation. Do not
    // materialize a second large value just to choose a bounded public view.
    if (prompt.len <= json.payload_limits.bytes) {
        const parsed = json.parse(a, prompt, json.payload_limits) catch |err| switch (err) {
            error.Capacity => null,
            else => return err,
        };
        if (parsed) |inline_prompt| {
            try json.put(a, &result, "prompt", inline_prompt.value);
            if (try json.fits(a, result, json.payload_limits)) return result;
            _ = result.object.swapRemove("prompt");
        }
    }
    try json.put(a, &result, "prompt_ref", try questionPromptReference(a, question));
    return result;
}

pub fn messageData(
    a: std.mem.Allocator,
    message: Message,
    disposition: MessageDisposition,
) !json.Value {
    var result = json.object();
    try json.put(
        a,
        &result,
        "message_id",
        json.string(try a.dupe(u8, &std.fmt.bytesToHex(message.id, .lower))),
    );
    try json.put(
        a,
        &result,
        "ordinal",
        json.string(try std.fmt.allocPrint(a, "{d}", .{message.ordinal})),
    );
    try json.put(a, &result, "disposition", json.string(@tagName(disposition)));
    return result;
}

pub const EventType = enum {
    accepted,
    input_required,
    input_accepted,
    message_queued,
    message_consumed,
    message_not_consumed,
    cancellation_requested,
    parked,
    resumed,
    blocked,
    delivery_unknown,
    completed,
    failed,
    cancelled,
    imported,
    reconciled,
    workspace,
    workspace_progress,
    workspace_read,
    controller,
    controller_requested,
    execution,
    preparation,
    preparation_rejected,
    cut,
};
pub const ControllerReadCut = struct {
    event_watermark: u64,
    execution_revision: u64,

    pub fn from(task: Task) ControllerReadCut {
        return .{
            .event_watermark = task.event_high,
            .execution_revision = task.execution_revision,
        };
    }
};

pub const Event = struct {
    task: TaskId,
    seq: u64,
    revision: u64,
    kind: EventType,
    /// An admitted public projection. Raw provider captures and checkpoints do
    /// not enter this field or acquire artifact-read permission by their digest.
    data: contracts.Bytes(48 * 1024),
    /// Native publication bindings, separate from the public event projection.
    /// Snapshots still require checkpoint, occurrence, and provenance validation.
    workspace_publications: contracts.Vector(WorkPublication, null) = .{ .items = &.{} },
    workspace_command: ?Reference = null,
    subject_publications: contracts.Vector(SubjectPublication, null) = .{ .items = &.{} },
    controller_read: ?ControllerReadCut = null,
    root_publication: ?RootPublication = null,
    preparation_attempt: ?Reference = null,
    preparation_rejection: ?PreparationRejection = null,

    pub fn childBlockRevision(self: *const Event) ?u64 {
        if (self.kind != .workspace and self.kind != .workspace_progress) return null;
        for (self.workspace_publications.items) |*work| {
            if (work.control.blocker == .publication_refused) return self.revision;
        }
        for (self.subject_publications.items) |*subject| {
            if (subject.* == .residual and subject.residual.value.blocker == .publication_refused)
                return self.revision;
        }
        return null;
    }

    pub const Block = union(enum) {
        root,
        refusal,
        cleanup: struct { residual: Digest, control: u64, premises: Digest },
    };

    pub fn block(self: *const Event, a: std.mem.Allocator) !Block {
        std.debug.assert(self.kind == .blocked);
        var parsed = try json.parse(a, self.data.bytes, .{});
        defer parsed.deinit();
        const data = parsed.value;
        if (json.get(data, "error") == null or json.get(data, "class") == null or
            json.get(data, "count") == null) return .root;
        if (data.object.count() == 3) return .refusal;
        const residual = json.get(data, "residual") orelse return .root;
        if (data.object.count() != 6) return .root;
        const control = json.get(data, "control") orelse return .root;
        const premises = json.get(data, "premises") orelse return .root;
        return .{ .cleanup = .{
            .residual = try blockDigest(residual),
            .control = json.decimal(u64, control) catch return error.InvalidArchive,
            .premises = try blockDigest(premises),
        } };
    }

    fn blockDigest(value: json.Value) !Digest {
        const text = json.text(value) catch return error.InvalidArchive;
        var id: Digest = undefined;
        if (text.len != 2 * id.len) return error.InvalidArchive;
        _ = std.fmt.hexToBytes(&id, text) catch return error.InvalidArchive;
        return id;
    }
};

pub const PreparationRejection = struct {
    occurrence: occurrence.Occurrence,
    controller_context: ?ControllerContext,
};

pub const RootCut = struct {
    controller: ?Digest,
    checkpoint: Digest,

    pub fn from(task: Task) RootCut {
        return .{ .controller = task.controller, .checkpoint = task.checkpoint.digest };
    }
};

pub const RootPublication = struct {
    before: RootCut,
    outcome: union(enum) { committed: RootCut, abandoned: ?u64 },

    pub fn after(self: RootPublication) RootCut {
        return switch (self.outcome) {
            .committed => |cut| cut,
            .abandoned => self.before,
        };
    }
};

pub const RootHistory = struct {
    advances: u64 = 0,
    origin: ?u64,
    event_watermark: u64,
    current: ?RootCut = null,
    advance_revision: u64 = 0,
    previous_revision: u64 = 0,
    advance: enum { committed, abandoned } = .committed,
    wakes_only: bool = false,
    cancellation_requested: bool = false,

    pub fn init(task: Task) RootHistory {
        return .{
            .origin = if (task.event_floor == 1) 0 else null,
            .event_watermark = task.event_floor -| 1,
        };
    }

    pub fn observeRevision(self: *RootHistory, execution_revision: u64) !void {
        const origin = std.math.sub(u64, execution_revision, self.advances) catch
            return error.InvalidArchive;
        if (self.origin) |expected| if (origin != expected) return error.InvalidArchive;
        self.origin = origin;
    }

    pub fn observeCut(self: *RootHistory, cut: RootCut) !void {
        if (self.current) |expected| if (!contracts.eql(expected, cut)) return error.InvalidArchive;
        self.current = cut;
    }

    pub fn observeRead(self: *RootHistory, read: ControllerReadCut) !void {
        if (read.event_watermark != self.event_watermark) return error.InvalidArchive;
        try self.observeRevision(read.execution_revision);
    }

    pub fn waking(self: *const RootHistory, revision: u64) bool {
        return self.wakes_only and revision == self.advance_revision;
    }

    fn followAdvance(self: *RootHistory, event: Event) !void {
        if (self.advance_revision == 0 or self.previous_revision != event.revision or
            event.controller_read != null or
            event.workspace_command != null or event.workspace_publications.items.len != 0)
            return error.InvalidArchive;
        const subjects = event.subject_publications.items;
        if (!self.wakes_only) {
            if (self.advance == .abandoned) {
                if (event.kind == .cancellation_requested and subjects.len == 0) {
                    self.wakes_only = true;
                    return;
                }
                if (!self.cancellation_requested) return error.InvalidArchive;
            } else if (subjects.len == 0) return switch (event.kind) {
                .message_consumed, .message_not_consumed, .completed, .failed, .cancelled => {},
                else => error.InvalidArchive,
            };
        }
        if (event.kind != .workspace_progress or subjects.len != 1) return error.InvalidArchive;
        const item = subjects[0].residualOf() orelse return error.InvalidArchive;
        const pending = item.occurrence orelse return error.InvalidArchive;
        const value = item.value;
        if (value.schedule != .queued or value.blocker != null or !value.cancellation_applied or
            pending.state != .ready or pending.work != null or
            !contracts.eql(value.current_occurrence, pending.id) or
            !contracts.eql(pending.residual, value.id) or !contracts.eql(value.task, event.task) or
            !contracts.eql(pending.task, event.task)) return error.InvalidArchive;
        self.wakes_only = true;
    }

    pub fn observe(self: *RootHistory, event: Event) !void {
        if (event.seq != (std.math.add(u64, self.event_watermark, 1) catch
            return error.InvalidArchive)) return error.InvalidArchive;
        if ((event.kind == .preparation) != (event.preparation_attempt != null))
            return error.InvalidArchive;
        if ((event.kind == .preparation_rejected) != (event.preparation_rejection != null))
            return error.InvalidArchive;
        const advances = event.kind == .execution or event.kind == .controller;
        if (advances != (event.root_publication != null)) return error.InvalidArchive;
        if (event.controller_read) |read| {
            if (advances) return error.InvalidArchive;
            try self.observeRead(read);
        }
        if (event.root_publication) |publication| {
            if (event.revision <= self.previous_revision) return error.InvalidArchive;
            const same_controller = contracts.eql(
                publication.before.controller,
                publication.after().controller,
            );
            if (same_controller != (event.kind == .execution)) return error.InvalidArchive;
            if (event.kind == .execution and (event.workspace_command != null or
                event.workspace_publications.items.len != 0 or
                event.subject_publications.items.len != 0)) return error.InvalidArchive;
            if (event.kind == .controller) {
                if (event.subject_publications.items.len != 1) return error.InvalidArchive;
                const published = event.subject_publications.items[0].residualOf() orelse
                    return error.InvalidArchive;
                const residual = published.value;
                try self.observeRevision(residual.execution_revision);
                if (!std.meta.eql(
                    publication.before.controller,
                    @as(?Digest, residual.controller),
                ) or
                    !std.meta.eql(
                        publication.before.checkpoint,
                        residual.initial_checkpoint.digest,
                    ))
                    return error.InvalidArchive;
            }
            try self.observeCut(publication.before);
            self.current = publication.after();
            self.advance = if (publication.outcome == .abandoned) .abandoned else .committed;
            self.wakes_only = false;
            self.advances = std.math.add(u64, self.advances, 1) catch
                return error.InvalidArchive;
            self.advance_revision = event.revision;
        } else if (event.revision == self.advance_revision) try self.followAdvance(event);

        if (event.kind == .cancellation_requested) self.cancellation_requested = true;
        self.previous_revision = event.revision;
        self.event_watermark = event.seq;
    }

    pub fn finish(self: *RootHistory, task: Task) !void {
        if (self.event_watermark != task.event_high) return error.InvalidArchive;
        try self.observeRevision(task.execution_revision);
        if (task.event_floor == 0 or self.origin.? > task.event_floor - 1)
            return error.InvalidArchive;
        try self.observeCut(.from(task));
    }
};

pub const WorkPublication = struct {
    work: Digest,
    execution_revision: u64,
    control_revision: u64,
    runtime: ?Reference = null,
    realization_revision: u64 = 0,
    runtime_capsule: ?Reference = null,
    runtime_trace: bool = false,
    outer_operation: ?Reference = null,
    checkpoint: ?Reference = null,
    observation: Digest,
    control: @import("workspace_state.zig").ControlObservation,
    observer: ?@import("workspace_state.zig").Observer = null,
    guard: ?@import("workspace_state.zig").Guard = null,
    guest_work: u64 = 0,
    outer_cursor: @import("workspace_state.zig").OuterCursor = .{},
};

pub const Artifact = struct {
    id: Digest,
    task: ?TaskId,
    value: Reference,
    media_type: contracts.Text(128),
    schema_id: ?Name,
};

pub const CaptureDisposition = enum {
    complete,
    definitely_not_sent,
    unknown,
    operator_disposed,

    pub fn hasResponse(self: CaptureDisposition) bool {
        return self == .complete or self == .operator_disposed;
    }
};
pub const AttemptOperation = enum { environment, workspace_build, frozen_capture };
pub const ControllerContext = struct {
    epoch: u64,
    event_cut: u64,
    next_message: u64,
    overlay: Reference,
};
pub const Attempt = struct {
    id: Digest,
    task: TaskId,
    occurrence: Digest,
    request: Reference,
    profile: Reference,
    capability: Name,
    inference: bool,
    prepared: ?Reference = null,
    operation: AttemptOperation = .environment,
    controller_context: ?ControllerContext = null,
    controller_read: ?ControllerReadCut = null,
    dispatch_checkpoint: ?Reference = null,
    preparation_cut: ?u64 = null,
};
pub const Capture = struct {
    task: TaskId,
    occurrence: Digest,
    attempt: Digest,
    request: Reference,
    response: ?Reference,
    disposition: CaptureDisposition,
    /// Published with occurrence settlement. Archive traversal follows every
    /// replay object instead of guessing references inside opaque reply bytes.
    projection: ?struct {
        reply: Reference,
        objects: contracts.Vector(Reference, null),
        output_tokens: ?u64,
    } = null,
    reconciliation: ?Digest = null,
};

/// Recovery is a new observation about one original attempt. The original
/// ambiguous occurrence and every predecessor body remain private audit roots.
pub const RecoveryRequest = enum { rederive, lookup };
pub const Reconciliation = struct {
    version: u32 = 1,
    id: Digest,
    task: TaskId,
    client_operation_id: Name,
    request_digest: Digest,
    admission_revision: u64,
    occurrence: Digest,
    attempt: Digest,
    original_occurrence: Reference,
    original_attempt: Reference,
    original_capture: ?Reference = null,
    request: Reference,
    prepared: ?Reference,
    profile: Reference,
    resources: contracts.Vector(Reference, null),
    capability: Name,
    mechanism: Name,
    mechanism_version: u32,
    provenance: enum { none, rederived, authentic, authoritative },
    outcome: union(enum) {
        unresolved: enum { unsupported, unavailable, interrupted, inconclusive, rejected },
        capture_admitted: Reference,
        reply_settled: Reference,
        pending,
        not_sent: Reference,
    },
    previous: ?Reference = null,
    selection: RecoveryRequest = .rederive,
    owner_epoch: ?Digest = null,
    evidence: ?Reference = null,
};

/// Decode historical owners instead of trusting dependency rows or treating
/// their content hashes as sufficient proof of the retained closure.
pub fn visitReconciliationHistory(
    a: std.mem.Allocator,
    store: anytype,
    initial: Reconciliation,
    collector: anytype,
) anyerror!void {
    var retained: ?contracts.Decoded(Reconciliation) = null;
    defer if (retained) |*decoded| decoded.deinit();
    var next: ?Reconciliation = initial;
    while (next) |current| {
        const prior = try visitReconciliationNode(a, store, current, collector);
        if (retained) |*decoded| decoded.deinit();
        retained = prior;
        next = if (prior) |decoded| decoded.value else null;
    }
}

fn visitReconciliationNode(
    a: std.mem.Allocator,
    store: anytype,
    current: Reconciliation,
    collector: anytype,
) anyerror!?contracts.Decoded(Reconciliation) {
    if (current.version != 1 or current.admission_revision == 0) return error.CorruptState;
    try visitReconciliationSources(a, store, current, collector);
    try validateReconciliationOutcome(current);
    if (current.previous) |ref| {
        const bytes = try store.object(a, ref, null);
        defer a.free(bytes);
        var prior = try contracts.decodeOwned(Reconciliation, a, bytes);
        errdefer prior.deinit();
        // The transition graph is acyclic: pending -> completed, and then
        // capture_admitted -> reply_settled. No history-depth quota is needed.
        if (prior.value.outcome == .pending) {
            if (current.outcome == .pending or
                (current.outcome == .reply_settled and
                    current.selection != .rederive))
                return error.CorruptState;
        } else if (prior.value.outcome == .capture_admitted) {
            if (current.outcome != .reply_settled or
                current.provenance != prior.value.provenance or
                !std.meta.eql(
                    current.evidence,
                    prior.value.evidence,
                )) return error.CorruptState;
        } else return error.CorruptState;
        var normalized = current;
        normalized.outcome = prior.value.outcome;
        normalized.previous = prior.value.previous;
        normalized.provenance = prior.value.provenance;
        normalized.evidence = prior.value.evidence;
        const expected = try contracts.encodeOwned(Reconciliation, a, normalized);
        defer a.free(expected);
        if (!std.mem.eql(u8, expected, bytes)) return error.CorruptState;
        try collector.typed(Reconciliation, ref, prior.value);
        return prior;
    }
    return null;
}

pub fn controllerExecutionIdentity(id: TaskId) Digest {
    var hash = Sha256.init(.{});
    hash.update("protean.controller.outer.v1\x00");
    hash.update(&id);
    var result: Digest = undefined;
    hash.final(&result);
    return result;
}

/// An operation receipt retains the exact observation returned at admission,
/// including historical work checkpoints superseded by later execution.
pub fn visitWorkspaceReceipt(
    a: std.mem.Allocator,
    store: anytype,
    receipt: Receipt,
    collector: anytype,
) anyerror!void {
    if (receipt.method != .workspace) {
        if (receipt.workspace != null or
            receipt.workspace_kind != null or
            receipt.workspace_observation != null)
            return error.CorruptState;
        return;
    }
    const id = receipt.workspace orelse return error.CorruptState;
    const ref = receipt.workspace_observation orelse return error.CorruptState;
    const kind = receipt.workspace_kind orelse return error.CorruptState;
    const bytes = try store.object(a, ref, null);
    defer a.free(bytes);
    const w = @import("workspace_state.zig");
    inline for (.{
        .{ .program, w.ProgramArtifact },
        .{ .work, w.WorkObservation },
        .{ .value, w.ValueArtifact },
        .{ .view, w.ViewArtifact },
        .{ .runtime, w.Runtime },
        .{ .residual, ControllerResidual },
        .{ .controller, w.ControllerRealization },
        .{ .candidate, w.SemanticObservation },
    }) |entry| {
        if (kind == entry[0]) {
            const T = entry[1];
            var decoded = try contracts.decodeOwned(T, a, bytes);
            defer decoded.deinit();
            try validateWorkspaceReceiptValue(T, a, decoded.value, id, receipt, ref);
            try collector.typed(T, ref, decoded.value);
            return;
        }
    }
    return error.CorruptState;
}

pub fn visitWorkspaceEvent(
    a: std.mem.Allocator,
    store: anytype,
    event_ref: Reference,
    event: Event,
    collector: anytype,
) anyerror!void {
    for (event.subject_publications.items) |subject| switch (subject) {
        .residual => {},
        inline .root, .succession => |cut, kind| {
            const T = if (kind == .root) RootOperation else ControllerSuccession;
            const bytes = try store.object(a, cut.observation, null);
            defer a.free(bytes);
            var snapshot = try contracts.decodeOwned(T, a, bytes);
            defer snapshot.deinit();
            if (!contracts.eql(snapshot.value.task, event.task) or
                !contracts.eql(snapshot.value.id, cut.id)) return error.CorruptState;
            try collector.typed(T, cut.observation, snapshot.value);
        },
    };
    for (event.workspace_publications.items) |publication| {
        const ref = try store.objectReference(publication.observation, null);
        const bytes = try store.object(a, ref, null);
        defer a.free(bytes);
        const T = @import("workspace_state.zig").WorkObservation;
        var decoded = try contracts.decodeOwned(T, a, bytes);
        defer decoded.deinit();
        if (!std.meta.eql(decoded.value.work.task, event.task) or
            !std.meta.eql(decoded.value.work.id, publication.work)) return error.CorruptState;
        try collector.typed(Reference, event_ref, ref);
        try collector.typed(T, ref, decoded.value);
    }
    const ref = event.workspace_command orelse return;
    const bytes = try store.object(a, ref, null);
    defer a.free(bytes);
    const T = @import("workspace_state.zig").PublicationCommand;
    var decoded = try contracts.decodeOwned(T, a, bytes);
    defer decoded.deinit();
    try collector.typed(T, ref, decoded.value);
}

pub const Origin = struct {
    id: Digest,
    task: TaskId,
    build: Reference,
    native_identity: Digest,
    source_revision: u64,
    transfer: ?Digest = null,
};

/// Environmental archive metadata uses the existing ordinary Protean codec.
/// Its payload objects retain their canonical image/state/value bytes.
pub const ArchiveRecord = struct { kind: RecordKind, id: Digest, body: Reference };
pub const ArchiveEvent = struct { seq: u64, revision: u64, body: Reference };
pub const ArchiveOperation = struct { key: Name, request: Digest, body: Reference };
pub const ArchiveSchema = struct { name: Name, definition: Reference };
pub const ArchivePair = struct { artifact: Digest, compiler: Digest, code: Digest };
pub const ArchiveWitness = struct { issuer: u64, sequence: u64, step: u64, field: u64 };
pub const ArchiveFence = struct { pair: ArchivePair, witness: ArchiveWitness };
pub const ArchiveExposure = struct {
    work: ?Digest,
    pair: ArchivePair,
    uses: u64,
    fixed: @import("certification.zig").Unchecked,
    shared: u64 = 0,
    replay: ?@import("certification.zig").ExposureWindow.Entry = null,
    suspect: bool,
    witness: ArchiveWitness,
};
pub const ArchiveStage = struct {
    child: ?ArchivePublisher,
    key: ?@import("certification.zig").Id = null,
};
pub const ArchivePublisher = struct { work: Digest, role: enum { work, boot, residual } };
pub const ArchiveDrop = struct {
    child: ?ArchivePublisher,
    scope: @import("certification.zig").DropScope,
    report: @import("protean_evaluator").Omission,
};
pub const ArchiveCertification = struct {
    hold: bool,
    stages: contracts.Vector(ArchiveStage, null),
    fences: contracts.Vector(ArchiveFence, null),
    exposures: contracts.Vector(ArchiveExposure, null),
    drops: contracts.Vector(ArchiveDrop, null) = .{ .items = &.{} },

    pub fn stagesHeld(self: ArchiveCertification) bool {
        return self.hold or self.stages.items.len == 0;
    }
};

pub const Archive = struct {
    pub const wire_version: u32 = 11;

    version: u32,
    classification: enum { private },
    profile: enum { offline_copy },
    task: Reference,
    build: Reference,
    schemas: contracts.Vector(ArchiveSchema, null),
    records: contracts.Vector(ArchiveRecord, null),
    events: contracts.Vector(ArchiveEvent, null),
    operations: contracts.Vector(ArchiveOperation, null),
    objects: contracts.Vector(Reference, null),
    certification: ArchiveCertification,

    pub fn validateFormat(self: *const Archive) error{ NonPortable, InvalidArchive }!void {
        if (self.version != wire_version) return error.NonPortable;
        try @import("certification_archive.zig").validate(self.certification);
    }
};

test "the reference visitor walks under-aligned slices in declared order" {
    const Held = struct {
        first: Reference,
        loose: []align(1) const Reference,
        choice: union(enum) { none, one: Reference },
        maybe: ?Reference,
        pair: [2]Reference,
    };
    var references: [7]Reference = undefined;
    for (&references, 0..) |*ref, index| ref.* = .{ .digest = @splat(@intCast(index)), .bytes = 1 };
    var bytes: [2 * @sizeOf(Reference) + 1]u8 align(@alignOf(Reference)) = undefined;
    const many: [*]align(1) Reference = @ptrCast(bytes[1..].ptr);
    many[0] = references[1];
    many[1] = references[2];
    const value: Held = .{
        .first = references[0],
        .loose = many[0..2],
        .choice = .{ .one = references[3] },
        .maybe = references[4],
        .pair = .{ references[5], references[6] },
    };
    var seen: [7]u8 = undefined;
    var collector = struct {
        seen: []u8,
        count: usize = 0,
        pub fn add(self: *@This(), ref: Reference) !void {
            self.seen[self.count] = ref.digest[0];
            self.count += 1;
        }
    }{ .seen = &seen };
    try visitReferencesAs(Held, Reference, value, &collector);
    try std.testing.expectEqual(seen.len, collector.count);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 6 }, &seen);
}

test "task metadata retains resource and input identities past former capacities" {
    const a = std.testing.allocator;
    const references: [65]Reference = @splat(.{ .digest = @splat(7), .bytes = 3 });
    const messages: [17]Digest = @splat(@splat(8));
    var task = std.mem.zeroes(Task);
    task.resources.items = &references;
    task.messages.items = &messages;
    const bytes = try contracts.encodeOwned(Task, a, task);
    defer a.free(bytes);
    var decoded = try contracts.decodeOwned(Task, a, bytes);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(task.resources, decoded.value.resources);
    try std.testing.expectEqualDeep(task.messages, decoded.value.messages);
}

fn visitReconciliationSources(
    a: std.mem.Allocator,
    store: anytype,
    current: Reconciliation,
    collector: anytype,
) !void {
    const occurrence_bytes = try store.object(a, current.original_occurrence, null);
    defer a.free(occurrence_bytes);
    var original = try contracts.decodeOwned(occurrence.Occurrence, a, occurrence_bytes);
    defer original.deinit();
    if (!std.meta.eql(original.value.task, current.task) or !std.meta.eql(
        original.value.id,
        current.occurrence,
    ) or original.value.state != .unknown or !std.meta.eql(
        original.value.state.unknown.id,
        current.attempt,
    ) or !std.meta.eql(
        original.value.request_object,
        current.request,
    )) return error.CorruptState;
    try collector.typed(occurrence.Occurrence, current.original_occurrence, original.value);
    const attempt_bytes = try store.object(a, current.original_attempt, null);
    defer a.free(attempt_bytes);
    var attempt = try contracts.decodeOwned(Attempt, a, attempt_bytes);
    defer attempt.deinit();
    if (!std.meta.eql(attempt.value.task, current.task) or
        !std.meta.eql(attempt.value.id, current.attempt) or
        !std.meta.eql(attempt.value.occurrence, current.occurrence) or
        !std.meta.eql(attempt.value.request, current.request) or
        !std.meta.eql(attempt.value.prepared, current.prepared) or
        !std.meta.eql(attempt.value.profile, current.profile) or
        !std.mem.eql(
            u8,
            attempt.value.capability.bytes,
            current.capability.bytes,
        )) return error.CorruptState;
    try collector.typed(Attempt, current.original_attempt, attempt.value);
    try visitReconciliationCapture(a, store, current, collector);
}

fn validateReconciliationOutcome(current: Reconciliation) !void {
    if (current.selection == .rederive and current.evidence != null) return error.CorruptState;
    switch (current.outcome) {
        .pending => if (current.owner_epoch == null or
            current.provenance != .none or
            current.previous != null or
            current.evidence != null)
            return error.CorruptState,
        .unresolved => if (current.provenance != .none) return error.CorruptState,
        .capture_admitted, .reply_settled => {
            const provenance: @FieldType(
                Reconciliation,
                "provenance",
            ) = if (current.selection == .rederive) .rederived else .authentic;
            if (current.provenance != provenance) return error.CorruptState;
            if (current.owner_epoch == null) return error.CorruptState;
            if (current.outcome == .capture_admitted and
                current.prepared == null)
                return error.CorruptState;
            if (current.selection == .lookup and
                (current.evidence == null or
                    current.owner_epoch == null))
                return error.CorruptState;
        },
        .not_sent => |proof| if (current.selection != .lookup or
            current.provenance != .authoritative or
            current.evidence == null or
            !std.meta.eql(
                proof,
                current.evidence.?,
            ) or current.owner_epoch == null) return error.CorruptState,
    }
    if (current.outcome != .pending and
        current.owner_epoch != null and
        current.previous == null)
        return error.CorruptState;
}

fn visitReconciliationCapture(
    a: std.mem.Allocator,
    store: anytype,
    current: Reconciliation,
    collector: anytype,
) !void {
    if (current.original_capture) |ref| {
        const bytes = try store.object(a, ref, null);
        defer a.free(bytes);
        var captured = try contracts.decodeOwned(Capture, a, bytes);
        defer captured.deinit();
        if (!std.meta.eql(captured.value.task, current.task) or
            !std.meta.eql(captured.value.attempt, current.attempt) or
            !std.meta.eql(
                captured.value.occurrence,
                current.occurrence,
            ) or current.prepared == null or !std.meta.eql(
            captured.value.request,
            current.prepared.?,
        ) or captured.value.projection != null) return error.CorruptState;
        try collector.typed(Capture, ref, captured.value);
    }
}

fn validateWorkspaceReceiptValue(
    comptime T: type,
    a: std.mem.Allocator,
    value: T,
    id: Digest,
    receipt: Receipt,
    ref: Reference,
) !void {
    const w = @import("workspace_state.zig");
    if (T == w.WorkObservation) {
        const work = value.work;
        if (!std.meta.eql(work.id, id) or
            !std.meta.eql(work.task, receipt.task))
            return error.CorruptState;
        if (value.occurrence) |pending| {
            if (!std.meta.eql(work.current_occurrence, pending.id) or
                !std.meta.eql(pending.task, work.task) or
                !std.meta.eql(pending.work, work.id))
                return error.CorruptState;
        } else if (work.current_occurrence != null) return error.CorruptState;
    } else if (T == ControllerResidual) {
        if (!std.meta.eql(value.id, id) or !std.meta.eql(
            value.task,
            receipt.task,
        )) return error.CorruptState;
    } else if (T == w.Runtime) {
        const selection = try w.runtimeSelection(a, value);
        if (!contracts.eql(selection.digest, id) or !contracts.eql(
            value.task,
            receipt.task,
        )) return error.CorruptState;
    } else if (T == w.ControllerRealization) {
        if (!std.meta.eql(
            controllerExecutionIdentity(receipt.task),
            id,
        )) return error.CorruptState;
    } else if (T == w.SemanticObservation) {
        const expected = if (value.candidate) |candidate|
            candidate.digest
        else
            ref.digest;
        if (!std.meta.eql(expected, id)) return error.CorruptState;
    } else if (!std.meta.eql(ref.digest, id)) return error.CorruptState;
}
