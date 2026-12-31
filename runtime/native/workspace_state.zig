//! Workspace records are custody and observation, never an executable plan.
const contracts = @import("protean_contracts");
const state = @import("state.zig");
const std = @import("std");
const Sha256 = @import("protean_content").Sha256;

pub fn custodyId(a: std.mem.Allocator, task: state.TaskId, content: state.Digest) !state.Digest {
    const Key = struct { task: state.TaskId, program: state.Digest };
    const bytes = try contracts.encodeOwned(Key, a, .{ .task = task, .program = content });
    defer a.free(bytes);
    var hash = Sha256.init(.{});
    hash.update("agent.native.operation.v1\x00");
    hash.update(bytes);
    var result: state.Digest = undefined;
    hash.final(&result);
    return result;
}

pub const Subject = struct {
    task: state.TaskId,
    work: ?state.Digest = null,
    residual: ?state.Digest = null,
};
/// Every occurrence has one immutable execution owner and exact image. This
/// remains valid when the parent journal or the physical resident changes.
pub const ExecutionRoute = struct {
    id: state.Digest,
    task: state.TaskId,
    work: ?state.Digest,
    image: state.Reference,
    program_identity: state.Digest,
    controller: ?state.Digest = null,
    controller_epoch: ?u64 = null,
    interaction: ?state.Digest = null,
    residual: ?state.Digest = null,
    port: ?state.Reference = null,
    delegation: ?state.Reference = null,
};
pub const Wait = struct {
    id: state.Digest,
    task: state.TaskId,
    request: state.Reference,
    selection: @FieldType(contracts.workspace.Work, "wait"),
};

pub const Operation = enum {
    build,
    start,
    control,
    interact,
    specialize,
    realize,
    request_cut,
    pump,
    derive,
    validate,
    observe,
    stop_observing,
};
pub const Command = union(enum) {
    advance,
    park,
    delegate: RunPolicy,
    cancel: state.Reason,
    cancel_unknown: struct {
        occurrence: state.Digest,
        attempt: state.Digest,
        reason: state.Reason,
    },

    pub fn isCancellation(self: Command) bool {
        return self.cancellationReason() != null;
    }

    pub fn cancellationReason(self: Command) ?state.Reason {
        return switch (self) {
            .cancel => |reason| reason,
            .cancel_unknown => |selected| selected.reason,
            .advance, .park, .delegate => null,
        };
    }
};

pub const ResidualDisposition = struct {
    occurrence: state.Digest,
    attempt: state.Digest,
    value: contracts.Bytes(null),
};

pub const ResidualCommand = union(enum) {
    advance,
    park,
    delegate: RunPolicy,
    cancel: state.Reason,
    dispose: ResidualDisposition,
    infer_once: struct { occurrence: state.Digest, operation: [64]u8 },

    pub fn from(command: Command) !ResidualCommand {
        return switch (command) {
            .cancel_unknown => error.InvalidControl,
            inline else => |payload, tag| @unionInit(ResidualCommand, @tagName(tag), payload),
        };
    }
};

pub const RunPolicy = contracts.workspace.Policy;

/// Content identity excludes task custody. Interfaces are canonical Horos
/// descriptors derived from the admitted image, not model-supplied assertions.
pub const ProgramArtifact = struct {
    version: u32 = 2,
    source: state.Reference,
    source_kind: enum {
        source_records,
        component_recipe,
        instrument_model,
        instrument_snapshot,
        source_derivation,
    },
    construction_contract: state.Name,
    authoring_identity: state.Digest,
    image: state.Reference,
    input_schema: state.Reference,
    result_schema: state.Reference,
    failure_schema: state.Reference,
    catalog: ?state.Reference = null,
    exposures: contracts.Vector(contracts.workspace.Exposure, null) = .{ .items = &.{} },
    ports: contracts.Vector(PortInterface, null) = .{ .items = &.{} },
    controller: ?contracts.controller.Descriptor = null,
    controller_schemas: contracts.Vector(state.Reference, null) = .{ .items = &.{} },
};

