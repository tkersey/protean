const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const evaluator = @import("protean_evaluator");
const state = @import("../state.zig");
const storage = @import("../store.zig");
const workspace = @import("../workspace_state.zig");
const certification = @import("../certification.zig");
const Sha256 = @import("protean_content").Sha256;
const task_types = @import("types.zig");
const json = @import("../json.zig");
const kosmos = @import("kosmos");
const Refused = evaluator.Driver.Refused;
pub const Delivery = std.meta.Tag(@import("../occurrence.zig").State);

pub const retries = 3;
pub const limit = 8;
pub const succession_cut = "{\"subject\":\"succession\"}";
pub const root_cut = "{\"subject\":\"root\"}";

pub const Turn = union(enum) {
    root: *state.RootOperation,
    residual: *state.ControllerResidual,
    work: *workspace.Work,
    succession: *state.ControllerSuccession,

    pub fn stored(self: Turn) ?state.CutRecord {
        return switch (self) {
            inline else => |row| row.cut,
        };
    }
    pub fn pending(self: Turn) ?state.OuterOperation {
        return switch (self) {
            .root => |row| row.pending,
            .succession => null,
            .residual => |row| row.outer_operation,
            .work => |row| row.outer_operation orelse
                if (row.guard) |guard| guard.reference_operation else null,
        };
    }
    fn subject(self: Turn, task: state.TaskId) workspace.Subject {
        return switch (self) {
            .root, .succession => .{ .task = task },
            .residual => |row| .{ .task = task, .residual = row.id },
            .work => |row| .{ .task = task, .work = row.id },
        };
    }
    fn canCancel(self: Turn, task: state.Task, delivery: ?Delivery, unknown: bool) bool {
        return switch (self) {
            .root => cancelReplaces(task, delivery, false),
            .work => |row| cancelReplaces(row.*, delivery, unknown),
            .residual => true,
            .succession => !task.cancellation_applied,
        };
    }
    fn replacedByCancel(self: Turn, task: state.Task) bool {
        if (self.stored() == null) return false;
        return switch (self) {
            .root => |row| row.pending == null and task.cancellation == null,
            .work => |row| row.outer_operation == null and row.cancellation == null,
            .succession, .residual => false,
        };
    }
    fn facts(
        self: Turn,
        task: state.Task,
        input: Input,
        record: state.CutRecord,
        delivery: ?Delivery,
    ) Facts {
        const hold_deferred = deferredWorkHold(self, input, record);
        const replaces = input.cancel_command and
            self.canCancel(task, delivery, input.cancel_unknown);
        const cancelling = replaces or (!hold_deferred and switch (self) {
            .root => supersedes(task, delivery),
            .succession => task.cancellation != null and !task.cancellation_applied,
            .residual => |row| !row.cancellation_applied,
            .work => |row| supersedes(row.*, delivery),
        });
        return .{
            .cancelling = cancelling,
            .cancel = input.turn_cancel orelse record.cancel,
            .in_flight = input.in_flight or (input.cancel_command and self.replacedByCancel(task)),
            .restarts = self == .succession,
            .ordinary_reply = ordinaryReply(delivery, self.pending()) and switch (self) {
                .root => task.cancellation != null and !task.cancellation_applied,
                .work => |row| row.cancellation != null and !row.cancellation_applied,
                .residual, .succession => false,
            },
        };
    }
};

fn deferredWorkHold(turn: Turn, input: Input, record: state.CutRecord) bool {
    return turn == .work and !input.cancel_command and
        turn.work.blocker == .certification_deferred and
        turn.work.outer_operation == null and !refuses(record);
}

fn hasResponse(delivery: ?Delivery) bool {
    return delivery == .captured or delivery == .settled_reply;
}

pub fn cancelReplaces(
    row: anytype,
    delivery: ?Delivery,
    unknown: bool,
) bool {
    if (row.cancellation_applied) return false;
    if (hasResponse(delivery)) return row.cancellation == null;
    return deliveryCanCancel(delivery) or (unknown and delivery == .unknown);
}

pub const ResponseRefusal = enum { retained, ordinary, client };

fn clientCut(db: *storage.Store, a: std.mem.Allocator, event: state.Event) !bool {
    if (event.kind != .workspace_progress) return false;
    const ref = event.workspace_command orelse return false;
    const bytes = try db.object(a, ref, null);
    defer a.free(bytes);
    var command = try contracts.decodeBorrowed(workspace.PublicationCommand, a, bytes);
    defer command.deinit();
    return command.value == .request_cut;
}

pub fn responseRefusal(
    db: *storage.Store,
    a: std.mem.Allocator,
    work: workspace.Work,
    delivery: ?Delivery,
) !ResponseRefusal {
    const cut = work.cut orelse return .retained;
    if (!hasResponse(delivery) or work.cancellation == null or work.cancellation_applied or
        cut.class == null or cut.cancel or work.outer_operation != null) return .retained;
    var query = try db.database.prepare(
        "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body " ++
            "WHERE e.task=? AND e.seq<=? ORDER BY e.seq DESC",
        &.{ .{ .blob = &work.task }, .{
            .integer = std.math.cast(i64, work.event_watermark) orelse return error.InvalidArchive,
        } },
    );
    defer query.deinit();
    var reply_count: u32 = 0;
    var client_count: u32 = 0;
    while (try query.step() == .row) {
        var event = try contracts.decodeBorrowed(state.Event, a, try query.bytes(0));
        defer event.deinit();
        for (event.value.workspace_publications.items) |item| {
            if (!contracts.eql(item.work, work.id)) continue;
            if (item.execution_revision != work.execution_revision) return .ordinary;
            const ref = try db.objectReference(item.observation, null);
            const bytes = try db.object(a, ref, null);
            defer a.free(bytes);
            var saved = try contracts.decodeBorrowed(workspace.WorkObservation, a, bytes);
            defer saved.deinit();
            const prior = saved.value.work;
            if (!contracts.eql(prior.current_occurrence, work.current_occurrence))
                return .ordinary;
            const count_then = if (prior.cut) |held| held.refusals else 0;
            if (reply_count > count_then) return .retained;
            if (client_count > count_then and count_then == 0) return .client;
            if (prior.cancellation == null or !hasResponse(item.control.delivery)) return .ordinary;
            if (prior.outer_operation) |pending|
                return if (pending.guest_quantum == 0) .retained else .ordinary;
            if (count_then == 0) return .client;
            if (try clientCut(db, a, event.value)) {
                reply_count = 0;
                client_count = count_then;
            } else {
                client_count = 0;
                reply_count = if (item.control.delivery == .settled_reply) count_then else 0;
            }
        }
    }
    return .ordinary;
}

pub fn pendingCleanup(store: *storage.Store, _: std.mem.Allocator, row: anytype) !bool {
    return storage.Cleanup.active(store, row);
}

pub fn deliveryCanCancel(delivery: ?Delivery) bool {
    const state_tag = delivery orelse return true;
    return switch (state_tag) {
        .ready, .awaiting, .not_sent, .refused => true,
        else => false,
    };
}

pub const Input = struct {
    cancel_command: bool = false,
    cancel_unknown: bool = false,
    request_cut: bool = false,
    in_flight: bool = false,
    turn_cancel: ?bool = null,
};

pub fn premises(task: state.Task, turn: Turn, executable: state.Digest) state.Digest {
    var digest: Sha256 = .init(.{});
    digest.update(@tagName(turn));
    digest.update(&executable);
    digest.update(&task.profile.digest);
    switch (turn) {
        .root => {
            reference(&digest, task.controller_runtime);
            revision(&digest, task.realization_revision);
        },
        .residual => |row| {
            reference(&digest, row.runtime);
            digest.update(&row.controller);
        },
        .work => |row| {
            reference(&digest, row.runtime);
            revision(&digest, row.realization_revision);
        },
        .succession => |row| {
            optional(&digest, row.successor);
            optional(&digest, row.converter);
            digest.update(&row.policy.digest);
        },
    }
    return digest.finalResult();
}

fn reference(digest: *Sha256, value: ?state.Reference) void {
    if (value) |held| digest.update(&held.digest) else digest.update("-");
}

fn optional(digest: *Sha256, value: ?state.Digest) void {
    if (value) |held| digest.update(&held) else digest.update("-");
}

fn revision(digest: *Sha256, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    digest.update(&bytes);
}

pub fn under(stored: ?state.CutRecord, premise: state.Digest, voided: bool) state.CutRecord {
    const held = stored orelse return .{ .premises = premise };
    if (voided or !contracts.eql(held.premises, premise))
        return .{ .premises = premise, .at = held.at };
    return held;
}

pub fn follows(after: kosmos.Capsule.Record, before: kosmos.Capsule.Record) bool {
    return contracts.eql(after.provenance, before.provenance) and
        after.outer_revision > before.outer_revision and
        (after.guest_revision == before.guest_revision or after.guest_revision == 0);
}

pub fn refused(record: state.CutRecord, value: Refused, cancel: bool) state.CutRecord {
    var next = record;
    next.refusals +|= 1;
    next.cancel = cancel;
    if (record.class == null or record.class == .transient) {
        switch (value.origin) {
            .kosmos => |failure| {
                next.class = certification.cutClass(failure.err);
                next.@"error" = .of(@errorName(failure.err));
                next.reason = .of(failure.reason);
            },
            .cut => |cause| {
                next.class = .deterministic;
                next.@"error" = .of(cause.name);
                next.reason = .{};
            },
        }
    }
    if (value.pair) |pair| {
        next.pair = pairOf(pair);
    } else if (value.origin == .cut or value.settles()) next.pair = null;
    return next;
}

pub fn recordedRefusal(scheduling: *const task_types.Scheduling, err: anyerror) ?state.CutRecord {
    return if (err == error.PublicationRefused) scheduling.cut_refusal else null;
}

pub fn isRefusal(err: anyerror) bool {
    return err == error.PublicationRefused;
}

pub fn commandRefusal(
    scheduling: *const task_types.Scheduling,
    fenced: bool,
    epoch: u64,
    err: anyerror,
) anyerror {
    if (!fenced and scheduling.recorded_epoch != epoch) return error.PublicationRefused;
    return err;
}

pub fn refusalOfRecord(record: state.CutRecord) workspace.ReplyEvidence.CutRefusal {
    return .{
        .@"error" = record.@"error",
        .class = record.class orelse .unclassified,
        .count = count(record),
        .reason = record.reason,
    };
}

pub fn cutRefusalJson(
    a: std.mem.Allocator,
    refusal: workspace.ReplyEvidence.CutRefusal,
) !json.Value {
    const name = try refusal.@"error".text();
    const reason = try refusal.reason.text();
    var result = json.object();
    try json.put(a, &result, "error", json.string(try a.dupe(u8, name)));
    try json.put(a, &result, "class", json.string(@tagName(refusal.class)));
    const counted = try std.fmt.allocPrint(a, "{d}", .{refusal.count});
    try json.put(a, &result, "count", json.string(counted));
    try json.put(a, &result, "reason", json.string(try a.dupe(u8, reason)));
    return result;
}

pub fn refusalJson(a: std.mem.Allocator, record: state.CutRecord) !json.Value {
    return cutRefusalJson(a, refusalOfRecord(record));
}

pub fn reopened(record: state.CutRecord, pair: ?state.CutPair) state.CutRecord {
    var next = record;
    next.reopens +|= 1;
    if (next.pair == null) next.pair = pair;
    if (next.reopens >= limit and (next.class orelse .transient) == .transient) {
        next.class = .unclassified;
        next.@"error" = .of("ReopenLimit");
        next.reason = .{};
    }
    return next;
}

