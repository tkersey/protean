const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const evaluator = @import("../driver.zig");
const kosmos = @import("kosmos");
const registry = @import("../registry.zig");
const json = @import("../json.zig");
const workspace = @import("../workspace_state.zig");
const Sha256 = @import("../hash_abi.zig").Sha256;
const wc = contracts.workspace;

/// Terminal execution and settled cleanup are distinct Kosmos observations.
pub fn cleanupComplete(outcome: data.invocation.Outcome) bool {
    return switch (outcome) {
        .completed => true,
        .failed => |failure| std.mem.eql(u8, failure.cleanup_failures, &.{0}),
        .cancelled => |cancelled| std.mem.eql(u8, cancelled.cleanup_failures, &.{0}),
        else => false,
    };
}

pub const Profile = struct {
    id: []const u8,
    runtime_identity: state.Digest,
    /// Admitted immutable profile bytes, including concrete resource bindings.
    bytes: []const u8,
    authority: registry.Authority,
    /// Launch-owned adapter state, never persisted. Its stable address and
    /// backing allocations must outlive every joined worker using this profile.
    environment: ?*anyopaque = null,
    /// Immutable resource objects admitted with every new task. Their ordinary
    /// references are retained by the task and therefore included in archives.
    resources: []const []const u8 = &.{},
    placement: ?*const @import("../placement.zig").Configuration = null,
    semantic_construction: ?SemanticPolicy = null,

    pub fn validate(self: Profile) !void {
        _ = try name(self.id);
        _ = try name(self.authority.principal);
        if (self.authority.revoked) return error.Denied;
    }

    pub fn resourceIdentity(
        self: Profile,
        a: std.mem.Allocator,
        image: state.Digest,
    ) !state.Digest {
        const refs = try a.alloc(state.Reference, self.resources.len);
        defer a.free(refs);
        for (self.resources, refs) |bytes, *ref| ref.* = .{
            .digest = storage.digest(bytes),
            .bytes = bytes.len,
        };
        return registry.resourceIdentity(image, storage.digest(self.bytes), refs);
    }
};
pub const SemanticPolicy = @import("../configuration.zig").SemanticPolicy;
pub const FrozenInputs = struct {
    profile_id: []const u8,
    profile: []const u8,
    resources: []const []const u8,
};
pub fn readFrozenInputs(a: std.mem.Allocator, value: state.Task, source: anytype) !FrozenInputs {
    const resources = try a.alloc([]const u8, value.resources.items.len);
    var acquired: usize = 0;
    errdefer {
        for (resources[0..acquired]) |bytes| a.free(bytes);
        a.free(resources);
    }
    for (value.resources.items, resources) |reference, *bytes| {
        bytes.* = try source.object(a, reference, null);
        acquired += 1;
    }
    const profile_id = try a.dupe(u8, value.profile_id.bytes);
    errdefer a.free(profile_id);
    return .{
        .profile_id = profile_id,
        .profile = try source.object(a, value.profile, null),
        .resources = resources,
    };
}
pub const Admission = struct { receipt: state.Receipt, replayed: bool };
pub const RecoveryAvailability = struct {
    occurrence: state.Digest,
    attempt: state.Digest,
    mechanisms: []const state.RecoveryRequest,
};
pub const Status = state.Status;
pub const Work = struct {
    owner_epoch: state.Digest,
    task: state.TaskId,
    subject_work: ?state.Digest = null,
    subject_residual: ?state.Digest = null,
    operation: state.AttemptOperation = .environment,
    controller_projection: ?registry.ControllerProjection = null,
    occurrence: state.Digest,
    attempt: state.Digest,
    request: []const u8,
    prepared: ?[]const u8 = null,
    profile: []const u8 = &.{},
    entry: registry.Entry,
    cleanup: bool,
    /// A new cancellation request for this physical work, not prior task intent.
    cancel_requested: bool = false,
    recovery: ?struct { id: state.Digest, body: []const u8 } = null,
};
pub const WorkResult = union(enum) {
    acquired: []const u8,
    rederived: registry.RederivationFinding,
    not_sent,
    not_sent_with_reason: registry.EnvironmentFailure,
    unknown,
    failure: anyerror,
};
pub const RecoveryCompletion =
    union(enum) { evidence: []const u8, rederived: registry.RederivationFinding };
pub const Recovered =
    union(enum) {
        capture: []const u8,
        reply: []const u8,
        not_sent,
        unsupported,
        unavailable,
        inconclusive,
        rejected,
    };