pub const PortInterface = struct {
    identity: contracts.Utf8,
    class: @FieldType(contracts.workspace.Exposure, "class"),
    argument: state.Reference,
    observation: state.Reference,
    payload: state.Reference,
    command: state.Reference,
};

/// Immutable binding to one real pending driver request. The continuation
/// itself remains exclusively in the work checkpoint.
pub const Port = struct {
    id: state.Digest,
    task: state.TaskId,
    work: state.Digest,
    program: state.Reference,
    occurrence: state.Digest,
    request: state.Reference,
    request_identity: state.Digest,
    generation: u64,
    interface: PortInterface,
    payload: state.Reference,
};
pub const PortReply = struct {
    id: state.Digest,
    task: state.TaskId,
    port: state.Reference,
    reply: state.Reference,
    input: ?state.Reference,
    command: enum { resume_value, finish },
};

/// Task-scoped access to immutable, reusable program content.
pub const Program = struct {
    id: state.Digest,
    task: state.TaskId,
    artifact: state.Reference,
    description: ProgramArtifact,
};

/// Approved by this host's exact source/translation checker, scoped to the
/// existing task and guest program. Content possession alone is insufficient.
pub const Runtime = struct {
    id: state.Digest,
    task: state.TaskId,
    program: state.Digest,
    artifact: state.Reference,
    validation: ?ValidationFact = null,
};

const binding_domain = "protean.runtime-binding/2";
const BindingBytes = [binding_domain.len + 4 + 16 + 32 + 8 + 32]u8;

pub fn runtimeBinding(task: state.TaskId, code: state.Reference, guest: state.Digest) BindingBytes {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, code.bytes, .little);
    return binding_domain.* ++ [1]u8{task.len} ++ task ++ [1]u8{code.digest.len} ++
        code.digest ++ [1]u8{length.len} ++ length ++ [1]u8{guest.len} ++ guest;
}

pub fn runtimeSelection(a: std.mem.Allocator, row: Runtime) !state.Reference {
    if (contracts.eql(row.id, try custodyId(a, row.task, row.artifact.digest)))
        return error.InvalidRuntime;
    return .{ .digest = row.id, .bytes = @sizeOf(BindingBytes) };
}

pub fn validateRuntimeBinding(_: std.mem.Allocator, row: Runtime, guest: state.Digest) !void {
    const binding = runtimeBinding(row.task, row.artifact, guest);
    if (!contracts.eql(row.id, @import("protean_content").digest(&binding)))
        return error.InvalidRuntime;
}

pub const CandidateArtifact = struct {
    version: u32 = 1,
    ancestor: state.Reference,
    guest: state.Reference,
    proposal: state.Reference,
    code: state.Reference,
    producer: ?state.Reference,
    root: state.Digest,
    checker: state.Name,
};

pub const Candidate = struct {
    id: state.Digest,
    task: state.TaskId,
    program: state.Digest,
    artifact: state.Reference,
    description: CandidateArtifact,
};

pub const ValidationFact = struct {
    version: u32 = 1,
    candidate: state.Reference,
    ancestor: state.Reference,
    guest: state.Reference,
    root: state.Digest,
    checker: state.Name,
};

pub const SemanticRequest = struct {
    method: state.Method = .workspace,
    task: state.TaskId,
    command: contracts.workspace.Program,
};
pub const SemanticObservation = struct {
    candidate: ?state.Reference,
    runtime: ?state.Reference,
    output: state.Reference,
};

/// One source-derived cut observation and the exact machine that produced it.
pub const RuntimeTrace = struct {
    output: @import("kosmos").Instrumentation.Output,
    capsule: state.Reference,
    dependencies: contracts.Vector(state.Reference, null),
};

pub const OuterOperation = state.OuterOperation;