pub fn refusalOf(prior: ?state.CutRecord, after: state.CutRecord, recomputed: state.Digest) bool {
    const name = after.@"error".text() catch return false;
    if (name.len == 0) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    const transient = std.mem.eql(u8, name, "Busy") or
        std.mem.eql(u8, name, "RegistryFull") or
        std.mem.eql(u8, name, "OutOfMemory");
    if (after.class != (if (transient) state.CutClass.transient else .deterministic))
        return false;
    if (prior) |held| if (refuses(held)) return false;
    const base = prior orelse baseOf(after, recomputed);
    return contracts.eql(after.premises, recomputed) and
        contracts.eql(base.premises, after.premises) and
        contracts.eql(base.executable, after.executable) and
        after.refusals == base.refusals +| 1 and after.reopens == base.reopens;
}

pub fn pendingCancel(
    db: *storage.Store,
    a: std.mem.Allocator,
    pending: state.OuterOperation,
) !bool {
    const bytes = try db.object(a, pending.control, null);
    defer a.free(bytes);
    var control = try contracts.decodeOwned(data.invocation.Control, a, bytes);
    defer control.deinit();
    return control.value == .cancel;
}

fn effectiveCancel(
    db: *storage.Store,
    a: std.mem.Allocator,
    work: workspace.Work,
    cancel: bool,
) !bool {
    const pending = work.outer_operation orelse return cancel;
    return pendingCancel(db, a, pending);
}

fn occurrenceDelivery(
    db: *storage.Store,
    a: std.mem.Allocator,
    task_id: state.TaskId,
    current_occurrence: ?state.Digest,
) !?Delivery {
    const id = current_occurrence orelse return null;
    const bytes = try db.recordBytes(a, "occurrence", id, task_id) orelse return null;
    defer a.free(bytes);
    const occurrence = @import("../occurrence.zig");
    var decoded = try contracts.decodeOwned(occurrence.Occurrence, a, bytes);
    defer decoded.deinit();
    return std.meta.activeTag(decoded.value.state);
}

fn refusalAdmitted(
    db: *storage.Store,
    a: std.mem.Allocator,
    parent: state.Task,
    turn: Turn,
    after: state.CutRecord,
    work_cancel: ?bool,
) !bool {
    if (turn == .succession)
        return after.class == .transient and !after.cancel and after.at == null;
    if (turn.pending()) |pending| return after.cancel == try pendingCancel(db, a, pending);
    return switch (turn) {
        .succession => unreachable,
        .residual => |row| after.cancel == !row.cancellation_applied,
        .work => if (work_cancel) |expected| after.cancel == expected else false,
        .root => if (parent.cancellation == null) !after.cancel else true,
    };
}

fn reopenAdmitted(
    turn: Turn,
    base: state.CutRecord,
    replay: state.CutRecord,
    after: state.CutRecord,
) bool {
    const pending = turn.pending();
    var expected = replay;
    if (turn == .residual and pending == null) {
        if (expected.class == .unclassified and base.class == null)
            expected.cancel = !turn.residual.cancellation_applied;
        const has_capsule = after.at != null and after.at.?.capsule != null;
        const kept_floor = base.at != null and base.at.?.capsule == null and
            contracts.eql(after.at, base.at);
        if (!has_capsule and !kept_floor and base.class == null) return false;
        if (base.pair == null) expected.pair = after.pair;
        if (has_capsule) expected.at = after.at;
        return contracts.eql(expected, after);
    }
    if (pending == null and base.class == null) return false;
    if (contracts.eql(expected, after)) return true;
    if (expected.pair != null) return false;
    expected.pair = pendingPair(pending);
    return contracts.eql(expected, after);
}

pub fn baseOf(after: state.CutRecord, recomputed: state.Digest) state.CutRecord {
    return .{ .premises = recomputed, .executable = after.executable };
}

pub fn reopenOf(prior: ?state.CutRecord, after: state.CutRecord, recomputed: state.Digest) bool {
    if (prior) |held| if (refuses(held)) return false;
    const base = prior orelse baseOf(after, recomputed);
    return contracts.eql(after.premises, recomputed) and
        contracts.eql(base.premises, after.premises) and
        contracts.eql(base.executable, after.executable) and
        after.refusals == base.refusals and after.reopens == base.reopens +| 1;
}

fn progressed(record: state.CutRecord, at: state.CutAt) state.CutRecord {
    var next = record;
    next.reopens = 0;
    if (next.class == null) next.pair = null;
    next.at = at;
    return next;
}

pub const Moment = enum { refusal, reopen };
pub const Blocked = struct {
    @"error": state.CutName,
    class: state.CutClass,
    count: u32,

    fn detail(blocked: Blocked, a: std.mem.Allocator) ![]u8 {
        const err_json = try json.canonical(a, json.string(try blocked.@"error".text()));
        defer a.free(err_json);
        return std.fmt.allocPrint(
            a,
            "{{\"error\":{s},\"class\":\"{s}\",\"count\":\"{d}\"}}",
            .{ err_json, @tagName(blocked.class), blocked.count },
        );
    }
};

pub const ChildBlock = struct {
    revision: u64,
    detail: ?state.Digest = null,

    pub fn matches(child: ?ChildBlock, blocked_revision: u64, detail: state.Digest) bool {
        const value = child orelse return false;
        if (value.revision != blocked_revision) return false;
        return if (value.detail) |expected| contracts.eql(expected, detail) else true;
    }

    pub fn read(a: std.mem.Allocator, store: *storage.Store, event: state.Event) !?ChildBlock {
        if (event.childBlockRevision()) |rev| return .{ .revision = rev };
        if (event.kind != .workspace_progress or event.workspace_publications.items.len != 1 or
            event.subject_publications.items.len != 0) return null;
        const work = event.workspace_publications.items[0];
        if (!state.Blocker.certification(work.control.blocker)) return null;
        const ref = event.workspace_command orelse return null;
        const bytes = try store.object(a, ref, null);
        defer a.free(bytes);
        var command = try contracts.decodeBorrowed(workspace.PublicationCommand, a, bytes);
        defer command.deinit();
        if (command.value != .request_cut) return null;
        const expected = command.value.request_cut.expected;
        const id = try @import("../workspace_projection.zig").identity(expected.work, .work);
        if (!contracts.eql(id, work.work) or expected.control_revision != work.control_revision or
            expected.execution_revision != work.execution_revision) return null;
        const snapshot = try store.objectReference(work.observation, null);
        const body = try store.object(a, snapshot, null);
        defer a.free(body);
        var observed = try contracts.decodeBorrowed(workspace.WorkObservation, a, body);
        defer observed.deinit();
        const row = &observed.value.work;
        if (!contracts.eql(row.id, id) or !contracts.eql(row.task, event.task) or
            row.blocker != work.control.blocker) return null;
        const facts: Facts = .{ .cancelling = false, .cancel = false };
        const verdict = Verdict.validate(row.cut, facts, .refusal);
        const held = verdict.blocked() orelse return null;
        const detail = try held.detail(a);
        defer a.free(detail);
        return .{ .revision = event.revision, .detail = storage.digest(detail) };
    }
};

pub const Facts = struct {
    cancelling: bool,
    cancel: bool,
    in_flight: bool = false,
    restarts: bool = false,
    ordinary_reply: bool = false,
};

pub const Scoped = struct {
    record: state.CutRecord,
    stored: ?state.CutRecord,
    facts: Facts,
    can_cancel: bool = true,

    pub fn lift(self: Scoped) ?state.CutRecord {
        const held = self.stored orelse return null;
        return if (contracts.eql(held, self.record)) null else self.record;
    }
};

pub const Verdict = union(enum) {
    runs,
    retries,
    abandons,
    blocks: Blocked,

    pub fn plan(scoped: Scoped, moment: Moment) Verdict {
        return decide(scoped.record, scoped.facts, moment);
    }

    pub fn refusal(
        scoped: Scoped,
        value: Refused,
        cancel: bool,
    ) struct { Verdict, state.CutRecord } {
        const record = refused(scoped.record, value, cancel);
        var facts = scoped.facts;
        facts.cancel = cancel;
        return .{ decide(record, facts, .refusal), record };
    }

    pub fn reopening(scoped: Scoped, next: state.CutRecord) Verdict {
        var facts = scoped.facts;
        if (next.class != null and scoped.record.class == null) facts.cancel = next.cancel;
        return decide(next, facts, .reopen);
    }

    pub fn validate(before: ?state.CutRecord, facts: Facts, moment: Moment) Verdict {
        const record = before orelse return decide(null, facts, moment);
        var held = facts;
        held.cancel = record.cancel;
        return decide(record, held, moment);
    }

    pub fn blocked(self: Verdict) ?Blocked {
        return switch (self) {
            .blocks => |held| held,
            else => null,
        };
    }
};

fn decide(stored: ?state.CutRecord, facts: Facts, moment: Moment) Verdict {
    if (facts.cancelling and facts.restarts) return .runs;
    const held = if (stored) |record| record.class != null else false;
    if (held and facts.ordinary_reply) return .abandons;
    if (facts.cancelling and !facts.cancel and (held or facts.in_flight)) return .abandons;
    const record = stored orelse return .runs;
    return publicationVerdict(record, moment);
}

pub fn publicationVerdict(record: state.CutRecord, moment: Moment) Verdict {
    const class = record.class orelse return .runs;
    switch (moment) {
        .refusal => if (retried(record)) return .retries,
        .reopen => if (!refuses(record)) return .runs,
    }
    return .{ .blocks = .{
        .@"error" = record.@"error",
        .class = class,
        .count = count(record),
    } };
}

pub fn parkedRetry(work: workspace.Work) bool {
    const cut = work.cut orelse return false;
    return work.schedule == .parked and work.policy.continuation == .explicit_only and
        !work.terminal() and work.cancellation == null and work.blocker == null and retried(cut);
}

fn retried(record: state.CutRecord) bool {
    return record.class == .transient and record.refusals < limit and
        record.reopens < limit and record.refusals % retries != 0;
}

fn refuses(record: state.CutRecord) bool {
    const class = record.class orelse return false;
    return class != .transient or record.refusals >= limit or record.reopens >= limit;
}

pub fn ordinaryReply(delivery: ?Delivery, pending: ?state.OuterOperation) bool {
    const operation = pending orelse return false;
    return delivery == .settled_reply and operation.guest_quantum != 0;
}

fn supersedes(row: anytype, delivery: ?Delivery) bool {
    return row.cancellation != null and !row.cancellation_applied and deliveryCanCancel(delivery);
}

pub fn mayWaitForPort(
    work: workspace.Work,
    schedule: state.Schedule,
    blocker: ?state.Blocker,
) bool {
    if (schedule != .queued and !(schedule == .parked and blocker == .observation_blocked))
        return false;
    if (work.current_port == null or work.outer_operation != null or work.cancellation == null)
        return false;
    // An observer may defer retirement of a refused turn. Once retired or
    // lifted, only an answer can advance a protected port.
    return Verdict.validate(work.cut, .{
        .cancelling = supersedes(work, .ready),
        .cancel = false,
    }, .reopen) != .abandons;
}

pub fn cleanupRecorded(
    a: std.mem.Allocator,
    event: state.Event,
    residual: state.ControllerResidual,
    record: state.CutRecord,
) !bool {
    if (!refuses(record)) return false;
    const block = try event.block(a);
    return block == .cleanup and block.cleanup.control == residual.control_revision and
        contracts.eql(block.cleanup.residual, residual.id) and
        contracts.eql(block.cleanup.premises, record.premises);
}

fn settledTurn(turn: ?state.OuterOperation) ?state.OuterOperation {
    var kept = turn orelse return null;
    kept.pair = pendingPair(kept);
    kept.attempt = null;
    kept.omission = null;
    return kept;
}

