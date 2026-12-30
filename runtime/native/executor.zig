const std = @import("std");
const kosmos = @import("kosmos");
const launch = @import("protean_launch");

pub const Realization = launch.Realization;
pub const Request = launch.Request;
pub const Handed = launch.Handed;
pub const Handoff = launch.Handoff;
pub const Observer = launch.Observer;
pub const root_base_quantum = launch.root_base_quantum;
pub const turn_slice = launch.turn_slice;
pub const Program = launch.Program;
pub const host_capacities = launch.host_capacities;
pub const check_capacities = launch.check_capacities;
pub const Driver = launch.Driver;
pub const Cut = launch.Cut;
pub const Roots = launch.Roots;
pub const Root = launch.Root;
pub const Origin = launch.Origin;
pub const Pending = launch.Pending;
pub const Turned = launch.Turned;
pub const Suspension = launch.Suspension;
pub const Publisher = launch.Publisher;
pub const Status = launch.Status;
pub const recordDigest = launch.recordDigest;
pub const Subject = launch.Subject;
pub const AttemptKey = launch.AttemptKey;
pub const Attempt = launch.Attempt;
pub const matchAttemptRecord = launch.matchAttemptRecord;
pub const Omission = launch.Omission;
pub const Dropped = launch.Dropped;
pub const Failure = launch.Failure;
pub const CaptureSelection = launch.CaptureSelection;
pub const observeKey = launch.observeKey;
pub const MissingCapture = launch.MissingCapture;
pub const Refusal = launch.Refusal;
pub const Certifier = launch.Certifier;
pub const Owned = launch.Owned;
pub const Execution = launch.Execution;
pub const Certified = launch.Certified;
pub const Source = launch.Source;
pub const slicedRoot = launch.slicedRoot;
pub const transient = launch.transient;
pub const referenceOf = launch.referenceOf;
pub const Reaper = launch.Reaper;
pub const endOrReap = launch.endOrReap;
pub const discardOrReap = launch.discardOrReap;
pub const Private = launch.Private;
pub const EndEffect = launch.EndEffect;
pub const Teardown = launch.Teardown;
pub const Outcome = launch.Outcome;
pub const Settlement = launch.Settlement;
pub const Settling = launch.Settling;
pub fn refusals() *@TypeOf(launch.refusals) {
    return &launch.refusals;
}
pub fn kosmosRefusals() *@TypeOf(launch.kosmos_refusals) {
    return &launch.kosmos_refusals;
}
pub fn outcomes() *@TypeOf(launch.outcomes) {
    return &launch.outcomes;
}
pub fn teardownFaults() *@TypeOf(launch.teardown_faults) {
    return &launch.teardown_faults;
}
pub fn kosmosCalls() *@TypeOf(launch.kosmos_calls) {
    return &launch.kosmos_calls;
}

pub const Outward = struct {
    name: []const u8,
    payload: type,
    pending: bool = false,
    core_only: bool = false,
};

pub const root_outward = [_]Outward{
    .{ .name = "bindFence", .payload = void },
    .{ .name = "begin", .payload = void },
    .{ .name = "step", .payload = ?Turned, .pending = true },
    .{ .name = "stepped", .payload = ?Root.Stepped, .pending = true },
    .{ .name = "complete", .payload = Turned },
    .{ .name = "completed", .payload = Root.Stepped },
    .{ .name = "awaitingPublication", .payload = bool, .pending = true },
    .{ .name = "attemptOpen", .payload = bool, .pending = true },
    .{ .name = "hasActiveAttempt", .payload = bool, .pending = true },
    .{ .name = "needsReopen", .payload = bool, .pending = true },
    .{ .name = "revise", .payload = void },
    .{ .name = "live", .payload = bool, .pending = true },
    .{ .name = "retainTurn", .payload = Outcome(Suspension) },
    .{ .name = "slotCommitted", .payload = void },
    .{ .name = "settling", .payload = ?Settling, .pending = true },
    .{ .name = "outerRevision", .payload = u64 },
    .{ .name = "turnBaseline", .payload = u64 },
    .{ .name = "progressPair", .payload = ?launch.Certification.Pair, .pending = true },
    .{ .name = "failed", .payload = anyerror },
    .{ .name = "carryDropped", .payload = void },
    .{ .name = "droppedOmission", .payload = ?Omission, .pending = true },
    .{ .name = "custodyKey", .payload = ?AttemptKey, .pending = true },
    .{ .name = "slotKey", .payload = ?AttemptKey, .pending = true },
    .{ .name = "source", .payload = Source },
    .{ .name = "runtimeBytes", .payload = Outcome([]u8) },
    .{ .name = "parkCapsule", .payload = []u8 },
    .{ .name = "realize", .payload = kosmos.Capsule.SwitchDecision },
    .{ .name = "retire", .payload = void },
    .{ .name = "close", .payload = void },
    .{ .name = "lose", .payload = void },
    .{ .name = "rejected", .payload = ?Settlement, .pending = true },
    .{ .name = "end", .payload = void },
    .{ .name = "reap", .payload = void },
    .{ .name = "destroy", .payload = void },
};