pub const Step = union(enum) { idle, progressed, waiting, work: Work };
pub const ApplicationValue = struct {
    allocator: std.mem.Allocator,
    task: state.TaskId,
    revision: u64,
    schema_id: []const u8,
    reference: state.Reference,
    encoding: enum { contract, json },
    bytes: []u8,

    pub fn deinit(self: *ApplicationValue) void {
        self.allocator.free(self.schema_id);
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};
pub const NotificationHistory = struct {
    complete: bool = false,
    attempts: u64 = 0,
    definitely_not_sent: u64 = 0,
    complete_captures: u64 = 0,
    unresolved: u64 = 0,
    captured: ?struct {
        attempt: state.Digest,
        occurrence: state.Digest,
        response: ?state.Reference,
        reply: ?state.Reference,
    } = null,

    pub fn transmissionExcluded(self: NotificationHistory) bool {
        return self.complete and self.attempts == self.definitely_not_sent;
    }
};
pub const TaskPage = struct {
    allocator: std.mem.Allocator,
    tasks: []state.TaskId,
    next: ?state.TaskId,

    pub fn deinit(self: *TaskPage) void {
        self.allocator.free(self.tasks);
        self.* = undefined;
    }
};
pub const AttemptView = struct {
    id: state.Digest,
    occurrence: state.Digest,
    capability: []const u8,
    inference: bool,
    request: state.Reference,
    prepared: ?state.Reference,
    capture: ?struct {
        disposition: state.CaptureDisposition,
        response: ?state.Reference,
        reply: ?state.Reference,
        output_tokens: ?u64,
    },
};
pub const AttemptPage = struct {
    arena: std.heap.ArenaAllocator,
    task: state.TaskId,
    revision: u64,
    attempts: []const AttemptView,
    next: ?state.Digest,

    pub fn deinit(self: *AttemptPage) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
pub const AttemptValuePart = enum { response, reply };
pub const AttemptValue = struct {
    allocator: std.mem.Allocator,
    task: state.TaskId,
    revision: u64,
    attempt: state.Digest,
    part: AttemptValuePart,
    reference: state.Reference,
    bytes: []u8,

    pub fn deinit(self: *AttemptValue) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};
pub const DispatchRequest = struct {
    task: state.TaskId,
    work: ?state.Digest = null,
    residual: ?state.Digest = null,
    identity: state.Digest,
    kind: enum { acquisition, recovery_lookup, placement_move, placement_control },
    capability: []const u8 = "",
    resource_role: []const u8 = "",
    inference: bool = false,
};
pub const DispatchGate = union(enum) {
    unrestricted,
    held,
    selected: struct {
        context: *anyopaque,
        permits: *const fn (*anyopaque, std.mem.Allocator, DispatchRequest) anyerror!bool,
    },

    pub fn permits(self: DispatchGate, a: std.mem.Allocator, request: DispatchRequest) !bool {
        return switch (self) {
            .unrestricted => true,
            .held => false,
            .selected => |selected| selected.permits(selected.context, a, request),
        };
    }
};
pub const ActiveSubject =
    union(enum) { root, work: state.Digest, preparation: state.Digest, residual: state.Digest };
pub const Active = struct {
    task: state.TaskId,
    subject: ActiveSubject = .root,
    execution_revision: u64,
    realization_revision: u64 = 0,
    outer_operation: ?state.Reference = null,
    root_control: ?[]u8 = null,
    root_quantum: u64 = 0,
    root_cut_ready: bool = false,
    driver: *evaluator.Driver,
};

pub fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub fn operation(comptime T: type, a: std.mem.Allocator, value: T) !state.Digest {
    const bytes = try contracts.encodeOwned(T, a, value);
    defer a.free(bytes);
    var hash = Sha256.init(.{});
    hash.update("agent.native.operation.v1\x00");
    hash.update(bytes);
    var result: state.Digest = undefined;
    hash.final(&result);
    return result;
}
pub fn name(bytes: []const u8) !state.Name {
    if (bytes.len == 0 or bytes.len > 128 or !std.unicode.utf8ValidateSlice(bytes))
        return error.InvalidParams;
    return .{ .bytes = bytes };
}
pub fn answerDigest(
    a: std.mem.Allocator,
    task_id: state.TaskId,
    question_id: state.Digest,
    revision: u64,
    request_digest: state.Digest,
    schema_id: []const u8,
    answer: []const u8,
) !state.Digest {
    const Request = struct {
        method: state.Method,
        task: state.TaskId,
        question: state.Digest,
        revision: u64,
        request: state.Digest,
        schema: state.Name,
        answer: contracts.Bytes(null),
    };
    return operation(
        Request,
        a,
        .{
            .method = .respond,
            .task = task_id,
            .question = question_id,
            .revision = revision,
            .request = request_digest,
            .schema = try name(schema_id),
            .answer = .{ .bytes = answer },
        },
    );
}

pub fn cancelDigest(
    a: std.mem.Allocator,
    task_id: state.TaskId,
    reason: state.Reason,
) !state.Digest {
    const Request = struct { method: state.Method, task: state.TaskId, reason: state.Reason };
    return operation(Request, a, .{ .method = .cancel, .task = task_id, .reason = reason });
}

pub fn reconcileDigest(
    a: std.mem.Allocator,
    task_id: state.TaskId,
    expected: u64,
    occurrence_id: state.Digest,
    attempt_id: state.Digest,
    recovery: state.RecoveryRequest,
) !state.Digest {
    const Request = struct {
        method: state.Method,
        task: state.TaskId,
        revision: u64,
        occurrence: state.Digest,
        attempt: state.Digest,
        recovery: state.RecoveryRequest,
    };
    return operation(Request, a, .{
        .method = .reconcile,
        .task = task_id,
        .revision = expected,
        .occurrence = occurrence_id,
        .attempt = attempt_id,
        .recovery = recovery,
    });
}

pub const PlacementKind = enum { move, control };

pub const CompilerFact = struct {
    kind: enum { program, candidate, runtime, output, guest_segment },
    input: state.Reference,
    output: state.Reference,
    context: state.Digest = @splat(0),
};

pub const SemanticRendering = union(enum) {
    source: struct { guest: state.Reference, section: wc.SemanticSection, page: wc.Page },
    value: struct { module: wc.SemanticModule, references: bool },
};

pub const SemanticReadSubject = struct { runtime: ?state.Reference, guest: state.Reference };

pub const RemoteWorkState = struct {
    const p = @import("../placement.zig");
    latest: ?contracts.Decoded(p.ControlRecord) = null,
    inspection: ?Observation = null,
    inspected_at: u64 = 0,
    sibling_claim_at: u64 = 0,
    pending: bool = false,
    retry_pending: ?state.Digest = null,
    cleanup: ?Grant = null,
    allocator: std.mem.Allocator,
    prefix: ?Observation = null,
    cuts: std.ArrayList(Cut) = .empty,
    siblings: std.ArrayList(Publication) = .empty,
    demands: std.ArrayList(Demand) = .empty,
    exported_by: ?u64 = null,
    origin: ?p.Site = null,
    original_executor: ?struct { site: p.Site, controller: u64 } = null,

    const Destination = struct { generation: u64, controller: u64 };

    // The receipt describes the operation. The accompanying lifecycle can be
    // sampled much later, when an interrupted report is finally published.
    const Observation = struct {
        execution_revision: u64,
        control_revision: u64,
        event: u64,
        epoch: u64,
        schedule: state.Schedule,
        outcome: state.Outcome,
        delivery: ?std.meta.Tag(occurrence.State),
        request: ?state.Digest,
        blocker: ?state.Blocker,
        outer: bool,
        runnable: ?bool,
        pending_cancel: bool,
        waiting: bool = false,
        explicit_only: bool = false,
        executor: ?p.Site = null,
        discounted: bool = false,
        frozen: bool = false,
        move: ?struct { through: u64, controller: u64 } = null,

        fn flag(value: json.Value, key: []const u8) !?bool {
            const field = json.get(value, key) orelse return null;
            if (field != .bool) return error.CorruptState;
            return field.bool;
        }

        fn controlTrace(v: json.Value) json.Value {
            const evidence = json.get(v, "interpretation_evidence") orelse return .null;
            const trace = json.get(evidence, "observed_control_trace") orelse return .null;
            return json.get(trace, "control") orelse .null;
        }

        fn revision(value: json.Value, key: []const u8) !u64 {
            const n = json.get(value, key) orelse return error.CorruptState;
            if (n != .number_string) return error.CorruptState;
            return json.numberInteger(u64, n.number_string);
        }

        fn tag(comptime T: type, value: json.Value, key: []const u8) !?T {
            const item = json.get(value, key) orelse return null;
            return std.meta.stringToEnum(T, try json.text(item)) orelse return error.CorruptState;
        }

        fn decode(a: std.mem.Allocator, report: p.Report) !Observation {
            const bytes = report.reply.observation_json.bytes;
            var parsed = try json.parseAsset(a, bytes, bytes.len);
            defer parsed.deinit();
            const v = parsed.value;
            const cut = json.get(v, "available_cut") orelse return error.CorruptState;
            const control = controlTrace(v);
            const policy = json.get(control, "policy") orelse .null;
            const mode = try tag(@FieldType(wc.Policy, "continuation"), policy, "continuation");
            const applied = try flag(control, "cancellation_applied");
            // Live rendering may omit an inherited diagnostic. A later executor
            // can still show it from the same unmodified publication.
            const live = try tag(state.Blocker, v, "blocker");
            const stored = json.get(control, "blocker") orelse .null;
            const blocker = if (stored == .null)
                live
            else
                try tag(state.Blocker, control, "blocker");
            var request: ?state.Digest = null;
            if (json.get(v, "occurrence")) |id| {
                var buf: state.Digest = undefined;
                if ((try std.fmt.hexToBytes(&buf, try json.text(id))).len != buf.len)
                    return error.CorruptState;
                request = buf;
            }
            return .{
                .execution_revision = try revision(v, "execution_revision"),
                .control_revision = try revision(v, "control_revision"),
                .event = try revision(v, "event_watermark"),
                .epoch = report.custody_epoch,
                .schedule = try tag(state.Schedule, v, "schedule") orelse return error.CorruptState,
                .outcome = try tag(state.Outcome, v, "outcome") orelse return error.CorruptState,
                .delivery = try tag(std.meta.Tag(occurrence.State), v, "delivery"),
                .request = request,
                .blocker = blocker,
                .discounted = blocker != null and live == null,
                .executor = report.executor,
                .outer = same(try json.text(cut), "outer_execution"),
                .runnable = try flag(v, "trial_runnable") orelse try flag(v, "capture_runnable"),
                .waiting = try flag(v, "observation_blocked") orelse false,
                .pending_cancel = report.work_state.?.cancellation != null and applied == false,
                .explicit_only = mode == .explicit_only and applied == true,
            };
        }

        pub fn matches(self: Observation, work: p.WorkState) bool {
            return self.execution_revision == work.execution_revision and
                self.control_revision == work.control_revision;
        }

        fn sameRequest(self: Observation, other: Observation) bool {
            return self.execution_revision == other.execution_revision and
                self.request != null and std.meta.eql(self.request, other.request);
        }

        fn adjacent(
            self: Observation,
            prior: Observation,
            steps: u64,
            log: *const RemoteWorkState,
            destination: ?Destination,
        ) bool {
            if (self.epoch < prior.epoch or self.event <= prior.event) return false;
            const events = self.event - prior.event;
            const imports = self.epoch - prior.epoch;
            if (imports > events or steps > events - imports) return false;
            const extra = events - imports - steps;
            if (extra == 0) return true;
            if (imports != 0) {
                const at = destination orelse return false;
                if (imports != 1) return false;
                // Work exported first was frozen here and had to follow the
                // controller there. In the other order import cannot precede
                // the shared cut. Both orders must exclude another attempt.
                if (prior.move) |move| {
                    if (steps == 1 and at.controller > move.controller and
                        (prior.frozen or self.event - 2 <= move.through) and
                        (at.generation == 3 or at.generation == 4)) return true;
                }
                // Import, receipt and publication occupy three generations.
                if (at.generation != 3) return false;
                if (prior.frozen and steps == 1) return true;
            }
            const site = prior.executor orelse if (imports == 0) self.executor.? else return false;
            const high = if (imports == 0) self.event else self.event - imports - 1;
            return log.filled(site, prior.event, high, if (imports == 0) 0 else steps - 1);
        }

        pub fn beforeRequest(self: Observation) bool {
            return self.schedule == .queued and
                (self.outer or self.outcome == .yielded or self.outcome == .progressed);
        }

        fn advancesTo(
            self: Observation,
            next: Observation,
            masks_schedule: bool,
            destination: ?Destination,
            log: *const RemoteWorkState,
        ) bool {
            if (!self.beforeRequest() or next.execution_revision <= self.execution_revision)
                return false;
            // Without a scheduling command a failure would still be parked.
            // An explicit-only successor was born parked and could not have run.
            if (self.explicit_only or (!masks_schedule and next.schedule == .queued)) return true;
            const controls = next.control_revision - self.control_revision;
            const advances = next.execution_revision - self.execution_revision;
            return next.adjacent(self, advances +| controls, log, destination);
        }

        fn continuesTo(self: Observation, next: Observation, log: *const RemoteWorkState) bool {
            if (self.blocker != next.blocker) return false;
            if (self.sameRequest(next))
                return !self.outer and self.delivery == next.delivery and
                    self.schedule == next.schedule;
            return self.advancesTo(next, false, null, log);
        }
    };

    // A receipt proves an effect even when publication was delayed. Only a
    // current inspection can say whether that effect still needs an owner.
    pub const Grant = union(enum) {
        completion: u64,
        cancellation: u64,

        pub fn revision(self: Grant) u64 {
            return switch (self) {
                inline else => |n| n,
            };
        }

        pub fn admits(self: Grant, value: p.Control) bool {
            if (!value.parent_stopped or !value.automatic()) return false;
            if (value.cleanup_request) |r| return r == self.revision();
            // The only unmarked automatic control is the old completion pump.
            return self == .completion;
        }
    };

    const Publication = struct {
        site: p.Site,
        work: state.Digest,
        epoch: u64,
        event: u64,
        execution: u64,
        control: u64,
        before: ?Revisions = null,

        fn less(_: void, left: Publication, right: Publication) bool {
            const work = std.mem.order(u8, &left.work, &right.work);
            if (work != .eq) return work == .lt;
            if (left.epoch != right.epoch) return left.epoch < right.epoch;
            if (left.event != right.event) return left.event < right.event;
            return left.before != null and right.before == null;
        }

        fn revisions(item: Publication) Revisions {
            return .{ .execution = item.execution, .control = item.control };
        }
    };

    const Revisions = struct { execution: u64, control: u64 };

    // Publications use distinct task events. A read costs nothing, but two
    // reads can require changes anywhere in (after, by] on this executor.
    const Demand = struct {
        site: p.Site,
        after: u64,
        by: u64,
        count: u64,
        through: ?u64 = null,

        fn less(_: void, left: Demand, right: Demand) bool {
            return left.by < right.by;
        }
    };

    fn requireEvents(self: *@This(), item: Publication, previous: ?Publication) !void {
        const prior = if (previous) |last| valid: {
            if (last.epoch != item.epoch or !std.meta.eql(last.site, item.site) or
                !std.meta.eql(last.work, item.work)) break :valid null;
            if (last.event >= item.event) return;
            break :valid last;
        } else null;
        var end = item.event;
        if (item.before != null) {
            if (end == 0) return error.CorruptState;
            end -= 1;
            try self.demands.append(self.allocator, .{
                .site = item.site,
                .after = end,
                .by = item.event,
                .count = 1,
            });
        }
        const start = prior orelse return;
        const until = item.before orelse item.revisions();
        // One operation can change both revisions. Its signed precondition
        // prevents counting that operation again as an intervening change.
        const count = @max(until.execution -| start.execution, until.control -| start.control);
        if (count != 0) try self.demands.append(self.allocator, .{
            .site = item.site,
            .after = start.event,
            .by = end,
            .count = count,
        });
    }

    // If every event is needed, there is no slot for an unreported failure.
    // A full interval can start only at a release and end at a deadline.
    // Check wider intervals too, since overlapping reads share the same slots.
    fn filled(self: *const @This(), site: p.Site, low: u64, high: u64, imported: u64) bool {
        if (imported != 0 and self.fullThrough(site, low, high, imported) >= high) return true;
        for (self.demands.items) |*first| {
            if (first.after > low or !std.meta.eql(first.site, site)) continue;
            // Only the minimal import fixes additional steps on the old branch.
            // All other gaps share the same sweep result for each start.
            if (imported != 0) {
                if (self.fullThrough(site, first.after, high, imported) >= high) return true;
            } else {
                if (first.through == null)
                    first.through = self.fullThrough(site, first.after, 0, 0);
                if (first.through.? >= high) return true;
            }
        }
        return false;
    }

    fn fullThrough(self: *const @This(), site: p.Site, start: u64, high: u64, extra: u64) u64 {
        var required = extra;
        var through = start;
        for (self.demands.items) |item| {
            if (item.after < start or !std.meta.eql(item.site, site)) continue;
            const end = @max(item.by, high);
            required = std.math.add(u64, required, item.count) catch return start;
            if (required > end - start) return start;
            if (required == end - start) through = end;
        }
        return through;
    }

    const Cut = struct {
        command: std.meta.Tag(wc.Work),
        receipt: Observation,
        created: bool = false,
        automatic: bool = false,
        destination: ?Destination = null,
        before: ?Revisions = null,

        fn less(_: void, left: Cut, right: Cut) bool {
            const x = left.receipt;
            const y = right.receipt;
            if (x.epoch != y.epoch) return x.epoch < y.epoch;
            if (x.event != y.event) return x.event < y.event;
            // Readbacks of a publication follow its producing operation.
            return left.command != .inspect and right.command == .inspect;
        }

        fn preserves(step: Cut, prior: Observation, log: *const RemoteWorkState) bool {
            const next = step.receipt;
            if (next.control_revision == prior.control_revision)
                return step.command == .inspect and prior.continuesTo(next, log);
            if (next.control_revision -| prior.control_revision != 1 or
                next.delivery != .ready) return false;
            const waiting = step.command == .cancel and
                next.blocker == .observation_blocked and next.schedule == .queued;
            if (prior.blocker != next.blocker and !waiting) return false;
            const masks = switch (step.command) {
                .request_cut, .realize, .guard, .unguard => false,
                .delegate, .park => true,
                .cancel => if (waiting) true else return false,
                else => return false,
            };
            if (!prior.sameRequest(next))
                return prior.advancesTo(next, masks, step.destination, log);
            if (prior.delivery != .ready or prior.outer) return false;
            // A failure replaces the wait marker. Only another waiting cancel
            // could restore it, and the one control in this gap is accounted for.
            if (!waiting and next.blocker == .observation_blocked) return true;
            if (prior.schedule == .parked or (!masks and prior.schedule == next.schedule))
                return true;
            return next.adjacent(prior, 1, log, step.destination);
        }
    };

    pub fn init(a: std.mem.Allocator, grant: ?Grant) @This() {
        return .{ .cleanup = grant, .allocator = a };
    }

    fn expectedCut(command: wc.Work) ?wc.Expected {
        return switch (command) {
            .advance, .park, .stop_observing => |v| v,
            inline .pump,
            .cancel,
            .delegate,
            .request_cut,
            .realize,
            .guard,
            .unguard,
            .interact,
            => |v| v.expected,
            else => null,
        };
    }

    pub fn siblingPublication(
        self: *@This(),
        a: std.mem.Allocator,
        saved: p.ControlRecord,
        owner: p.Site,
    ) !void {
        const control = saved.control.value;
        const report = saved.report orelse return;
        if (control.expansion != null or report.value.reply.disposition != .observed) return;
        try p.matchReport(a, control, saved.route.items, report);
        // A mutation on this executor can reclaim the entire task. Inspections
        // must not wake one another when several children are dormant.
        if (control.command != .inspect and std.meta.eql(report.value.executor, owner))
            self.sibling_claim_at = @max(
                self.sibling_claim_at,
                report.value.work_state.?.observed_at,
            );
        // A delegated instrument can publish two subjects in one event.
        if (control.command == .delegate and
            control.command.delegate.interpretation != .none) return;
        const expected = expectedCut(control.command);
        if (expected == null and control.command != .inspect) return;
        const bytes = report.value.reply.observation_json.bytes;
        var parsed = try json.parseAsset(a, bytes, bytes.len);
        defer parsed.deinit();
        const v = parsed.value;
        if (json.get(v, "event_watermark") == null) return;
        const c = try Observation.revision(v, "control_revision");
        const e = try Observation.revision(v, "execution_revision");
        try self.siblings.append(self.allocator, .{
            .site = report.value.executor,
            .work = control.subject.work orelse return,
            .epoch = report.value.custody_epoch,
            .event = try Observation.revision(v, "event_watermark"),
            .execution = e,
            .control = c,
            .before = if (expected) |prior| .{
                .execution = prior.execution_revision,
                .control = prior.control_revision,
            } else null,
        });
    }

    fn orderedCuts(self: *const @This()) []const Cut {
        const cuts = self.cuts.items;
        if (!std.sort.isSorted(Cut, cuts, {}, Cut.less)) std.mem.sort(Cut, cuts, {}, Cut.less);
        return cuts;
    }

    fn publication(seen: Observation, before: ?Revisions) Publication {
        return .{
            .work = @splat(0),
            .site = seen.executor.?,
            .epoch = seen.epoch,
            .event = seen.event,
            .execution = seen.execution_revision,
            .control = seen.control_revision,
            .before = before,
        };
    }

    pub fn orderEvents(self: *@This()) !void {
        self.demands.clearRetainingCapacity();
        if (self.siblings.items.len == 0) return;
        std.mem.sort(Publication, self.siblings.items, {}, Publication.less);
        var previous: ?Publication = null;
        for (self.siblings.items) |item| {
            try self.requireEvents(item, previous);
            previous = item;
        }
        if (self.demands.items.len == 0) return;
        previous = null;
        if (self.prefix) |start| {
            if (start.executor != null) previous = publication(start, null);
        }
        for (self.orderedCuts()) |step| {
            const seen = step.receipt;
            if (self.prefix) |start| if (seen.event <= start.event) continue;
            const item = publication(seen, step.before);
            try self.requireEvents(item, previous);
            previous = item;
        }
        std.mem.sort(Demand, self.demands.items, {}, Demand.less);
    }

    pub fn observe(
        self: *@This(),
        a: std.mem.Allocator,
        value: p.Control,
        report: p.Report,
        current: bool,
        same_executor: bool,
    ) !void {
        const grant = self.cleanup orelse return;
        if (report.custody_epoch != 0)
            self.exported_by = @min(
                self.exported_by orelse value.controller_epoch,
                value.controller_epoch,
            );
        if (report.custody_epoch == 0 and (self.original_executor == null or
            self.original_executor.?.controller < value.controller_epoch))
            self.original_executor = .{
                .site = report.executor,
                .controller = value.controller_epoch,
            };
        if (value.expansion != null) return;
        if (value.command == .inspect) {
            const seen = try Observation.decode(a, report);
            const work = report.work_state.?;
            if (current and value.parent_stopped and seen.matches(work) and
                self.inspected_at <= work.observed_at)
            {
                self.inspection = seen;
                self.inspected_at = work.observed_at;
            }
            try self.cuts.append(self.allocator, .{ .command = .inspect, .receipt = seen });
            return;
        }
        const before = expectedCut(value.command) orelse return;
        const receipt = try Observation.decode(a, report);
        const c = receipt.control_revision;
        const e = receipt.execution_revision;
        const control = c > 0 and before.control_revision == c - 1;
        if (!control and (value.command != .advance or before.control_revision != c)) return;
        const created = e > 0 and before.execution_revision == e - 1;
        if (!created and before.execution_revision != e) return;
        try self.cuts.append(self.allocator, .{
            .command = std.meta.activeTag(value.command),
            .receipt = receipt,
            .created = created or receipt.outer,
            .before = .{
                .execution = before.execution_revision,
                .control = before.control_revision,
            },
            .automatic = control and !created and grant.admits(value) and
                (value.command != .pump or same_executor),
            .destination = .{
                .generation = report.work_state.?.observed_at,
                .controller = value.controller_epoch,
            },
        });
    }

    pub fn remember(self: *@This(), receipt: Observation) void {
        self.prefix = receipt;
    }

    // Moving only the controller preserves the old executor's published prefix.
    // The copy cannot establish liveness, custody or a new right to retry.
    pub fn localPrefix(self: *const @This(), child: workspace.Work) ?Observation {
        const seen = self.inspection orelse return null;
        if (child.trial == null or child.cancellation == null or seen.delivery != .ready or
            (child.blocker != seen.blocker and seen.blocker != .observation_blocked)) return null;
        const prior: Observation = .{
            .execution_revision = child.execution_revision,
            .control_revision = child.control_revision,
            .event = child.event_watermark,
            .epoch = 0,
            .schedule = child.schedule,
            .outcome = child.outcome_kind,
            .delivery = if (child.current_occurrence == null) null else .ready,
            .request = child.current_occurrence,
            .blocker = child.blocker,
            .outer = child.outer_operation != null,
            .runnable = null,
            .pending_cancel = !child.cancellation_applied,
            .explicit_only = child.cancellation_applied and
                child.policy.continuation == .explicit_only,
            .frozen = self.exported_by == 0,
            .executor = self.origin,
        };
        if (prior.beforeRequest() and prior.execution_revision < seen.execution_revision)
            return prior;
        if (child.cancellation_applied and prior.sameRequest(seen) and !prior.outer) return prior;
        return null;
    }

    // Follow only the scheduling controls after a proved automatic park.
    pub fn internalPause(self: *const @This(), current: p.WorkState) bool {
        var revision = current.control_revision;
        const cuts = self.orderedCuts();
        var i = cuts.len;
        while (i > 0) {
            i -= 1;
            const step = cuts[i];
            if (step.command == .inspect) continue;
            if (step.receipt.control_revision != revision or revision == 0) return false;
            switch (step.command) {
                .park => return step.automatic and step.receipt.schedule == .parked,
                .advance, .delegate, .cancel => return false,
                else => revision -= 1,
            }
        }
        return false;
    }

    pub fn activated(self: *const @This()) bool {
        for (self.cuts.items) |step| {
            if (step.command == .pump and step.automatic and step.receipt.schedule == .queued and
                step.receipt.delivery == .ready and step.receipt.sameRequest(self.inspection.?))
                return true;
        }
        return false;
    }

    pub fn observationBlocked(self: *const @This(), current: p.WorkState) bool {
        // Release does not invalidate the mutation receipt's revisions.
        if (self.inspection) |seen| {
            if (seen.matches(current)) return seen.waiting;
        }
        for (self.cuts.items) |step| {
            if (step.command != .inspect and step.receipt.matches(current))
                return step.receipt.waiting;
        }
        return false;
    }

    pub fn parkedAfterStop(self: *const @This(), current: p.WorkState) bool {
        const control = self.latest.?.value.control.value;
        if (!control.parent_stopped or control.command != .park) return false;
        for (self.cuts.items) |step| {
            if (step.command == .park and step.receipt.matches(current))
                return step.receipt.delivery != .dispatching;
        }
        return false;
    }

    pub fn pausedDispatch(self: *const @This()) bool {
        const seen = self.inspection.?;
        if (seen.schedule != .parked or seen.blocker != null) return false;
        var queued = false;
        for (self.orderedCuts()) |step| {
            const receipt = step.receipt;
            if (!receipt.sameRequest(seen)) continue;
            if (receipt.control_revision == seen.control_revision and
                step.command == .park and step.automatic and receipt.schedule == .parked)
                return receipt.delivery == .dispatching or
                    (queued and receipt.delivery == .captured and receipt.blocker == null);
            if (receipt.control_revision +| 1 == seen.control_revision and
                receipt.schedule == .queued and receipt.delivery == .ready) queued = true;
        }
        return false;
    }

    // Fold the published history, never the order in which reports arrived.
    // A read can extend a proven interval. It cannot fill an unknown one.
    pub fn inheritedDiagnostic(self: *const @This()) bool {
        const seen = self.inspection.?;
        var prior = self.prefix;
        for (self.orderedCuts()) |step| {
            const next = step.receipt;
            if (next.epoch > seen.epoch or next.event > seen.event) break;
            if (self.prefix) |start| if (next.event <= start.event) continue;
            if (step.created or next.beforeRequest() or
                (next.delivery == .ready and (next.blocker == null or next.discounted)))
            {
                prior = next;
            } else if (prior) |from| {
                prior = if (step.preserves(from, self)) next else null;
            }
        }
        const last = prior orelse return false;
        return last.control_revision == seen.control_revision and last.continuesTo(seen, self);
    }

    pub fn deinit(self: *@This()) void {
        if (self.latest) |*saved| saved.deinit();
        self.demands.deinit(self.allocator);
        self.siblings.deinit(self.allocator);
        self.cuts.deinit(self.allocator);
    }
};

pub const Ownership = enum { preserve, acquire };

pub const OccurrenceSubject = struct { image: state.Digest, cancelling: bool, cleanup: bool };

pub const ControllerHandoff =
    union(enum) { ordinary, progressed, diagnostic: contracts.controller.Diagnostic };

pub const ControllerSuccessionAdmission = struct {
    successor: state.Digest,
    converter: state.Digest,
    input: []u8,
    works: []workspace.WorkObservation,
};

pub const ControllerAdoption = struct {
    operation_id: []const u8,
    task_id: state.TaskId,
    expected_revision: u64,
    request: state.Digest,
    parent: state.Task,
    interaction: state.ControllerInteraction,
    pending: occurrence.Occurrence,
    admitted: ControllerSuccessionAdmission,
    encoded: []const u8,
    succession_id: state.Digest,
};

pub const PlacementImport = struct {
    offer: @import("../placement.zig").Signed(@import("../placement.zig").Offer),
    decision: @import("../placement.zig").Signed(@import("../placement.zig").Decision),
    peer: @import("../placement.zig").Peer,
};

pub const WorkspaceExecution = union(enum) { observation: json.Value, admitted: Admission };

pub const SemanticRuntime = struct {
    admitted: kosmos.RuntimeArtifact,
    guest: state.Reference,
    reference: ?state.Digest = null,

    pub fn deinit(value: *SemanticRuntime) void {
        value.admitted.deinit();
    }
};

pub const InteractionInput = struct { bytes: []u8, origin: ?state.Reference = null };

pub const EncodedInteraction = struct {
    input: ?InteractionInput,
    bytes: []u8,

    pub fn deinit(encoded: *EncodedInteraction, a: std.mem.Allocator) void {
        a.free(encoded.bytes);
        if (encoded.input) |input| a.free(input.bytes);
    }
};

pub const InteractionPublication = struct {
    operation_id: []const u8,
    request: state.Digest,
    parent: state.Task,
    work: workspace.Work,
    port_reference: state.Reference,
    port: workspace.Port,
    pending: occurrence.Occurrence,
    interaction: @FieldType(wc.Work, "interact"),
    encoded: EncodedInteraction,
};

pub const WorkspaceSource = union(enum) { text: []u8, value: WorkspaceValueReference };

pub const WorkspaceValueReference = struct {
    artifact: state.Reference,
    value: state.Reference,
    schema: state.Reference,
    provenance: state.Reference,
};

pub const PreparedSemanticValue = struct {
    schema: []u8,
    value: []u8,
    runtime: []u8,
    origin: workspace.SemanticSource,
    basis: contracts.Decoded(workspace.ReadObservation),

    pub fn deinit(prepared: *PreparedSemanticValue, a: std.mem.Allocator) void {
        a.free(prepared.schema);
        a.free(prepared.value);
        a.free(prepared.runtime);
        prepared.basis.deinit();
    }
};

pub const InspectionValue = struct { schema: []u8, value: []u8 };

pub const WorkspaceAdmission = struct {
    request: state.Digest,
    work: state.Digest,
    kind: @FieldType(wc.Ref, "kind"),
    observation: ?state.Reference,
};

pub const CompilerReadPosition = struct {
    occurrence: state.Digest,
    event_watermark: u64,
    controller_read: ?state.ControllerReadCut,
    root: state.RootCut,
};

pub const SelectedRuntime = struct {
    record: contracts.Decoded(workspace.Runtime),
    admitted: kosmos.RuntimeArtifact,
    pub fn deinit(self: *SelectedRuntime) void {
        self.admitted.deinit();
        self.record.deinit();
    }
};

pub const ControllerRuntimeCut = struct {
    runtime: ?state.Reference = null,
    realization_revision: u64 = 0,
};

pub const StartDelegation = struct {
    record: workspace.Delegation,
    view: ?workspace.ViewArtifact = null,
    request: state.Digest,
    policy: workspace.RunPolicy,
    command: @FieldType(wc.Work, "delegate"),
};

pub const GuardOperation = struct {
    operation_id: ?[]const u8,
    request: state.Digest,
    command: ?workspace.PublicationCommand,
};

pub const GuardRetention = struct {
    candidate: ?[]const u8 = null,
    segment: ?kosmos.RuntimeExperiment.Segment = null,
    reference: ?[]const u8 = null,
    code: ?[]const u8 = null,
};

pub const PlacementPending = struct {
    task: state.TaskId,
    id: state.Digest,
    kind: PlacementKind,
};

pub const PlacementJob = struct {
    task: state.TaskId,
    id: state.Digest,
    kind: PlacementKind,
    job: *@import("../placement_job.zig").Job,
};

pub const RuntimeCache = struct {
    epoch: u64,
    artifact: kosmos.RuntimeArtifact,
    compiled: bool = false,
};