pub fn retryWork(row: anytype, command: ?std.meta.Tag(workspace.PublicationCommand)) void {
    const parked_pump = command == .pump and row.schedule == .parked and
        row.cancellation == null and row.policy.continuation == .explicit_only;
    const preserve = command == .request_cut or parked_pump;
    if (!preserve or state.Blocker.held(row.blocker)) row.blocker = null;
    if (!preserve) row.schedule = .queued;
}

pub fn apply(
    task: *state.Task,
    turn: Turn,
    moment: Moment,
    v: Verdict,
    record: state.CutRecord,
    command: ?std.meta.Tag(workspace.PublicationCommand),
    next_floor: ?u64,
) !void {
    if (v == .abandons) return abandon(task, turn, next_floor);
    switch (turn) {
        inline else => |row| row.cut = record,
    }
    const blocks = v == .blocks;
    switch (turn) {
        .root, .succession => if (blocks) {
            task.blocker = .publication_refused;
            task.schedule = .parked;
        },
        .residual => |row| if (blocks) {
            row.blocker = .publication_refused;
            row.schedule = .parked;
        } else if (moment == .refusal) {
            row.blocker = null;
        },
        .work => |row| {
            if (command == .request_cut and state.Blocker.certification(row.blocker)) return;
            if (blocks) {
                row.blocker = .publication_refused;
                row.schedule = .parked;
            } else if (moment == .refusal) {
                retryWork(row, command);
            }
        },
    }
}

pub fn clearRuntimeCapsule(row: *workspace.Work) void {
    row.runtime_capsule = null;
    row.runtime_dependencies = .{ .items = &.{} };
}

pub fn retireOuter(row: anytype) void {
    if (row.outer_operation == null) return;
    if (@TypeOf(row) == *workspace.Work) clearRuntimeCapsule(row);
    row.outer_operation = null;
}

pub fn endOuter(row: anytype, next_floor: ?u64) void {
    retireOuter(row);
    row.cut = null;
    row.floor = next_floor;
}

pub fn abandon(task: *state.Task, turn: Turn, next_floor: ?u64) !void {
    switch (turn) {
        .succession => return error.CorruptState,
        .root => |row| {
            task.execution_revision = try std.math.add(u64, task.execution_revision, 1);
            row.execution_revision = task.execution_revision;
            row.pending = null;
            row.cut = null;
            row.floor = next_floor;
            if (task.blocker == .publication_refused) task.blocker = null;
        },
        .residual => |row| {
            row.execution_revision = try std.math.add(u64, row.execution_revision, 1);
            endOuter(row, next_floor);
            row.blocker = null;
        },
        .work => |row| {
            row.execution_revision = try std.math.add(u64, row.execution_revision, 1);
            endOuter(row, next_floor);
            row.guard = null;
            row.blocker = null;
            row.schedule = .queued;
            clearRuntimeCapsule(row);
        },
    }
}

fn floorOfTurn(turn: Turn) ?u64 {
    return switch (turn) {
        .root => |row| row.floor,
        .residual => |row| row.floor,
        .work => |row| row.floor,
        .succession => null,
    };
}

fn clearPending(turn: Turn, next_floor: ?u64) !void {
    switch (turn) {
        .root => |row| {
            row.floor = next_floor;
            row.pending = null;
        },
        .residual => |row| {
            row.floor = next_floor;
            retireOuter(row);
        },
        .work => |row| {
            row.floor = next_floor;
            if (row.outer_operation != null) {
                retireOuter(row);
            } else if (row.guard) |*guard| {
                guard.revision = try std.math.add(u64, guard.revision, 1);
                guard.reference_operation = null;
            }
        },
        .succession => {},
    }
}

fn settle(turn: Turn, settlement: ?evaluator.Settlement, primary_only: bool) void {
    switch (turn) {
        .root => |row| row.pending = settledTurn(row.pending),
        .succession => {},
        .residual => |row| row.outer_operation = settledTurn(row.outer_operation),
        .work => |row| {
            row.outer_operation = settledTurn(row.outer_operation);
            if (!primary_only and row.outer_operation == null) if (row.guard) |*guard| {
                guard.reference_operation = settledTurn(guard.reference_operation);
            };
            clearSlots(settlement, row);
        },
    }
}

fn clearSlots(settlement: ?evaluator.Settlement, work: *workspace.Work) void {
    const key = certification.settledKey(settlement orelse return) orelse return;
    for (certification.workSlots(work)) |slot| {
        const turn = slot orelse continue;
        const attempt = certification.turnAttempt(turn.*) orelse continue;
        if (contracts.eql(attempt.key, key))
            turn.* = settledTurn(turn.*);
    }
}

pub fn count(record: state.CutRecord) u32 {
    return if (record.class == .unclassified) record.reopens else record.refusals;
}

pub fn pairOf(pair: certification.Pair) state.CutPair {
    return .{ .artifact = pair.artifact, .compiler = pair.compiler, .code = pair.code };
}

pub fn pendingPair(turn: ?state.OuterOperation) ?state.CutPair {
    const held = turn orelse return null;
    if (held.attempt) |attempt|
        return .{
            .artifact = attempt.artifact,
            .compiler = attempt.compiler,
            .code = attempt.code,
        };
    if (held.omission) |omitted| {
        if (omitted.dropped != null and omitted.reason == .unpaired_drop) return null;
        return pairOf(omitted.pair);
    }
    return held.pair;
}