pub const Guard = struct {
    candidate: state.Reference,
    code: state.Reference,
    revision: u64,
    continuation: ?state.Reference = null,
    pending_control: ?state.Reference = null,
    initialized: bool = false,
    guest_quantum: u64 = 0,
    disposition: enum { ready, agreed, incomplete, diverged } = .ready,
    failure: ?state.Name = null,
    reason: ?contracts.Utf8 = null,
    agreed_segments: u64 = 0,
    reference_nanoseconds: u64 = 0,
    candidate_nanoseconds: u64 = 0,
    reference_operation: ?OuterOperation = null,
    candidate_segment: ?struct {
        checkpoint: state.Reference,
        observation: state.Reference,
        guest_work: u64,
    } = null,
};

pub const Trial = struct {
    id: state.Digest,
    task: state.TaskId,
    selection: contracts.workspace.Trial,
    view: state.Reference,
    view_works: contracts.Vector(WorkObservation, null),
    policy: state.Reference,
    responses: contracts.Vector(
        struct { identity: contracts.Utf8, payload: state.Reference, response: state.Reference },
        null,
    ),
};

pub const Observer = struct {
    pub const Incomplete = struct {
        publication: u64,
        revision: u64,
        source: state.Reference,
        runtime_code: state.Reference,
        diagnostic: enum { invalid_disclosure, outer_cut_unavailable, publication_refused },
    };

    stopped: bool = false,
    incomplete: ?Incomplete = null,
    selection: contracts.workspace.Observe,
    source: state.Reference,
    source_work: state.Digest,
    source_revision: u64,
    accumulator: state.Reference,
    previous: ?state.Reference = null,
    consumed_revision: ?u64 = null,
    gap_first: ?u64 = null,
    gap_last: ?u64 = null,
    successor: ?state.Digest = null,
};

pub const ObserverEnvelope = struct {
    selection: contracts.workspace.GuestViewSelection,
    publication: u64,
    cursor: u64,
    prior_cursor: ?u64,
    guest_work_delta: ?u64,
    gap_first: ?u64,
    gap_last: ?u64,
    granularity: @FieldType(contracts.workspace.ObserverPolicy, "granularity"),
    disclosed_value: state.Reference,
    control: ControlObservation,
};

pub const OuterCursor = struct {
    revision: u64 = 0,
    last: ?state.Digest = null,
};

pub const Work = struct {
    version: u32 = 3,
    id: state.Digest,
    task: state.TaskId,
    trial: ?state.Digest = null,
    origin_work: ?state.Digest = null,
    delegation: ?state.Reference = null,
    answer_value: ?state.Reference = null,
    instrument_occurrence: ?state.Digest = null,
    program: state.Digest,
    runtime: ?state.Reference = null,
    realization_revision: u64 = 0,
    /// Read-only published capsule; execution still belongs to the work owner.
    runtime_capsule: ?state.Reference = null,
    runtime_trace: ?RuntimeTrace = null,
    outer_operation: ?OuterOperation = null,
    cut: ?state.CutRecord = null,
    floor: ?u64 = null,
    runtime_dependencies: contracts.Vector(state.Reference, null) = .{ .items = &.{} },
    input: state.Reference,
    input_value: ?state.Reference = null,
    checkpoint: state.Reference,
    outcome: state.Reference,
    outcome_kind: state.Outcome,
    execution_revision: u64,
    control_revision: u64,
    schedule: state.Schedule,
    blocker: ?state.Blocker = null,
    policy: RunPolicy,
    current_occurrence: ?state.Digest = null,
    current_port: ?state.Reference = null,
    port_generation: u64 = 0,
    result: ?state.Reference = null,
    result_value: ?state.Reference = null,
    cancellation: ?state.Reason = null,
    cancellation_applied: bool = false,
    event_watermark: u64,
    /// All antecedents remain explicit even when equal results are deduplicated.
    inputs: contracts.Vector(state.Reference, null) = .{ .items = &.{} },
    /// Measured owner drive/publication time, excluding I/O wait and inference.
    /// Informational accounting, never execution or import authority.
    native_publication_nanoseconds: u64 = 0,
    observer: ?Observer = null,
    guard: ?Guard = null,
    guest_work: u64 = 0,
    outer_cursor: OuterCursor = .{},

    pub fn validateGuardExclusion(self: *const Work) error{InvalidArchive}!void {
        if (self.guard != null and (self.outer_operation != null or self.cancellation != null))
            return error.InvalidArchive;
    }

    pub fn terminal(self: Work) bool {
        return switch (self.outcome_kind) {
            .completed, .failed, .cancelled => true,
            else => false,
        };
    }
};

