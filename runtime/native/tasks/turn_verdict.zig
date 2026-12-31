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
            @import("work_continuation.zig").retire(row);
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