pub const roots_outward = [_]Outward{
    .{ .name = "openDefault", .payload = *Roots },
    .{ .name = "close", .payload = void },
    .{ .name = "host", .payload = *kosmos.PackageHost },
    .{ .name = "checks", .payload = *kosmos.Checks },
    .{ .name = "baseQuantum", .payload = u64 },
    .{ .name = "pace", .payload = void },
    .{ .name = "prepare", .payload = kosmos.Prepared, .core_only = true },
    .{ .name = "deriveProgram", .payload = kosmos.Prepared, .core_only = true },
    .{ .name = "producer", .payload = kosmos.ProducingRoot },
    .{ .name = "retainRuntime", .payload = kosmos.RuntimeArtifact },
    .{ .name = "source", .payload = Source },
    .{ .name = "reference", .payload = *Driver, .core_only = true },
    .{ .name = "start", .payload = *Root },
    .{ .name = "startFloored", .payload = *Root },
    .{ .name = "startSelected", .payload = *Root },
    .{ .name = "startSelectedFloored", .payload = *Root },
    .{ .name = "restore", .payload = *Root },
    .{ .name = "origin", .payload = Origin },
    .{ .name = "reaper", .payload = *Reaper },
};

comptime {
    requireOutward(Root, &root_outward);
    requireOutward(Roots, &roots_outward);
}

pub fn requireOutward(comptime Handle: type, comptime table: []const Outward) void {
    @setEvalBranchQuota(1_000_000);
    for (std.meta.declarations(Handle)) |name| {
        const value = @field(Handle, name);
        if (@typeInfo(@TypeOf(value)) != .@"fn") continue;
        const entry = outward(table, name) orelse @compileError(
            @typeName(Handle) ++ "." ++ name ++ " is not a declared outward executor call",
        );
        if (payloadOf(@TypeOf(value)) != entry.payload) @compileError(
            @typeName(Handle) ++ "." ++ name ++ " returns " ++
                @typeName(payloadOf(@TypeOf(value))) ++ ", declared " ++ @typeName(entry.payload),
        );
    }
    for (table) |entry| {
        if (!@hasDecl(Handle, entry.name)) @compileError(
            @typeName(Handle) ++ " declares no outward call " ++ entry.name,
        );
        const decided = @typeInfo(entry.payload) == .optional or entry.payload == bool;
        if (decided != entry.pending) @compileError(
            @typeName(Handle) ++ "." ++ entry.name ++
                " returns an optional or a flag outside the pending observation",
        );
        if (!entry.core_only and mentionsForm(entry.payload)) @compileError(
            @typeName(Handle) ++ "." ++ entry.name ++ " returns a form-dependent value",
        );
    }
}

fn outward(comptime table: []const Outward, comptime name: []const u8) ?Outward {
    for (table) |entry| if (std.mem.eql(u8, entry.name, name)) return entry;
    return null;
}

fn payloadOf(comptime Function: type) type {
    const Result = @typeInfo(Function).@"fn".return_type.?;
    return switch (@typeInfo(Result)) {
        .error_union => |union_info| union_info.payload,
        else => Result,
    };
}

const form_dependent = [_]type{
    Realization,
    Driver,
    Driver.Segment,
    Driver.Publication,
    kosmos.Capsule.Binding,
    kosmos.CapsuleReceipt,
} ++ if (@import("builtin").is_test) [_]type{kosmos.Diagnostics.Statistics} else [_]type{};

fn mentionsForm(comptime Result: type) bool {
    comptime var pending: []const type = &.{Result};
    comptime var seen: []const type = &.{};
    inline while (pending.len != 0) {
        const T = pending[0];
        pending = pending[1..];
        if (contains(&form_dependent, T)) return true;
        if (!contains(seen, T)) {
            if (seen.len == types_max) @compileError("outward result graph exceeds its bound");
            seen = seen ++ [_]type{T};
            pending = pending ++ components(T);
        }
    }
    return false;
}

const types_max = 4096;

fn contains(comptime list: []const type, comptime T: type) bool {
    for (list) |Listed| if (Listed == T) return true;
    return false;
}

fn components(comptime T: type) []const type {
    return switch (@typeInfo(T)) {
        .optional => |info| &.{info.child},
        .pointer => |info| &.{info.child},
        .array => |info| &.{info.child},
        .@"struct" => |info| info.field_types,
        .@"union" => |info| info.field_types,
        else => &.{},
    };
}