/// A receipt observes one committed instant. The live occurrence can later
/// change without changing this work revision or its replayed observation.
pub const WorkObservation = struct {
    work: Work,
    occurrence: ?@import("occurrence.zig").Occurrence,
};

/// Native control facts are checked independently of the execution checkpoint.
/// Keep only the facts needed to validate adjacent journal publications.
pub const ControlObservation = struct {
    policy: RunPolicy,
    schedule: state.Schedule,
    blocker: ?state.Blocker,
    cancellation: ?state.Reason,
    cancellation_applied: bool,
    outcome: state.Outcome,
    instrument: bool,
    trial: bool = false,
    port: bool,
    delivery: ?std.meta.Tag(@import("occurrence.zig").State),

    pub fn from(observed: WorkObservation) ControlObservation {
        const work = observed.work;
        return .{
            .policy = work.policy,
            .schedule = work.schedule,
            .blocker = work.blocker,
            .cancellation = work.cancellation,
            .cancellation_applied = work.cancellation_applied,
            .outcome = work.outcome_kind,
            .instrument = work.delegation != null,
            .trial = work.trial != null,
            .port = work.current_port != null,
            .delivery = if (observed.occurrence) |pending| std.meta.activeTag(
                pending.state,
            ) else null,
        };
    }
};

pub const StartRequest = struct {
    method: state.Method = .workspace,
    kind: Operation = .start,
    task: state.TaskId,
    program: state.Digest,
    input: contracts.Bytes(
        null,
    ),
    policy: RunPolicy,
    origin: ?state.Reference,
    runtime: ?state.Reference = null,
    trial: contracts.workspace.Trial = .{
        .none = .{},
    },
};
pub const ObserveRequest = struct {
    method: state.Method = .workspace,
    kind: Operation = .observe,
    task: state.TaskId,
    selection: contracts.workspace.Observe,
};
pub const StopObservingRequest = struct {
    method: state.Method = .workspace,
    kind: Operation = .stop_observing,
    task: state.TaskId,
    expected: contracts.workspace.Expected,
};
pub const SpecializeRequest = struct {
    method: state.Method = .workspace,
    kind: Operation = .specialize,
    task: state.TaskId,
    program: state.Digest,
    hooks: contracts.workspace.RuntimeHooks = .{},
};
pub const RealizeRequest = struct {
    method: state.Method = .workspace,
    kind: Operation = .realize,
    task: state.TaskId,
    work: state.Digest,
    execution: u64,
    control: u64,
    realization: u64,
    runtime: ?state.Reference,
};
pub const CutRequest = struct {
    method: state.Method = .workspace,
    kind: Operation = .request_cut,
    task: state.TaskId,
    command: @FieldType(contracts.workspace.Work, "request_cut"),
};
pub const PumpRequest = struct {
    method: state.Method = .workspace,
    kind: Operation = .pump,
    task: state.TaskId,
    command: @FieldType(contracts.workspace.Work, "pump"),
};
pub const GuardRequest = struct {
    method: state.Method = .workspace,
    task: state.TaskId,
    command: union(enum) {
        guard: @FieldType(contracts.workspace.Work, "guard"),
        unguard: @FieldType(contracts.workspace.Work, "unguard"),
    },
};
pub const ResidualControlRequest = struct {
    method: state.Method = .workspace,
    task: state.TaskId,
    residual: state.Digest,
    execution: u64,
    control: u64,
    command: ResidualCommand,
};
pub const ControlRequest = struct {
    method: state.Method = .workspace,
    kind: Operation = .control,
    task: state.TaskId,
    work: state.Digest,
    execution: u64,
    control: u64,
    command: Command,
};
pub const InteractionRequest = struct {
    kind: Operation = .interact,
    task: state.TaskId,
    interaction: @FieldType(contracts.workspace.Work, "interact"),
};
pub const DelegationRequest = struct {
    task: state.TaskId,
    command: @FieldType(contracts.workspace.Work, "delegate"),
};
pub const BuildRequest = struct {
    method: state.Method = .workspace,
    kind: Operation = .build,
    task: state.TaskId,
    source: contracts.Bytes(null),
    source_kind: contracts.workspace.SourceKind,
    catalog: ?state.Reference,
    exposures: contracts.Vector(contracts.workspace.Exposure, null),
    role: contracts.workspace.ProgramRole = .computation,
};
pub const ContextRequest = struct {
    task: state.TaskId,
    command: contracts.workspace.Context,
    snapshot: ?state.Reference,
    input: ?state.Reference,
};

