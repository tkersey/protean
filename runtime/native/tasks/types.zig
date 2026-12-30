const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const evaluator = @import("protean_evaluator");
const kosmos = @import("kosmos");
const registry = @import("../registry.zig");
const json = @import("../json.zig");
const workspace = @import("../workspace_state.zig");
const Sha256 = @import("protean_content").Sha256;
const wc = contracts.workspace;
const PlacementSubject = @import("../placement.zig").Subject;

/// Terminal execution and settled cleanup are distinct Kosmos observations.
pub fn cleanupComplete(outcome: data.invocation.Outcome) bool {
    return switch (outcome) {
        .completed => true,
        .failed => |failure| std.mem.eql(u8, failure.cleanup_failures, &.{0}),
        .cancelled => |cancelled| std.mem.eql(u8, cancelled.cleanup_failures, &.{0}),
        else => false,
    };
}

pub const ProfileObjects = struct {
    policy: storage.Content,
    resources: []storage.Content,

    pub fn init(a: std.mem.Allocator, profile: Profile) !ProfileObjects {
        const resources = try a.alloc(storage.Content, profile.resources.len);
        for (resources, profile.resources) |*content, bytes| content.* = .of(bytes);
        return .{ .policy = .of(profile.bytes), .resources = resources };
    }

    fn current(content: storage.Content, bytes: []const u8) storage.Content {
        if (bytes.ptr == content.bytes.ptr and bytes.len == content.bytes.len) return content;
        return .of(bytes);
    }

    pub fn policyFor(self: ProfileObjects, profile: Profile) storage.Content {
        return current(self.policy, profile.bytes);
    }

    pub fn resourceFor(self: ProfileObjects, profile: Profile, index: usize) storage.Content {
        const bytes = profile.resources[index];
        if (index >= self.resources.len) return .of(bytes);
        return current(self.resources[index], bytes);
    }
};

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
    roots: ?*evaluator.Roots = null,
    certification_hold: bool = false,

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
        return self.boundResources(a, image, null);
    }

    pub fn boundResources(
        self: Profile,
        a: std.mem.Allocator,
        image: state.Digest,
        objects: ?ProfileObjects,
    ) !state.Digest {
        const refs = try a.alloc(state.Reference, self.resources.len);
        defer a.free(refs);
        for (self.resources, refs, 0..) |bytes, *ref, i| {
            ref.* = if (objects) |held|
                held.resourceFor(self, i).reference
            else
                storage.Content.of(bytes).reference;
        }
        const policy = if (objects) |held| held.policyFor(self) else storage.Content.of(self.bytes);
        return registry.resourceIdentity(image, policy.reference.digest, refs);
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
pub const Stepped = ?Admission;
pub const RecoveryAvailability = struct {
    occurrence: state.Digest,
    attempt: state.Digest,
    mechanisms: []const state.RecoveryRequest,
};
pub const SubjectAction = union(enum) {
    none,
    recovery: RecoveryAvailability,
    disposition: Selection,
    unknown_child: Selection,

    pub const Selection = struct {
        occurrence: state.Digest,
        attempt: state.Digest,
        execution_revision: u64,
        control_revision: u64,
    };
};
pub const Status = state.Status;
pub const Work = struct {
    owner_epoch: state.Digest,
    content_stamp: ?u64 = null,
    dispatch_index: usize = 0,
    sealed_at: u64 = 0,
    started: bool = false,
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

    pub fn subject(self: Work) workspace.Subject {
        return .{ .task = self.task, .work = self.subject_work, .residual = self.subject_residual };
    }

    pub fn retainedBytes(self: Work) u64 {
        const prepared: u64 = if (self.prepared) |body| body.len else 0;
        const recovery: u64 = if (self.recovery) |item| item.body.len else 0;
        return self.request.len + prepared + self.profile.len + recovery;
    }

    pub fn sameAttempt(self: Work, other: Work) bool {
        if (!same(&self.owner_epoch, &other.owner_epoch) or
            !contracts.eql(self.subject(), other.subject()) or
            self.operation != other.operation or
            !same(&self.occurrence, &other.occurrence) or
            !same(&self.attempt, &other.attempt)) return false;
        if ((self.recovery != null) != (other.recovery != null)) return false;
        if (self.recovery) |item| return same(&item.id, &other.recovery.?.id);
        return true;
    }
};
const Preview = @import("cleanup_preview.zig").Pending;
pub const PendingBoot = struct {
    allocator: std.mem.Allocator,
    reaper: *evaluator.Reaper,
    key: state.Digest,
    active: Active,

    pub fn destroy(self: *PendingBoot) void {
        evaluator.discardOrReap(self.active.driver.work, self.reaper);
        self.allocator.destroy(self);
    }
};
pub const Runnable = struct {
    boot: ?*PendingBoot = null,
    preview: ?*Preview = null,
    subject: workspace.Subject,
    authored_wait: ?state.Digest = null,
    policy_denied: bool = false,
    comparison_after: i96 = 0,
    until: i96 = 0,
    pair: ?state.CutPair = null,
};
pub const RunnableQueue = struct {
    const Rows = std.MultiArrayList(Runnable);
    rows: Rows = .empty,
    len: usize = 0,
    cursor: usize = 0,
    pub fn deinit(self: *RunnableQueue, a: std.mem.Allocator) void {
        self.rows.deinit(a);
    }
    pub fn items(self: *const RunnableQueue, comptime field: Rows.Field) []@FieldType(
        Runnable,
        @tagName(field),
    ) {
        return self.rows.items(field)[0..self.len];
    }
    pub fn ensureUnusedCapacity(self: *RunnableQueue, a: std.mem.Allocator, n: usize) !void {
        try self.rows.ensureUnusedCapacity(a, n);
    }
    pub fn append(self: *RunnableQueue, a: std.mem.Allocator, entry: Runnable) !void {
        try self.ensureUnusedCapacity(a, 1);
        self.appendAssumeCapacity(entry);
    }
    pub fn appendAssumeCapacity(self: *RunnableQueue, entry: Runnable) void {
        if (self.cursor != 0) {
            self.rows.insertAssumeCapacity(self.cursor, entry);
            self.cursor += 1;
        } else if (self.len == self.rows.len) {
            self.rows.appendAssumeCapacity(entry);
        } else {
            self.rows.appendAssumeCapacity(self.rows.get(self.len));
            self.rows.set(self.len, entry);
        }
        self.len += 1;
    }
    pub fn find(self: *const RunnableQueue, subject: workspace.Subject, start: usize) ?usize {
        for (self.rows.items(.subject)[start..], start..) |item, i| {
            if (contracts.eql(item, subject)) return i;
        }
        return null;
    }
    pub fn takePreview(self: *RunnableQueue, id: state.TaskId) ?*Preview {
        const index = self.find(.{ .task = id }, 0) orelse return null;
        const slot = &self.rows.items(.preview)[index];
        const held = slot.*;
        slot.* = null;
        return held;
    }
    pub fn takeBoot(self: *RunnableQueue, id: state.TaskId) ?*PendingBoot {
        const index = self.find(.{ .task = id }, 0) orelse return null;
        const slot = &self.rows.items(.boot)[index];
        const held = slot.*;
        slot.* = null;
        return held;
    }
    pub fn clearPreparations(self: *RunnableQueue) void {
        for (0..self.len) |index| self.endPreparation(index);
    }
    fn endPreparation(self: *RunnableQueue, index: usize) void {
        if (self.items(.preview)[index]) |held| held.destroy();
        if (self.items(.boot)[index]) |held| held.destroy();
        self.items(.preview)[index] = null;
        self.items(.boot)[index] = null;
    }
    pub fn rejoin(self: *RunnableQueue, subject: workspace.Subject) void {
        const index = self.find(subject, 0) orelse return;
        if (index >= self.len or (index + 1) % self.len == self.cursor) return;
        const entry = self.rows.get(index);
        self.items(.preview)[index] = null;
        self.items(.boot)[index] = null;
        self.removeAt(index);
        self.appendAssumeCapacity(entry);
    }
    pub fn suspendWait(
        self: *RunnableQueue,
        subject: workspace.Subject,
        id: state.Digest,
    ) void {
        const index = self.find(subject, 0) orelse return;
        if (index >= self.len) return;
        self.removeAt(index);
        self.rows.appendAssumeCapacity(.{ .subject = subject, .authored_wait = id });
    }
    pub fn awaits(self: *const RunnableQueue, subject: workspace.Subject, id: state.Digest) bool {
        const index = self.find(subject, self.len) orelse return false;
        const waiting = self.rows.items(.authored_wait)[index] orelse return false;
        return same(&waiting, &id);
    }
    pub fn removePlacement(self: *RunnableQueue, subject: PlacementSubject) void {
        var index = self.rows.len;
        while (index != 0) {
            index -= 1;
            const item = self.rows.items(.subject)[index];
            if (contracts.eql(item.task, subject.task) and contracts.eql(item.work, subject.work))
                self.removeAt(index);
        }
    }
    pub fn remove(self: *RunnableQueue, subject: workspace.Subject) void {
        const index = self.find(subject, 0) orelse return;
        self.removeAt(index);
    }
    fn removeAt(self: *RunnableQueue, index: usize) void {
        if (index >= self.len) {
            if (self.rows.items(.authored_wait)[index] != null) self.rows.swapRemove(index);
            return;
        }
        self.endPreparation(index);
        self.rows.orderedRemove(index);
        self.len -= 1;
        if (index < self.cursor) self.cursor -= 1;
        if (self.cursor == self.len) self.cursor = 0;
    }
};
pub const ShutdownCancellation = struct {
    identity: state.Digest,
    control_revision: u64,
    reason: [state.Reason.max_length.?]u8 = undefined,
    reason_len: u16,

    pub fn init(identity: state.Digest, revision: u64, reason: []const u8) !ShutdownCancellation {
        try validReason(.{ .bytes = reason });
        var pending: ShutdownCancellation = .{
            .identity = identity,
            .control_revision = revision,
            .reason_len = @intCast(reason.len),
        };
        @memcpy(pending.reason[0..reason.len], reason);
        return pending;
    }
};

pub const Scheduling = struct {
    shutdown_rescan: bool = false,
    resident_releases: u64 = 0,
    resident_opens: u64 = 0,
    owner_step_ns_max: u64 = 0,
    cut_refusal: state.CutRecord = .{ .premises = @splat(0) },
    cut_cancel_refused: bool = false,
    refusal_epoch: u64 = 0,
    recorded_epoch: u64 = 0,
};
pub const attempts_count_default: u32 = 32;
pub const attempts_bytes_default: u64 = 512 * 1024 * 1024;
pub const Attempts = struct {
    const Send = registry.SendGate.Send;
    sends: []Send = &.{},
    items: std.ArrayList(Work) = .empty,
    bytes: u64 = 0,
    count_max: u32 = attempts_count_default,
    bytes_max: u64 = attempts_bytes_default,

    pub fn reserve(self: *Attempts, a: std.mem.Allocator) !void {
        if (self.count_max == 0) return error.InvalidState;
        if (!self.idle()) return error.Busy;
        const sends = try a.alloc(Send, self.count_max);
        errdefer a.free(sends);
        try self.items.ensureTotalCapacityPrecise(a, self.count_max);
        @memset(sends, .{});
        a.free(self.sends);
        self.sends = sends;
    }

    fn registered(self: *Attempts, id: state.Digest) ?*Send {
        for (self.sends) |*send| {
            if (send.gate != null and same(&send.attempt, &id)) return send;
        }
        return null;
    }

    pub fn authorizeSend(
        self: *Attempts,
        gate: *registry.SendGate,
        id: state.Digest,
    ) !*Send {
        if (self.registered(id)) |send| return send;
        for (self.sends) |*send| {
            if (send.gate != null) continue;
            gate.authorize(send, id);
            return send;
        }
        return error.InvalidState;
    }

    pub fn deinit(self: *Attempts, a: std.mem.Allocator) void {
        std.debug.assert(self.items.items.len == 0);
        a.free(self.sends);
        self.items.deinit(a);
        self.* = undefined;
    }

    pub fn admits(self: *const Attempts, subject: workspace.Subject) bool {
        if (self.items.items.len >= self.count_max) return false;
        if (self.bytes >= self.bytes_max) return false;
        for (self.items.items) |item| if (contracts.eql(item.subject(), subject)) return false;
        return true;
    }

    pub fn idle(self: *const Attempts) bool {
        return self.items.items.len == 0;
    }

    pub fn first(self: *const Attempts) ?Work {
        if (self.items.items.len == 0) return null;
        return self.items.items[0];
    }

    pub fn find(self: *Attempts, subject: workspace.Subject) ?*Work {
        for (self.items.items) |*item| if (contracts.eql(item.subject(), subject)) return item;
        return null;
    }

    pub fn retained(self: *Attempts, work: Work) !*Work {
        const entries = self.items.items;
        if (work.dispatch_index < entries.len) {
            const item = &entries[work.dispatch_index];
            if (item.sameAttempt(work)) return item;
        }
        const item = self.find(work.subject()) orelse return error.StaleOccurrence;
        if (!item.sameAttempt(work)) return error.StaleOccurrence;
        return item;
    }

    pub fn holds(self: *const Attempts, work: Work) bool {
        for (self.items.items) |item| if (item.sameAttempt(work)) return true;
        return false;
    }

    pub fn holdsPlacement(self: *const Attempts, subject: PlacementSubject) bool {
        for (self.items.items) |work| {
            if (contracts.eql(work.task, subject.task) and
                contracts.eql(work.subject_work, subject.work)) return true;
        }
        return false;
    }

    pub fn holdsTask(self: *const Attempts, task: state.TaskId) bool {
        for (self.items.items) |item| if (same(&item.task, &task)) return true;
        return false;
    }

    pub fn insert(self: *Attempts, work: Work) !*Work {
        if (!self.admits(work.subject())) return error.Busy;
        if (self.items.items.len >= self.items.capacity) return error.InvalidState;
        const index = self.items.items.len;
        self.items.appendAssumeCapacity(work);
        const issued = &self.items.items[index];
        issued.dispatch_index = index;
        issued.sealed_at = 0;
        issued.started = false;
        self.bytes += work.retainedBytes();
        return issued;
    }

    pub fn take(self: *Attempts, work: Work) ?Work {
        for (self.items.items, 0..) |item, index| if (item.sameAttempt(work)) {
            const removed = self.items.swapRemove(index);
            if (self.registered(removed.attempt)) |send| send.retire();
            self.bytes -= removed.retainedBytes();
            return removed;
        };
        return null;
    }

    pub fn discard(self: *Attempts, work: Work) void {
        _ = self.take(work);
    }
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
pub const Release = enum { retire, close };
pub const Active = struct {
    task: state.TaskId,
    subject: ActiveSubject = .root,
    execution_revision: u64,
    realization_revision: u64 = 0,
    outer_operation: ?state.Reference = null,
    root_control: ?[]u8 = null,
    root_quantum: u64 = 0,
    root_cut_ready: bool = false,
    residual_traced: bool = false,
    advanced: bool = false,
    turn: ?Turn = null,
    driver: Resident,
};

pub const Turn = struct {
    event_watermark: u64,
    control: []u8,
    quantum: u64,
    elapsed: u64,
};

pub const resident_capacity = 32;

comptime {
    const host = evaluator.host_capacities;
    std.debug.assert(resident_capacity * 3 + runtime_cache_capacity * 2 < host.prepared);
    std.debug.assert(resident_capacity + runtime_cache_capacity * 2 < host.runtime);
    std.debug.assert(resident_capacity < host.resident);
}

pub const Services = struct {
    first: ?*Residents = null,
    delays: std.ArrayList(Runnable) = .empty,

    pub fn delayed(self: Services, subject: workspace.Subject) ?usize {
        for (self.delays.items, 0..) |entry, index| {
            if (contracts.eql(entry.subject, subject)) return index;
        }
        return null;
    }

    pub fn reserveDelay(self: *Services, a: std.mem.Allocator, at: i96) !void {
        var i: usize = 0;
        while (i < self.delays.items.len) {
            if (self.delays.items[i].until > at) {
                i += 1;
            } else _ = self.delays.swapRemove(i);
        }
        try self.delays.ensureUnusedCapacity(a, 1);
    }

    pub fn attach(self: *Services, pool: *Residents, epoch: state.Digest) void {
        pool.epoch = epoch;
        pool.next = self.first;
        self.first = pool;
    }

    pub fn detach(self: *Services, pool: *Residents) void {
        var link = &self.first;
        while (link.*) |item| : (link = &item.next) {
            if (item != pool) continue;
            link.* = item.next;
            return;
        }
        unreachable;
    }

    pub fn expireRootWait(
        self: Services,
        publisher: *const RunnableQueue,
        prior: *const occurrence.Occurrence,
    ) void {
        var next = self.first;
        while (next) |pool| : (next = pool.next) {
            const queue = &pool.runnable;
            if (queue == publisher) continue;
            const index = queue.find(.{ .task = prior.task }, 0) orelse continue;
            const expected = queue.rows.items(.authored_wait)[index] orelse continue;
            if (same(&expected, &prior.id)) queue.removeAt(index);
        }
    }

    pub fn endPreparations(self: Services, id: state.TaskId) void {
        var next = self.first;
        while (next) |pool| : (next = pool.next) {
            const queue = &pool.runnable;
            const index = queue.find(.{ .task = id }, 0) orelse continue;
            if (index < queue.len) queue.endPreparation(index);
        }
    }

    pub fn holdsRoot(self: Services, id: state.TaskId) bool {
        var next = self.first;
        while (next) |pool| : (next = pool.next) {
            const active = pool.active orelse continue;
            if (active.subject == .root and same(&active.task, &id) and
                active.root_control != null) return true;
        }
        return false;
    }

    pub fn recoveryOwner(self: Services, item: *const state.Reconciliation) ?*Residents {
        const epoch = item.owner_epoch orelse return null;
        var next = self.first;
        while (next) |pool| : (next = pool.next) {
            if (same(&pool.epoch, &epoch) and pool.recoveries.contains(item.id)) return pool;
        }
        return null;
    }

    pub fn find(self: Services, subject: workspace.Subject) ?*Work {
        var next = self.first;
        while (next) |pool| : (next = pool.next) {
            if (pool.attempts.find(subject)) |work| return work;
        }
        return null;
    }

    pub fn holdsPlacement(self: Services, subject: PlacementSubject) bool {
        var next = self.first;
        while (next) |pool| : (next = pool.next) {
            if (pool.attempts.holdsPlacement(subject)) return true;
        }
        return false;
    }

    pub fn waitingToFreeze(self: Services, task: state.TaskId) bool {
        return self.freezePriority(task, .replay);
    }

    pub fn freezePriority(
        self: Services,
        task: state.TaskId,
        turn: enum { replay, controller },
    ) bool {
        var next = self.first;
        while (next) |pool| : (next = pool.next) {
            const wait = pool.freeze_wait orelse continue;
            if (turn == .controller and wait.slot_busy) continue;
            if (same(&wait.task, &task)) return true;
        }
        return false;
    }

    pub fn releaseFreezeWait(self: Services, task: state.TaskId, transfer: state.Digest) void {
        var next = self.first;
        while (next) |pool| : (next = pool.next) {
            const wait = pool.freeze_wait orelse continue;
            if (same(&wait.task, &task) and same(&wait.transfer, &transfer))
                pool.freeze_wait = null;
        }
    }

    pub fn busy(self: Services, task: ?state.TaskId) bool {
        var next = self.first;
        while (next) |pool| : (next = pool.next) {
            if (task) |id| {
                if (pool.attempts.holdsTask(id)) return true;
            } else if (!pool.attempts.idle()) return true;
        }
        return false;
    }

    pub fn cancelWorkWait(self: Services, task: state.TaskId, work: state.Digest) void {
        var next = self.first;
        while (next) |pool| : (next = pool.next)
            pool.preparations.cancelWait(.{ .task = task, .work = work });
    }

    pub fn cancel(self: Services, task: state.TaskId) void {
        var next = self.first;
        while (next) |pool| : (next = pool.next) {
            pool.preparations.cancelTaskWaits(task);
            for (pool.attempts.items.items) |*work| {
                if (same(&work.task, &task)) work.cancel_requested = true;
            }
        }
    }
};

pub const Residents = struct {
    next: ?*Residents = null,
    epoch: state.Digest = undefined,
    allocator: std.mem.Allocator,
    profile: Profile,
    roots: *evaluator.Roots,
    attempts: Attempts = .{},
    preparations: @import("../preparation.zig").Preparations,
    recoveries: std.AutoHashMapUnmanaged(state.Digest, void) = .empty,
    runnable: RunnableQueue = .{},
    freeze_wait: ?struct {
        task: state.TaskId,
        transfer: state.Digest,
        slot_busy: bool = false,
    } = null,
    active: ?Active = null,
    entries: [resident_capacity]Parked = undefined,
    count: usize = 0,
    clock: u64 = 0,
    limit: usize = resident_capacity,

    pub const Parked = struct { active: Active, stopped: u64 };

    pub fn push(self: *Residents, active: Active) void {
        std.debug.assert(self.count < resident_capacity);
        self.clock += 1;
        self.entries[self.count] = .{ .active = active, .stopped = self.clock };
        self.count += 1;
    }

    pub fn take(self: *Residents, index: usize) Active {
        std.debug.assert(index < self.count);
        const taken = self.entries[index].active;
        self.count -= 1;
        self.entries[index] = self.entries[self.count];
        return taken;
    }

    pub fn owner(self: *const Residents, subject: workspace.Subject) ?usize {
        for (self.entries[0..self.count], 0..) |entry, index| {
            if (owns(entry.active, subject)) return index;
        }
        return null;
    }

    pub fn victim(self: *const Residents) usize {
        std.debug.assert(self.count > 0);
        var chosen: ?usize = null;
        var oldest: ?usize = null;
        for (self.entries[0..self.count], 0..) |entry, index| {
            if (entry.active.turn != null) continue;
            if (oldest == null or entry.stopped < self.entries[oldest.?].stopped) oldest = index;
            if (entry.active.driver.hasActiveAttempt()) continue;
            if (chosen == null or entry.stopped < self.entries[chosen.?].stopped) chosen = index;
        }
        return chosen orelse oldest.?;
    }

    pub fn occupied(self: *const Residents) bool {
        return self.active != null or self.count != 0;
    }

    pub fn holds(self: *const Residents) bool {
        var held: usize = 0;
        for (self.entries[0..self.count]) |entry| held += @intFromBool(entry.active.turn != null);
        return held + 3 <= self.limit;
    }
};

pub fn owns(active: Active, subject: workspace.Subject) bool {
    if (!same(&active.task, &subject.task)) return false;
    return switch (active.subject) {
        .root, .preparation => subject.work == null and subject.residual == null,
        .work => |id| subject.work != null and contracts.eql(id, subject.work.?),
        .residual => |id| subject.residual != null and contracts.eql(id, subject.residual.?),
    };
}

pub const Resident = union(enum) {
    root: *evaluator.Root,
    work: *evaluator.Driver,

    pub fn revise(self: Resident, revision: u64) void {
        switch (self) {
            .root => |root| root.revise(revision),
            .work => |driver| driver.revise(revision),
        }
    }

    pub fn attemptOpen(self: Resident) bool {
        return switch (self) {
            .root => |root| root.attemptOpen(),
            .work => |driver| driver.attemptOpen(),
        };
    }

    pub fn hasActiveAttempt(self: Resident) bool {
        return switch (self) {
            .root => |root| root.hasActiveAttempt(),
            .work => |driver| driver.hasActiveAttempt(),
        };
    }

    pub fn live(self: Resident) bool {
        return switch (self) {
            .root => |root| root.live(),
            .work => |driver| driver.live(),
        };
    }
    pub fn retire(self: Resident) !void {
        switch (self) {
            .root => |root| try root.retire(),
            .work => |driver| try driver.retire(),
        }
    }
    pub fn close(self: Resident) !void {
        switch (self) {
            .root => |root| try root.close(),
            .work => |driver| try driver.close(),
        }
    }
    pub fn destroy(self: Resident) !void {
        switch (self) {
            .root => |root| try root.destroy(),
            .work => |driver| try driver.destroy(),
        }
    }
    pub fn end(self: Resident, teardown: evaluator.Teardown) !void {
        switch (self) {
            .root => |root| try root.end(teardown),
            .work => |driver| try driver.end(teardown),
        }
    }
    pub fn source(self: Resident) !evaluator.Source {
        return switch (self) {
            .root => |root| root.source(),
            .work => |driver| driver.source(),
        };
    }
    pub fn settling(self: Resident) ?evaluator.Settling {
        return switch (self) {
            .root => |root| root.settling(),
            .work => |driver| driver.settling(),
        };
    }
    pub fn position(self: Resident) !state.CutAt {
        const revision = switch (self) {
            .root => |root| try root.outerRevision(),
            .work => |driver| try driver.turnRevision(),
        };
        const origin = switch (self) {
            inline else => |driver| driver.turnBaseline(),
        };
        return .{ .revision = revision, .origin = origin };
    }
    pub fn progressPair(self: Resident) !?kosmos.Diagnostics.Certification.Pair {
        return switch (self) {
            .root => |root| root.progressPair(),
            .work => |driver| driver.progressPair(),
        };
    }
    pub fn custodyKey(self: Resident) ?evaluator.AttemptKey {
        return switch (self) {
            .root => |root| root.custodyKey(),
            .work => |driver| driver.custodyKey(),
        };
    }
    pub fn slotKey(self: Resident) ?evaluator.AttemptKey {
        return switch (self) {
            .root => |root| root.slotKey(),
            .work => |driver| driver.slotKey(),
        };
    }
    pub fn reap(self: Resident, reaper: *evaluator.Reaper) void {
        switch (self) {
            .root => |root| root.reap(),
            .work => |driver| driver.reapInto(reaper),
        }
    }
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
pub fn placementImportDigest(
    a: std.mem.Allocator,
    archive: state.Digest,
    transfer: state.Digest,
) !state.Digest {
    const Request = struct {
        method: state.Method,
        archive: state.Digest,
        transfer: state.Digest,
    };
    return operation(Request, a, .{
        .method = .import_checkpoint,
        .archive = archive,
        .transfer = transfer,
    });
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

    pub fn derivedRuntime(
        code: state.Reference,
        ancestor: state.Reference,
        checker: []const u8,
    ) CompilerFact {
        return .{
            .kind = .runtime,
            .input = code,
            .output = ancestor,
            .context = storage.digest(checker),
        };
    }
};

pub const SemanticRendering = union(enum) {
    source: struct { guest: ?state.Reference, section: wc.SemanticSection },
    page: struct { guest: state.Reference, section: wc.SemanticSection, page: wc.Page },
    value: struct { module: wc.SemanticModule, references: bool },
};

pub const SemanticReadSubject = struct { runtime: ?state.Reference, guest: state.Reference };

pub const RemoteWorkState = @import("../placement_journal.zig").RemoteWorkState;

pub const Ownership = enum { preserve, acquire, restore };

pub const OccurrenceSubject = struct { image: state.Digest, cancellation: occurrence.Cancellation };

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
    automatic: bool,
    offer: @import("../placement.zig").Signed(@import("../placement.zig").Offer),
    decision: @import("../placement.zig").Signed(@import("../placement.zig").Decision),
    peer: @import("../placement.zig").Peer,
};

pub const WorkspaceExecution = union(enum) { observation: json.Value, admitted: Admission };

pub const SemanticRuntime = struct {
    host: *kosmos.Host,
    admitted: kosmos.RuntimeArtifact,
    guest: state.Reference,
    reference: ?state.Reference = null,
    owns_host: bool = false,

    pub fn deinit(value: *SemanticRuntime) void {
        releaseRuntime(value.host, value.admitted);
        if (value.owns_host) @import("../workspace_build.zig").destroyHost(value.host);
    }
};

pub fn releaseRuntime(host: *kosmos.Host, runtime: kosmos.RuntimeArtifact) void {
    host.releaseRuntime(runtime) catch |err| {
        std.debug.panic("runtime release failed: {s}", .{@errorName(err)});
    };
}

pub fn releasePrepared(host: *kosmos.Host, prepared: kosmos.Prepared) void {
    host.releasePrepared(prepared) catch |err| {
        std.debug.panic("preparation release failed: {s}", .{@errorName(err)});
    };
}

pub fn readCapsule(
    a: std.mem.Allocator,
    bytes: []const u8,
) !contracts.Decoded(kosmos.Capsule.Envelope) {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const value = try kosmos.Capsule.read(arena.allocator(), bytes);
    return .{ .arena = arena, .value = value };
}

pub fn readCapsuleCommand(
    a: std.mem.Allocator,
    bytes: []const u8,
) !contracts.Decoded(kosmos.Capsule.Command) {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const value = try kosmos.Capsule.readCommand(arena.allocator(), bytes);
    return .{ .arena = arena, .value = value };
}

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

pub const Executable = struct {
    prepared: kosmos.Prepared,
    producer: kosmos.ProducingRoot,

    pub fn sliced(self: Executable) bool {
        return evaluator.slicedRoot(self.producer);
    }
};

pub const SelectedRuntime = struct {
    record: contracts.Decoded(workspace.Runtime),
    host: *kosmos.Host,
    admitted: kosmos.RuntimeArtifact,
    hooks: kosmos.Instrumentation.Hooks,
    guest: state.Digest,
    owns_host: bool = false,
    pub fn deinit(self: *SelectedRuntime) void {
        releaseRuntime(self.host, self.admitted);
        if (self.owns_host) @import("../workspace_build.zig").destroyHost(self.host);
        self.record.deinit();
    }
};

pub const Decision = enum { admit, preserve };

pub const RuntimeUse = enum {
    execution,
    inspection,

    pub fn isolated(use: RuntimeUse) bool {
        return use == .inspection;
    }
};

pub const RootFamily = union(enum) {
    packaged,
    authored: state.Digest,
};

pub const CheckedFamily = struct {
    family: RootFamily,
    stamp: u64,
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
    replaced_outer: bool = false,
    dropped: ?evaluator.Omission = null,
};

pub fn elapsedSince(io: std.Io, started: std.Io.Timestamp) u64 {
    const nanoseconds = std.Io.Clock.awake.now(io).nanoseconds - started.nanoseconds;
    return std.math.cast(u64, @max(0, nanoseconds)) orelse std.math.maxInt(u64);
}

pub fn validReason(reason: state.Reason) !void {
    if (reason.bytes.len > 256 or !std.unicode.utf8ValidateSlice(reason.bytes))
        return error.InvalidParams;
}

pub const GuardRetention = struct {
    candidate: ?[]const u8 = null,
    segment: ?kosmos.ExperimentSegment = null,
    reference: ?evaluator.Driver.Retained = null,
    clear_drop: bool = false,
};

pub const PlacementPending = struct {
    subject: PlacementSubject,
    id: state.Digest,
    kind: PlacementKind,
    waiting_at: ?u64 = null,
};

pub const PlacementJob = struct {
    subject: PlacementSubject,
    id: state.Digest,
    kind: PlacementKind,
    job: *@import("../placement_job.zig").Job,
};

pub const RuntimeCache = struct {
    selection: ?struct {
        task: state.TaskId,
        reference: state.Reference,
        root: state.Digest,
    } = null,
    epoch: u64,
    artifact: kosmos.RuntimeArtifact,
    identity: kosmos.Digest,
    guest: ?kosmos.Digest,
    hooks: kosmos.Instrumentation.Hooks,
    compiled: bool = false,
    used: u64 = 0,
};

pub const runtime_cache_capacity = 16;

pub const RuntimeCaches = struct {
    entries: [runtime_cache_capacity]RuntimeCache = undefined,
    count: usize = 0,
    clock: u64 = 0,
    families: std.AutoHashMapUnmanaged(state.Digest, CheckedFamily) = .empty,

    pub fn find(self: *RuntimeCaches, identity: kosmos.Digest) ?*RuntimeCache {
        for (self.entries[0..self.count]) |*entry| {
            if (!contracts.eql(entry.identity, identity)) continue;
            self.clock += 1;
            entry.used = self.clock;
            return entry;
        }
        return null;
    }

    pub fn put(self: *RuntimeCaches, host: *kosmos.Host, entry: RuntimeCache) *RuntimeCache {
        std.debug.assert(self.count <= runtime_cache_capacity);
        const slot = if (self.find(entry.identity)) |stale| replaced: {
            releaseRuntime(host, stale.artifact);
            break :replaced stale;
        } else if (self.count < runtime_cache_capacity) fresh: {
            self.count += 1;
            break :fresh &self.entries[self.count - 1];
        } else oldest: {
            var victim = &self.entries[0];
            for (self.entries[1..]) |*candidate| {
                if (candidate.used < victim.used) victim = candidate;
            }
            releaseRuntime(host, victim.artifact);
            break :oldest victim;
        };
        self.clock += 1;
        slot.* = entry;
        slot.used = self.clock;
        return slot;
    }

    pub fn latest(self: *RuntimeCaches) ?*RuntimeCache {
        if (self.count == 0) return null;
        var newest = &self.entries[0];
        for (self.entries[1..self.count]) |*entry| {
            if (entry.used > newest.used) newest = entry;
        }
        return newest;
    }

    pub fn release(self: *RuntimeCaches, host: *kosmos.Host) void {
        for (self.entries[0..self.count]) |entry| releaseRuntime(host, entry.artifact);
        self.count = 0;
    }

    pub fn rememberFamily(
        self: *RuntimeCaches,
        allocator: std.mem.Allocator,
        root: state.Digest,
        checked: CheckedFamily,
    ) error{OutOfMemory}!void {
        if (self.families.count() >= evaluator.host_capacities.runtime and
            !self.families.contains(root)) self.families.clearRetainingCapacity();
        try self.families.put(allocator, root, checked);
    }
};

pub fn packagedIdentity(roots: *evaluator.Roots) !kosmos.Digest {
    const host = kosmos.recordingHost(roots.host());
    const runtime = try roots.retainRuntime();
    defer releaseRuntime(host, runtime);
    return host.artifactIdentity(runtime);
}

pub fn preparedIdentity(host: *kosmos.Host, prepared: kosmos.Prepared) !kosmos.Digest {
    const runtime = try host.retainRuntime(prepared);
    defer releaseRuntime(host, runtime);
    return host.artifactIdentity(runtime);
}