pub const ReopenedRoot = struct {
    arena: std.heap.ArenaAllocator,
    value: state.RootOperation,
    had_refusal: bool,

    fn from(saved: contracts.Decoded(state.RootOperation), had_refusal: bool) ReopenedRoot {
        return .{ .arena = saved.arena, .value = saved.value, .had_refusal = had_refusal };
    }

    pub fn deinit(self: *ReopenedRoot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Reopened = struct {
    root: ?ReopenedRoot,
    boot: ?contracts.Decoded(state.ControllerSuccession),
    retired: std.ArrayList(struct { subject: workspace.Subject, blocked: bool }) = .empty,

    fn blocked(self: *const Reopened, subject: workspace.Subject) bool {
        for (self.retired.items) |entry| {
            if (entry.blocked and contracts.eql(entry.subject, subject)) return true;
        }
        return false;
    }

    pub fn deinit(self: *Reopened, a: std.mem.Allocator) void {
        self.retired.deinit(a);
        if (self.root) |*held| held.deinit();
        if (self.boot) |*held| held.deinit();
    }
};

const CutCommand = struct {
    operation_id: ?[]const u8 = null,
    request: state.Digest = @splat(0),
    command: ?workspace.PublicationCommand = null,
    work: ?workspace.Work = null,
    rearm: ?@import("../occurrence.zig").Binding = null,
    execution: ?certification.request_stage.Basis = null,
    had_refusal: bool = false,
    clear_drop: bool = false,

    fn kind(self: CutCommand) ?std.meta.Tag(workspace.PublicationCommand) {
        return std.meta.activeTag(self.command orelse return null);
    }
};

const ReopenedWork = struct {
    saved: contracts.Decoded(workspace.Work),
    had_refusal: bool,
};

pub const TurnHistory = struct {
    position: union(enum) { floor: u64, pending: state.CutAt } = .{ .floor = 0 },
    hold: enum { open, stamped, pending, fixed } = .open,

    pub fn stamp(history: *TurnHistory, before: ?state.CutRecord, after: ?state.CutRecord) !void {
        const cut = after orelse return;
        const at = cut.at orelse return;
        if (before) |prior| if (contracts.eql(prior.at, cut.at)) return;
        if (history.hold != .open) return error.InvalidArchive;
        if (at.capsule == null) {
            try at.validate();
            return history.clear(if (at.origin == 1) null else at.origin);
        }
        try history.observe(at);
    }

    pub fn blockResidual(
        history: *TurnHistory,
        before: ?state.CutRecord,
        after: state.CutRecord,
        moment: Moment,
    ) void {
        const prior = if (before) |cut| cut.at else null;
        if (moment == .reopen and (before == null or before.?.class == null)) {
            history.hold = .pending;
        } else if (!contracts.eql(prior, after.at) and after.at.?.capsule == null) {
            history.hold = .fixed;
        } else if (history.hold == .open) {
            history.hold = .stamped;
        }
    }

    fn observe(history: *TurnHistory, at: state.CutAt) !void {
        try at.validate();
        switch (history.position) {
            .floor => |floor| {
                if (history.hold == .fixed or at.origin < floor) return error.InvalidArchive;
            },
            .pending => |last| {
                if (history.hold == .fixed and !contracts.eql(last, at))
                    return error.InvalidArchive;
                if (at.revision < last.revision or
                    (at.origin != last.origin and at.origin <= last.revision))
                    return error.InvalidArchive;
            },
        }
        history.position = .{ .pending = at };
        if (history.hold != .open) history.hold = .fixed;
    }

    fn clear(history: *TurnHistory, next: ?u64) !void {
        const floor = next orelse 0;
        if (next != null and floor < 3) return error.InvalidArchive;
        if (history.hold == .pending) return error.InvalidArchive;
        switch (history.position) {
            .floor => |prior| {
                if (floor < prior or floor - prior == 1 or
                    (history.hold == .fixed and floor != prior))
                    return error.InvalidArchive;
            },
            .pending => |last| {
                if (history.hold == .fixed or floor <= last.revision) return error.InvalidArchive;
            },
        }
        history.position = .{ .floor = floor };
        if (history.hold != .open) history.hold = .fixed;
    }

    pub fn abandon(history: *TurnHistory, next: ?u64) !void {
        if (history.hold == .fixed) {
            const expected = switch (history.position) {
                .floor => |floor| floor,
                .pending => |at| std.math.add(u64, at.revision, 1) catch
                    return error.InvalidArchive,
            };
            if ((next orelse 0) != expected) return error.InvalidArchive;
        }
        if (history.hold == .pending and next == null) return error.InvalidArchive;
        history.hold = .open;
        try history.clear(next);
    }
};

const Suspension = enum { absent, possible, required };

const CutPosition = struct {
    at: state.CutAt,
    decoded: ?contracts.Decoded(kosmos.Capsule.Envelope) = null,

    fn fromCapsule(a: std.mem.Allocator, ref: state.Reference, bytes: []const u8) !CutPosition {
        const decoded = try task_types.readCapsule(a, bytes);
        const outer = decoded.value.record.outer_revision;
        return .{ .at = .{ .capsule = ref, .revision = outer }, .decoded = decoded };
    }
    fn suspension(self: *const @This()) Suspension {
        const image = self.record() orelse return .absent;
        const distance = self.at.revision - self.at.origin;
        if (distance <= 1) return .absent;
        if (image.operation == .advance) return .required;
        return if (distance > 2) .possible else .absent;
    }
    pub fn record(self: *const @This()) ?kosmos.Capsule.Record {
        const held = self.decoded orelse return null;
        return held.value.record;
    }
    pub fn deinit(self: *@This()) void {
        if (self.decoded) |*held| held.deinit();
    }
};

const Staged = struct {
    settlement: ?evaluator.Settlement,
    settling: ?evaluator.Settling,
    role: certification.request_stage.Role = .work,
    origin: ?certification.ReservedOrigin = null,
    live_drop: ?evaluator.Omission = null,

    const none: Staged = .{ .settlement = null, .settling = null };

    fn prepare(staged: *Staged, owner: ?*certification.Owner, source: evaluator.Source) !void {
        const settlement = staged.settlement orelse return;
        const certifier = owner orelse return;
        staged.origin = try certifier.registerSettlement(settlement, source);
    }

    fn deinit(staged: Staged) void {
        if (staged.origin) |held| held.deinit();
        if (staged.settlement) |held| if (staged.settling) |owner| owner.free(held);
    }

    fn stage(
        staged: Staged,
        owner: ?*certification.Owner,
        local: certification.request_stage.LocalStage,
    ) !void {
        const settlement = staged.settlement orelse return;
        const held = staged.settling orelse return;
        const certifier = owner orelse return;
        if (staged.origin) |origin| try origin.bind(certifier);
        const publisher = certification.request_stage.Publisher.of(held.subject, staged.role);
        try certifier.settleTurn(publisher, held.revision, settlement, held.image, local);
    }
};

fn PublicationGuard(comptime Service: type) type {
    return struct {
        service: *Service,
        epoch: u64,

        pub fn failed(guard: @This()) void {
            if (guard.service.scheduling.refusal_epoch == guard.epoch)
                guard.service.namespace.fence();
        }
    };
}

const CutOutcome = struct {
    step: task_types.Step,
    admitted: ?task_types.Admission,
    record: state.CutRecord,
};

fn maxFloor(first: ?u64, second: ?u64) ?u64 {
    const lhs = first orelse return second;
    const rhs = second orelse return lhs;
    return @max(lhs, rhs);
}

fn abandonBumpsControl(command: ?workspace.PublicationCommand) bool {
    const issued = command orelse return false;
    return switch (issued) {
        .pump => true,
        .control => |control| control.command.isCancellation(),
        else => false,
    };
}

fn residentDroppedOmission(resident: task_types.Resident) ?evaluator.Omission {
    return switch (resident) {
        .root => |root| root.droppedOmission(),
        .work => |driver| driver.droppedOmission(),
    };
}

pub const CancelReadiness = enum { ready, delayed, blocked };

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Residuals = @import("controller_residuals.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Publication = @import("workspace_publication.zig").Operations(Types, Self);
        const Observers = @import("workspace_observers.zig").Operations(Types, Self);
        const store = Lifecycle.store;
        pub const Command = CutCommand;
        pub const Position = CutPosition;
        pub const Outcome = CutOutcome;
        pub fn cancellationTakesOver(
            self: *Self,
            a: std.mem.Allocator,
            row: anytype,
            control: data.invocation.Control,
            pending: ?state.OuterOperation,
        ) !bool {
            if (control == .cancel or row.cancellation == null or row.cancellation_applied)
                return false;
            const task = if (@TypeOf(row) == state.Task) row.id else row.task;
            const delivery = try occurrenceDelivery(store(self), a, task, row.current_occurrence);
            return supersedes(row, delivery) or ordinaryReply(delivery, pending);
        }

        pub fn current(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            input: Input,
        ) !Scoped {
            const stored = turn.stored();
            const voids = if (stored) |held| try fenced(self, held.pair) else false;
            var record = under(stored, premises(parent, turn, parent.runtime_identity), voids);
            record.executable = parent.runtime_identity;
            const current_occ: ?state.Digest = switch (turn) {
                .root => parent.current_occurrence,
                .work => |row| row.current_occurrence,
                .residual, .succession => null,
            };
            const delivery = try occurrenceDelivery(store(self), a, parent.id, current_occ);
            var facts = turn.facts(parent, input, record, delivery);
            const refusal = if (turn == .work and record.class != null)
                try responseRefusal(store(self), a, turn.work.*, delivery)
            else
                ResponseRefusal.retained;
            if (!deferredWorkHold(turn, input, record) and
                (refusal == .ordinary or (refusal == .client and !input.request_cut)))
                facts.cancelling = true;
            return .{
                .record = record,
                .stored = stored,
                .facts = facts,
                .can_cancel = refusal != .retained or
                    turn.canCancel(parent, delivery, input.cancel_unknown),
            };
        }

        fn applyLifted(turn: Turn, lifted: state.CutRecord) void {
            switch (turn) {
                inline else => |row| row.cut = lifted,
            }
            switch (turn) {
                inline .work, .residual => |row| if (row.blocker == .publication_refused) {
                    row.blocker = null;
                },
                .root, .succession => {},
            }
        }

        pub fn scope(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            turn: Turn,
            input: Input,
        ) !Scoped {
            const scoped = try current(self, a, parent.*, turn, input);
            const lifted = scoped.lift() orelse return scoped;
            try store(self).begin();
            defer store(self).rollback();
            switch (turn) {
                .root => |row| {
                    var next = row.*;
                    next.cut = lifted;
                    try liftTask(self, a, parent, .{ .root = &next });
                },
                .succession => |row| {
                    var next = row.*;
                    next.cut = lifted;
                    try liftTask(self, a, parent, .{ .succession = &next });
                },
                .work => |row| {
                    var next = row.*;
                    applyLifted(.{ .work = &next }, lifted);
                    try Lifecycle.requireCustody(self, a, parent.id, next.id);
                    next.event_watermark = try std.math.add(u64, parent.event_high, 1);
                    try Publication.writeWorkspaceWork(self, &next, .replace);
                    const snapshot = try Records.snapshotRecord(
                        self,
                        workspace.Work,
                        a,
                        "workspace_work",
                        next.id,
                        parent.id,
                    );
                    try liftCommit(self, a, parent, next.id, .work, snapshot, next);
                    row.* = next;
                },
                .residual => |row| {
                    var next = row.*;
                    applyLifted(.{ .residual = &next }, lifted);
                    try Controller.putResidual(self, next);
                    const snapshot = try Records.snapshotRecord(
                        self,
                        state.ControllerResidual,
                        a,
                        "controller_residual",
                        next.id,
                        parent.id,
                    );
                    try liftCommit(self, a, parent, next.id, .residual, snapshot, next);
                },
            }
            if (turn != .work) applyLifted(turn, lifted);
            Scheduling.unpace(self, turn.subject(parent.id));
            var scoped_after = scoped;
            scoped_after.stored = lifted;
            return scoped_after;
        }

        fn liftCommit(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            id: state.Digest,
            kind: @FieldType(contracts.workspace.Ref, "kind"),
            snapshot: state.Reference,
            row: anytype,
        ) !void {
            const command: workspace.PublicationCommand = .{ .lift = .{
                .execution = row.execution_revision,
                .control = row.control_revision,
            } };
            _ = try Publication.workspaceCommit(
                self,
                a,
                parent.*,
                null,
                @splat(0),
                id,
                kind,
                snapshot,
                command,
            );
            try refreshParent(self, a, parent);
        }

        pub fn refreshParent(self: *Self, a: std.mem.Allocator, parent: *state.Task) !void {
            var saved = try self.task(a, parent.id);
            defer saved.deinit();
            parent.revision = saved.value.revision;
            parent.execution_revision = saved.value.execution_revision;
            parent.event_high = saved.value.event_high;
            parent.schedule = saved.value.schedule;
            parent.blocker = saved.value.blocker;
        }

        fn liftTask(self: *Self, a: std.mem.Allocator, parent: *state.Task, turn: Turn) !void {
            var task = parent.*;
            task.revision = try std.math.add(u64, parent.revision, 1);
            if (task.blocker == .publication_refused) task.blocker = null;
            const command: workspace.PublicationCommand = .{ .lift = .{
                .execution = 0,
                .control = 0,
            } };
            const bytes = try contracts.encodeOwned(workspace.PublicationCommand, a, command);
            defer a.free(bytes);
            const lift = try store(self).putObject(bytes);
            switch (turn) {
                .root => |row| try putRoot(self, a, &task, row, lift),
                .succession => |row| try putSuccession(self, a, &task, row, lift),
                .residual, .work => return error.CorruptState,
            }
            const transition = "controller.cut-lifted";
            try Records.persist(self, a, task, parent.revision, transition, .preserve);
            try refreshParent(self, a, parent);
        }

        fn putRoot(
            self: *Self,
            a: std.mem.Allocator,
            task: *state.Task,
            row: *const state.RootOperation,
            command: ?state.Reference,
        ) !void {
            try Controller.putRootOperation(self, a, row.*);
            if (row.cut == null) return;
            const Root = state.RootOperation;
            const kind = "root_operation";
            const snapshot = try Records.snapshotRecord(self, Root, a, kind, row.id, task.id);
            const cut: state.CutPublication = .{ .id = row.id, .observation = snapshot };
            try publishCut(self, task, .{ .root = cut }, command);
        }

        fn putSuccession(
            self: *Self,
            a: std.mem.Allocator,
            task: *state.Task,
            row: *const state.ControllerSuccession,
            command: ?state.Reference,
        ) !void {
            const Succession = state.ControllerSuccession;
            const kind = "controller_succession";
            try store(self).putRecord(Succession, kind, row.id, task.id, row.*);
            const snapshot = try Records.snapshotRecord(self, Succession, a, kind, row.id, task.id);
            const cut: state.CutPublication = .{ .id = row.id, .observation = snapshot };
            try publishCut(self, task, .{ .succession = cut }, command);
        }

        fn publishCut(
            self: *Self,
            task: *state.Task,
            publication: state.SubjectPublication,
            command: ?state.Reference,
        ) !void {
            try Records.subjectPublicationEvent(
                self,
                task,
                .cut,
                if (publication == .root) root_cut else succession_cut,
                &.{},
                &.{publication},
                command,
                null,
                null,
            );
        }

        pub fn liftSubject(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            subject: workspace.Subject,
        ) !void {
            if (subject.work) |id| {
                var saved = try self.workspaceWork(a, parent.id, id);
                defer saved.deinit();
                _ = try scope(self, a, parent, .{ .work = &saved.value }, .{});
            } else if (subject.residual) |id| {
                const Residual = state.ControllerResidual;
                var saved =
                    try Records.record(self, Residual, a, "controller_residual", id, parent.id);
                defer saved.deinit();
                _ = try scope(self, a, parent, .{ .residual = &saved.value }, .{});
            } else {
                var saved = try Controller.rootOperation(self, a, parent.*) orelse return;
                defer saved.deinit();
                _ = try scope(self, a, parent, .{ .root = &saved.value }, .{});
            }
        }
        pub fn position(
            self: *Self,
            a: std.mem.Allocator,
            capsule: ?state.Reference,
            revision_now: u64,
        ) !Position {
            const ref = capsule orelse return .{ .at = .{ .revision = revision_now } };
            const bytes = try store(self).object(a, ref, null);
            defer a.free(bytes);
            return Position.fromCapsule(a, ref, bytes);
        }
        pub fn later(
            self: *Self,
            a: std.mem.Allocator,
            after: state.CutAt,
            record: ?kosmos.Capsule.Record,
            before: ?state.CutAt,
        ) !bool {
            const held = before orelse return true;
            if (!try after.advances(held)) return false;
            if (held.capsule == null) return true;
            const moved = record orelse return false;
            var prior = try position(self, a, held.capsule, held.revision);
            defer prior.deinit();
            const prior_rec = prior.record().?;
            if (!follows(moved, prior_rec)) return false;
            if (after.origin == held.origin)
                return moved.guest_revision == prior_rec.guest_revision;
            return after.origin > held.revision and moved.guest_revision == 0;
        }
        pub fn stamp(
            self: *Self,
            a: std.mem.Allocator,
            at: ?state.CutAt,
            now: state.CutAt,
            record: ?kosmos.Capsule.Record,
        ) !?state.CutAt {
            const held = at orelse return now;
            if (contracts.eql(held, now) or try later(self, a, now, record, at)) return now;
            return at;
        }
        fn retainedPosition(
            self: *Self,
            a: std.mem.Allocator,
            pending: state.OuterOperation,
            bytes: ?[]const u8,
        ) !Position {
            var now = if (bytes) |content|
                try Position.fromCapsule(a, pending.capsule, content)
            else
                try position(self, a, pending.capsule, 0);
            errdefer now.deinit();
            try pending.validateOrigin(now.at.revision);
            now.at.origin = pending.origin;
            return now;
        }
        pub fn stampTurn(
            self: *Self,
            a: std.mem.Allocator,
            at: ?state.CutAt,
            pending: state.OuterOperation,
        ) !?state.CutAt {
            var now = try retainedPosition(self, a, pending, null);
            defer now.deinit();
            return stamp(self, a, at, now.at, now.record());
        }
        pub fn progressedAt(
            self: *Self,
            a: std.mem.Allocator,
            stored: ?state.CutRecord,
            pending: state.OuterOperation,
            bytes: ?[]const u8,
        ) !?state.CutRecord {
            const held = stored orelse return null;
            var now = try retainedPosition(self, a, pending, bytes);
            defer now.deinit();
            if (!try later(self, a, now.at, now.record(), held.at)) return stored;
            return progressed(held, now.at);
        }
        pub fn floorOf(
            self: *Self,
            a: std.mem.Allocator,
            floor: ?u64,
            pending: ?state.OuterOperation,
        ) !?u64 {
            const held = pending orelse return floor;
            var dropped = try position(self, a, held.capsule, 0);
            defer dropped.deinit();
            return maxFloor(floor, try std.math.add(u64, dropped.at.revision, 1));
        }
        pub fn abandonFloor(self: *Self, a: std.mem.Allocator, turn: Turn) !?u64 {
            return switch (turn) {
                .succession => null,
                .root => |row| try floorOf(self, a, row.floor, row.pending),
                .residual => |row| try floorOf(self, a, row.floor, row.outer_operation),
                .work => |row| blk: {
                    const base = try floorOf(self, a, row.floor, row.outer_operation);
                    break :blk try floorGuard(self, a, base, row.guard);
                },
            };
        }
        pub fn floorGuard(
            self: *Self,
            a: std.mem.Allocator,
            floor: ?u64,
            guard: ?workspace.Guard,
        ) !?u64 {
            const active = guard orelse return floor;
            return floorOf(self, a, floor, active.reference_operation);
        }
        fn provenanceOf(parent: state.Task, turn: Turn) ?kosmos.Capsule.Provenance {
            const Guards = @import("workspace_guards.zig").Operations(Types, Self);
            return switch (turn) {
                .root => Controller.rootProvenance(parent),
                .residual => |row| Residuals.residualProvenance(row.*),
                .work => |row| Guards.runtimeProvenance(row.*),
                .succession => null,
            };
        }
        fn samePublication(
            left: ?kosmos.Capsule.Reference,
            right: ?kosmos.Capsule.Reference,
        ) bool {
            const lhs = left orelse return right == null;
            const rhs = right orelse return false;
            return contracts.eql(lhs.digest, rhs.digest);
        }
        fn anchored(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            at: state.CutAt,
            exact: bool,
        ) !Position {
            try at.validate();
            var held = try position(self, a, at.capsule, at.revision);
            errdefer held.deinit();
            held.at.origin = at.origin;
            const record = held.record() orelse return held;
            if (turn.pending()) |pending| {
                if (contracts.eql(at.capsule.?, pending.capsule) and at.origin != pending.origin)
                    return error.InvalidArchive;
            }
            const provenance = provenanceOf(parent, turn) orelse return error.InvalidArchive;
            const owner = contracts.eql(record.provenance.execution, provenance.execution) and
                contracts.eql(record.provenance.custody, provenance.custody) and
                samePublication(record.provenance.publication, provenance.publication);
            if (record.kind != .outer_execution or record.outer_revision != at.revision or !owner or
                (exact and !contracts.eql(record.provenance, provenance)))
                return error.InvalidArchive;
            return held;
        }

        pub fn stampAdmitted(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            base: ?state.CutAt,
            after: ?state.CutAt,
        ) !void {
            if (turn != .succession and after == null) return error.InvalidArchive;
            if (contracts.eql(base, after)) return;
            const held = after orelse return error.InvalidArchive;
            if (held.capsule == null) {
                if (turn.pending() != null) return error.InvalidArchive;
                if (turn != .residual and held.origin != @max(1, floorOfTurn(turn) orelse 0))
                    return error.InvalidArchive;
            } else if (turn.pending()) |pending| {
                if (!contracts.eql(held.capsule.?, pending.capsule)) return error.InvalidArchive;
            }
            var now = try anchored(self, a, parent, turn, held, turn != .root);
            defer now.deinit();
            const next = try stamp(self, a, base, held, now.record());
            if (!contracts.eql(next, after)) return error.InvalidArchive;
        }

        pub fn observeTurn(
            self: *Self,
            a: std.mem.Allocator,
            history: *TurnHistory,
            turn: Turn,
        ) !void {
            const floor = floorOfTurn(turn);
            const pending = turn.pending() orelse return history.clear(floor);
            if (floor != null) return error.InvalidArchive;
            var now = try retainedPosition(self, a, pending, null);
            defer now.deinit();
            try history.observe(now.at);
            const cut = turn.stored() orelse return;
            if ((history.hold != .open or now.suspension() == .required) and
                try later(self, a, now.at, now.record(), cut.at)) return error.InvalidArchive;
        }

        fn progressAdmitted(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            last: ?state.CutAt,
            after: state.CutAt,
            exact: bool,
        ) !Suspension {
            var now = try anchored(self, a, parent, turn, after, exact);
            defer now.deinit();
            if (!try later(self, a, after, now.record(), last)) return .absent;
            return now.suspension();
        }

        pub fn cutAdmitted(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            last: ?state.CutRecord,
            after: state.CutRecord,
            lift: bool,
        ) !?Moment {
            if (last) |held| if (after.at) |at| {
                if (at.capsule != null and !contracts.eql(held.at, after.at)) {
                    const step =
                        try progressAdmitted(self, a, parent, turn, held.at, at, turn != .root);
                    if (step == .possible) {
                        if (cutPublished(self, a, parent, turn, held, after, lift, null)) |moment|
                            return moment
                        else |err| if (err != error.InvalidArchive) return err;
                    }
                    if (step != .absent) {
                        const moved = progressed(held, at);
                        return cutPublished(self, a, parent, turn, moved, after, lift, null);
                    }
                }
            };
            return cutPublished(self, a, parent, turn, last, after, lift, null);
        }

        pub fn cutCarried(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            last: ?state.CutRecord,
            kept: ?state.CutRecord,
        ) !void {
            if (kept) |*cut| try cut.validateNames();
            if (contracts.eql(last, kept)) {
                if (kept) |held| if (held.at) |at| if (at.capsule != null) {
                    var now = try anchored(self, a, parent, turn, at, true);
                    now.deinit();
                };
                return;
            }
            const prior = last orelse return error.InvalidArchive;
            const held = kept orelse return error.InvalidArchive;
            const at = held.at orelse return error.InvalidArchive;
            if (!contracts.eql(progressed(prior, at), held) or at.capsule == null or
                try progressAdmitted(self, a, parent, turn, prior.at, at, true) == .absent)
                return error.InvalidArchive;
        }

        pub fn residualCarried(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            last: state.ResidualPublication,
            kept: state.ResidualPublication,
        ) !void {
            try cutCarried(self, a, parent, turn, last.cut, kept.cut);
            var masked = kept;
            masked.cut = last.cut;
            if (!contracts.eql(last, masked)) return error.InvalidArchive;
        }

        pub fn progressTurn(
            self: *Self,
            a: std.mem.Allocator,
            turn: Turn,
            bytes: ?[]const u8,
        ) !void {
            const pending = turn.pending() orelse return error.CorruptState;
            switch (turn) {
                .succession => return error.CorruptState,
                inline else => |row| row.cut = try progressedAt(self, a, row.cut, pending, bytes),
            }
        }

        pub fn fenced(self: *Self, pair: ?state.CutPair) !bool {
            const subject = pair orelse return false;
            const executor: certification.Pair = .{
                .artifact = subject.artifact,
                .compiler = subject.compiler,
                .code = subject.code,
            };
            if (self.carried_fences) |view| return view.fenced(executor);
            const owner = self.certifier orelse return false;
            return owner.fenced(executor);
        }
        pub fn fencedOperation(self: *Self, turn: state.OuterOperation) !bool {
            return fenced(self, pendingPair(turn));
        }

        fn livePair(self: *Self, turn: ?state.OuterOperation) !?state.CutPair {
            const pair = pendingPair(turn);
            return if (try fenced(self, pair)) null else pair;
        }

        fn pairAdmitted(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            after: state.CutRecord,
            stamped: bool,
        ) !bool {
            const pair = after.pair orelse return true;
            const Programs = @import("workspace_programs.zig").Operations(Types, Self);
            const runtime_ref: ?state.Reference = switch (turn) {
                .root => parent.controller_runtime,
                .work => |row| row.runtime,
                .residual => |row| row.runtime,
                .succession => |row| try Controller.successionRuntime(self, a, row.*),
            };
            if (runtime_ref) |selected| {
                var row = try Programs.findRuntimeRow(self, a, parent.id, selected.digest) orelse
                    return false;
                defer row.deinit();
                return contracts.eql(pair.artifact, row.value.artifact.digest);
            }
            if (turn.pending()) |pending| {
                var pos = try position(self, a, pending.capsule, 0);
                defer pos.deinit();
                return contracts.eql(pair.artifact, pos.record().?.artifact.digest);
            }
            if (turn == .residual) if (after.at) |at| if (at.capsule != null) {
                var pos = try position(self, a, at.capsule, at.revision);
                defer pos.deinit();
                const same_capsule = contracts.eql(pair.artifact, pos.record().?.artifact.digest);
                if (stamped or same_capsule) return same_capsule;
            };
            if (contracts.eql(after.executable, self.profile.runtime_identity)) {
                const packaged = try self.roots.retainRuntime();
                defer task_types.releaseRuntime(self.recordingHost(), packaged);
                const host = self.recordingHost();
                return contracts.eql(pair.artifact, try host.artifactIdentity(packaged));
            }
            return true;
        }

        pub fn cutPublished(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            before: ?state.CutRecord,
            after: state.CutRecord,
            lift: bool,
            work_cancel: ?bool,
        ) !?Moment {
            try after.validateNames();
            if (lift) {
                try liftAdmitted(self, parent, turn, before, after);
                return null;
            }
            const recomputed = premises(parent, turn, after.executable);
            const base = before orelse baseOf(after, recomputed);
            const stamped = !contracts.eql(base.at, after.at);
            if (refusalOf(before, after, recomputed)) {
                if (!try refusalAdmitted(store(self), a, parent, turn, after, work_cancel))
                    return error.InvalidArchive;
                if (!try pairAdmitted(self, a, parent, turn, after, stamped))
                    return error.InvalidArchive;
                try stampAdmitted(self, a, parent, turn, base.at, after.at);
                return .refusal;
            }
            if (!reopenOf(before, after, recomputed)) return error.InvalidArchive;
            const replay = try reopenedTurn(self, a, base, turn.pending());
            if (!reopenAdmitted(turn, base, replay, after)) return error.InvalidArchive;
            if (!try pairAdmitted(self, a, parent, turn, after, stamped))
                return error.InvalidArchive;
            try stampAdmitted(self, a, parent, turn, base.at, after.at);
            return .reopen;
        }

        pub fn liftAdmitted(
            self: *Self,
            parent: state.Task,
            turn: Turn,
            before: ?state.CutRecord,
            after: state.CutRecord,
        ) !void {
            const prior = before orelse return error.InvalidArchive;
            const executable = after.executable;
            switch (turn) {
                inline .work, .residual => |row| if (row.blocker == .publication_refused)
                    return error.InvalidArchive,
                .root, .succession => {},
            }
            const recomputed = premises(parent, turn, executable);
            const fresh: state.CutRecord =
                .{ .premises = recomputed, .executable = executable, .at = prior.at };
            if (!contracts.eql(after, fresh)) return error.InvalidArchive;
            if (contracts.eql(prior.premises, recomputed) and
                !try fenced(self, prior.pair))
                return error.InvalidArchive;
        }

        pub fn recordRefusal(
            self: *Self,
            scoped: Scoped,
            record: state.CutRecord,
        ) void {
            var cancelled = scoped;
            cancelled.record = record;
            cancelled.facts.cancelling = scoped.can_cancel;
            cancelled.facts.cancel = record.cancel;
            self.scheduling.cut_refusal = record;
            self.scheduling.cut_cancel_refused = Verdict.plan(cancelled, .reopen) == .blocks;
            self.scheduling.recorded_epoch +%= 1;
        }

        fn raise(self: *Self, scoped: Scoped, record: state.CutRecord) error{PublicationRefused} {
            recordRefusal(self, scoped, record);
            return error.PublicationRefused;
        }

        pub fn requireWorkReady(self: *Self, row: *const workspace.Work) !void {
            if (row.cut == null) return;
            if (!Scheduling.waiting(self, .{ .task = row.task, .work = row.id })) return;
            if (self.remote_stopped_parent) |parent| {
                if (contracts.eql(parent, row.task)) return error.WorkRetryPending;
            }
            return error.Overloaded;
        }
        pub fn checkAdmissible(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            input: Input,
        ) !void {
            const scoped = try current(self, a, parent, turn, input);
            if (scoped.lift() != null) return;
            if (Verdict.plan(scoped, .reopen) == .blocks) return raise(self, scoped, scoped.record);
        }
        pub fn admit(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            turn: Turn,
            input: Input,
        ) !Verdict {
            const scoped = try scope(self, a, parent, turn, input);
            const v = Verdict.plan(scoped, .reopen);
            if (v == .blocks) return raise(self, scoped, scoped.record);
            return v;
        }

        pub fn guardPublication(self: *Self) PublicationGuard(Self) {
            return .{ .service = self, .epoch = self.scheduling.refusal_epoch };
        }
        pub fn firstTurn(
            self: *Self,
            comptime run: anytype,
            args: anytype,
        ) @TypeOf(@call(.auto, run, args)) {
            const before = if (self.certifier) |owner| owner.selection_failures else 0;
            return @call(.auto, run, args) catch |err| {
                const after = if (self.certifier) |owner| owner.selection_failures else 0;
                if (before == after or !evaluator.Failure.of(err).deferrable()) {
                    self.namespace.fence();
                    return err;
                }
                if (store(self).fenced) return err;
                const active = self.residents.active.?;
                if (active.subject == .root)
                    self.namespace.accounts.remove(self.namespace.allocator, active.task);
                kosmos.Scope.unrecorded(Lifecycle.endActive, .{ self, .discard }) catch |failure| {
                    self.namespace.fence();
                    return failure;
                };
                return err;
            };
        }

        pub fn refuseFirst(self: *Self, value: Refused) anyerror {
            store(self).rollback();
            const active = self.residents.active.?;
            const publisher: certification.request_stage.Publisher = switch (active.subject) {
                .root => .{ .task = active.task },
                .work => |id| .{ .task = active.task, .child = .{ .role = .work, .work = id } },
                .preparation => |id| .{
                    .task = active.task,
                    .child = .{ .role = .boot, .work = id },
                },
                .residual => |id| .{
                    .task = active.task,
                    .child = .{ .role = .residual, .work = id },
                },
            };
            var staged: Staged = .{
                .settlement = value.settlement,
                .settling = active.driver.settling(),
                .role = publisher.roleOf(),
            };
            defer staged.deinit();
            settleFirst(self, active.driver, publisher, &staged) catch |err| {
                self.namespace.fence();
                return err;
            };
            self.scheduling.refusal_epoch +%= 1;
            return value.cause();
        }

        pub fn refuseRequest(self: *Self, value: Refused) anyerror {
            const failure = refuseFirst(self, value);
            if (store(self).fenced) return failure;
            self.scheduling.cut_refusal = refused(.{ .premises = @splat(0) }, value, false);
            self.scheduling.cut_cancel_refused = true;
            return error.PublicationRefused;
        }

        fn settleFirst(
            self: *Self,
            resident: task_types.Resident,
            publisher: certification.request_stage.Publisher,
            staged: *Staged,
        ) !void {
            if (staged.settlement != null)
                try staged.prepare(self.certifier, try resident.source());
            try Lifecycle.endActive(self, .discard);
            const settles = staged.settlement != null and self.certifier != null;
            if (!settles and
                !try certification.request_stage.present(store(self), publisher)) return;
            try store(self).begin();
            defer store(self).rollback();
            if (settles) {
                if (staged.settling) |held|
                    if (contracts.eql(held.image, self.application.image.reference.digest)) {
                        _ = try store(self).putContent(self.application.image);
                    };
                try staged.stage(self.certifier, .release);
            }
            try certification.request_stage.supersedeStaged(
                self.namespace,
                self.certifier,
                publisher,
            );
            try self.namespace.commit("certification.refusal");
        }

        fn syncWorkRefusal(
            self: *Self,
            a: std.mem.Allocator,
            work: *workspace.Work,
            initial: workspace.Work,
        ) !void {
            work.control_revision = initial.control_revision;
            work.cancellation = initial.cancellation;
            work.floor = maxFloor(work.floor, initial.floor);
            if (work.cancellation != null) {
                work.floor = try floorGuard(self, a, work.floor, work.guard);
                work.guard = null;
            }
            if (initial.outer_operation == null and work.outer_operation != null) {
                retireOuter(work);
            }
            if (work.guard) |*guard| if (initial.guard) |restarted| {
                if (restarted.reference_operation == null and guard.reference_operation != null) {
                    guard.reference_operation = null;
                    guard.revision += 1;
                }
            };
        }

        pub fn refuseCut(
            self: *Self,
            a: std.mem.Allocator,
            subject: workspace.Subject,
            value: Refused,
            cancel: bool,
            command: Command,
        ) !Outcome {
            const resident = self.residents.active.?.driver;
            var staged: Staged = .{
                .settlement = value.settlement,
                .settling = resident.settling(),
                .role = if (subject.residual != null) .residual else .work,
                .live_drop = if (value.settlement == null)
                    residentDroppedOmission(resident)
                else
                    null,
            };
            defer staged.deinit();
            var discarded = false;
            errdefer {
                if (!discarded or staged.settlement != null or staged.live_drop != null)
                    self.namespace.fence()
                else
                    self.scheduling.refusal_epoch +%= 1;
            }
            const revision_now = try resident.position();
            {
                var lifted = try self.task(a, subject.task);
                defer lifted.deinit();
                try liftSubject(self, a, &lifted.value, subject);
            }
            if (staged.settlement != null)
                try staged.prepare(self.certifier, try resident.source());
            try Lifecycle.endActive(self, .discard);
            discarded = true;
            var parent = try self.task(a, subject.task);
            defer parent.deinit();
            const task = parent.value;
            if (subject.work) |id| {
                var saved = try self.workspaceWork(a, task.id, id);
                defer saved.deinit();
                const work = &saved.value;
                if (command.work) |initial|
                    try syncWorkRefusal(self, a, work, initial);
                const turn: Turn = .{ .work = work };
                const effective = try effectiveCancel(store(self), a, work.*, cancel);
                return refuse(self, a, task, turn, value, effective, staged, command, revision_now);
            }
            if (subject.residual) |id| {
                const Residual = state.ControllerResidual;
                const kind = "controller_residual";
                var saved = try Records.record(self, Residual, a, kind, id, task.id);
                defer saved.deinit();
                const turn: Turn = .{ .residual = &saved.value };
                return refuse(self, a, task, turn, value, cancel, staged, command, revision_now);
            }
            var saved = try Controller.rootOperation(self, a, task);
            defer if (saved) |*held| held.deinit();
            var operation: state.RootOperation = if (saved) |held| held.value else .{
                .id = Controller.rootIdentity(task.id),
                .task = task.id,
                .execution_revision = task.execution_revision,
                .pending = null,
            };
            const turn: Turn = .{ .root = &operation };
            return refuse(self, a, task, turn, value, cancel, staged, command, revision_now);
        }

        pub fn refuseBoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            succession: state.ControllerSuccession,
            value: Refused,
        ) !task_types.Step {
            var task = parent;
            var row = succession;
            const turn: Turn = .{ .succession = &row };
            _ = scope(self, a, &task, turn, .{}) catch |err| {
                self.namespace.fence();
                return err;
            };
            const live_drop = self.residents.active.?.driver.work.droppedOmission();
            Lifecycle.endActive(self, .discard) catch |err| {
                self.namespace.fence();
                return err;
            };
            std.debug.assert(!value.settles() and value.settlement == null);
            errdefer {
                if (live_drop != null)
                    self.namespace.fence()
                else
                    self.scheduling.refusal_epoch +%= 1;
            }
            const staged: Staged = .{
                .settlement = null,
                .settling = null,
                .role = .boot,
                .live_drop = live_drop,
            };
            return (try refuse(self, a, task, turn, value, false, staged, .{}, null)).step;
        }

        fn refuse(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            turn: Turn,
            value: Refused,
            cancel: bool,
            staged: Staged,
            command: Command,
            revision_now: ?state.CutAt,
        ) !Outcome {
            var prior = try current(self, a, parent, turn, .{});
            const request = command.kind() == .request_cut;
            const pending_turn = if (request) turn.work.outer_operation else turn.pending();
            if (request) {
                prior.facts.cancelling = false;
                prior.facts.ordinary_reply = false;
            }
            const refused_cancel = if (request and pending_turn == null)
                prior.record.class != null and prior.record.cancel
            else
                cancel;
            const v, var record = Verdict.refusal(prior, value, refused_cancel);
            if (record.class == .transient and record.pair == null)
                record.pair = try livePair(self, pending_turn);
            const fenced_pending = if (pending_turn) |pending|
                try fencedOperation(self, pending)
            else
                false;
            const keep_dropped = if (pending_turn) |pending|
                pending.droppedOmission() != null and value.settlement == null
            else
                false;
            const retire = record.class != .transient and !keep_dropped;
            const transfer = turn != .work and keep_dropped and value.pair != null;
            const next_floor = if (fenced_pending and (retire or transfer))
                try floorOf(self, a, floorOfTurn(turn), pending_turn)
            else
                null;
            const restarted = !request and next_floor != null and
                revision_now != null and revision_now.?.origin >= next_floor.?;
            if (turn != .succession) record.at = if (pending_turn != null and !restarted)
                try stampTurn(self, a, record.at, pending_turn.?)
            else
                try stamp(self, a, record.at, revision_now orelse return error.CorruptState, null);
            if (next_floor != null and (retire or restarted)) try clearPending(turn, next_floor);
            if (retire) settle(turn, value.settlement, request);
            var task = parent;
            var cmd = command;
            cmd.had_refusal = prior.record.class != null or record.class != null;
            const floor = if (v == .abandons) try abandonFloor(self, a, turn) else null;
            try apply(&task, turn, .refusal, v, record, command.kind(), floor);
            return commit(self, a, parent, &task, turn, .refusal, v, record, staged, cmd);
        }

        fn commit(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            task: *state.Task,
            turn: Turn,
            moment: Moment,
            v: Verdict,
            record: state.CutRecord,
            staged: Staged,
            command: Command,
        ) !Outcome {
            const subject = turn.subject(parent.id);
            const persists = turn != .work;
            const reserved = (v == .retries or v == .runs) and
                try Scheduling.reserveWait(self, subject);
            errdefer if (reserved) Scheduling.cancelWaitReservation(self, subject);
            task.revision = try std.math.add(u64, parent.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            if (v.blocked()) |held| try blockedEvent(self, a, task, held);
            const admitted = try put(self, a, parent, task, turn, moment, v, staged, command);
            if (persists) {
                const transition = switch (v) {
                    .blocks => if (moment == .reopen)
                        "controller.reopen-limit"
                    else if (turn == .residual)
                        "controller.residual-held"
                    else
                        "task.blocked",
                    .abandons => "controller.turn-abandoned",
                    .retries, .runs => "controller.cut-refused",
                };
                try Records.persist(self, a, task.*, parent.revision, transition, .preserve);
            }
            switch (v) {
                .blocks => {
                    Scheduling.unpace(self, subject);
                    Scheduling.withdraw(self, subject);
                },
                .abandons => Scheduling.unpace(self, subject),
                .retries, .runs => {
                    if (command.kind() == .pump and turn.work.schedule == .parked)
                        Scheduling.subjectAddAssumeCapacity(self, subject);
                    Scheduling.pace(self, subject, record);
                },
            }
            return .{
                .step = if (v == .blocks) .waiting else .progressed,
                .admitted = admitted,
                .record = record,
            };
        }

        fn put(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            task: *state.Task,
            turn: Turn,
            moment: Moment,
            v: Verdict,
            staged: Staged,
            command: Command,
        ) !?task_types.Admission {
            const publisher = stagePublisher(turn, task.id);
            if (command.clear_drop) if (self.certifier) |owner|
                try owner.clearPendingDrop(publisher);
            try staged.stage(self.certifier, if (heldTurn(turn)) .hold else .release);
            if (v == .abandons) switch (turn) {
                .root => {},
                .succession, .work, .residual => try abandonStage(
                    self,
                    publisher,
                    command.had_refusal,
                ),
            } else {
                if (v == .blocks)
                    try releaseRequest(self, turn, task.id)
                else if (moment == .refusal and !heldTurn(turn))
                    try retryRequest(self, turn, task.id, command);
            }
            if (command.rearm) |binding| _ = try store(self).change(binding, .rearm);
            try putRow(self, a, task, turn);
            if (v != .abandons and staged.settlement == null) if (staged.live_drop) |dropped| {
                if (self.certifier) |owner| try owner.stagePendingDropScoped(
                    publisher,
                    dropped,
                    dropScopeOf(task.*, turn),
                );
            };
            switch (turn) {
                .root => |row| if (v == .abandons)
                    try abandonedEvent(self, task, row.floor, command.had_refusal),
                .succession => {},
                .residual => |row| try Residuals.residualProgressEvent(self, a, task, row.*),
                .work => |row| {
                    const kind = "workspace_work";
                    const snapshot =
                        try Records.snapshotRecord(self, workspace.Work, a, kind, row.id, task.id);
                    return try Publication.workspaceCommitRelated(
                        self,
                        a,
                        .{ .initial = parent, .current = task.* },
                        command.operation_id,
                        command.request,
                        row.id,
                        .work,
                        snapshot,
                        null,
                        command.command,
                    );
                },
            }
            return null;
        }

        fn abandonStage(
            self: *Self,
            publisher: certification.request_stage.Publisher,
            had_refusal: bool,
        ) !void {
            try certification.request_stage.abandonStaged(
                self.namespace,
                self.certifier,
                publisher,
                had_refusal,
            );
            if (self.certifier) |owner| try owner.clearPendingDrop(publisher);
        }
        pub fn discardRequest(self: *Self, subject: workspace.Subject) !void {
            const publisher = publisherFor(subject);
            try certification.request_stage.discardStaged(
                self.namespace,
                self.certifier,
                publisher,
            );
            if (self.certifier) |owner| try owner.clearPendingDrop(publisher);
        }
        pub fn abandonRequest(
            self: *Self,
            subject: workspace.Subject,
            had_refusal: bool,
        ) !void {
            try abandonStage(self, publisherFor(subject), had_refusal);
        }
        fn retryRequest(self: *Self, turn: Turn, task: state.TaskId, command: Command) !void {
            if (command.kind() == .request_cut) return;
            const control_revision = switch (turn) {
                .root, .succession => return releaseRequest(self, turn, task),
                .residual => |row| if (row.schedule == .parked)
                    return releaseRequest(self, turn, task)
                else
                    row.control_revision,
                .work => |row| row.control_revision,
            };
            try certification.request_stage.supersedeStale(
                self.namespace,
                self.certifier,
                stagePublisher(turn, task),
                control_revision,
                command.execution,
            );
        }
        fn releaseRequest(self: *Self, turn: Turn, task: state.TaskId) !void {
            if (!heldTurn(turn)) try certification.request_stage.supersedeStaged(
                self.namespace,
                self.certifier,
                stagePublisher(turn, task),
            );
        }
        fn heldTurn(turn: Turn) bool {
            return switch (turn) {
                .root, .succession => false,
                inline .work, .residual => |row| state.Blocker.certification(row.blocker),
            };
        }
        fn stagePublisher(turn: Turn, task: state.TaskId) certification.request_stage.Publisher {
            return switch (turn) {
                .succession => |row| .{
                    .task = task,
                    .child = .{ .role = .boot, .work = row.id },
                },
                .root, .work, .residual => publisherFor(turn.subject(task)),
            };
        }
        fn dropScopeOf(task: state.Task, turn: Turn) ?certification.DropScope {
            return switch (turn) {
                .root => .forTask(task, false),
                .work => |row| .forWork(row.*, false),
                .residual => |row| .forResidual(row.*, false),
                .succession => |row| .forBoot(task, row.*, false),
            };
        }
        fn publisherFor(subject: workspace.Subject) certification.request_stage.Publisher {
            return .of(.{
                .task = subject.task,
                .work = subject.work orelse subject.residual,
            }, if (subject.residual != null) .residual else .work);
        }

        fn abandonedEvent(
            self: *Self,
            task: *state.Task,
            floor: ?u64,
            had_refusal: bool,
        ) !void {
            try abandonStage(self, .{ .task = task.id }, had_refusal);
            const kept: state.RootCut = .from(task.*);
            try Records.subjectPublicationEvent(
                self,
                task,
                .execution,
                "{}",
                &.{},
                &.{},
                null,
                null,
                .{ .before = kept, .outcome = .{ .abandoned = floor } },
            );
        }

        fn putRow(self: *Self, a: std.mem.Allocator, task: *state.Task, turn: Turn) !void {
            switch (turn) {
                .root => |row| try putRoot(self, a, task, row, null),
                .succession => |row| try putSuccession(self, a, task, row, null),
                .residual => |row| try Controller.putResidual(self, row.*),
                .work => |row| {
                    try Lifecycle.requireCustody(self, a, task.id, row.id);
                    row.event_watermark = try std.math.add(u64, task.event_high, 1);
                    try Publication.writeWorkspaceWork(self, row, .refusal);
                },
            }
        }

        pub fn reopenTask(self: *Self, a: std.mem.Allocator, value: *state.Task) !Reopened {
            var root = try reopenRoot(self, a, value, .reopen);
            errdefer if (root) |*held| held.deinit();
            return .{ .root = root, .boot = try reopenBoot(self, a, value) };
        }
        fn reopenBoot(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
        ) !?contracts.Decoded(state.ControllerSuccession) {
            if (value.cancellation != null and !value.cancellation_applied) return null;
            var saved = try pendingBoot(self, a, value.*) orelse return null;
            errdefer saved.deinit();
            if (try reopenTurn(self, a, value, .{ .succession = &saved.value }, .{}) != null)
                return saved;
            saved.deinit();
            return null;
        }

        fn pendingBoot(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
        ) !?contracts.Decoded(state.ControllerSuccession) {
            if (value.cancellation != null) return null;
            const id = value.controller_succession orelse return null;
            const Succession = state.ControllerSuccession;
            var saved =
                try Records.record(self, Succession, a, "controller_succession", id, value.id);
            if (saved.value.phase == .preparing and
                saved.value.next_message == value.next_message and
                contracts.eql(@as(?state.Digest, saved.value.predecessor), value.controller) and
                contracts.eql(@as(?state.Digest, saved.value.handoff), value.current_occurrence) and
                contracts.eql(saved.value.checkpoint, value.checkpoint) and
                contracts.eql(saved.value.policy, value.profile)) return saved;
            saved.deinit();
            return null;
        }

        fn parentCancelRetry(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work_id: state.Digest,
        ) !bool {
            if (parent.cancellation == null) return false;
            const high = std.math.cast(i64, parent.event_high) orelse return error.InvalidArchive;
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.seq<=? ORDER BY e.seq DESC",
                &.{ .{ .blob = &parent.id }, .{ .integer = high } },
            );
            defer query.deinit();
            var cancel_after_block = false;
            var saw_root_pub = false;
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer saved.deinit();
                if (saved.value.kind == .cancellation_requested) {
                    if (cancel_after_block) return true;
                    if (parent.terminal() and !saw_root_pub) return true;
                    cancel_after_block = true;
                    continue;
                }
                if (cancel_after_block) continue;
                if (saved.value.root_publication != null) saw_root_pub = true;
                for (saved.value.workspace_publications.items) |item| {
                    if (contracts.eql(item.work, work_id) and
                        item.control.blocker == .publication_refused) return false;
                }
            }
            return false;
        }

        pub fn cancelReadiness(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: *workspace.Work,
        ) !CancelReadiness {
            return cancelReadinessFor(self, a, parent, value, true);
        }

        pub fn cancelReadinessFor(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: *workspace.Work,
            cancel_command: bool,
        ) !CancelReadiness {
            if (value.cut == null) return .ready;
            const input: Input = .{ .cancel_command = cancel_command };
            const scoped = try current(self, a, parent, .{ .work = value }, input);
            const verdict = Verdict.plan(scoped, .reopen);
            if (verdict == .blocks) return .blocked;
            if (value.blocker == .publication_refused and
                Verdict.plan(scoped, .refusal) == .blocks and
                !try parentCancelRetry(self, a, parent, value.id)) return .blocked;
            if (scoped.record.class != null and verdict != .abandons and Scheduling.waiting(
                self,
                .{ .task = value.task, .work = value.id },
            )) return .delayed;
            return .ready;
        }

        fn cleanupRearm(
            self: *Self,
            a: std.mem.Allocator,
            prior: workspace.Work,
            command: ?workspace.PublicationCommand,
        ) !?@import("../occurrence.zig").Binding {
            const issued = command orelse return null;
            if (issued != .control or issued.control.command != .cancel or
                prior.cancellation == null) return null;
            const id = prior.current_occurrence orelse return null;
            var pending = try Records.read(self, a, .occurrence, id, prior.task);
            defer pending.deinit();
            if (pending.value.state != .not_sent) return null;
            const Execution = @import("workspace_execution.zig").Operations(Types, Self);
            const next = try Execution.continueCleanup(self, prior, pending.value) orelse
                return null;
            return if (next.rearm) pending.value.binding(prior.task) else null;
        }

        pub fn abandonWork(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            reason: state.Reason,
            issued: Command,
        ) !task_types.Admission {
            try task_types.validReason(reason);
            try Lifecycle.discardSubject(self, .{ .task = parent.id, .work = initial.id });
            var work = initial;
            if (work.cancellation == null) work.cancellation = reason;
            if (abandonBumpsControl(issued.command))
                work.control_revision = try std.math.add(u64, work.control_revision, 1);
            var task = parent;
            const turn: Turn = .{ .work = &work };
            try abandon(&task, turn, try abandonFloor(self, a, turn));
            const v: Verdict = .abandons;
            const empty: state.CutRecord = .{ .premises = @splat(0) };
            var cmd = issued;
            cmd.rearm = try cleanupRearm(self, a, initial, issued.command);
            cmd.had_refusal = initial.cut != null and initial.cut.?.class != null;
            const done = try commit(
                self,
                a,
                parent,
                &task,
                turn,
                .refusal,
                v,
                empty,
                .none,
                cmd,
            );
            Scheduling.claim(self, parent.id);
            return done.admitted.?;
        }

        pub fn abandonRoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation: state.RootOperation,
        ) !task_types.Step {
            if (self.residents.active) |active| if (active.subject == .root and
                contracts.eql(active.task, parent.id)) try Lifecycle.endActive(self, .discard);
            var row = operation;
            var task = parent;
            const turn: Turn = .{ .root = &row };
            try abandon(&task, turn, try abandonFloor(self, a, turn));
            const v: Verdict = .abandons;
            const empty: state.CutRecord = .{ .premises = @splat(0) };
            return (try commit(self, a, parent, &task, turn, .reopen, v, empty, .none, .{
                .had_refusal = operation.cut != null and operation.cut.?.class != null,
            })).step;
        }

        pub fn cancelRoot(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            row: *state.RootOperation,
            had_refusal: bool,
        ) !void {
            if (row.cut == null) if (self.residents.active) |active| {
                if (active.subject == .root and contracts.eql(active.task, value.id))
                    try Lifecycle.endActive(self, .discard);
            };
            try putRoot(self, a, value, row, null);
            if (row.cut != null) return;
            try abandonedEvent(self, value, row.floor, had_refusal);
        }

        pub fn reopenedTurn(
            self: *Self,
            a: std.mem.Allocator,
            record: state.CutRecord,
            turn: ?state.OuterOperation,
        ) !state.CutRecord {
            const pair = if (record.pair == null) try livePair(self, turn) else record.pair;
            var next = reopened(record, pair);
            if (turn) |held| next.at = try stampTurn(self, a, record.at, held);
            if (next.class == .unclassified and record.class == null) {
                const pending = turn orelse return next;
                next.cancel = try pendingCancel(store(self), a, pending);
            }
            return next;
        }

        pub fn gateResume(self: *Self, a: std.mem.Allocator, value: *state.Task) !void {
            if (try pendingBoot(self, a, value.*)) |saved_boot| {
                var boot = saved_boot;
                defer boot.deinit();
                _ = try admit(self, a, value, .{ .succession = &boot.value }, .{});
            }
            var saved = try Controller.rootOperation(self, a, value.*) orelse return;
            defer saved.deinit();
            _ = try admit(self, a, value, .{ .root = &saved.value }, .{});
        }

        pub fn reopenRoot(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            command: enum { reopen, cancel, defer_cancel },
        ) !?ReopenedRoot {
            var saved = try Controller.rootOperation(self, a, value.*) orelse return null;
            errdefer saved.deinit();
            const turn: Turn = .{ .root = &saved.value };
            if (command == .defer_cancel) {
                if (saved.value.cut != null) {
                    const scoped = try current(self, a, value.*, turn, .{ .cancel_command = true });
                    const delivery = try occurrenceDelivery(
                        store(self),
                        a,
                        value.id,
                        value.current_occurrence,
                    );
                    const dropped = scoped.record.class == null and turn.replacedByCancel(value.*);
                    const refused_reply =
                        delivery == .settled_reply and scoped.record.class != null;
                    if ((dropped or refused_reply) and turn.canCancel(value.*, delivery, false)) {
                        const had_refusal = scoped.record.class != null;
                        try abandon(value, turn, try abandonFloor(self, a, turn));
                        return ReopenedRoot.from(saved, had_refusal);
                    }
                }
                saved.deinit();
                return null;
            }
            const input: Input = .{ .cancel_command = command == .cancel };
            if (input.cancel_command) _ = try admit(self, a, value, turn, input);
            if (try reopenTurn(self, a, value, turn, input)) |had_refusal|
                return ReopenedRoot.from(saved, had_refusal);
            saved.deinit();
            return null;
        }
        fn reopenTurn(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            turn: Turn,
            input: Input,
        ) !?bool {
            const pending = turn.pending();
            var next_input = input;
            if (next_input.turn_cancel == null) if (pending) |held| {
                next_input.turn_cancel = try pendingCancel(store(self), a, held);
            };
            const scoped = try current(self, a, value.*, turn, next_input);
            if (pending == null and scoped.record.class == null and
                Verdict.plan(scoped, .reopen) != .abandons) return null;
            const next = try reopenedTurn(self, a, scoped.record, pending);
            const v = Verdict.reopening(scoped, next);
            if (v == .abandons and !input.cancel_command) {
                _ = try abandonRoot(self, a, value.*, turn.root.*);
                try refreshParent(self, a, value);
                return null;
            }
            const had_refusal = scoped.record.class != null;
            const parent = value.*;
            const floor = if (v == .abandons) try abandonFloor(self, a, turn) else null;
            try apply(value, turn, .reopen, v, next, null, floor);
            if (v != .blocks) return had_refusal;
            if (turn == .root) try Lifecycle.dropTurn(self, turn.subject(parent.id));
            _ = try commit(self, a, parent, value, turn, .reopen, v, next, .none, .{});
            return raise(self, scoped, next);
        }
        pub fn reopenTurns(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            rows: *Reopened,
            turns: []const state.Digest,
            eligible: *std.ArrayList(workspace.Subject),
        ) !void {
            if (rows.root) |*row| try putRow(self, a, value, .{ .root = &row.value });
            if (rows.boot) |*row| try putRow(self, a, value, .{ .succession = &row.value });
            var works: std.ArrayList(ReopenedWork) = .empty;
            defer {
                for (works.items) |*work| work.saved.deinit();
                works.deinit(a);
            }
            for (turns) |id| {
                var work = try reopenWork(self, a, value, rows, id) orelse continue;
                works.append(a, work) catch |err| {
                    work.saved.deinit();
                    return err;
                };
            }
            const publications = try a.alloc(state.WorkPublication, works.items.len);
            defer a.free(publications);
            for (works.items, publications) |*entry, *publication| {
                const work = &entry.saved.value;
                if (work.cut == null) {
                    const subject: workspace.Subject = .{ .task = value.id, .work = work.id };
                    try Lifecycle.discardSubject(self, subject);
                    try abandonRequest(self, subject, entry.had_refusal);
                    try rows.retired.append(a, .{ .subject = subject, .blocked = false });
                }
                work.event_watermark = try std.math.add(u64, value.event_high, 1);
                try Publication.writeWorkspaceWork(self, work, .replace);
                _ = try Publication.publishObservation(self, a, value.id, work.*, publication);
            }
            try Records.publicationEvent(self, value, .resumed, "{}", publications, null);
            var kept: usize = @min(eligible.items.len, 1);
            for (eligible.items[kept..]) |child| {
                if (child.work != null and rows.blocked(child)) continue;
                if (!try reopenResidual(self, a, value, child)) {
                    try rows.retired.append(a, .{ .subject = child, .blocked = true });
                    continue;
                }
                eligible.items[kept] = child;
                kept += 1;
            }
            eligible.shrinkRetainingCapacity(kept);
        }
        fn reopenWork(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            rows: *Reopened,
            id: state.Digest,
        ) !?ReopenedWork {
            var saved = try self.workspaceWork(a, parent.id, id);
            errdefer saved.deinit();
            const work = &saved.value;
            const turn: Turn = .{ .work = work };
            const pending = turn.pending();
            const turn_cancel = if (pending) |held|
                try pendingCancel(store(self), a, held)
            else
                null;
            const input: Input = .{ .turn_cancel = turn_cancel };
            const scoped = try current(self, a, parent.*, turn, input);
            const subject = turn.subject(parent.id);
            const blocked = Verdict.plan(scoped, .reopen) == .blocks;
            if (blocked or ((pending == null or work.schedule == .parked) and
                scoped.record.class == null))
            {
                if (blocked) try rows.retired.append(a, .{ .subject = subject, .blocked = true });
                saved.deinit();
                return null;
            }
            try Lifecycle.requireCustody(self, a, parent.id, id);
            const next = try reopenedTurn(self, a, scoped.record, pending);
            const v = Verdict.reopening(scoped, next);
            if (v == .abandons) {
                Observers.observerAdvanceAllowed(self, a, work.*) catch |err| switch (err) {
                    error.ObservationBlocked => {
                        saved.deinit();
                        return null;
                    },
                    else => return err,
                };
            }
            const had_refusal = scoped.record.class != null;
            const floor = if (v == .abandons) try abandonFloor(self, a, turn) else null;
            try apply(parent, turn, .reopen, v, next, null, floor);
            if (v.blocked()) |held| {
                try releaseRequest(self, turn, parent.id);
                try blockedEvent(self, a, parent, held);
                try rows.retired.append(a, .{ .subject = subject, .blocked = true });
            }
            return .{ .saved = saved, .had_refusal = had_refusal };
        }
        fn reopenResidual(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            subject: workspace.Subject,
        ) !bool {
            const id = subject.residual orelse return true;
            const Residual = state.ControllerResidual;
            var saved =
                try Records.record(self, Residual, a, "controller_residual", id, parent.id);
            defer saved.deinit();
            const row = &saved.value;
            const scoped = try current(self, a, parent.*, .{ .residual = row }, .{});
            if (row.outer_operation == null and scoped.record.class == null) return true;
            const next = try reopenedTurn(self, a, scoped.record, row.outer_operation);
            const v = Verdict.reopening(scoped, next);
            const turn: Turn = .{ .residual = row };
            const had_refusal = scoped.record.class != null;
            const floor = if (v == .abandons) try abandonFloor(self, a, turn) else null;
            try apply(parent, turn, .reopen, v, next, null, floor);
            if (v == .abandons) try abandonRequest(self, turn.subject(parent.id), had_refusal);
            if (v.blocked()) |held| {
                try Lifecycle.dropTurn(self, subject);
                try releaseRequest(self, turn, parent.id);
                try blockedEvent(self, a, parent, held);
            }
            try Controller.putResidual(self, row.*);
            try Residuals.residualProgressEvent(self, a, parent, row.*);
            return v != .blocks;
        }
        pub fn cleanup(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
            issued: anytype,
        ) !bool {
            _ = issued catch |err| switch (err) {
                error.UnsettledOccurrence => return false,
                error.PublicationRefused => try cleanupBlocked(self, a, parent, residual),
                else => return err,
            };
            return true;
        }
        fn cleanupBlocked(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
        ) !void {
            const record = self.scheduling.cut_refusal;
            var task = parent;
            task.revision = try std.math.add(u64, task.revision, 1);
            const err_json = try json.canonical(a, json.string(try record.@"error".text()));
            defer a.free(err_json);
            const body = try std.fmt.allocPrint(
                a,
                "{{\"error\":{s},\"class\":\"{s}\",\"count\":\"{d}\"," ++
                    "\"residual\":\"{s}\",\"control\":\"{d}\",\"premises\":\"{s}\"}}",
                .{
                    err_json,
                    if (record.class) |class| @tagName(class) else "deterministic",
                    count(record),
                    std.fmt.bytesToHex(residual.id, .lower),
                    residual.control_revision,
                    std.fmt.bytesToHex(record.premises, .lower),
                },
            );
            defer a.free(body);
            try store(self).begin();
            defer store(self).rollback();
            try Records.event(self, &task, .blocked, body);
            const transition = "controller.cleanup-blocked";
            try Records.persist(self, a, task, parent.revision, transition, .preserve);
        }
        fn blockedEvent(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            blocked: Blocked,
        ) !void {
            const body = try blocked.detail(a);
            defer a.free(body);
            try Records.event(self, value, .blocked, body);
        }
    };
}