/// The existing receipt binds these inputs by request digest. Start input bytes
/// and identity already have immutable work custody, so do not copy them here.
pub const ControllerRealizeRequest = struct {
    task: state.TaskId,
    command: @FieldType(contracts.workspace.Work, "realize_controller"),
};
pub const ControllerRealization = struct {
    cut: contracts.workspace.ControllerCut,
    occurrence: ?state.Digest,
    command: @FieldType(contracts.workspace.Work, "realize_controller"),
    controller: ?state.Digest,
    checkpoint: state.Reference,
    runtime: ?state.Reference,
    source: state.Reference,
    target: state.Reference,
    dependencies: contracts.Vector(state.Reference, null),
};

pub const PublicationCommand = union(enum) {
    realize_controller: ControllerRealization,
    stop_observing: contracts.workspace.Expected,
    residual: struct { execution: u64, control: u64, command: ResidualCommand },
    lift: struct { execution: u64, control: u64 },
    build,
    specialize: struct { program: state.Digest, hooks: contracts.workspace.RuntimeHooks = .{} },
    semantic: struct {
        command: contracts.workspace.Program,
        input: state.Reference,
        output: state.Reference,
    },
    realize: struct {
        execution: u64,
        control: u64,
        realization: u64,
        runtime: ?state.Reference,
        source: state.Reference,
        target: state.Reference,
        dependencies: contracts.Vector(state.Reference, null),
    },
    request_cut: @FieldType(contracts.workspace.Work, "request_cut"),
    guard: @FieldType(contracts.workspace.Work, "guard"),
    unguard: @FieldType(contracts.workspace.Work, "unguard"),
    pump: @FieldType(contracts.workspace.Work, "pump"),
    context: struct {
        command: contracts.workspace.Context,
        snapshot: ?state.Reference,
        input: ?state.Reference,
    },
    start: struct {
        observer: ?Observer = null,
        policy: RunPolicy,
        origin: bool,
        runtime: ?state.Reference = null,
        trial: contracts.workspace.Trial = .{
            .none = .{},
        },
    },
    control: struct { execution: u64, control: u64, command: Command },
    interact: @FieldType(contracts.workspace.Work, "interact"),
    delegate: @FieldType(contracts.workspace.Work, "delegate"),
};

pub const SemanticPolicyObservation = struct {
    roots: contracts.Vector(state.Digest, null),
    checkers: contracts.Vector(state.Name, null),
    guard: bool,
};

/// Inputs to a read projection, captured before later work can replace them.
/// Executable claims in each work are checked against its retained checkpoint.
pub const ControllerObservation = struct {
    binding: ?state.Digest,
    epoch: u64,
    execution_revision: u64,
    runtime: ?state.Reference = null,
    realization_revision: u64 = 0,
    interaction: ?state.Digest = null,
    residuals: contracts.Vector(state.Digest, null),
    event_watermark: u64,
};
pub const ConsumerInterface = struct {
    request: state.Reference,
    protected_identity: state.Digest,
    model_profile: state.Digest,
};
pub const ConsumerObservation = struct {
    task: state.TaskId,
    tenant: state.Name,
    application: state.Reference,
    policy: state.Reference,
    input: state.Reference,
    next_message: u64,
    input_revision: u64,
    controller: ControllerObservation,
    interface: ConsumerInterface,
    selection: contracts.workspace.ConsumerInspection,
    model: ?ModelBinding,
    target: ?WorkObservation,
    required_current: contracts.Vector(WorkObservation, null),

    pub fn requireTask(self: ConsumerObservation, parent: state.Task) !void {
        if (!std.meta.eql(self.task, parent.id) or
            !std.mem.eql(u8, self.tenant.bytes, parent.tenant.bytes) or
            !std.meta.eql(self.application, parent.image) or
            !std.meta.eql(self.policy, parent.profile) or
            !std.meta.eql(self.input, parent.input) or
            !std.meta.eql(self.controller.binding, parent.controller) or
            self.controller.epoch != parent.controller_epoch or
            self.next_message != parent.next_message) return error.StaleConsumer;
    }
};
pub const ReadObservation = union(enum) {
    immutable,
    controller: ControllerObservation,
    residual: struct { value: state.ControllerResidualObservation, event_watermark: u64 },
    works: struct {
        works: contracts.Vector(?WorkObservation, null),
        event_watermark: u64,
    },
    /// The retained event prefix determines which work had been published.
    scope: u64,
    wait: struct {
        works: contracts.Vector(?WorkObservation, null),
        interrupted: bool,
        event_watermark: u64,
    },
    semantic_policy: struct { policy: ?SemanticPolicyObservation, event_watermark: u64 },
    consumer: ConsumerObservation,

    pub fn watermark(basis: ReadObservation) ?u64 {
        return switch (basis) {
            .immutable => null,
            .scope => |at| at,
            .consumer => |value| value.controller.event_watermark,
            inline else => |value| value.event_watermark,
        };
    }
};

/// The local operation owns these inputs; reply JSON is always a projection.
/// Rejections retain a native diagnostic event, never a result or authority.
pub const ReplyEvidence = union(enum) {
    read: ReadObservation,
    admitted: struct { replayed: bool },
    placement: state.Reference,
    rejected: Rejection,
    kosmos_rejected: struct { rejection: Rejection, reason: contracts.Utf8 },
    refusal_rejected: struct { rejection: Rejection, refusal: CutRefusal },

    pub fn authorizationRejected(evidence: ReplyEvidence) bool {
        return evidence == .rejected and evidence.rejected.stage == .authorization;
    }

    pub const Rejection = struct {
        stage: enum { authorization, preparation, operation },
        code: state.Name,
    };

    pub const CutRefusal = struct {
        @"error": state.CutName,
        class: state.CutClass,
        count: u32,
        reason: state.CutName,
    };

    pub fn reject(
        stage: @FieldType(Rejection, "stage"),
        code: state.Name,
        reason: ?[]const u8,
    ) ReplyEvidence {
        const rejection: Rejection = .{ .stage = stage, .code = code };
        return if (reason) |text|
            .{ .kosmos_rejected = .{ .rejection = rejection, .reason = .{ .bytes = text } } }
        else
            .{ .rejected = rejection };
    }
};
pub const ReplyObservation = struct {
    id: state.Digest,
    task: state.TaskId,
    attempt: state.Digest,
    request: state.Reference,
    evidence: ReplyEvidence,
};

/// Epistemic origin is retained alongside canonical values. Equal payloads do
/// not erase independent origins or convert a hypothesis into an acquisition.
pub const Derivation = struct {
    kind: enum { hypothesis, computation, acquisition, judgment, inspection, trial },
    sources: contracts.Vector(state.Reference, null),
    program: ?state.Reference = null,
    work: ?state.Digest = null,
    acquisition: ?SnapshotRange = null,
    frozen_input: ?state.Reference = null,
    delegation: ?state.Reference = null,
    capture: ?state.Reference = null,
    inspection: ?Inspection = null,
    semantic_source: ?SemanticSource = null,
};

pub const SemanticSource = struct {
    selection: @FieldType(contracts.workspace.Materialization, "semantic_source"),
    basis: ReadObservation,
    guest: state.Reference,
    runtime: state.Reference,
};

/// Ordinary immutable evidence. Nominal references in the retained snapshot
/// keep its checkpoint and runtime dependencies inside archive closure.
pub const Inspection = struct {
    level: @FieldType(contracts.workspace.GuestViewSelection, "level") = .guest_cut,
    observation: WorkObservation,
    nodes: contracts.workspace.NodeScope,
    disclosure: ?contracts.workspace.Disclosure = null,
    runtime_code: state.Reference,
};

pub const ModelBinding = struct {
    profile_id: contracts.Text(64),
    profile_digest: state.Digest,
    settings: Settings,
    reasoning_mode: contracts.Text(32),
    reasoning_context: contracts.Text(32),
};
/// Admission belongs to one actual controller action and one actual port. The
/// instrument has its own ordinary image, checkpoint, occurrence and attempt.
pub const Delegation = struct {
    id: state.Digest,
    task: state.TaskId,
    parent_occurrence: state.Digest,
    parent_request: state.Reference,
    work: state.Digest,
    instrument: state.Digest,
    program: state.Reference,
    port: state.Reference,
    control_revision: u64,
    selection: contracts.workspace.Interpretation,
    model: ?ModelBinding = null,
    snapshot: ?state.Reference = null,
    inputs: contracts.Vector(state.Reference, null),
    context: ?state.Reference = null,
};
pub const SnapshotRange = struct {
    snapshot: state.Reference,
    path: contracts.Utf8,
    file_digest: state.Digest,
    start: u64,
    end: u64,
    file_bytes: u64,
    excluded_entries: u64,
};
/// The compiled adapter supplies its exact frozen read binding only after
/// admitting the original model action and its current permission.
pub const Authorized = struct {
    command: contracts.workspace.Command,
    snapshot: ?state.Reference = null,
    catalog: ?state.Reference = null,
    input: ?state.Reference = null,
    model: ?ModelBinding = null,
    consumer: ?ConsumerInterface = null,
};
pub const ValueArtifact = struct {
    version: u32 = 1,
    schema: state.Reference,
    value: state.Reference,
    provenance: state.Reference,
};
pub const Value = struct {
    id: state.Digest,
    task: state.TaskId,
    artifact: state.Reference,
    description: ValueArtifact,
    derivation: Derivation,
};

/// The selected set is complete; it makes no claim about the universe from
/// which the controller chose it. Each value retains its own derivation.
pub const ViewArtifact = struct {
    version: u32 = 1,
    values: contracts.Vector(state.Reference, null),
    coverage: enum { selected_values_only } = .selected_values_only,
    projection: ?ProjectionSelection = null,
};
pub const ProjectionSelection = struct {
    result: state.Reference,
    work: state.Reference,
    program: state.Reference,
    input: state.Reference,
    observation: state.Reference,
    values: contracts.Vector(state.Reference, null),
};
pub const View = struct {
    id: state.Digest,
    task: state.TaskId,
    artifact: state.Reference,
    description: ViewArtifact,
};

pub const Settings = struct {
    endpoint: contracts.Text(2048),
    audience: contracts.Text(128),
    model: contracts.Text(128),
    effort: contracts.Text(16),
    max_output_tokens: ?u32,
    request_bytes: ?u32,
    response_bytes: ?u32,
    timeout_ms: ?u32,
    contract: contracts.ResponsesContract = .{},
};
