//! Transactional environmental state. Kosmos bytes are opaque objects; every
//! acknowledged mutation publishes its receipt, records and events together.
const std = @import("std");
const contracts = @import("protean_contracts");
const sqlite = @import("sqlite.zig");
const state = @import("state.zig");
const request_stage = @import("tasks/request_stage.zig");
const occurrence = @import("occurrence.zig");
const Sha256 = @import("protean_content").Sha256;
const Digest = state.Digest;
pub const format: u32 = @import("native_options").state_format;

pub const digest = @import("protean_content").digest;
pub const Content = @import("protean_content").Content;

test "object digests retain SHA-256 across padding and large input boundaries" {
    try std.testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &std.fmt.bytesToHex(digest(""), .lower),
    );
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &std.fmt.bytesToHex(digest("abc"), .lower),
    );
    const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    for (bytes, 0..) |*byte, i| byte.* = @truncate(i *% 37);
    for ([_]usize{ 1, 55, 56, 63, 64, 65, 255, 1024, 65535, 65536, 65537, bytes.len }) |length| {
        var expected: Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes[0..length], &expected, .{});
        try std.testing.expectEqualSlices(u8, &expected, &digest(bytes[0..length]));
        const prefix = @min(length, 7);
        var hash: Sha256 = .init(.{});
        hash.update(bytes[0..prefix]);
        hash.update(bytes[prefix..length]);
        try std.testing.expectEqual(expected, hash.finalResult());
    }
}

test "digest observation counts every entry-point digest of each subject by content" {
    var unthreaded: std.Io.Threaded = .init_single_threaded;
    try expectObservedDigests(std.testing.io, if (@import("builtin").single_threaded) 0 else 4);
    try expectObservedDigests(unthreaded.io(), 0);
}

fn expectObservedDigests(io: std.Io, concurrent_expected: usize) !void {
    const observation = @import("protean_content").observation;
    const subject = try std.testing.allocator.dupe(u8, "observed subject bytes");
    observation.watch(&.{ subject, "other observed subject" });
    defer observation.watch(&.{});
    std.testing.allocator.free(subject);
    const Worker = struct {
        fn run() void {
            for (0..64) |_| {
                _ = digest("observed subject bytes");
                var streamed: Sha256 = .init(.{});
                streamed.update("other observed ");
                streamed.update("subject");
                _ = streamed.finalResult();
                _ = digest("unobserved other bytes");
            }
        }
    };
    var workers: [4]std.Io.Future(void) = undefined;
    var started: usize = 0;
    {
        defer for (workers[0..started]) |*worker| worker.await(io);
        for (0..workers.len) |_| {
            workers[started] = io.concurrent(Worker.run, .{}) catch |err| switch (err) {
                error.ConcurrencyUnavailable => {
                    Worker.run();
                    continue;
                },
            };
            started += 1;
        }
    }
    try std.testing.expectEqual(concurrent_expected, started);
    try std.testing.expectEqual(4 * 64, observation.observed(0));
    try std.testing.expectEqual(4 * 64, observation.observed(1));
    try std.testing.expectEqual(0, observation.observed(2));
    observation.watch(&.{});
    _ = digest("observed subject bytes");
    try std.testing.expectEqual(0, observation.observed(0));
}

test "watching a repeated subject starts each of its counts at zero" {
    const observation = @import("protean_content").observation;
    observation.watch(&.{ "repeated subject", "repeated subject" });
    defer observation.watch(&.{});
    try std.testing.expectEqual(0, observation.observed(0));
    try std.testing.expectEqual(0, observation.observed(1));
    _ = digest("repeated subject");
    try std.testing.expectEqual(1, observation.observed(0));
    try std.testing.expectEqual(1, observation.observed(1));
}

pub const Head = struct { generation: u64, parent: Digest, digest: Digest };
const ObjectCache = struct {
    const item_limit = 1024 * 1024;
    const byte_limit = 64 * item_limit;

    allocator: ?std.mem.Allocator = null,
    entries: std.AutoHashMapUnmanaged(Digest, []u8) = .empty,
    occupied: usize = 0,

    fn remember(self: *ObjectCache, a: std.mem.Allocator, id: Digest, bytes: []const u8) void {
        if (bytes.len > item_limit) return;
        const charge = bytes.len + 4 * (@sizeOf(Digest) + @sizeOf([]u8) + 1);
        if (charge > byte_limit - self.occupied) self.clear();
        const owner = self.allocator orelse a;
        self.allocator = owner;
        const saved = owner.dupe(u8, bytes) catch return;
        self.entries.putNoClobber(owner, id, saved) catch {
            owner.free(saved);
            return;
        };
        self.occupied += charge;
    }

    pub fn clear(self: *ObjectCache) void {
        const a = self.allocator orelse return;
        var values = self.entries.valueIterator();
        while (values.next()) |entry| a.free(entry.*);
        self.entries.deinit(a);
        self.* = .{};
    }
};
/// Native retention includes every portable kind and source-local snapshots.
/// Deriving the inclusion keeps new portable kinds in the native audit too.
pub const RecordKind = blk: {
    const names = @typeInfo(
        state.RecordKind,
    ).@"enum".field_names ++ &[_][]const u8{
        "placement_snapshot",
    };
    break :blk @Enum(u32, .exhaustive, names, &std.simd.iota(u32, names.len));
};
pub fn Record(comptime kind: []const u8) type {
    return switch (@field(RecordKind, kind)) {
        .occurrence => occurrence.Occurrence,
        .question => state.Question,
        .message => state.Message,
        .artifact => state.Artifact,
        .capture => state.Capture,
        .attempt => state.Attempt,
        .reconciliation => state.Reconciliation,
        .origin => state.Origin,
        .workspace_program => @import("workspace_state.zig").Program,
        .workspace_runtime => @import("workspace_state.zig").Runtime,
        .workspace_candidate => @import("workspace_state.zig").Candidate,
        .workspace_work => @import("workspace_state.zig").Work,
        .workspace_trial => @import("workspace_state.zig").Trial,
        .workspace_value => @import("workspace_state.zig").Value,
        .workspace_view => @import("workspace_state.zig").View,
        .workspace_port => @import("workspace_state.zig").Port,
        .workspace_port_reply => @import("workspace_state.zig").PortReply,
        .execution_route => @import("workspace_state.zig").ExecutionRoute,
        .workspace_wait => @import("workspace_state.zig").Wait,
        .workspace_delegation => @import("workspace_state.zig").Delegation,
        .workspace_reply => @import("workspace_state.zig").ReplyObservation,
        .placement_custody => @import("placement.zig").Custody,
        .placement_control => @import("placement.zig").ControlRecord,
        .placement_action => @import("placement.zig").ActionRecord,
        .placement_move => @import("placement.zig").Move,
        .placement_succession => @import("placement.zig").Succession,
        .placement_snapshot => @import("placement.zig").Snapshot,
        .root_operation => state.RootOperation,
        .controller_binding => state.ControllerBinding,
        .controller_interaction => state.ControllerInteraction,
        .controller_succession => state.ControllerSuccession,
        .controller_residual => state.ControllerResidual,
        .placement_behavior => @import("placement.zig").BehaviorRecord,
    };
}
pub const HeldSends = struct {
    pub const Witness = @import("namespace.zig").HeldWitness;
    attempts: [Witness.capacity]Digest = undefined,
    count: usize = 0,
    seal: ?Witness = null,

    fn hold(self: *HeldSends, attempt: Digest) void {
        if (self.count == self.attempts.len) return;
        self.attempts[self.count] = attempt;
        self.count += 1;
    }

    fn release(self: *HeldSends, attempt: Digest) void {
        if (self.count == 0) return;
        if (!std.mem.eql(u8, &self.attempts[self.count - 1], &attempt)) return;
        self.count -= 1;
    }

    fn witness(self: *HeldSends, device: *@import("durability.zig").Device) void {
        if (self.count == 0) return;
        const seal = self.seal orelse return;
        seal.record(device, self.attempts[0..self.count]) catch |err| {
            std.log.warn("fence could not witness its held sends: {s}", .{@errorName(err)});
            return;
        };
        self.count = 0;
    }
};

pub const Change = union(enum) {
    authorization: u64,
    dispatch: struct { attempt: Digest, cut: ?u64 = null },
    captured: Digest,
    unknown: Digest,
    rearm,
};

pub const Cleanup = struct {
    pub const Handle = @import("workspace_state.zig").Subject;
    const Occurrence = occurrence.Occurrence;
    const Row = struct {
        current_occurrence: ?Digest,
        current_port: ?state.Reference,
        checkpoint: state.Reference,
        outcome: state.Reference,
        outcome_kind: state.Outcome,
        cancellation_applied: bool,
        cancelling: bool,
        schedule: state.Schedule,

        fn from(value: anytype) Row {
            return .{
                .current_occurrence = value.current_occurrence,
                .current_port = port(value),
                .checkpoint = value.checkpoint,
                .outcome = value.outcome,
                .outcome_kind = value.outcome_kind,
                .cancellation_applied = value.cancellation_applied,
                .cancelling = if (@hasField(@TypeOf(value), "cancellation"))
                    value.cancellation != null
                else
                    true,
                .schedule = value.schedule,
            };
        }

        fn port(value: anytype) ?state.Reference {
            return if (@hasField(@TypeOf(value), "current_port")) value.current_port else null;
        }

        fn sameState(self: Row, other: anytype) bool {
            return contracts.eql(self.current_occurrence, other.current_occurrence) and
                contracts.eql(self.current_port, port(other)) and
                contracts.eql(self.checkpoint, other.checkpoint) and
                contracts.eql(self.outcome, other.outcome) and
                self.outcome_kind == other.outcome_kind and
                self.cancellation_applied == other.cancellation_applied;
        }
    };

    pub fn handle(p: Occurrence) Handle {
        return .{ .task = p.task, .work = p.work, .residual = p.residual };
    }

    fn subject(db: *Store, h: Handle) !Row {
        if (h.work != null and h.residual != null) return error.StaleOccurrence;
        if (h.work) |id| {
            var w = try read(db, "workspace_work", id, h.task);
            defer w.deinit();
            return .from(w.value);
        }
        if (h.residual) |id| {
            var r = try read(db, "controller_residual", id, h.task);
            defer r.deinit();
            return .from(r.value);
        }
        var t = try db.decodedTask(db.allocator, h.task);
        defer t.deinit();
        return .from(t.value);
    }

    pub fn active(db: *Store, row: anytype) !bool {
        if (row.cancellation_applied) return true;
        const a = db.allocator;
        const bytes = try db.object(a, row.checkpoint, null);
        defer a.free(bytes);
        var image = try @import("horos_data").state_image.decodeGraphBorrowed(a, bytes, .{});
        defer image.deinit();
        const roots = image.state.roots;
        const pending = roots.pending orelse return false;
        if (roots.exit != null) return true;
        if (Row.port(row) == null) return false;
        return @import("workspace_driver.zig").cleanupPort(image.state, pending);
    }

    fn onCancel(db: *Store, row: anytype) !occurrence.Cancellation {
        return if (try active(db, row)) .preserve else .preempt;
    }

    pub fn cancellation(db: *Store, row: anytype) !occurrence.Cancellation {
        const intent = if (@TypeOf(row) == Row) row.cancelling else row.cancellation != null;
        return if (intent) try onCancel(db, row) else .none;
    }

    pub fn preempts(db: *Store, row: anytype) !bool {
        return try cancellation(db, row) == .preempt;
    }

    pub fn protectedAt(db: *Store, row: anytype, p: Occurrence) !bool {
        if (!contracts.eql(row.current_occurrence, p.id)) return error.StaleOccurrence;
        return switch (p.state) {
            .ready, .awaiting, .not_sent, .refused, .unknown => try active(db, row),
            .captured, .dispatching, .settled_reply, .admitted => false,
        };
    }

    pub fn requireReady(db: *Store, p: Occurrence) !void {
        const current = try db.loadCurrent(p.binding(p.task));
        if (current.occurrence.state != .ready) return error.UnsettledOccurrence;
        if (try preempts(db, current.row)) return error.CancellationPending;
    }

    fn preserve(db: *Store, h: Handle, next: anytype) !void {
        const old = try subject(db, h);
        const id = old.current_occurrence orelse return;
        if (old.sameState(next) and (!old.cancelling or Row.from(next).cancelling)) return;
        var prior = try read(db, "occurrence", id, h.task);
        defer prior.deinit();
        if (prior.value.state == .admitted) return;
        if (@TypeOf(next) == state.Task and next.controller != null and
            next.controller_succession == null and !old.cancellation_applied and !old.cancelling and
            (prior.value.state == .ready or prior.value.state == .not_sent) and
            contracts.eql(prior.value.id, id))
        {
            if (try successionTransferred(db, prior.value, old)) return;
        }
        return error.UnsettledOccurrence;
    }

    fn successionTransferred(db: *Store, prior: Occurrence, old: Row) !bool {
        const task_id = prior.task;
        var task = try db.decodedTask(db.allocator, task_id);
        defer task.deinit();
        const seq = task.value.controller_succession orelse return false;
        var transfer = try read(db, "controller_succession", seq, task_id);
        defer transfer.deinit();
        const moved = transfer.value.residual orelse return false;
        var saved = try read(db, "controller_residual", moved, task_id);
        defer saved.deinit();
        const residual = saved.value;
        if (transfer.value.phase != .activated or residual.schedule == .parked or
            residual.outcome_kind != .requested or !old.sameState(residual)) return false;
        if (!try active(db, old)) return true;
        const interaction = try inherited(db, residual, prior, transfer.value) orelse return false;
        return prior.state == .ready and contracts.eql(interaction.handoff, prior.id);
    }

    const invocation = @import("horos_data").invocation;
    pub const residual_quantum: u64 = 256;
    pub const superseded: invocation.Control = .{ .cancel = .{ .text = "Controller superseded" } };

    pub fn inherited(
        db: *Store,
        residual: state.ControllerResidual,
        p: Occurrence,
        op: state.ControllerSuccession,
    ) !?state.ControllerInteraction {
        if (residual.cancellation_applied or p.work != null or p.residual != null or
            (p.state != .ready and p.state != .not_sent) or
            !contracts.eql(residual.current_occurrence, p.id) or
            !contracts.eql(residual.task, p.task) or !contracts.eql(op.task, p.task) or
            !contracts.eql(residual.succession, op.id) or
            !contracts.eql(op.residual, residual.id) or
            op.phase != .activated or op.activation_event == null or op.activated_epoch == null or
            !contracts.eql(op.predecessor, residual.controller) or
            !contracts.eql(op.checkpoint, residual.initial_checkpoint) or
            !contracts.eql(op.checkpoint, residual.checkpoint) or
            !contracts.eql(op.outcome, residual.outcome) or !contracts.eql(op.handoff, p.id))
            return null;
        const interaction = try inheritedInteraction(db, p, op) orelse return null;
        if (p.state == .ready and contracts.eql(interaction.handoff, p.id)) return interaction;
        if (op.operator_admission != null and interaction.handoff == null and
            contracts.eql(interaction.model, p.id)) return interaction;
        return null;
    }

    pub fn inheritedInteraction(
        db: *Store,
        p: Occurrence,
        op: state.ControllerSuccession,
    ) !?state.ControllerInteraction {
        if (!contracts.eql(op.handoff, p.id) or !contracts.eql(op.task, p.task)) return null;
        var route = try read(db, "execution_route", p.id, p.task);
        defer route.deinit();
        const id = route.value.interaction orelse return null;
        if (route.value.work != null or route.value.residual != null or
            !contracts.eql(route.value.controller, op.predecessor)) return null;
        var saved = try read(db, "controller_interaction", id, p.task);
        defer saved.deinit();
        const interaction = saved.value;
        if (!contracts.eql(interaction.id, id) or !contracts.eql(interaction.task, p.task) or
            !contracts.eql(interaction.controller, op.predecessor)) return null;
        if (op.operator_admission == null and !contracts.eql(op.id, id)) return null;
        return interaction;
    }

    pub fn mayRebind(db: *Store, residual: state.ControllerResidual, p: Occurrence) !bool {
        var op = try read(db, "controller_succession", residual.succession, p.task);
        defer op.deinit();
        return try inherited(db, residual, p, op.value) != null;
    }

    pub fn sameRebound(before: invocation.Request, after: invocation.Request) bool {
        var expected = before.binding;
        expected.pending_state_digest = after.binding.pending_state_digest;
        return !contracts.eql(before.request_identity, after.request_identity) and
            contracts.eql(expected, after.binding);
    }

    fn consumeRebound(
        db: *Store,
        h: Handle,
        p: Occurrence,
        reason: invocation.Reason,
        outcome: []const u8,
    ) !Occurrence {
        const id = h.residual orelse return error.UnsettledOccurrence;
        if (!contracts.eql(superseded.cancel, reason)) return error.InvalidControl;
        var saved = try read(db, "controller_residual", id, h.task);
        defer saved.deinit();
        if (!try mayRebind(db, saved.value, p)) return error.UnsettledOccurrence;
        const a = db.allocator;
        var decoded = try invocation.decode(invocation.Outcome, a, outcome);
        defer decoded.deinit();
        if (decoded.value != .requested) return error.UnsettledOccurrence;
        const bytes = try db.object(a, p.request_object, null);
        defer a.free(bytes);
        var before = try invocation.decode(invocation.Request, a, bytes);
        defer before.deinit();
        var after = try invocation.decode(invocation.Request, a, decoded.value.requested.request);
        defer after.deinit();
        if (!contracts.eql(before.value.request_identity, p.request) or
            !sameRebound(before.value, after.value)) return error.UnsettledOccurrence;
        return occurrence.consumed(p, p.binding(h.task), .cancel, .preempt);
    }

    pub fn reopened(db: *Store, row: anytype, p: Occurrence) !void {
        if (p.state == .admitted) return error.StaleOccurrence;
        _ = try protectedAt(db, row, p);
    }

    pub fn consumeAt(
        db: *Store,
        row: anytype,
        p: Occurrence,
        binding: occurrence.Binding,
        control: occurrence.Control,
        cancelling: bool,
    ) !Occurrence {
        if (!contracts.eql(row.current_occurrence, p.id)) return error.StaleOccurrence;
        const effect = if (control != .reply and cancelling) try onCancel(db, row) else .none;
        return occurrence.consumed(p, binding, control, effect);
    }

    pub fn replayCancellation(db: *Store, prior: Occurrence) !void {
        if (prior.state != .ready and prior.state != .not_sent) return error.InvalidArchive;
        const expected = occurrence.consumed(
            prior,
            prior.binding(prior.task),
            .cancel,
            .preempt,
        ) catch return error.InvalidArchive;
        var saved = try read(db, "occurrence", prior.id, prior.task);
        defer saved.deinit();
        if (!contracts.eql(expected, saved.value)) return error.InvalidArchive;
    }

    pub fn replayAdvance(
        db: *Store,
        row: anytype,
        p: Occurrence,
        control: occurrence.Control,
        cancelling: bool,
    ) !void {
        var saved = try read(db, "occurrence", p.id, row.task);
        defer saved.deinit();
        const final = saved.value;
        if (final.state != .admitted) return error.InvalidArchive;
        const choice: occurrence.Control = if (control == .cancel and
            final.state.admitted == .cancelled_unknown)
            .{ .cancel_unknown = final.state.admitted.cancelled_unknown }
        else
            control;
        const expected = consumeAt(db, row, p, p.binding(row.task), choice, cancelling) catch
            return error.InvalidArchive;
        if (!contracts.eql(expected.state, final.state)) return error.InvalidArchive;
    }

    pub fn cutAt(p: Occurrence, cut: ?u64) !Occurrence {
        if (cut == null) return p;
        if (p.state != .ready or (p.workspace_cut != null and
            p.workspace_cut != cut)) return error.StaleOccurrence;
        var next = p;
        next.workspace_cut = cut;
        return next;
    }

    fn requireCurrent(db: *Store, p: Occurrence) !Row {
        const row = try subject(db, handle(p));
        if (!contracts.eql(row.current_occurrence, p.id)) return error.StaleOccurrence;
        return row;
    }

    fn currentAt(db: *Store, h: Handle, row: Row) !Occurrence {
        const id = row.current_occurrence orelse return error.StaleOccurrence;
        var saved = try read(db, "occurrence", id, h.task);
        defer saved.deinit();
        try occurrence.current(saved.value, .{
            .id = id,
            .task = h.task,
            .work = h.work,
            .residual = if (row.cancellation_applied) h.residual else null,
            .request = saved.value.request,
        });
        return saved.value;
    }

    pub fn rearmResidual(
        db: *Store,
        comptime T: type,
        residual: Digest,
        binding: occurrence.Binding,
    ) !void {
        if (comptime !@import("tasks/controller_residuals.zig").publishes(T))
            @compileError("residual control required");
        try db.writing();
        errdefer db.rollback();
        const h: Handle = .{ .task = binding.task, .residual = residual };
        const pending = try currentAt(db, h, try subject(db, h));
        const next = try occurrence.rearm(pending, binding);
        try db.replaceRecord(Occurrence, "occurrence", next.id, h.task, next);
    }

    fn requireBoundReply(db: *Store, request: Digest, reply: Digest) !void {
        const bytes = try db.acquiredObject(db.allocator, reply, null);
        defer db.allocator.free(bytes);
        var decoded = try @import("horos_data").invocation.decode(
            @import("horos_data").invocation.Result,
            db.allocator,
            bytes,
        );
        defer decoded.deinit();
        if (!contracts.eql(decoded.value.request_identity, request)) return error.ReplyConflict;
    }

    fn requireQuestion(db: *Store, p: Occurrence, id: Digest, pending_digest: Digest) !void {
        var saved = try read(db, "question", id, p.task);
        defer saved.deinit();
        if (!contracts.eql(saved.value.occurrence, p.id) or
            !contracts.eql(saved.value.pending_digest, pending_digest) or
            saved.value.answer != null) return error.QuestionMismatch;
    }

    fn requireRawCapture(
        db: *Store,
        task: state.TaskId,
        id: Digest,
        attempt: Digest,
    ) !contracts.Decoded(state.Capture) {
        var saved = try read(db, "capture", attempt, task);
        errdefer saved.deinit();
        const c = saved.value;
        if (c.disposition != .complete or c.projection != null or c.response == null or
            !contracts.eql(c.occurrence, id)) return error.UnsettledOccurrence;
        return saved;
    }

    fn requireAttempt(db: *Store, p: Occurrence, attempt_id: Digest) !state.Attempt {
        var saved = try read(db, "attempt", attempt_id, p.task);
        defer saved.deinit();
        if (!contracts.eql(saved.value.occurrence, p.id) or
            !contracts.eql(saved.value.request, p.request_object)) return error.StaleOccurrence;
        return saved.value;
    }

    pub fn disposition(p: Occurrence, attempt: Digest, reply: Digest) !Occurrence {
        if (p.state != .refused or p.residual == null or
            !contracts.eql(p.state.refused.id, attempt)) return error.UnsettledOccurrence;
        var next = p;
        next.state = .{ .settled_reply = .{ .attempt = attempt, .reply = reply } };
        return next;
    }

    fn read(
        db: *Store,
        comptime kind: []const u8,
        id: Digest,
        task: state.TaskId,
    ) !contracts.Decoded(Record(kind)) {
        const bytes = try db.recordBytes(db.allocator, kind, id, task) orelse
            return error.CorruptState;
        defer db.allocator.free(bytes);
        return contracts.decodeOwned(Record(kind), db.allocator, bytes);
    }

    pub fn recovered(db: *Store, comptime T: type, result: state.Reconciliation) !void {
        comptime @import("tasks/reconciliation.zig").requireVerified(T);
        if (result.outcome == .unresolved) return;
        var current = try read(db, "occurrence", result.occurrence, result.task);
        defer current.deinit();
        const p = current.value;
        _ = try requireCurrent(db, p);
        const binding = p.binding(result.task);
        if (p.state != .unknown) return error.UnsettledOccurrence;
        const next = switch (result.outcome) {
            .capture_admitted => try occurrence.recoveredCapture(p, binding, result.attempt),
            .not_sent => try occurrence.recoveredNotSent(p, binding, result.attempt),
            .reply_settled => |reply| blk: {
                try requireBoundReply(db, p.request, reply.digest);
                break :blk try occurrence.acquired(p, binding, result.attempt, reply.digest);
            },
            .pending, .unresolved => return error.UnsettledOccurrence,
        };
        try db.replaceRecord(Occurrence, "occurrence", p.id, result.task, next);
    }

    pub fn recoveredCapture(
        db: *Store,
        comptime T: type,
        attempt: Digest,
        task: state.TaskId,
        capture: state.Capture,
    ) !void {
        comptime @import("tasks/reconciliation.zig").requireVerified(T);
        var saved = try read(db, "capture", attempt, task);
        defer saved.deinit();
        if (capture.disposition != .complete or capture.projection != null or
            capture.response == null or capture.reconciliation == null or
            !contracts.eql(saved.value.occurrence, capture.occurrence))
            return error.UnsettledOccurrence;
        try db.replaceRecord(state.Capture, "capture", attempt, task, capture);
    }

    pub fn admitCapture(
        db: *Store,
        comptime T: type,
        b: occurrence.Binding,
        attempt: Digest,
        projected: state.Capture,
    ) !Occurrence {
        if (comptime !Store.ownedBy(T, .{
            @import("tasks/worker_execution.zig"),
            @import("tasks/workspace_builds.zig"),
        })) @compileError("capture projection belongs to interpretation");
        try db.writing();
        errdefer db.rollback();
        const p = (try db.loadCurrent(b)).occurrence;
        if (p.state != .captured or !contracts.eql(p.state.captured.id, attempt))
            return error.UnsettledOccurrence;
        var saved = try requireRawCapture(db, b.task, b.id, attempt);
        defer saved.deinit();
        var expected = saved.value;
        expected.projection = projected.projection orelse return error.UnsettledOccurrence;
        if (!contracts.eql(projected, expected)) return error.UnsettledOccurrence;
        const reply = expected.projection.?.reply.digest;
        try requireBoundReply(db, p.request, reply);
        const next = try occurrence.acquired(p, b, attempt, reply);
        try db.replaceRecord(state.Capture, "capture", attempt, b.task, projected);
        try db.replaceRecord(Occurrence, "occurrence", b.id, b.task, next);
        return next;
    }

    pub fn refused(db: *Store, comptime T: type, b: occurrence.Binding, attempt: Digest) !void {
        if (comptime !@import("tasks/worker_execution.zig").publishes(T))
            @compileError("capture refusal belongs to interpretation");
        const p = (try db.loadCurrent(b)).occurrence;
        var capture = try requireRawCapture(db, b.task, b.id, attempt);
        defer capture.deinit();
        const next = try occurrence.refused(p, b, attempt);
        try db.replaceRecord(Occurrence, "occurrence", b.id, b.task, next);
    }

    pub fn answer(
        db: *Store,
        comptime T: type,
        task: state.TaskId,
        answer_event: @import("workspace_state.zig").ResidualDisposition,
        expected: Digest,
    ) !void {
        try db.writing();
        errdefer db.rollback();
        if (comptime !@import("tasks/controller_residuals.zig").publishes(T))
            @compileError("residual disposition required");
        const id = answer_event.occurrence;
        var pending = try read(db, "occurrence", id, task);
        defer pending.deinit();
        _ = try requireCurrent(db, pending.value);
        const attempt = answer_event.attempt;
        var saved = try requireRawCapture(db, task, id, attempt);
        defer saved.deinit();
        var capture = saved.value;
        if (pending.value.residual == null or pending.value.state != .refused or
            !contracts.eql(pending.value.state.refused.id, attempt))
            return error.UnsettledOccurrence;
        const bytes = try invocation.encodeOwned(invocation.Result, db.allocator, .{
            .request_identity = pending.value.request,
            .value = answer_event.value.bytes,
        });
        defer db.allocator.free(bytes);
        const reply = try db.putObject(bytes);
        if (!contracts.eql(reply.digest, expected)) return error.ReplyConflict;
        capture.disposition = .operator_disposed;
        try db.replaceRecord(state.Capture, "capture", attempt, task, capture);
        const next = try disposition(pending.value, attempt, reply.digest);
        try db.replaceRecord(Occurrence, "occurrence", id, task, next);
    }
};

pub const Store = struct {
    send_gate: @import("registry.zig").SendGate = .{},
    held_sends: HeldSends = .{},

    allocator: std.mem.Allocator,
    database: *sqlite.Database,
    head: Head,
    dispatching: ?struct { id: Digest, sealed_at: *u64 } = null,
    transaction: bool = false,
    read_only: bool = false,
    batch: ?Sha256 = null,
    observe_transition: if (@import("builtin").is_test)
        ?*const fn (*Store, []const u8) anyerror!void
    else
        void = if (@import("builtin").is_test) null else {},
    fenced: bool = false,
    /// Independent of append generations: unrelated owner commits preserve
    /// validation facts, while a loss of custody invalidates all of them.
    integrity_epoch: u64 = 1,
    validation_epoch: u64 = 1,
    transition_epoch: u64 = 2,
    data_version: u64 = 0,
    sealed_generation: ?u64 = null,
    projecting: bool = false,
    projection_failures: u8 = 0,
    root_stages: request_stage.Roots = .{},
    request_holds: @import("certification.zig").RequestHolds = .{},
    job_totals: ?@import("certification.zig").JobTotals = null,
    prior_job_totals: ?@import("certification.zig").JobTotals = null,
    object_cache: ObjectCache = .{},
    auditing_objects: bool = false,
    context_cache: @import("adaptive_context.zig").Cache = .{},
    projection_cache: @import("adaptive_responses.zig").ProjectionCache = .{},
    retention_epoch: ?u64 = null,
    retention_image: ?Digest = null,

    /// The namespace owner has already authenticated the directory, acquired
    /// its OS lock and decided whether this is a new or existing database.
    pub fn init(
        a: std.mem.Allocator,
        database: *sqlite.Database,
        create: bool,
        namespace: Digest,
    ) !Store {
        try database.exec(
            "PRAGMA foreign_keys=ON; PRAGMA trusted_schema=OFF; PRAGMA sy" ++
                "nchronous=FULL;",
        );
        try database.exec("PRAGMA page_size=4096;");
        if (create) try createDatabase(database, namespace);
        var self = try initReadOnly(a, database, namespace);
        errdefer self.deinit();
        try self.installDispatchCustody();
        try database.exec(
            "CREATE TEMP TABLE IF NOT EXISTS rejected_attempts(" ++
                "task BLOB NOT NULL,id BLOB NOT NULL,PRIMARY KEY(task,id)) WITHOUT ROWID",
        );
        if (create) {
            self.root_stages.known = true;
        } else try self.root_stages.load(&self);
        return self;
    }

    pub fn initReadOnly(
        a: std.mem.Allocator,
        database: *sqlite.Database,
        namespace: Digest,
    ) !Store {
        var query = try database.prepare(
            "SELECT format,namespace,generation,parent,head FROM meta WHERE singleton=1",
            &.{},
        );
        defer query.deinit();
        if (try query.step() != .row) return error.CorruptState;
        if (try query.integer(0) != format) return error.UnsupportedStateFormat;
        if (!std.mem.eql(u8, try query.bytes(1), &namespace)) return error.CorruptState;
        const generation = try query.integer(2);
        if (generation < 0) return error.CorruptState;
        const parent = try query.bytes(3);
        const head = try query.bytes(4);
        if (parent.len != 32 or head.len != 32) return error.CorruptState;
        var store: Store = .{ .allocator = a, .database = database, .head = .{
            .generation = @intCast(generation),
            .parent = parent[0..32].*,
            .digest = head[0..32].*,
        } };
        store.data_version = try store.scalar("PRAGMA data_version");
        return store;
    }

    fn installDispatchCustody(self: *Store) !void {
        try self.database.exec(
            "CREATE TABLE IF NOT EXISTS unsealed_dispatches(" ++
                "attempt BLOB PRIMARY KEY CHECK(length(attempt)=32)) WITHOUT ROWID",
        );
    }

    pub fn hasReturnedReceipts(self: *Store) !bool {
        return try self.scalar(
            "SELECT EXISTS(SELECT 1 FROM sqlite_schema " ++
                "WHERE type='table' AND name='returned_receipts')",
        ) != 0;
    }

    pub fn installReturnedReceipts(self: *Store) !void {
        try self.writing();
        try self.database.exec(
            \\CREATE TABLE IF NOT EXISTS returned_receipts(
            \\ id TEXT PRIMARY KEY, request BLOB NOT NULL CHECK(length(request)=32),
            \\ receipt BLOB NOT NULL REFERENCES objects(digest),
            \\ task BLOB NOT NULL CHECK(length(task)=16),
            \\ observation BLOB NOT NULL REFERENCES objects(digest)
            \\) WITHOUT ROWID;
            \\CREATE TRIGGER IF NOT EXISTS returned_observation_immutable BEFORE UPDATE ON objects
            \\ WHEN EXISTS(SELECT 1 FROM returned_receipts WHERE observation=OLD.digest)
            \\ BEGIN SELECT RAISE(ABORT,'retained observation is immutable'); END;
        );
    }

    pub fn adoptHeldSends(self: *Store, attempts: []const Digest) !void {
        std.debug.assert(!self.database.inTransaction());
        if (attempts.len == 0) return;
        try self.database.exec("BEGIN IMMEDIATE;");
        errdefer self.database.exec("ROLLBACK;") catch self.fence();
        for (attempts) |attempt| try self.database.run(
            "INSERT OR IGNORE INTO unsealed_dispatches(attempt) VALUES(?)",
            &.{.{ .blob = &attempt }},
        );
        try self.database.exec("COMMIT;");
    }

    pub fn consumeUnsealedDispatch(self: *Store, attempt: Digest) !void {
        try self.writing();
        try self.database.run("DELETE FROM unsealed_dispatches WHERE attempt=?", &.{.{
            .blob = &attempt,
        }});
        if (try self.database.changes() != 1) return error.CorruptState;
    }

    pub fn recordNotSent(
        self: *Store,
        task: state.TaskId,
        occurrence_id: Digest,
        attempt: Digest,
        prepared: state.Reference,
    ) !void {
        try self.createRecord(state.Capture, "capture", attempt, task, .{
            .task = task,
            .occurrence = occurrence_id,
            .attempt = attempt,
            .request = prepared,
            .response = null,
            .disposition = .definitely_not_sent,
        });
    }

    pub fn dispatchWasUnsealed(self: *Store, attempt: Digest) !bool {
        var row = try self.database.prepare(
            "SELECT 1 FROM unsealed_dispatches WHERE attempt=?",
            &.{.{ .blob = &attempt }},
        );
        defer row.deinit();
        return try row.step() == .row;
    }

    fn createDatabase(database: *sqlite.Database, namespace: Digest) !void {
        try database.exec("BEGIN IMMEDIATE;");
        errdefer database.exec("ROLLBACK;") catch |err| {
            std.log.err("database creation rollback failed: {s}", .{@errorName(err)});
        };
        try database.exec(std.fmt.comptimePrint(
            "CREATE TABLE meta(singleton INTEGER PRIMARY KEY CHECK(single" ++
                "ton=1), format INTEGER NOT NULL CHECK(format={d}), namespace" ++
                " BLOB NOT NULL, generation INTEGER NOT NULL, parent BLOB NOT" ++
                " NULL, head BLOB NOT NULL);",
            .{
                format,
            },
        ) ++
            \\CREATE TABLE objects(digest BLOB PRIMARY KEY CHECK(length(digest)=32), body BLOB NOT NULL);
            \\CREATE TABLE dependencies(parent BLOB NOT NULL REFERENCES objects(digest), parent_bytes INTEGER NOT NULL CHECK(parent_bytes>=0), child BLOB NOT NULL REFERENCES objects(digest), child_bytes INTEGER NOT NULL CHECK(child_bytes>=0), PRIMARY KEY(parent,child)) WITHOUT ROWID;
            \\CREATE INDEX dependency_children ON dependencies(child,parent);
            \\CREATE TRIGGER dependency_lengths BEFORE INSERT ON dependencies BEGIN
            \\  SELECT CASE WHEN NOT EXISTS(SELECT 1 FROM objects WHERE digest=NEW.parent AND length(body)=NEW.parent_bytes) OR NOT EXISTS(SELECT 1 FROM objects WHERE digest=NEW.child AND length(body)=NEW.child_bytes) THEN RAISE(ABORT,'invalid dependency length') END;
            \\END;
            \\CREATE TRIGGER retained_object_immutable BEFORE UPDATE ON objects WHEN EXISTS(SELECT 1 FROM dependencies WHERE parent=OLD.digest OR child=OLD.digest) OR EXISTS(SELECT 1 FROM tasks WHERE body=OLD.digest) OR EXISTS(SELECT 1 FROM records WHERE body=OLD.digest) OR EXISTS(SELECT 1 FROM events WHERE body=OLD.digest) OR EXISTS(SELECT 1 FROM operations WHERE receipt=OLD.digest) BEGIN SELECT RAISE(ABORT,'retained object is immutable'); END;
            \\CREATE TABLE tasks(id BLOB PRIMARY KEY CHECK(length(id)=16), revision INTEGER NOT NULL, terminal INTEGER NOT NULL CHECK(terminal IN(0,1)), body BLOB NOT NULL REFERENCES objects(digest)) WITHOUT ROWID;
            \\CREATE TABLE operations(id TEXT PRIMARY KEY, request BLOB NOT NULL CHECK(length(request)=32), receipt BLOB NOT NULL REFERENCES objects(digest), task BLOB NOT NULL CHECK(length(task)=16)) WITHOUT ROWID;
            \\CREATE INDEX operation_tasks ON operations(task,id);
            \\CREATE TABLE records(kind TEXT NOT NULL, id BLOB NOT NULL, task BLOB NOT NULL REFERENCES tasks(id), body BLOB NOT NULL REFERENCES objects(digest), PRIMARY KEY(kind,id)) WITHOUT ROWID;
            \\CREATE TABLE events(task BLOB NOT NULL REFERENCES tasks(id), seq INTEGER NOT NULL, revision INTEGER NOT NULL, body BLOB NOT NULL REFERENCES objects(digest), PRIMARY KEY(task,seq)) WITHOUT ROWID;
            \\CREATE TABLE placement_decisions(transfer BLOB PRIMARY KEY CHECK(length(transfer)=32), body BLOB NOT NULL) WITHOUT ROWID;
            \\CREATE TABLE local_admissions(task BLOB PRIMARY KEY REFERENCES tasks(id) ON DELETE CASCADE) WITHOUT ROWID;
            \\CREATE TABLE certification(kind INTEGER NOT NULL, id BLOB NOT NULL, body BLOB NOT NULL, PRIMARY KEY(kind,id)) WITHOUT ROWID;
        );
        try database.run("INSERT INTO meta VALUES(1,?, ?,0,?,?)", &.{ .{
            .integer = format,
        }, .{
            .blob = &namespace,
        }, .{
            .blob = &@as(Digest, @splat(0)),
        }, .{
            .blob = &namespace,
        } });
        try database.exec("COMMIT;");
    }

    /// Supported replacement/corruption hooks must call this before mutation.
    /// Invalidating custody never grants validation authority for the new epoch.
    pub fn invalidateIntegrity(self: *Store) void {
        self.send_gate.hold();
        self.sealed_generation = null;
        self.invalidateArchiveIndex();
    }

    pub fn invalidateArchiveIndex(self: *Store) void {
        self.invalidateTransition();
        self.root_stages.known = false;
        self.job_totals = null;
        self.prior_job_totals = null;
        self.validation_epoch = self.nextValidationEpoch();
        self.context_cache.deinit(self.allocator);
        self.projection_cache.deinit(self.allocator);
        self.retention_epoch = null;
        self.retention_image = null;
        self.integrity_epoch = std.math.add(u64, self.integrity_epoch, 1) catch {
            self.fenceConnection();
            return;
        };
    }
    pub fn closeSends(self: *Store) void {
        const held = &self.held_sends;
        const count = self.send_gate.close(held.attempts[held.count..]);
        held.count += count;
    }
    pub fn fence(self: *Store) void {
        self.closeSends();
        if (!self.fenced) self.invalidateIntegrity();
        self.fenceConnection();
        self.held_sends.witness(self.database.device());
    }
    fn fenceConnection(self: *Store) void {
        self.closeSends();
        self.database.fence();
        self.fenced = true;
    }
    fn invalidateTransition(self: *Store) void {
        self.object_cache.clear();
        self.transition_epoch = self.nextValidationEpoch();
    }

    fn nextValidationEpoch(self: *Store) u64 {
        return std.math.add(u64, @max(self.transition_epoch, self.validation_epoch), 1) catch {
            self.fenceConnection();
            return 0;
        };
    }

    pub fn validationStamp(self: *const Store) u64 {
        if ((self.transaction and !self.read_only) or self.batch != null)
            return self.transition_epoch;
        return self.validation_epoch;
    }

    pub fn contentStamp(self: *const Store) u64 {
        return self.validation_epoch;
    }

    pub fn acceptsValidation(self: *const Store, stamp: ?u64) bool {
        return !self.fenced and (stamp == self.validation_epoch or stamp == self.transition_epoch);
    }

    pub fn rememberValidation(
        self: *Store,
        a: std.mem.Allocator,
        map: anytype,
        key: anytype,
    ) !void {
        if (map.get(key) == self.validation_epoch) return;
        try map.put(a, key, self.validationStamp());
    }
    fn corrupt(self: *Store) error{CorruptState} {
        self.fence();
        return error.CorruptState;
    }
    pub fn checkIntegrity(self: *Store) !void {
        if (self.fenced) return error.StorageUnavailable;
        errdefer self.fence();
        if (try self.scalar("PRAGMA data_version") != self.data_version) return error.CorruptState;
    }
    /// Namespace calls this only after verifying or durably publishing its seal.
    /// SQL commit alone cannot make a new head available for validation reuse.
    pub fn confirmSealed(self: *Store, head: Head) !void {
        try self.checkIntegrity();
        if (self.transaction or self.batch != null or !contracts.eql(head, self.head))
            return error.InvalidState;
        self.sealed_generation = head.generation;
        if (self.dispatching) |dispatch| self.held_sends.release(dispatch.id);
        self.send_gate.seal(head.generation);
    }
    /// Publication custody only; callers must separately validate the complete
    /// dependency closure before retaining any semantic validation facts.
    pub fn publicationEpoch(self: *Store) !u64 {
        try self.checkIntegrity();
        if (self.transaction or
            self.sealed_generation != self.head.generation)
            return error.InvalidState;
        return self.integrity_epoch;
    }
    /// Reconstruct dependency closure under one database snapshot. Reopening,
    /// import and explicit audit never trust serialized retention metadata.
    pub fn auditRetention(
        self: *Store,
        handlers: @import("registry.zig").Registry,
        image: Digest,
    ) !@import("retention.zig").Statistics {
        const opened = !self.transaction;
        if (opened) try self.beginReadOnly();
        defer if (opened) self.rollback();
        const statistics = @import("retention.zig").verify(self, handlers) catch |err| {
            const failure = @import("kosmos").Scope.code(err);
            if (failure != error.OutOfMemory and failure != error.Capacity) self.fence();
            return err;
        };
        if (opened and self.sealed_generation == self.head.generation) {
            self.retention_epoch = self.integrity_epoch;
            self.retention_image = image;
        }
        return statistics;
    }

    pub fn deinit(self: *Store) void {
        self.request_holds.deinit(self.allocator);
        self.root_stages.ids.deinit(self.allocator);
        self.object_cache.clear();
        self.context_cache.deinit(self.allocator);
        self.projection_cache.deinit(self.allocator);
    }

    /// Run a pure projection under one read snapshot, releasing it before the
    /// caller can publish or dispatch environmental work. Import may borrow its
    /// existing transaction, but projection code still cannot write through the
    /// Store. A sealed view reconstructs missing cold retention facts through
    /// the registered codecs before projection. Transaction-scoped import/audit
    /// views still validate fully and cannot create reusable semantic facts.
    /// Results belong to the caller's arena; the view cannot escape this call.
    pub fn project(
        self: *Store,
        comptime Result: type,
        a: std.mem.Allocator,
        handlers: @import("registry.zig").Registry,
        binding: @import("registry.zig").ProjectionBinding,
        operation: anytype,
    ) anyerror!Result {
        if (!self.transaction and self.sealed_generation == self.head.generation and
            (self.retention_epoch != self.integrity_epoch or self.retention_image == null or
                !std.meta.eql(self.retention_image.?, binding.application)))
            _ = try self.auditRetention(handlers, binding.application);
        var scope = try ProjectionScope.open(self, binding);
        const ctx = binding.context(a, .{
            .source = &scope,
            .read_object = ProjectionScope.read,
            .native_scope = &scope,
        });
        const result = @import("kosmos").Scope.unrecorded(@TypeOf(operation).run, .{
            operation, ctx,
        });
        // Check and release even when the pure adapter failed. A malformed
        // proposed descendant does not invalidate intact committed ancestors.
        try scope.finish();
        return result;
    }

    pub const ArchiveProjection = struct {
        manifest: *const state.Archive,
        binding: @import("registry.zig").ProjectionBinding,
        objects: @import("registry.zig").ReadView,

        pub fn project(
            scope: *const ArchiveProjection,
            a: std.mem.Allocator,
            operation: anytype,
        ) ![]u8 {
            if (scope.binding.consumer_cut != null or scope.objects.native_scope != null)
                return error.InvalidState;
            var objects = scope.objects;
            objects.archive_scope = scope;
            return @import("kosmos").Scope.unrecorded(@TypeOf(operation).run, .{
                operation, scope.binding.context(a, objects),
            });
        }

        fn recordBytes(
            scope: *const ArchiveProjection,
            a: std.mem.Allocator,
            comptime kind: state.RecordKind,
            id: Digest,
        ) !?[]u8 {
            const ref = @import("archive.zig").record(scope.manifest.*, kind, id) orelse
                return null;
            return try scope.objects.object(a, ref, std.math.maxInt(usize));
        }

        pub fn workspaceView(
            scope: *const ArchiveProjection,
            a: std.mem.Allocator,
            reference: contracts.workspace.Ref,
        ) !?contracts.Decoded(@import("workspace_state.zig").View) {
            var view = try readBoundView(scope, a, reference) orelse return null;
            errdefer view.deinit();
            if (scope.binding.workspace_cut) |cut|
                try scope.requirePublished(a, view.value.artifact, cut);
            return view;
        }

        fn requirePublished(
            scope: *const ArchiveProjection,
            a: std.mem.Allocator,
            view: state.Reference,
            cut: u64,
        ) !void {
            const events = scope.manifest.events.items;
            if (cut > events.len) return error.InvalidArchive;
            var count: usize = @intCast(cut);
            while (count > 0) {
                const event = events[count - 1];
                if (event.seq != count) return error.InvalidArchive;
                const bytes = try scope.objects.object(a, event.body, std.math.maxInt(usize));
                defer a.free(bytes);
                if (try viewPublication(scope, a, bytes, scope.binding.task, count, view)) return;
                count -= 1;
            }
            return error.ProjectionUnavailable;
        }

        fn object(
            scope: *const ArchiveProjection,
            a: std.mem.Allocator,
            ref: state.Reference,
            limit: ?usize,
        ) ![]u8 {
            return scope.objects.object(a, ref, limit orelse std.math.maxInt(usize));
        }

        fn acquiredObject(
            scope: *const ArchiveProjection,
            a: std.mem.Allocator,
            id: Digest,
            limit: ?usize,
        ) ![]u8 {
            for (scope.manifest.objects.items) |ref| {
                if (contracts.eql(ref.digest, id)) return scope.object(a, ref, limit);
            }
            return error.InvalidArchive;
        }

        pub fn requireConsumer(
            scope: *const ArchiveProjection,
            a: std.mem.Allocator,
            saved: @import("workspace_state.zig").ReplyObservation,
        ) !void {
            try requireBoundConsumer(scope, a, saved);
        }
    };

    pub fn readWorkspaceView(
        source: ?*anyopaque,
        a: std.mem.Allocator,
        reference: contracts.workspace.Ref,
    ) !?contracts.Decoded(@import("workspace_state.zig").View) {
        const scope = try projectionScope(source) orelse return null;
        var view = (readBoundView(scope, a, reference) catch |err|
            return scope.failed(err)) orelse return null;
        errdefer view.deinit();
        const at = if (scope.binding.consumer_cut) |cut|
            cut.event_watermark
        else
            scope.binding.workspace_cut;
        if (at) |watermark|
            scope.store.requireViewAt(
                a,
                scope.binding.task,
                view.value.artifact,
                watermark,
            ) catch |err| return scope.failed(err);
        return view;
    }

    fn readBoundView(
        scope: anytype,
        a: std.mem.Allocator,
        reference: contracts.workspace.Ref,
    ) !?contracts.Decoded(@import("workspace_state.zig").View) {
        const w = @import("workspace_state.zig");
        const id = try @import("workspace_projection.zig").identity(reference, .view);
        const key = try w.custodyId(a, scope.binding.task, id);
        const bytes = (try scope.recordBytes(a, .workspace_view, key)) orelse
            return error.ProjectionUnavailable;
        defer a.free(bytes);
        var view = try contracts.decodeOwned(w.View, a, bytes);
        errdefer view.deinit();
        const actual = try contracts.encodeOwned(w.ViewArtifact, a, view.value.description);
        defer a.free(actual);
        if (!std.meta.eql(view.value.id, key) or
            !std.meta.eql(view.value.task, scope.binding.task) or
            !std.meta.eql(view.value.artifact.digest, id) or
            !std.meta.eql(digest(actual), id) or actual.len != view.value.artifact.bytes)
            return error.InvalidProjection;
        return view;
    }

    fn requireViewAt(
        self: *Store,
        a: std.mem.Allocator,
        task: state.TaskId,
        view: state.Reference,
        at: u64,
    ) !void {
        var query = try self.database.prepare(
            "SELECT e.seq,o.body FROM events e JOIN objects o ON o.digest=e.body " ++
                "WHERE e.task=? AND e.seq<=? ORDER BY e.seq DESC",
            &.{ .{ .blob = &task }, .{
                .integer = std.math.cast(i64, at) orelse return error.InvalidState,
            } },
        );
        defer query.deinit();
        while (try query.step() == .row) {
            const sequence = std.math.cast(u64, try query.integer(0)) orelse
                return error.CorruptState;
            if (try viewPublication(self, a, try query.bytes(1), task, sequence, view)) return;
        }
        return error.ProjectionUnavailable;
    }

    fn viewPublication(
        source: anytype,
        a: std.mem.Allocator,
        encoded: []const u8,
        task: state.TaskId,
        sequence: u64,
        view: state.Reference,
    ) !bool {
        const w = @import("workspace_state.zig");
        var event = try contracts.decodeOwned(state.Event, a, encoded);
        defer event.deinit();
        if (!std.meta.eql(event.value.task, task) or
            event.value.seq != sequence) return error.CorruptState;
        if (event.value.kind != .workspace) return false;
        const command_ref = event.value.workspace_command orelse return error.CorruptState;
        const bytes = try source.object(a, command_ref, null);
        defer a.free(bytes);
        var command = try contracts.decodeOwned(w.PublicationCommand, a, bytes);
        defer command.deinit();
        return publishesView(source, a, event.value, command.value, view);
    }

    fn publishesView(
        self: anytype,
        a: std.mem.Allocator,
        event: state.Event,
        command: @import("workspace_state.zig").PublicationCommand,
        view: state.Reference,
    ) !bool {
        const w = @import("workspace_state.zig");
        const wp = @import("workspace_projection.zig");
        if (command == .context and command.context.command == .select) {
            var data = try @import("json.zig").parse(a, event.data.bytes, .{});
            defer data.deinit();
            const id = try @import("json.zig").text(
                @import("json.zig").get(data.value, "workspace_id") orelse
                    return error.CorruptState,
            );
            return std.meta.eql(view.digest, try wp.identity(.{
                .kind = .view,
                .id = .{ .bytes = id },
            }, .view));
        }
        if (command != .delegate) return false;
        for (event.workspace_publications.items) |publication| {
            var observed = try publicationObservation(self, a, event.task, publication, event.seq);
            defer observed.deinit();
            const ref = observed.value.work.delegation orelse continue;
            const bytes = try self.object(a, ref, null);
            defer a.free(bytes);
            var delegation = try contracts.decodeOwned(w.Delegation, a, bytes);
            defer delegation.deinit();
            if (!std.meta.eql(delegation.value.task, event.task) or
                !std.meta.eql(delegation.value.instrument, observed.value.work.id))
                return error.CorruptState;
            if (std.meta.eql(delegation.value.context, @as(?state.Reference, view))) return true;
        }
        return false;
    }

    fn projectionScope(source: ?*anyopaque) !?*ProjectionScope {
        const pointer = source orelse return null;
        const scope: *ProjectionScope = @ptrCast(@alignCast(pointer));
        if (!scope.store.projecting or scope.store.fenced or
            scope.epoch != scope.store.integrity_epoch) return error.InvalidState;
        return scope;
    }

    pub fn requireWorkspaceConsumer(
        source: ?*anyopaque,
        a: std.mem.Allocator,
        saved: @import("workspace_state.zig").ReplyObservation,
    ) !void {
        const scope = try projectionScope(source) orelse return error.ProjectionUnavailable;
        requireBoundConsumer(scope, a, saved) catch |err| return scope.failed(err);
        requireConsumerCut(scope, a, saved) catch |err| return scope.failed(err);
    }

    fn requireConsumerCut(
        scope: *ProjectionScope,
        a: std.mem.Allocator,
        saved: @import("workspace_state.zig").ReplyObservation,
    ) !void {
        const observed = saved.evidence.read.consumer;
        const cut = scope.binding.consumer_cut orelse return;
        var parent = try scope.store.decodedTask(a, saved.task);
        defer parent.deinit();
        if (cut.event_watermark > parent.value.event_high) return error.StaleConsumer;
        parent.value.controller = cut.controller;
        parent.value.controller_epoch = cut.controller_epoch;
        parent.value.next_message = cut.next_message;
        parent.value.event_high = cut.event_watermark;
        try scope.store.requireConsumerAt(a, parent.value, observed, .preparation);
    }

    fn requireBoundConsumer(
        scope: anytype,
        a: std.mem.Allocator,
        saved: @import("workspace_state.zig").ReplyObservation,
    ) !void {
        const w = @import("workspace_state.zig");
        if (!std.meta.eql(saved.task, scope.binding.task) or saved.evidence != .read or
            saved.evidence.read != .consumer) return error.InvalidConsumer;
        const recorded = (try scope.recordBytes(a, .workspace_reply, saved.id)) orelse
            return error.ProjectionUnavailable;
        defer a.free(recorded);
        if (scope.binding.workspace_cut) |cut| {
            var actual = try contracts.decodeOwned(w.ReplyObservation, a, recorded);
            defer actual.deinit();
            if (actual.value.evidence == .read and actual.value.evidence.read == .consumer and
                actual.value.evidence.read.consumer.controller.event_watermark >= cut)
                return error.ProjectionUnavailable;
        }
        const expected = try contracts.encodeOwned(w.ReplyObservation, a, saved);
        defer a.free(expected);
        if (!std.mem.eql(u8, recorded, expected)) return error.InvalidConsumer;
        const observed = saved.evidence.read.consumer;
        if (!std.meta.eql(observed.task, scope.binding.task) or
            !std.mem.eql(u8, observed.tenant.bytes, scope.binding.tenant) or
            !std.meta.eql(observed.policy.digest, digest(scope.binding.profile)))
            return error.InvalidConsumer;
    }

    pub fn requireConsumerAt(
        self: *Store,
        a: std.mem.Allocator,
        parent: state.Task,
        observed: @import("workspace_state.zig").ConsumerObservation,
        phase: enum { publication, preparation },
    ) !void {
        if (observed.controller.event_watermark > parent.event_high) return error.StaleConsumer;
        try observed.requireTask(parent);
        if (observed.input_revision != try self.userInputRevision(
            a,
            parent.id,
            parent.event_high,
        )) return error.StaleConsumer;
        for (observed.selection.required_current.items) |requirement|
            try self.requireWorkAt(a, parent.id, requirement, null, parent.event_high, true);
        if (observed.selection.target == .model) {
            const target = observed.selection.target.model;
            try self.requireWorkAt(
                a,
                parent.id,
                target.expected,
                target,
                parent.event_high,
                phase == .publication,
            );
        }
    }

    pub fn userInputRevision(self: *Store, a: std.mem.Allocator, task: state.TaskId, at: u64) !u64 {
        var query = try self.database.prepare(
            "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body " ++
                "WHERE e.task=? AND e.seq<=? ORDER BY e.seq DESC",
            &.{ .{ .blob = &task }, .{
                .integer = std.math.cast(i64, at) orelse return error.InvalidState,
            } },
        );
        defer query.deinit();
        while (try query.step() == .row) {
            var event = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
            defer event.deinit();
            if (event.value.kind == .message_queued or event.value.kind == .input_accepted)
                return event.value.seq;
        }
        return 0;
    }

    fn requireWorkAt(
        self: *Store,
        a: std.mem.Allocator,
        task: state.TaskId,
        expected: contracts.workspace.Expected,
        target: ?@FieldType(contracts.workspace.ConsumerTarget, "model"),
        at: u64,
        revisions: bool,
    ) !void {
        const wp = @import("workspace_projection.zig");
        const id = try wp.identity(expected.work, .work);
        var observed = try self.workObservationAt(a, task, id, at);
        defer observed.deinit();
        const work = observed.value.work;
        if (revisions and (work.execution_revision != expected.execution_revision or
            work.control_revision != expected.control_revision)) return error.StaleConsumer;
        if (target) |selected| try self.requireObservedPort(a, observed.value, selected);
    }

    fn workObservationAt(
        self: *Store,
        a: std.mem.Allocator,
        task: state.TaskId,
        work: state.Digest,
        at: u64,
    ) !contracts.Decoded(@import("workspace_state.zig").WorkObservation) {
        var query = try self.database.prepare(
            "SELECT e.seq,o.body FROM events e JOIN objects o ON o.digest=e.body " ++
                "WHERE e.task=? AND e.seq<=? ORDER BY e.seq DESC",
            &.{ .{ .blob = &task }, .{
                .integer = std.math.cast(i64, at) orelse return error.InvalidState,
            } },
        );
        defer query.deinit();
        while (try query.step() == .row) {
            var event = try contracts.decodeOwned(state.Event, a, try query.bytes(1));
            defer event.deinit();
            const sequence = std.math.cast(u64, try query.integer(0)) orelse
                return error.CorruptState;
            if (!std.meta.eql(event.value.task, task) or
                event.value.seq != sequence) return error.CorruptState;
            for (event.value.workspace_publications.items) |publication| {
                if (!std.meta.eql(publication.work, work)) continue;
                return publicationObservation(self, a, task, publication, event.value.seq);
            }
        }
        return error.ProjectionUnavailable;
    }

    fn publicationObservation(
        self: anytype,
        a: std.mem.Allocator,
        task: state.TaskId,
        publication: state.WorkPublication,
        event: u64,
    ) !contracts.Decoded(@import("workspace_state.zig").WorkObservation) {
        const w = @import("workspace_state.zig");
        const bytes = try self.acquiredObject(a, publication.observation, null);
        defer a.free(bytes);
        var observed = try contracts.decodeOwned(w.WorkObservation, a, bytes);
        errdefer observed.deinit();
        const work = observed.value.work;
        if (!std.meta.eql(work.task, task) or !std.meta.eql(work.id, publication.work) or
            work.execution_revision != publication.execution_revision or
            work.control_revision != publication.control_revision or
            work.event_watermark > event)
            return error.CorruptState;
        return observed;
    }

    fn requireObservedPort(
        self: *Store,
        a: std.mem.Allocator,
        observed: @import("workspace_state.zig").WorkObservation,
        selected: @FieldType(contracts.workspace.ConsumerTarget, "model"),
    ) !void {
        const w = @import("workspace_state.zig");
        const wp = @import("workspace_projection.zig");
        const work = observed.work;
        const reference = work.current_port orelse return error.StaleConsumer;
        const pending = observed.occurrence orelse return error.StaleConsumer;
        const bytes = try self.object(a, reference, null);
        defer a.free(bytes);
        var port = try contracts.decodeOwned(w.Port, a, bytes);
        defer port.deinit();
        if (!std.meta.eql(port.value.id, try wp.identity(selected.port, .port)) or
            !std.meta.eql(port.value.work, work.id) or
            !std.meta.eql(port.value.task, work.task) or
            port.value.generation != selected.generation or
            work.port_generation != selected.generation or
            !std.meta.eql(work.current_occurrence, @as(?state.Digest, port.value.occurrence)) or
            !std.meta.eql(pending.id, port.value.occurrence) or
            !std.meta.eql(pending.task, work.task) or
            !std.meta.eql(pending.work, @as(?state.Digest, work.id)) or
            !std.meta.eql(pending.request, port.value.request_identity) or
            !std.meta.eql(pending.request_object, port.value.request) or pending.state != .ready)
            return error.StaleConsumer;
    }

    fn projectionBit(err: anyerror) u8 {
        return switch (err) {
            error.Capacity => 1,
            error.Busy => 2,
            error.Closed => 4,
            error.Constraint => 8,
            error.AlreadyOpen => 16,
            error.RecoveryRequired => 32,
            else => 0,
        };
    }

    pub fn projectionReported(source: ?*anyopaque, err: anyerror) bool {
        const pointer = source orelse return false;
        const scope: *const ProjectionScope = @ptrCast(@alignCast(pointer));
        return scope.store.projection_failures & projectionBit(err) != 0;
    }

    pub fn projectionError(source: ?*anyopaque, err: anyerror) anyerror {
        if (projectionBit(err) != 0 and !projectionReported(source, err))
            return error.InvalidCapture;
        return err;
    }

    const ProjectionScope = struct {
        store: *Store,
        epoch: u64,
        opened: bool,
        borrowed: bool,
        binding: @import("registry.zig").ProjectionBinding,

        fn failed(scope: *ProjectionScope, err: anyerror) anyerror {
            if (err == error.ProjectionUnavailable) {
                if (scope.binding.missing_membership) |missing| missing.* = true;
            }
            scope.store.projection_failures |= projectionBit(err);
            return err;
        }

        fn open(self: *Store, binding: @import("registry.zig").ProjectionBinding) !ProjectionScope {
            if (self.projecting) return error.Busy;
            try self.checkIntegrity();
            const opened = !self.transaction and self.batch == null;
            if (opened) try self.database.exec("BEGIN;");
            errdefer if (opened) self.database.exec("ROLLBACK;") catch self.fence();
            // BEGIN alone is deferred. Reading the head establishes the actual
            // snapshot/shared lock before the external-change check.
            if (try self.scalar(
                "SELECT generation FROM meta WHERE singleton=1",
            ) != self.head.generation) return self.corrupt();
            try self.checkIntegrity();
            self.projection_failures = 0;
            self.projecting = true;
            return .{
                .store = self,
                .epoch = self.integrity_epoch,
                .opened = opened,
                .borrowed = self.transaction,
                .binding = binding,
            };
        }

        fn recordBytes(
            scope: *ProjectionScope,
            a: std.mem.Allocator,
            comptime kind: state.RecordKind,
            id: Digest,
        ) !?[]u8 {
            return scope.store.recordBytes(a, @tagName(kind), id, scope.binding.task);
        }

        fn read(
            source: *anyopaque,
            a: std.mem.Allocator,
            ref: state.Reference,
            limit: usize,
        ) ![]u8 {
            const scope: *ProjectionScope = @ptrCast(@alignCast(source));
            if (!scope.store.projecting or
                scope.store.fenced or
                scope.epoch != scope.store.integrity_epoch)
                return error.InvalidState;
            if (ref.bytes > limit) return error.Capacity;
            const bytes = scope.store.object(a, ref, limit) catch |err| return scope.failed(err);
            scope.store.context_cache.object_reads +|= 1;
            scope.store.context_cache.object_bytes +|= bytes.len;
            return bytes;
        }

        fn matches(
            scope: *const ProjectionScope,
            ctx: @import("registry.zig").ProjectionContext,
        ) bool {
            const source: *const anyopaque = scope;
            return ctx.objects.source == source and ctx.objects.read_object == read and
                contracts.eql(ctx.task, scope.binding.task) and
                std.mem.eql(u8, ctx.tenant, scope.binding.tenant) and
                std.mem.eql(u8, ctx.profile, scope.binding.profile) and
                contracts.eql(ctx.application, @as(?Digest, scope.binding.application)) and
                contracts.eql(ctx.execution, scope.binding.execution) and
                contracts.eql(ctx.controller, scope.binding.controller) and
                contracts.eql(ctx.trial, scope.binding.trial);
        }

        fn retained(scope: *const ProjectionScope) bool {
            const store = scope.store;
            return scope.opened and store.sealed_generation == store.head.generation and
                store.retention_epoch == scope.epoch and store.retention_image != null and
                contracts.eql(store.retention_image.?, scope.binding.application);
        }

        fn finish(self: *ProjectionScope) !void {
            const owner = self.store;
            defer owner.projecting = false;
            if (self.opened) owner.database.exec("ROLLBACK;") catch |err| {
                owner.fence();
                return err;
            };
            try owner.checkIntegrity();
            if (self.epoch != owner.integrity_epoch) return error.InvalidState;
        }
    };

    /// Called only by ReadView and the pure context validator. The scoped view
    /// selects custody; adapters cannot populate the validation cache.
    pub fn validateContext(
        comptime P: type,
        source: ?*anyopaque,
        ctx: @import("registry.zig").ProjectionContext,
        reference: anytype,
        audience: []const u8,
        catalog: P.AdaptiveCatalog,
        reader: *@import("adaptive_history.zig").History(P).Reader,
    ) !*@import("adaptive_context.zig").Projection(P).ValidatedContext {
        var owner: ?*Store = null;
        if (source) |pointer| {
            const scope: *ProjectionScope = @ptrCast(@alignCast(pointer));
            const store = scope.store;
            if (!store.projecting or
                store.fenced or
                scope.epoch != store.integrity_epoch)
                return error.InvalidState;
            if (!scope.matches(ctx) or reader.ctx.objects.source != pointer or
                reader.ctx.objects.read_object != ProjectionScope.read) return error.InvalidContext;
            if (scope.retained()) owner = store;
        }
        return @import("adaptive_context.zig").Projection(P).validate(
            ctx,
            reference,
            audience,
            catalog,
            reader,
            owner,
        );
    }

    pub const ProjectionMemo = struct {
        cache: *@import("adaptive_responses.zig").ProjectionCache,
        allocator: std.mem.Allocator,
        stamp: u64,
        validation_epoch: u64,
        transition_epoch: u64,
        retained: bool,

        pub fn accepts(memo: ProjectionMemo, stamp: u64) bool {
            return stamp == memo.validation_epoch or stamp == memo.transition_epoch;
        }
    };

    pub fn projectionMemo(ctx: @import("registry.zig").ProjectionContext) !?ProjectionMemo {
        const scope = try projectionScope(ctx.objects.native_scope) orelse return null;
        if (scope.borrowed or !scope.matches(ctx)) return null;
        const store = scope.store;
        if (store.fenced) return null;
        return .{
            .cache = &store.projection_cache,
            .allocator = store.allocator,
            .stamp = store.validationStamp(),
            .validation_epoch = store.validation_epoch,
            .transition_epoch = store.transition_epoch,
            .retained = scope.retained(),
        };
    }

    pub fn recordHistoryRead(source: *anyopaque, bytes: usize) void {
        const scope: *ProjectionScope = @ptrCast(@alignCast(source));
        scope.store.context_cache.history_bytes +|= bytes;
    }

    /// Derive expected edges from the exact decoded codec, never from an
    /// imported edge list. A context lease requires this check for every newly
    /// admitted root and history chunk before trusting their retained closure.
    pub fn checkDependencies(
        self: *Store,
        comptime T: type,
        comptime Ref: type,
        parent: state.Reference,
        value: T,
    ) !void {
        var sink = struct {
            store: *Store,
            parent: state.Reference,
            pub fn add(this: *@This(), child: state.Reference) !void {
                var row = try this.store.database.prepare(
                    "SELECT parent_bytes,child_bytes FROM dependencies WHERE parent=? AND child=?",
                    &.{ .{ .blob = &this.parent.digest }, .{ .blob = &child.digest } },
                );
                defer row.deinit();
                if (try row.step() != .row or try row.integer(
                    0,
                ) != this.parent.bytes or try row.integer(
                    1,
                ) != child.bytes) return this.store.corrupt();
            }
            pub fn reply(_: *@This(), _: occurrence.Acquired) !void {
                @compileError("context dependencies cannot contain host occurrence replies");
            }
            pub fn observerSource(_: *@This(), _: state.Reference) !void {
                @compileError("context dependencies cannot contain host observer evidence");
            }
        }{ .store = self, .parent = parent };
        state.visitReferencesAs(T, Ref, value, &sink) catch |err| {
            if (self.projecting) self.projection_failures |= projectionBit(err);
            return err;
        };
    }

    pub fn installAttemptIndex(self: *Store) !void {
        _ = try self.publicationEpoch();
        try self.begin();
        errdefer self.rollback();
        try self.database.exec(
            "CREATE INDEX IF NOT EXISTS attempt_tasks ON records(task,id) WHERE kind='attempt';",
        );
        self.database.exec("COMMIT;") catch |err| {
            self.fence();
            return err;
        };
        self.transaction = false;
        self.restoreSendGate();
    }

    fn restoreSendGate(self: *Store) void {
        if (self.fenced or self.transaction or self.batch != null) return;
        if (self.sealed_generation) |generation| self.send_gate.seal(generation);
    }

    pub fn begin(self: *Store) !void {
        if (self.fenced) return error.StorageUnavailable;
        if (self.transaction or self.projecting) return error.Busy;
        self.send_gate.hold();
        errdefer self.restoreSendGate();
        if (self.batch != null) {
            if (!self.database.inTransaction()) {
                self.fence();
                return error.StorageUnavailable;
            }
            self.database.exec("SAVEPOINT transition;") catch |err| {
                if (!self.database.inTransaction()) self.fence();
                return err;
            };
        } else try self.database.exec("BEGIN IMMEDIATE;");
        self.prior_job_totals = self.job_totals;
        self.transaction = true;
        errdefer self.rollback();
        // Acquire the writer lock before checking. Another connection cannot
        // slip a change between this custody check and authoritative writes.
        try self.checkIntegrity();
    }
    pub fn beginReadOnly(self: *Store) !void {
        if (self.fenced) return error.StorageUnavailable;
        if (self.transaction or self.projecting) return error.Busy;
        if (self.batch != null) {
            try self.begin();
            self.read_only = true;
            return;
        }
        try self.database.exec("BEGIN;");
        self.read_only = true;
        self.transaction = true;
        errdefer self.rollback();
        try self.checkIntegrity();
    }
    pub fn rollback(self: *Store) void {
        if (!self.transaction) return;
        self.request_holds.finish(false);
        // A borrowed import snapshot must not silently disappear beneath a
        // projection. Ordinary rollback after project returns preserves custody.
        if (self.projecting) self.fence();
        if (self.batch != null and !self.fenced) {
            self.database.exec("ROLLBACK TO transition; RELEASE transition;") catch self.fence();
        } else self.database.exec("ROLLBACK;") catch self.fence();
        if (!self.read_only and !self.fenced) {
            self.invalidateTransition();
            self.job_totals = self.prior_job_totals;
            if (self.root_stages.changed_at == self.head.generation) self.root_stages.known = false;
        }
        self.transaction = false;
        self.read_only = false;
        self.restoreSendGate();
    }

    pub fn discardBatch(self: *Store) void {
        if (self.batch == null) return;
        std.debug.assert(self.fenced);
        if (self.database.inTransaction()) self.database.exec("ROLLBACK;") catch self.fence();
        self.job_totals = null;
        self.batch = null;
        self.transaction = false;
    }
    pub fn writing(self: *Store) !void {
        if (self.projecting) return error.Busy;
        if (self.fenced or self.read_only or !self.transaction) return error.InvalidState;
    }

    /// The namespace must publish this returned head to its independently
    /// checked seal before acknowledging anything or dispatching an effect.
    pub fn commit(self: *Store, transition: []const u8) !Head {
        try self.stage(transition);
        return self.flush();
    }

    pub fn stage(self: *Store, transition: []const u8) !void {
        try self.writing();
        if (self.head.generation == std.math.maxInt(i64)) return error.Capacity;
        var hash = self.batch orelse start: {
            var initial: Sha256 = .init(.{});
            initial.update("agent.native.store.batch.v1\x00");
            initial.update(&self.head.digest);
            var generation: [8]u8 = undefined;
            std.mem.writeInt(u64, &generation, self.head.generation + 1, .little);
            initial.update(&generation);
            break :start initial;
        };
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, transition.len, .little);
        hash.update(&length);
        hash.update(transition);
        if (comptime @import("builtin").is_test) {
            if (self.observe_transition) |observe| try observe(self, transition);
        }
        if (self.batch != null) try self.database.exec("RELEASE transition;");
        self.request_holds.finish(true);
        self.batch = hash;
        self.transaction = false;
        self.sealed_generation = null;
    }

    pub fn flush(self: *Store) !Head {
        if (self.fenced) return error.StorageUnavailable;
        if (self.transaction or self.projecting) return error.Busy;
        var hash = self.batch orelse return error.InvalidState;
        errdefer self.fence();
        if (!self.database.inTransaction()) return error.StorageUnavailable;
        try self.checkIntegrity();
        var next: Head = .{
            .generation = self.head.generation + 1,
            .parent = self.head.digest,
            .digest = undefined,
        };
        hash.final(&next.digest);
        try self.database.run(
            "UPDATE meta SET generation=?,parent=?,head=? WHERE singleton" ++
                "=1 AND generation=? AND head=?",
            &.{
                .{ .integer = @intCast(next.generation) },
                .{ .blob = &next.parent },
                .{ .blob = &next.digest },
                .{ .integer = @intCast(self.head.generation) },
                .{ .blob = &self.head.digest },
            },
        );
        if (try self.database.changes() != 1) return error.CorruptState;
        try self.database.exec("COMMIT;");
        self.batch = null;
        self.head = next;
        self.sealed_generation = null;
        if (self.dispatching) |dispatch| self.held_sends.hold(dispatch.id);
        return next;
    }
    fn scalar(self: *Store, comptime sql: [:0]const u8) !u64 {
        var query = try self.database.prepare(sql, &.{});
        defer query.deinit();
        if (try query.step() != .row) return error.CorruptState;
        const value = try query.integer(0);
        if (value < 0) return error.CorruptState;
        return @intCast(value);
    }

    pub fn objectFits(self: *Store, body_bytes: u64) !bool {
        const limit = try self.database.blobLimit();
        if (body_bytes > limit) return false;
        const body_serial_type = 12 + 2 * body_bytes;
        const body_serial_bytes = 1 + std.math.log2_int(u64, body_serial_type) / 7;
        const header_bytes = 2 + body_serial_bytes;
        return body_bytes + @sizeOf(Digest) + header_bytes <= limit;
    }

    pub fn putObject(self: *Store, bytes: []const u8) !state.Reference {
        return self.putBytes(.of(bytes), .fresh_digest);
    }

    pub fn putContent(self: *Store, content: Content) !state.Reference {
        return self.putBytes(content, .supplied_digest);
    }

    fn putBytes(self: *Store, content: Content, comptime proof: Proof) !state.Reference {
        try self.writing();
        errdefer self.rollback();
        if (content.bytes.len != content.reference.bytes) return error.InvalidObject;
        var source = struct {
            bytes: []const u8,
            pub fn read(this: *@This(), target: []u8) !void {
                @memcpy(target, this.bytes[0..target.len]);
                this.bytes = this.bytes[target.len..];
            }
        }{ .bytes = content.bytes };
        self.storeObject(content.reference, &source, proof) catch |err| {
            if (proof == .supplied_digest and err == error.CorruptState and
                !std.mem.eql(u8, &digest(content.bytes), &content.reference.digest))
                return error.InvalidObject;
            return err;
        };
        return content.reference;
    }

    /// Acquire an exact-size source inside the caller's unpublished transaction.
    /// A duplicate whose stored length or bytes differ from the source fails
    /// with CorruptState; otherwise a source that does not hash to its
    /// reference fails with InvalidObject. A failed acquisition rolls back the
    /// entire transaction.
    pub fn acquireObject(self: *Store, ref: state.Reference, source: anytype) !void {
        return self.storeObject(ref, source, .unverified_stream);
    }

    const Proof = enum { fresh_digest, supplied_digest, unverified_stream };

    fn storeObject(
        self: *Store,
        ref: state.Reference,
        source: anytype,
        comptime proof: Proof,
    ) !void {
        try self.writing();
        errdefer self.rollback();
        if (!try self.objectFits(ref.bytes)) return error.Capacity;
        try self.database.run(
            "INSERT OR IGNORE INTO objects VALUES(?,zeroblob(?))",
            &.{ .{
                .blob = &ref.digest,
            }, .{ .integer = @intCast(ref.bytes) } },
        );
        const inserted = try self.database.changes() == 1;
        const location = try self.objectLocation(ref.digest, (try self.database.blobLimit()));
        if (location.bytes != ref.bytes) return error.CorruptState;
        var blob = try self.database.openBlob("objects", "body", location.row, inserted);
        var closed = false;
        defer if (!closed) blob.close() catch |err| {
            self.fence();
            std.log.err("object blob cleanup failed: {s}", .{@errorName(err)});
        };
        if (blob.length() != ref.bytes) return error.CorruptState;
        const hashed = proof == .unverified_stream or (proof == .supplied_digest and inserted);
        var hash: Sha256 = .init(.{});
        var buffer: [64 * 1024]u8 = undefined;
        var prior: [64 * 1024]u8 = undefined;
        var offset: usize = 0;
        while (offset < ref.bytes) {
            const chunk = buffer[0..@min(buffer.len, ref.bytes - offset)];
            try source.read(chunk);
            if (hashed) hash.update(chunk);
            if (inserted) {
                try blob.write(chunk, offset);
            } else {
                try blob.read(prior[0..chunk.len], offset);
                if (!std.mem.eql(u8, prior[0..chunk.len], chunk)) return error.CorruptState;
            }
            offset += chunk.len;
        }
        closed = true;
        try blob.close();
        if (!hashed) return;
        if (!std.mem.eql(u8, &hash.finalResult(), &ref.digest)) return error.InvalidObject;
    }
    pub fn object(self: *Store, a: std.mem.Allocator, ref: state.Reference, limit: ?usize) ![]u8 {
        if (limit != null and ref.bytes > limit.?) return error.Capacity;
        const bytes = try self.acquiredObject(a, ref.digest, limit);
        errdefer a.free(bytes);
        if (bytes.len != ref.bytes) return error.CorruptState;
        return bytes;
    }
    pub fn objectContent(
        self: *Store,
        a: std.mem.Allocator,
        ref: state.Reference,
        limit: ?usize,
    ) !Content {
        return .{ .bytes = try self.object(a, ref, limit), .reference = ref };
    }
    /// Check the complete immutable object, retaining only the requested range.
    /// An empty destination verifies integrity without materializing the object.
    pub fn objectRange(self: *Store, ref: state.Reference, start: usize, destination: []u8) !void {
        if (ref.bytes > (try self.database.blobLimit())) return error.Capacity;
        if (start > ref.bytes or destination.len > ref.bytes - start) return error.InvalidParams;
        var sink = struct {
            start: usize,
            destination: []u8,
            offset: usize = 0,
            pub fn write(this: *@This(), chunk: []const u8) !void {
                const first = @max(this.offset, this.start);
                const last = @min(this.offset + chunk.len, this.start + this.destination.len);
                if (first < last) @memcpy(
                    this.destination[first - this.start .. last - this.start],
                    chunk[first - this.offset .. last - this.offset],
                );
                this.offset += chunk.len;
            }
        }{ .start = start, .destination = destination };
        try self.writeObject(ref, &sink);
    }

    /// Sink bytes remain unpublished until this complete integrity check returns.
    pub fn writeObject(self: *Store, ref: state.Reference, sink: anytype) !void {
        if (ref.bytes > (try self.database.blobLimit())) return error.Capacity;
        const location = try self.objectLocation(ref.digest, (try self.database.blobLimit()));
        if (location.bytes != ref.bytes) return error.CorruptState;
        var blob = try self.database.openBlob("objects", "body", location.row, false);
        var closed = false;
        defer if (!closed) blob.close() catch |err| {
            self.fence();
            std.log.err("object blob cleanup failed: {s}", .{@errorName(err)});
        };
        if (blob.length() != ref.bytes) return error.CorruptState;
        var hash: Sha256 = .init(.{});
        var buffer: [64 * 1024]u8 = undefined;
        var offset: usize = 0;
        while (offset < location.bytes) {
            const chunk = buffer[0..@min(buffer.len, location.bytes - offset)];
            try blob.read(chunk, offset);
            hash.update(chunk);
            try sink.write(chunk);
            offset += chunk.len;
        }
        closed = true;
        try blob.close();
        if (!std.mem.eql(u8, &hash.finalResult(), &ref.digest)) return self.corrupt();
    }
    /// Private occurrence lookup. Public artifact reads require a separate
    /// task/audience-bound artifact record, never a bare content digest.
    pub fn acquiredObject(self: *Store, a: std.mem.Allocator, id: Digest, limit: ?usize) ![]u8 {
        const cacheable = !self.auditing_objects and !self.fenced;
        const maximum = @min(limit orelse std.math.maxInt(usize), try self.database.blobLimit());
        if (cacheable) {
            if (self.object_cache.entries.get(id)) |saved| {
                if (saved.len > maximum) return error.Capacity;
                return a.dupe(u8, saved);
            }
        }
        const location = try self.objectLocation(id, maximum);
        const bytes = try a.alloc(u8, location.bytes);
        errdefer a.free(bytes);
        var blob = try self.database.openBlob("objects", "body", location.row, false);
        var closed = false;
        defer if (!closed) blob.close() catch |err| {
            self.fence();
            std.log.err("object blob cleanup failed: {s}", .{@errorName(err)});
        };
        if (blob.length() != bytes.len) return error.CorruptState;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const chunk = bytes[offset..@min(bytes.len, offset + 64 * 1024)];
            try blob.read(chunk, offset);
            offset += chunk.len;
        }
        closed = true;
        try blob.close();
        if (!std.mem.eql(u8, &digest(bytes), &id)) return self.corrupt();
        if (cacheable) self.object_cache.remember(self.allocator, id, bytes);
        return bytes;
    }
    fn objectLocation(self: *Store, id: Digest, limit: ?usize) !struct { row: i64, bytes: usize } {
        var query = try self.database.prepare(
            "SELECT rowid,length(body) FROM objects WHERE digest=?",
            &.{.{ .blob = &id }},
        );
        defer query.deinit();
        if (try query.step() != .row) return error.MissingArtifact;
        const length = try query.integer(1);
        if (length < 0 or (limit != null and length > limit.?)) return error.Capacity;
        return .{ .row = try query.integer(0), .bytes = @intCast(length) };
    }
    fn recordObject(self: *Store, a: std.mem.Allocator, reference: []const u8) ![]u8 {
        if (reference.len != 32) return error.CorruptState;
        return self.acquiredObject(a, reference[0..32].*, null) catch |err| switch (err) {
            error.MissingArtifact => error.CorruptState,
            else => err,
        };
    }

    /// Idempotency precedes mutable task/question checks. The caller hashes the
    /// admitted typed operation (including method), excluding JSON-RPC id.
    pub fn receipt(self: *Store, a: std.mem.Allocator, id: []const u8, request: Digest) !?[]u8 {
        return self.findReceipt(a, id, request, false);
    }
    pub fn savedReceipt(self: *Store, a: std.mem.Allocator, id: []const u8) !?[]u8 {
        return self.findReceipt(a, id, null, false);
    }
    pub fn findReceipt(
        self: *Store,
        a: std.mem.Allocator,
        id: []const u8,
        request: ?Digest,
        include_returned: bool,
    ) !?[]u8 {
        const current = "SELECT request,receipt,task FROM operations WHERE id=?1";
        const prior = "SELECT request,receipt,task FROM returned_receipts WHERE id=?1";
        var query = if (include_returned and try self.hasReturnedReceipts())
            try self.database.prepare(current ++ " UNION ALL " ++ prior, &.{.{ .text = id }})
        else
            try self.database.prepare(current, &.{.{ .text = id }});
        defer query.deinit();
        if (try query.step() == .done) return null;
        const saved = try query.bytes(0);
        if (request) |expected| {
            if (!std.mem.eql(u8, saved, &expected)) return error.OperationConflict;
        }
        return try self.checkedReceipt(a, try query.bytes(1), saved, try query.bytes(2));
    }

    pub fn returnedObservation(self: *Store, a: std.mem.Allocator, id: []const u8) !?[]u8 {
        if (!try self.hasReturnedReceipts()) return null;
        var query = try self.database.prepare(
            "SELECT observation FROM returned_receipts WHERE id=?",
            &.{.{ .text = id }},
        );
        defer query.deinit();
        if (try query.step() == .done) return null;
        return try self.recordObject(a, try query.bytes(0));
    }

    fn checkedReceipt(
        self: *Store,
        a: std.mem.Allocator,
        reference: []const u8,
        request: []const u8,
        task: []const u8,
    ) ![]u8 {
        const bytes = try self.recordObject(a, reference);
        errdefer a.free(bytes);
        var decoded = try contracts.decodeOwned(state.Receipt, a, bytes);
        defer decoded.deinit();
        if (!std.mem.eql(u8, &decoded.value.task, task) or !std.mem.eql(
            u8,
            &decoded.value.request_digest,
            request,
        )) return error.CorruptState;
        return bytes;
    }
    pub fn putReceipt(self: *Store, id: []const u8, request: Digest, bytes: []const u8) !void {
        try self.writing();
        errdefer self.rollback();
        if (id.len == 0 or id.len > 128) return error.Capacity;
        var decoded = try contracts.decodeOwned(state.Receipt, self.allocator, bytes);
        defer decoded.deinit();
        if (!std.mem.eql(u8, &decoded.value.request_digest, &request)) return error.CorruptState;
        const ref = try self.putObject(bytes);
        try self.retainValue(state.Receipt, ref, decoded.value);
        try self.database.run("INSERT INTO operations VALUES(?,?,?,?)", &.{ .{
            .text = id,
        }, .{ .blob = &request }, .{ .blob = &ref.digest }, .{ .blob = &decoded.value.task } });
    }

    /// The selected registry entry supplies a pure, compiled codec. Adapters
    /// receive no Store capability, and Projection carries no asserted edges.
    pub fn retainProjection(
        self: *Store,
        decode: @import("registry.zig").DependencyDecoder,
        objects: []const []const u8,
    ) !void {
        return self.retainProjectionFor(.archive, decode, objects);
    }

    pub fn retainProjectionFor(
        self: *Store,
        comptime mode: enum { live, archive },
        decode: @import("registry.zig").DependencyDecoder,
        objects: []const []const u8,
    ) !void {
        try self.writing();
        errdefer self.rollback();
        const dependencies = decode(self.allocator, objects) catch |err| {
            if (mode == .archive) return err;
            return projectionError(null, err);
        };
        defer self.allocator.free(dependencies);
        var parents: std.AutoHashMap(Digest, u64) = .init(self.allocator);
        defer parents.deinit();
        for (objects) |bytes| try parents.put(digest(bytes), bytes.len);
        for (dependencies) |edge| {
            if ((parents.get(edge.parent.digest) orelse
                return error.InvalidProjection) != edge.parent.bytes)
                return error.InvalidProjection;
            try self.retainReference(edge.parent, edge.child);
        }
    }

    fn retainReference(self: *Store, parent: state.Reference, child: state.Reference) !void {
        try self.writing();
        if (parent.bytes > std.math.maxInt(i64) or
            child.bytes > std.math.maxInt(i64))
            return error.Capacity;
        try self.database.run("INSERT OR IGNORE INTO dependencies VALUES(?,?,?,?)", &.{ .{
            .blob = &parent.digest,
        }, .{
            .integer = @intCast(parent.bytes),
        }, .{
            .blob = &child.digest,
        }, .{
            .integer = @intCast(child.bytes),
        } });
    }
    fn retainValue(self: *Store, comptime T: type, parent: state.Reference, value: T) !void {
        try self.retainValueDirect(T, parent, value);
        if (T == state.Reconciliation or T == state.Receipt or T == state.Event) {
            var history = struct {
                store: *Store,
                pub fn typed(
                    this: *@This(),
                    comptime V: type,
                    ref: state.Reference,
                    item: V,
                ) !void {
                    try this.store.retainValueDirect(V, ref, item);
                }
            }{ .store = self };
            if (T == state.Reconciliation) try state.visitReconciliationHistory(
                self.allocator,
                self,
                value,
                &history,
            ) else if (T == state.Event) try state.visitWorkspaceEvent(
                self.allocator,
                self,
                parent,
                value,
                &history,
            ) else try state.visitWorkspaceReceipt(self.allocator, self, value, &history);
        }
    }
    fn retainValueDirect(self: *Store, comptime T: type, parent: state.Reference, value: T) !void {
        var sink = struct {
            store: *Store,
            parent: state.Reference,
            pub fn add(this: *@This(), child: state.Reference) !void {
                try this.store.retainReference(this.parent, child);
            }
            pub fn reply(this: *@This(), acquired: occurrence.Acquired) !void {
                try this.add(try this.store.objectReference(acquired.reply, null));
            }
            pub fn observerSource(this: *@This(), ref: state.Reference) !void {
                try state.visitObserverSource(this.store.allocator, this.store, ref, this);
            }
            pub fn typed(this: *@This(), comptime V: type, ref: state.Reference, item: V) !void {
                try this.store.retainValueDirect(V, ref, item);
            }
        }{ .store = self, .parent = parent };
        try state.visitReferences(self.allocator, T, value, &sink);
    }
    fn retainEncoded(self: *Store, comptime T: type, parent: state.Reference) !void {
        const bytes = try self.object(self.allocator, parent, null);
        defer self.allocator.free(bytes);
        var decoded = try contracts.decodeOwned(T, self.allocator, bytes);
        defer decoded.deinit();
        try self.retainValue(T, parent, decoded.value);
    }

    pub fn putTask(self: *Store, task: state.Task, previous: ?u64) !void {
        try self.writing();
        errdefer self.rollback();
        if (task.revision > std.math.maxInt(i64)) return error.Capacity;
        if (previous != null) try Cleanup.preserve(self, .{ .task = task.id }, task);
        const body = try contracts.encodeOwned(state.Task, self.allocator, task);
        defer self.allocator.free(body);
        const ref = try self.putObject(body);
        try self.retainValue(state.Task, ref, task);
        if (previous) |revision| {
            if (revision >= std.math.maxInt(
                i64,
            ) or task.revision != revision + 1) return error.StaleRevision;
            try self.database.run(
                "UPDATE tasks SET revision=?,terminal=?,body=? WHERE id=? AND revision=?",
                &.{
                    .{ .integer = @intCast(task.revision) },
                    .{ .integer = @intFromBool(task.terminal()) },
                    .{ .blob = &ref.digest },
                    .{ .blob = &task.id },
                    .{ .integer = @intCast(revision) },
                },
            );
            if (try self.database.changes() != 1) return error.StaleRevision;
            try self.request_holds.retire(self.allocator, .{ .task = task.id }, null);
        } else {
            if (task.revision != 1) return error.StaleRevision;
            try self.database.run("INSERT INTO tasks VALUES(?,?,?,?)", &.{ .{
                .blob = &task.id,
            }, .{
                .integer = 1,
            }, .{
                .integer = @intFromBool(task.terminal()),
            }, .{
                .blob = &ref.digest,
            } });
            // This namespace-local admission is deliberately absent from
            // archives. Import restores task data through its separate owner.
            try self.database.run("INSERT INTO local_admissions VALUES(?)", &.{.{
                .blob = &task.id,
            }});
        }
    }
    pub fn locallyAdmitted(self: *Store, task_id: state.TaskId) !bool {
        var query = try self.database.prepare("SELECT 1 FROM local_admissions WHERE task=?", &.{.{
            .blob = &task_id,
        }});
        defer query.deinit();
        return try query.step() == .row;
    }
    pub fn taskBytes(self: *Store, a: std.mem.Allocator, id: state.TaskId) ![]u8 {
        return self.readTask([]u8, a, id);
    }

    pub fn decodedTask(
        self: *Store,
        a: std.mem.Allocator,
        id: state.TaskId,
    ) !contracts.Decoded(state.Task) {
        return self.readTask(contracts.Decoded(state.Task), a, id);
    }

    fn readTask(self: *Store, comptime T: type, a: std.mem.Allocator, id: state.TaskId) !T {
        var query = try self.database.prepare(
            "SELECT body,revision,terminal FROM tasks WHERE id=?",
            &.{.{ .blob = &id }},
        );
        defer query.deinit();
        if (try query.step() != .row) return error.UnknownTask;
        const bytes = try self.recordObject(a, try query.bytes(0));
        errdefer a.free(bytes);
        var decoded = try contracts.decodeOwned(state.Task, a, bytes);
        errdefer decoded.deinit();
        if (!std.mem.eql(
            u8,
            &decoded.value.id,
            &id,
        ) or
            decoded.value.revision != try query.integer(1) or
            @intFromBool(decoded.value.terminal()) != try query.integer(2))
            return error.CorruptState;
        if (T == []u8) {
            decoded.deinit();
            return bytes;
        }
        a.free(bytes);
        return decoded;
    }
    pub fn issue(
        self: *Store,
        comptime T: type,
        b: occurrence.Binding,
        bytes: []const u8,
    ) !occurrence.Occurrence {
        if (comptime !@import("tasks/controller_activation.zig").publishes(T))
            try requirePublication(T, .{ .task = b.task, .work = b.work, .residual = b.residual });
        const next: occurrence.Occurrence = .{
            .id = b.id,
            .task = b.task,
            .work = b.work,
            .residual = b.residual,
            .request = b.request,
            .request_object = try self.putObject(bytes),
        };
        try self.insertRecord(occurrence.Occurrence, "occurrence", b.id, b.task, next);
        return next;
    }

    pub fn change(self: *Store, b: occurrence.Binding, fact: Change) !occurrence.Occurrence {
        try self.writing();
        errdefer self.rollback();
        const cur = try self.loadCurrent(b);
        const p = cur.occurrence;
        const next = switch (fact) {
            .authorization => |cut| try Cleanup.cutAt(p, cut),
            .rearm => try occurrence.rearm(p, b),
            .dispatch => |start| blk: {
                const sent = try occurrence.dispatch(
                    try Cleanup.cutAt(p, start.cut),
                    b,
                    start.attempt,
                    try Cleanup.cancellation(self, cur.row),
                );
                _ = try Cleanup.requireAttempt(self, p, start.attempt);
                break :blk sent;
            },
            .unknown => |id| try occurrence.unknown(p, b, id),
            .captured => |id| blk: {
                const next = try occurrence.captured(p, b, id);
                var saved = try Cleanup.requireRawCapture(self, b.task, p.id, id);
                defer saved.deinit();
                break :blk next;
            },
        };
        try self.replaceRecord(occurrence.Occurrence, "occurrence", b.id, b.task, next);
        return next;
    }

    fn ownedBy(comptime T: type, comptime owners: anytype) bool {
        inline for (owners) |owner| if (owner.publishes(T)) return true;
        return false;
    }

    fn requirePublication(comptime T: type, h: Cleanup.Handle) !void {
        const root = comptime @import("tasks/root_execution.zig").publishes(T);
        const work = comptime @import("tasks/workspace_execution.zig").publishes(T);
        const residual = comptime @import("tasks/controller_residuals.zig").publishes(T);
        if (!root and !work and !residual) @compileError("guest publication required");
        if (work != (h.work != null) or residual != (h.residual != null))
            return error.StaleOccurrence;
    }

    pub const Advance = struct {
        checkpoint: state.Reference,
        outcome: state.Reference,
        consumed: ?occurrence.Occurrence = null,
    };

    pub const Settlement = enum { acquired, immediate, awaiting, answered, not_sent };

    fn loadCurrent(
        self: *Store,
        b: occurrence.Binding,
    ) !struct { occurrence: occurrence.Occurrence, row: Cleanup.Row } {
        var saved = try Cleanup.read(self, "occurrence", b.id, b.task);
        defer saved.deinit();
        try occurrence.current(saved.value, b);
        return .{ .occurrence = saved.value, .row = try Cleanup.requireCurrent(self, saved.value) };
    }

    fn authorizeSettlement(comptime T: type, comptime kind: Settlement) void {
        comptime switch (kind) {
            .acquired, .awaiting => if (!@import("tasks/worker_execution.zig").publishes(T))
                @compileError("effect settlement belongs to execution"),
            .immediate => if (!ownedBy(T, .{
                @import("tasks/worker_execution.zig"),
                @import("tasks/workspace_execution.zig"),
                @import("tasks/workspace_waits.zig"),
                @import("tasks/workspace_interaction.zig"),
                @import("tasks/controller_succession.zig"),
                @import("tasks/controller_residuals.zig"),
            })) @compileError("immediate settlement belongs to effect owners"),
            .answered => if (!@import("tasks/messages.zig").publishes(T))
                @compileError("question answers belong to message handling"),
            .not_sent => if (!ownedBy(T, .{
                @import("tasks/worker_execution.zig"),
                @import("tasks/work_recovery.zig"),
            })) @compileError("non-transmission transition belongs to execution or recovery"),
        };
    }

    pub fn settle(
        self: *Store,
        comptime T: type,
        b: occurrence.Binding,
        comptime kind: Settlement,
        arg: anytype,
    ) !occurrence.Occurrence {
        comptime authorizeSettlement(T, kind);
        try self.writing();
        errdefer self.rollback();
        const cur = try self.loadCurrent(b);
        const p = cur.occurrence;
        const next = switch (kind) {
            .acquired => blk: {
                if (p.state != .dispatching) return error.UnsettledOccurrence;
                _ = try Cleanup.requireAttempt(self, p, arg.attempt);
                try Cleanup.requireBoundReply(self, p.request, arg.reply);
                break :blk try occurrence.acquired(p, b, arg.attempt, arg.reply);
            },
            .immediate => blk: {
                try Cleanup.requireBoundReply(self, p.request, arg.reply);
                const cut: ?u64 = if (@hasField(@TypeOf(arg), "cut")) arg.cut else null;
                const sent = try occurrence.dispatch(
                    try Cleanup.cutAt(p, cut),
                    b,
                    arg.attempt,
                    try Cleanup.cancellation(self, cur.row),
                );
                break :blk try occurrence.acquired(sent, b, arg.attempt, arg.reply);
            },
            .awaiting => blk: {
                try Cleanup.requireQuestion(self, p, arg.question, arg.pending_digest);
                break :blk try occurrence.awaiting(p, b, .{
                    .attempt = arg.attempt,
                    .question = arg.question,
                    .pending_digest = arg.pending_digest,
                }, try Cleanup.cancellation(self, cur.row));
            },
            .answered => blk: {
                try Cleanup.requireQuestion(self, p, arg.question, arg.pending_digest);
                try Cleanup.requireBoundReply(self, p.request, arg.reply);
                break :blk try occurrence.answered(
                    p,
                    b,
                    arg.question,
                    arg.pending_digest,
                    arg.digest,
                    arg.reply,
                    try Cleanup.cancellation(self, cur.row),
                );
            },
            .not_sent => blk: {
                const attempt = try Cleanup.requireAttempt(self, p, arg);
                if (comptime @import("tasks/work_recovery.zig").publishes(T)) {
                    if (!try self.dispatchWasUnsealed(arg) and
                        attempt.operation != .workspace_build and
                        attempt.operation != .frozen_capture) return error.UnsettledOccurrence;
                }
                break :blk try occurrence.notSent(p, b, arg);
            },
        };
        try self.replaceRecord(occurrence.Occurrence, "occurrence", b.id, b.task, next);
        return next;
    }

    pub fn markNotSent(
        self: *Store,
        comptime T: type,
        b: occurrence.Binding,
        attempt_id: Digest,
    ) !occurrence.Occurrence {
        return self.settle(T, b, .not_sent, attempt_id);
    }

    pub fn advance(
        self: *Store,
        comptime T: type,
        h: Cleanup.Handle,
        origin: state.Reference,
        guest_control: @import("horos_data").invocation.Control,
        consumed: ?occurrence.Control,
        publication: anytype,
    ) !Advance {
        const evaluator = @import("protean_evaluator");
        const P = @TypeOf(publication);
        try requirePublication(T, h);
        if (comptime P != evaluator.Turned and P != evaluator.Driver.Publication)
            @compileError("guest publication required");
        try self.writing();
        errdefer self.rollback();
        const expected = evaluator.recordDigest(
            @import("horos_data").invocation.Control,
            guest_control,
        );
        if (publication.applied_control == null or
            !contracts.eql(publication.applied_control.?, expected)) return error.InvalidControl;
        const published_origin = publication.origin_checkpoint orelse return error.StaleOccurrence;
        if (!contracts.eql(published_origin.digest, origin.digest) or
            published_origin.bytes != origin.bytes) return error.StaleOccurrence;
        var cut: Advance = .{
            .checkpoint = try self.putObject(publication.checkpoint),
            .outcome = try self.putObject(publication.outcome),
        };
        const row = try Cleanup.subject(self, h);
        if (!contracts.eql(row.checkpoint, origin)) return error.StaleOccurrence;
        const id = row.current_occurrence orelse return cut;
        const choice = consumed orelse return error.UnsettledOccurrence;
        const ok = switch (guest_control) {
            .reply => |r| choice == .reply and contracts.eql(choice.reply, digest(r)),
            .cancel => choice == .cancel or (h.work != null and choice == .cancel_unknown),
            .none, .resume_yield => false,
        };
        if (!ok) return error.InvalidControl;
        const p = try Cleanup.currentAt(self, h, row);
        if (h.residual != null and !row.cancellation_applied and choice != .cancel)
            return error.InvalidControl;
        const cancelling = row.cancelling or (h.work != null and choice != .reply);
        const next = if (h.residual != null and choice == .cancel and
            try Cleanup.protectedAt(self, row, p))
            try Cleanup.consumeRebound(self, h, p, guest_control.cancel, publication.outcome)
        else
            try Cleanup.consumeAt(self, row, p, p.binding(h.task), choice, cancelling);
        try self.replaceRecord(occurrence.Occurrence, "occurrence", id, h.task, next);
        cut.consumed = next;
        return cut;
    }

    pub const testPutOccurrence = if (@import("builtin").is_test) struct {
        fn put(db: *Store, id: Digest, task: state.TaskId, p: occurrence.Occurrence) !void {
            return db.replaceRecord(occurrence.Occurrence, "occurrence", id, task, p);
        }
    }.put else {};

    pub fn putRecord(
        self: *Store,
        comptime T: type,
        comptime kind: []const u8,
        id: Digest,
        task: state.TaskId,
        value: T,
    ) !void {
        if (T != Record(kind)) @compileError("native record type/kind mismatch");
        if (T == occurrence.Occurrence)
            @compileError("occurrence transitions belong to the store");
        if (T == state.Capture and !@import("builtin").is_test)
            @compileError("capture transitions belong to the store");
        if (comptime std.mem.eql(
            u8,
            kind,
            "placement_action",
        )) @compileError(
            "placement observations are immutable",
        );
        if (comptime std.mem.eql(
            u8,
            kind,
            "placement_succession",
        )) @compileError(
            "placement succession proofs are immutable",
        );
        if (comptime std.mem.eql(
            u8,
            kind,
            "workspace_runtime",
        )) @compileError(
            "immutable runtime records are created once",
        );
        if (comptime std.mem.eql(u8, kind, "workspace_candidate"))
            @compileError("immutable candidate records are created once");
        if (comptime turnRecord(kind))
            @compileError("turn rows are replaced only through their writer");
        if (comptime std.mem.eql(u8, kind, "artifact") or
            std.mem.eql(u8, kind, "attempt") or
            std.mem.eql(u8, kind, "origin") or
            std.mem.eql(u8, kind, "workspace_program") or
            std.mem.eql(u8, kind, "workspace_value") or
            std.mem.eql(u8, kind, "workspace_view") or
            std.mem.eql(u8, kind, "workspace_port") or
            std.mem.eql(u8, kind, "workspace_port_reply") or
            std.mem.eql(u8, kind, "execution_route") or
            std.mem.eql(u8, kind, "workspace_wait") or
            std.mem.eql(u8, kind, "workspace_delegation") or
            std.mem.eql(
                u8,
                kind,
                "workspace_reply",
            )) @compileError(
            "immutable native records are created once",
        );
        return self.replaceRecord(T, kind, id, task, value);
    }
    fn turnRecord(comptime kind: []const u8) bool {
        return std.mem.eql(u8, kind, "root_operation") or
            std.mem.eql(u8, kind, "controller_residual") or
            std.mem.eql(u8, kind, "workspace_work");
    }
    pub fn putTurnRecord(
        self: *Store,
        comptime T: type,
        comptime kind: []const u8,
        id: Digest,
        task: state.TaskId,
        value: T,
    ) !void {
        if (T != Record(kind)) @compileError("native record type/kind mismatch");
        if (comptime !turnRecord(kind)) @compileError("only turn rows have a writer");
        return self.replaceRecord(T, kind, id, task, value);
    }
    fn retainRecord(self: *Store, comptime T: type, value: T) !state.Reference {
        const placement = @import("placement.zig");
        const body = if (T == placement.Snapshot)
            try placement.encodeSnapshot(self.allocator, value)
        else
            try contracts.encodeOwned(T, self.allocator, value);
        defer self.allocator.free(body);
        const ref = try self.putObject(body);
        try self.retainValue(T, ref, value);
        return ref;
    }
    fn replaceRecord(
        self: *Store,
        comptime T: type,
        comptime kind: []const u8,
        id: Digest,
        task: state.TaskId,
        value: T,
    ) !void {
        try self.writing();
        errdefer self.rollback();
        if (T == Record("workspace_work") or T == state.ControllerResidual) {
            if (!contracts.eql(value.id, id) or !contracts.eql(value.task, task))
                return error.StaleOccurrence;
            const h: Cleanup.Handle = if (T == state.ControllerResidual)
                .{ .task = task, .residual = id }
            else
                .{ .task = task, .work = id };
            try Cleanup.preserve(self, h, value);
        }
        const ref = try self.retainRecord(T, value);
        try self.database.run(
            "UPDATE records SET body=? WHERE kind=? AND id=? AND task=?",
            &.{ .{
                .blob = &ref.digest,
            }, .{ .text = kind }, .{ .blob = &id }, .{ .blob = &task } },
        );
        if (try self.database.changes() != 1) return error.CorruptState;
    }
    pub fn createRecord(
        self: *Store,
        comptime T: type,
        comptime kind: []const u8,
        id: Digest,
        task: state.TaskId,
        value: T,
    ) !void {
        if (T != Record(kind)) @compileError("native record type/kind mismatch");
        if (T == occurrence.Occurrence)
            @compileError("occurrence transitions belong to the store");
        return self.insertRecord(T, kind, id, task, value);
    }
    fn insertRecord(
        self: *Store,
        comptime T: type,
        comptime kind: []const u8,
        id: Digest,
        task: state.TaskId,
        value: T,
    ) !void {
        try self.writing();
        errdefer self.rollback();
        if (comptime T == state.Attempt) try self.requireProviderAttempt(task, id);
        const ref = try self.retainRecord(T, value);
        try self.database.run(
            "INSERT INTO records VALUES(?,?,?,?)",
            &.{ .{ .text = kind }, .{ .blob = &id }, .{ .blob = &task }, .{ .blob = &ref.digest } },
        );
    }
    pub fn recordBytes(
        self: *Store,
        a: std.mem.Allocator,
        comptime kind: []const u8,
        id: Digest,
        task: state.TaskId,
    ) !?[]u8 {
        var query = try self.database.prepare(
            "SELECT body FROM records WHERE kind=? AND id=? AND task=?",
            &.{ .{ .text = kind }, .{ .blob = &id }, .{ .blob = &task } },
        );
        defer query.deinit();
        if (try query.step() != .row) return null;
        return try self.recordObject(a, try query.bytes(0));
    }
    pub fn certification(self: *Store, a: std.mem.Allocator, kind: u8, id: []const u8) !?[]u8 {
        var query = try self.database.prepare(
            "SELECT body FROM certification WHERE kind=? AND id=?",
            &.{ .{ .integer = kind }, .{ .blob = id } },
        );
        defer query.deinit();
        if (try query.step() != .row) return null;
        return try a.dupe(u8, try query.bytes(0));
    }
    pub fn insertJob(
        self: *Store,
        job: @import("certification.zig").Job,
    ) !@import("certification.zig").JobTotals {
        try self.writing();
        const cert = @import("certification.zig");
        const body = std.mem.asBytes(&job);
        var totals = try cert.JobTotals.current(self);
        try totals.add(body);
        try self.database.run("INSERT INTO certification VALUES(?,?,?)", &.{
            .{ .integer = @backingInt(cert.Kind.job) },
            .{ .blob = std.mem.asBytes(&job.key) },
            .{ .blob = body },
        });
        self.job_totals = totals;
        return totals;
    }

    pub inline fn putCertification(
        self: *Store,
        kind: u8,
        id: []const u8,
        body: []const u8,
    ) !void {
        self.putSizedCertification(kind, id, body) catch |err| switch (err) {
            error.RowTooLarge => return error.Capacity,
            else => return err,
        };
    }
    pub inline fn putSizedCertification(
        self: *Store,
        kind: u8,
        id: []const u8,
        body: []const u8,
    ) !void {
        if (kind == @backingInt(@import("certification.zig").Kind.request_stage)) {
            try self.writing();
            const publisher = try request_stage.publisherOf(id);
            try self.request_holds.retire(self.allocator, publisher, body);
            if (publisher.child == null) try self.root_stages.put(self, publisher.task);
        }
        return self.putCertificationRow(kind, id, body);
    }
    fn putCertificationRow(self: *Store, kind: u8, id: []const u8, body: []const u8) !void {
        try self.writing();
        const cert = @import("certification.zig");
        if (kind == @backingInt(cert.Kind.exposure) or kind == @backingInt(cert.Kind.suspect)) {
            _ = try cert.Owner.decodeExposure(id, body);
        } else if (kind == @backingInt(cert.Kind.exposure_window)) {
            if (id.len != 16 + 1 + 32 + @sizeOf(cert.Code) or id[16] > 1 or
                (id[16] == 0 and !std.mem.allEqual(u8, id[17..49], 0)) or
                body.len != @sizeOf(cert.ExposureWindow)) return error.CorruptState;
        }
        const totals = if (kind == @backingInt(cert.Kind.job))
            try cert.JobTotals.replacing(self, id, body)
        else
            null;
        try self.database.runRow(
            "INSERT OR REPLACE INTO certification VALUES(?,?,?)",
            &.{ .{ .integer = kind }, .{ .blob = id }, .{ .blob = body } },
        );
        if (totals) |updated| self.job_totals = updated;
    }
    pub inline fn deleteCertification(self: *Store, kind: u8, id: []const u8) !void {
        if (kind == @backingInt(@import("certification.zig").Kind.request_stage)) {
            try self.writing();
            const publisher = try request_stage.publisherOf(id);
            try self.request_holds.retire(self.allocator, publisher, null);
            if (publisher.child == null) self.root_stages.remove(self, publisher.task);
        }
        try self.deleteCertificationRow(kind, id);
    }
    fn deleteCertificationRow(self: *Store, kind: u8, id: []const u8) !void {
        try self.writing();
        const cert = @import("certification.zig");
        const totals = if (kind == @backingInt(cert.Kind.job))
            try cert.JobTotals.replacing(self, id, null)
        else
            null;
        try self.database.run(
            "DELETE FROM certification WHERE kind=? AND id=?",
            &.{ .{ .integer = kind }, .{ .blob = id } },
        );
        if (totals) |updated| self.job_totals = updated;
    }
    pub fn certificationRows(self: *Store, kind: u8) !sqlite.Statement {
        return self.database.prepare(
            "SELECT body FROM certification WHERE kind=? ORDER BY id",
            &.{.{ .integer = kind }},
        );
    }
    pub fn certifications(self: *Store, a: std.mem.Allocator, kind: u8) ![]const []u8 {
        var query = try self.certificationRows(kind);
        defer query.deinit();
        var rows: std.ArrayList([]u8) = .empty;
        errdefer {
            for (rows.items) |row| a.free(row);
            rows.deinit(a);
        }
        while (try query.step() == .row) {
            const body = try a.dupe(u8, try query.bytes(0));
            errdefer a.free(body);
            try rows.append(a, body);
        }
        return rows.toOwnedSlice(a);
    }
    pub fn taskIds(self: *Store, a: std.mem.Allocator, nonterminal: bool) ![]state.TaskId {
        var query = try self.database.prepare(
            "SELECT id FROM tasks WHERE (?=0 OR terminal=0) ORDER BY id",
            &.{.{ .integer = @intFromBool(nonterminal) }},
        );
        defer query.deinit();
        var ids: std.ArrayList(state.TaskId) = .empty;
        errdefer ids.deinit(a);
        while (try query.step() == .row) {
            const bytes = try query.bytes(0);
            if (bytes.len != 16) return error.CorruptState;
            try ids.append(a, bytes[0..16].*);
        }
        return ids.toOwnedSlice(a);
    }

    pub fn capabilityAttempts(self: *Store, task: state.TaskId, capability: []const u8) !u64 {
        var query = try self.database.prepare(
            "SELECT body FROM records WHERE kind='attempt' AND task=?",
            &.{.{ .blob = &task }},
        );
        defer query.deinit();
        var count: u64 = 0;
        while (try query.step() == .row) {
            const bytes = try self.recordObject(self.allocator, try query.bytes(0));
            defer self.allocator.free(bytes);
            var attempt = try contracts.decodeOwned(state.Attempt, self.allocator, bytes);
            defer attempt.deinit();
            if (!std.mem.eql(u8, &task, &attempt.value.task)) return error.CorruptState;
            if (std.mem.eql(
                u8,
                capability,
                attempt.value.capability.bytes,
            )) count = try std.math.add(u64, count, 1);
        }
        return count;
    }

    pub const ProjectionOwner = struct { attempt: Digest, object: state.Reference };
    /// Return provenance candidates, not permission. The capability owner must
    /// authorize disclosure before any returned object is read publicly.
    pub fn projectionOwners(
        self: *Store,
        a: std.mem.Allocator,
        task: state.TaskId,
        object_id: Digest,
    ) ![]ProjectionOwner {
        var query = try self.database.prepare(
            "SELECT id,body FROM records WHERE kind='capture' AND task=?",
            &.{.{ .blob = &task }},
        );
        defer query.deinit();
        var result: std.ArrayList(ProjectionOwner) = .empty;
        errdefer result.deinit(a);
        while (try query.step() == .row) {
            const bytes = try self.recordObject(self.allocator, try query.bytes(1));
            defer self.allocator.free(bytes);
            var capture = try contracts.decodeOwned(state.Capture, self.allocator, bytes);
            defer capture.deinit();
            if (!std.mem.eql(u8, &task, &capture.value.task) or !std.mem.eql(
                u8,
                try query.bytes(0),
                &capture.value.attempt,
            )) return error.CorruptState;
            if (capture.value.disposition != .complete) continue;
            if (capture.value.projection) |projection| for (projection.objects.items) |ref| {
                if (std.mem.eql(
                    u8,
                    &ref.digest,
                    &object_id,
                )) try result.append(
                    a,
                    .{ .attempt = capture.value.attempt, .object = ref },
                );
            };
        }
        return result.toOwnedSlice(a);
    }

    pub fn objectReference(self: *Store, id: Digest, limit: ?usize) !state.Reference {
        var query = try self.database.prepare(
            "SELECT length(body) FROM objects WHERE digest=?",
            &.{.{ .blob = &id }},
        );
        defer query.deinit();
        if (try query.step() != .row) return error.MissingArtifact;
        const length = try query.integer(0);
        if (length < 0 or (limit != null and length > limit.?)) return error.Capacity;
        return .{ .digest = id, .bytes = @intCast(length) };
    }
    fn indexedReference(self: *Store, bytes: []const u8) !state.Reference {
        if (bytes.len != 32) return error.CorruptState;
        return self.objectReference(bytes[0..32].*, null);
    }

    /// A task-scoped index snapshot. The archive owner validates each
    /// canonical record and computes its artifact closure before publication.
    /// Inside a transaction this observes its unpublished state. Source-local
    /// transfer snapshots are native obligations, never portable task records.
    pub fn archiveIndex(
        self: *Store,
        a: std.mem.Allocator,
        task_id: state.TaskId,
        build: state.Reference,
    ) !state.Archive {
        if (self.fenced) return error.Busy;
        const task_bytes = try self.taskBytes(a, task_id);
        defer a.free(task_bytes);
        var records: std.ArrayList(state.ArchiveRecord) = .empty;
        var events: std.ArrayList(state.ArchiveEvent) = .empty;
        var operations: std.ArrayList(state.ArchiveOperation) = .empty;
        // The caller supplies an arena. No borrowed SQLite column escapes.
        try self.collectArchiveRecords(a, task_id, &records);
        try self.collectArchiveEvents(a, task_id, &events);
        try self.collectArchiveOperations(a, task_id, &operations);
        return .{
            .version = state.Archive.wire_version,
            .classification = .private,
            .profile = .offline_copy,
            .task = .{ .digest = digest(task_bytes), .bytes = task_bytes.len },
            .build = build,
            .schemas = .{ .items = &.{} },
            .records = .{ .items = try records.toOwnedSlice(a) },
            .events = .{ .items = try events.toOwnedSlice(a) },
            .operations = .{ .items = try operations.toOwnedSlice(a) },
            .objects = .{ .items = &.{} },
            .certification = .{
                .hold = false,
                .stages = .{ .items = &.{} },
                .fences = .{ .items = &.{} },
                .exposures = .{ .items = &.{} },
            },
        };
    }

    fn collectArchiveRecords(
        self: *Store,
        a: std.mem.Allocator,
        task_id: state.TaskId,
        records: *std.ArrayList(state.ArchiveRecord),
    ) !void {
        var query = try self.database.prepare(
            "SELECT kind,id,body FROM records WHERE task=? AND kind!='pla" ++
                "cement_snapshot' ORDER BY kind,id",
            &.{.{ .blob = &task_id }},
        );
        defer query.deinit();
        while (try query.step() == .row) {
            const kind = std.meta.stringToEnum(
                state.RecordKind,
                try query.bytes(0),
            ) orelse return error.NonPortable;
            const id = try query.bytes(1);
            if (id.len != 32) return error.CorruptState;
            try records.append(a, .{
                .kind = kind,
                .id = id[0..32].*,
                .body = try self.indexedReference(try query.bytes(2)),
            });
        }
    }

    fn collectArchiveEvents(
        self: *Store,
        a: std.mem.Allocator,
        task_id: state.TaskId,
        events: *std.ArrayList(state.ArchiveEvent),
    ) !void {
        var query = try self.database.prepare(
            "SELECT seq,revision,body FROM events WHERE task=? ORDER BY seq",
            &.{.{ .blob = &task_id }},
        );
        defer query.deinit();
        while (try query.step() == .row) {
            const seq = try query.integer(0);
            const revision = try query.integer(1);
            if (seq <= 0 or revision <= 0) return error.CorruptState;
            try events.append(a, .{
                .seq = @intCast(seq),
                .revision = @intCast(revision),
                .body = try self.indexedReference(try query.bytes(2)),
            });
        }
    }

    fn collectArchiveOperations(
        self: *Store,
        a: std.mem.Allocator,
        task_id: state.TaskId,
        operations: *std.ArrayList(state.ArchiveOperation),
    ) !void {
        var query = try self.database.prepare(
            "SELECT id,request,receipt FROM operations WHERE task=? ORDER BY id",
            &.{.{ .blob = &task_id }},
        );
        defer query.deinit();
        while (try query.step() == .row) {
            const key = try query.bytes(0);
            const request = try query.bytes(1);
            if (key.len == 0 or key.len > 128 or request.len != 32) return error.CorruptState;
            try operations.append(a, .{
                .key = .{ .bytes = try a.dupe(u8, key) },
                .request = request[0..32].*,
                .body = try self.indexedReference(try query.bytes(2)),
            });
        }
    }
    pub fn depart(db: *Store, comptime T: type, task: state.TaskId) !void {
        comptime @import("tasks/checkpoint.zig").requireImport(T);
        const cert = @import("certification.zig");
        try db.writing();
        try db.request_holds.retireTask(db.allocator, task);
        db.invalidateArchiveIndex();
        try db.database.run(
            "DELETE FROM unsealed_dispatches WHERE attempt IN " ++
                "(SELECT id FROM records WHERE task=? AND kind='attempt')",
            &.{.{ .blob = &task }},
        );
        inline for (.{ "records", "events", "operations", "temp.rejected_attempts" }) |table|
            try db.database.run("DELETE FROM " ++ table ++ " WHERE task=?", &.{.{
                .blob = &task,
            }});
        try db.database.run("DELETE FROM tasks WHERE id=?", &.{.{ .blob = &task }});
        std.debug.assert(try db.database.changes() == 1);
        try db.database.exec(
            \\WITH RECURSIVE retained(digest) AS (
            \\ SELECT receipt FROM returned_receipts UNION
            \\ SELECT d.child FROM dependencies d JOIN retained r ON d.parent=r.digest
            \\) DELETE FROM dependencies WHERE parent NOT IN (SELECT digest FROM retained)
        );
        try db.database.run(
            "DELETE FROM objects WHERE digest NOT IN (" ++
                "SELECT receipt FROM returned_receipts UNION " ++
                "SELECT observation FROM returned_receipts UNION " ++
                "SELECT child FROM dependencies UNION " ++
                "SELECT substr(body,?,32) FROM certification WHERE kind=? UNION " ++
                "SELECT substr(body,?,32) FROM certification WHERE kind=?)",
            &.{
                .{ .integer = @offsetOf(cert.Origin, "image") + 1 },
                .{ .integer = @backingInt(cert.Kind.origin) },
                .{ .integer = @offsetOf(cert.Origin, "runtime") + 1 },
                .{ .integer = @backingInt(cert.Kind.origin) },
            },
        );
    }

    /// Import is confined to an empty task namespace transaction. It preserves the
    /// archived task ID and history; grants and resume remain caller-owned.
    pub fn restoreArchiveIndex(
        self: *Store,
        comptime T: type,
        a: std.mem.Allocator,
        archive: state.Archive,
        task: state.Task,
    ) !void {
        try self.writing();
        errdefer self.rollback();
        comptime @import("tasks/checkpoint.zig").requireImport(T);
        self.invalidateArchiveIndex();
        if (task.revision == 0 or
            task.revision > std.math.maxInt(i64) or
            try self.scalar("SELECT count(*) FROM tasks") != 0)
            return error.InvalidState;
        const bytes = try contracts.encodeOwned(state.Task, a, task);
        defer a.free(bytes);
        const body = try self.putObject(bytes);
        try self.retainValue(state.Task, body, task);
        try self.database.run("INSERT INTO tasks VALUES(?,?,?,?)", &.{ .{
            .blob = &task.id,
        }, .{
            .integer = @intCast(task.revision),
        }, .{
            .integer = @intFromBool(task.terminal()),
        }, .{
            .blob = &body.digest,
        } });
        for (archive.records.items) |row| {
            inline for (@typeInfo(state.RecordKind).@"enum".field_names) |kind| {
                if (row.kind == @field(
                    state.RecordKind,
                    kind,
                )) try self.retainEncoded(
                    Record(kind),
                    row.body,
                );
            }
            try self.database.run("INSERT INTO records VALUES(?,?,?,?)", &.{ .{
                .text = @tagName(row.kind),
            }, .{ .blob = &row.id }, .{ .blob = &task.id }, .{ .blob = &row.body.digest } });
        }
        for (archive.events.items) |row| {
            if (row.seq == 0 or row.seq > std.math.maxInt(
                i64,
            ) or row.revision == 0 or row.revision > task.revision) return error.CorruptState;
            try self.retainEncoded(state.Event, row.body);
            try self.database.run("INSERT INTO events VALUES(?,?,?,?)", &.{ .{
                .blob = &task.id,
            }, .{
                .integer = @intCast(row.seq),
            }, .{
                .integer = @intCast(row.revision),
            }, .{
                .blob = &row.body.digest,
            } });
        }
        for (archive.operations.items) |row| {
            const receipt_bytes = try self.object(a, row.body, null);
            defer a.free(receipt_bytes);
            try self.putReceipt(row.key.bytes, row.request, receipt_bytes);
        }
    }
    fn indexRejections(self: *Store, task: state.TaskId) !void {
        var indexed = try self.database.prepare(
            "SELECT 1 FROM temp.rejected_attempts WHERE task=? AND id=X''",
            &.{.{ .blob = &task }},
        );
        defer indexed.deinit();
        if (try indexed.step() == .row) return;
        var history = try self.database.prepare(
            "SELECT o.body FROM events e LEFT JOIN objects o ON e.body=o.digest WHERE e.task=?",
            &.{.{ .blob = &task }},
        );
        defer history.deinit();
        while (try history.step() == .row) {
            var event = try contracts.decodeBorrowed(
                state.Event,
                self.allocator,
                try history.bytes(0),
            );
            defer event.deinit();
            if (event.value.preparation_rejection) |rejected|
                try self.indexRejection(task, rejected);
        }
        try self.database.run(
            "INSERT INTO temp.rejected_attempts VALUES(?,X'')",
            &.{.{ .blob = &task }},
        );
    }

    fn indexRejection(
        self: *Store,
        task: state.TaskId,
        rejected: state.PreparationRejection,
    ) !void {
        const saved = rejected.occurrence;
        if (saved.state != .settled_reply or !contracts.eql(saved.task, task))
            return error.CorruptState;
        const id = saved.state.settled_reply.attempt;
        var existing = try self.database.prepare(
            "SELECT 1 FROM records WHERE kind IN ('attempt','capture') AND id=? AND task=?",
            &.{ .{ .blob = &id }, .{ .blob = &task } },
        );
        defer existing.deinit();
        if (try existing.step() == .row) return error.Constraint;
        try self.database.run(
            "INSERT INTO temp.rejected_attempts VALUES(?,?)",
            &.{ .{ .blob = &task }, .{ .blob = &id } },
        );
    }

    fn requireProviderAttempt(self: *Store, task: state.TaskId, id: Digest) !void {
        try self.indexRejections(task);
        var prior = try self.database.prepare(
            "SELECT 1 FROM temp.rejected_attempts WHERE task=? AND id=?",
            &.{ .{ .blob = &task }, .{ .blob = &id } },
        );
        defer prior.deinit();
        if (try prior.step() == .row) return error.Constraint;
    }

    pub fn putEvent(self: *Store, event: state.Event) !void {
        try self.writing();
        errdefer self.rollback();
        if (event.preparation_rejection) |rejected| {
            try self.indexRejections(event.task);
            try self.indexRejection(event.task, rejected);
        }
        if (event.seq == 0 or event.seq > std.math.maxInt(
            i64,
        ) or event.revision > std.math.maxInt(i64)) return error.Capacity;
        try @import("schemas.zig").validateEventData(self.allocator, event.kind, event.data.bytes);
        const body = try contracts.encodeOwned(state.Event, self.allocator, event);
        defer self.allocator.free(body);
        const ref = try self.putObject(body);
        try self.retainValue(state.Event, ref, event);
        try self.database.run("INSERT INTO events VALUES(?,?,?,?)", &.{ .{
            .blob = &event.task,
        }, .{
            .integer = @intCast(event.seq),
        }, .{
            .integer = @intCast(event.revision),
        }, .{
            .blob = &ref.digest,
        } });
    }
    pub fn eventsAfter(
        self: *Store,
        a: std.mem.Allocator,
        task: state.TaskId,
        after: u64,
        limit: u32,
    ) ![][]u8 {
        if (after > std.math.maxInt(i64) or limit == 0 or limit > 128) return error.InvalidParams;
        var query = try self.database.prepare(
            "SELECT e.body,o.body FROM events e LEFT JOIN objects o ON o." ++
                "digest=e.body WHERE e.task=? AND e.seq>? ORDER BY e.seq LIMI" ++
                "T ?",
            &.{ .{ .blob = &task }, .{ .integer = @intCast(after) }, .{ .integer = limit } },
        );
        defer query.deinit();
        var records: std.ArrayList([]u8) = .empty;
        errdefer {
            for (records.items) |bytes| a.free(bytes);
            records.deinit(a);
        }
        var total: usize = 0;
        while (try query.step() == .row) {
            const reference = try query.bytes(0);
            const bytes = try query.bytes(1);
            if (reference.len != 32 or !std.mem.eql(
                u8,
                &digest(bytes),
                reference,
            )) return error.CorruptState;
            if (records.items.len != 0 and total +| bytes.len > 384 * 1024) break;
            const copied = try a.dupe(u8, bytes);
            errdefer a.free(copied);
            try records.append(a, copied);
            total += bytes.len;
        }
        return records.toOwnedSlice(a);
    }
};

test "objects and immutable admission receipts commit together or disappear together" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    try std.testing.expectError(error.AlreadyOpen, sqlite.Database.open(a, ":memory:", true));
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    const receipt_bytes = try contracts.encodeOwned(state.Receipt, a, .{
        .id = @splat(1),
        .client_operation_id = .{ .bytes = "request-1" },
        .method = .submit,
        .request_digest = digest("submit/input"),
        .task = @splat(2),
        .revision = 1,
        .disposition = .accepted,
    });
    defer a.free(receipt_bytes);
    try store.begin();
    const ref = try store.putObject("acquired reply\x00\xff\x01");
    try store.putReceipt("request-1", digest("submit/input"), receipt_bytes);
    store.rollback();
    try std.testing.expect((try store.receipt(a, "request-1", digest("submit/input"))) == null);
    try std.testing.expectError(error.MissingArtifact, store.object(a, ref, 1024));
    try store.begin();
    _ = try store.putObject("acquired reply\x00\xff\x01");
    try store.putReceipt("request-1", digest("submit/input"), receipt_bytes);
    const head = try store.commit("admit/task-1");
    try std.testing.expectEqual(1, head.generation);
    const saved = (try store.receipt(a, "request-1", digest("submit/input"))).?;
    defer a.free(saved);
    try std.testing.expectEqualSlices(u8, receipt_bytes, saved);
    try std.testing.expectError(
        error.OperationConflict,
        store.receipt(a, "request-1", digest("submit/other-input")),
    );
    const bytes = try store.object(a, ref, 1024);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("acquired reply\x00\xff\x01", bytes);
    const reopened = try Store.init(a, db, false, @splat(7));
    try std.testing.expectEqualDeep(head, reopened.head);
    try std.testing.expectError(error.CorruptState, Store.init(a, db, false, @splat(8)));
    store.invalidateIntegrity();
    try db.run("UPDATE operations SET task=? WHERE id='request-1'", &.{.{
        .blob = &@as(state.TaskId, @splat(3)),
    }});
    try std.testing.expectError(
        error.CorruptState,
        store.receipt(a, "request-1", digest("submit/input")),
    );
    try db.run("UPDATE operations SET task=? WHERE id='request-1'", &.{.{
        .blob = &@as(state.TaskId, @splat(2)),
    }});
    try std.testing.expectError(
        error.Constraint,
        db.run("UPDATE objects SET body=? WHERE digest=?", &.{ .{
            .blob = "changed receipt",
        }, .{ .blob = &digest(receipt_bytes) } }),
    );
    store.invalidateIntegrity();
    const receipt_location = try store.objectLocation(digest(receipt_bytes), null);
    var corrupted = try db.openBlob("objects", "body", receipt_location.row, true);
    try corrupted.write(&.{receipt_bytes[0] ^ 1}, 0);
    try corrupted.close();
    try std.testing.expectError(
        error.CorruptState,
        store.receipt(a, "request-1", digest("submit/input")),
    );
}

test "file-backed objects cross former allocation limits and retain chunk integrity" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const path_length = try temporary.dir.realPath(io, &path_buffer);
    const path = try std.fmt.allocPrint(a, "{s}/objects.sqlite", .{path_buffer[0..path_length]});
    defer a.free(path);
    const fixture_bytes = 16 * 1024 * 1024 + 1;
    const bytes = try a.alloc(u8, fixture_bytes);
    defer a.free(bytes);
    @memset(bytes, 0x5a);
    const sizes = [_]usize{
        0,
        8 * 1024 * 1024,
        8 * 1024 * 1024 + 1,
        9 * 1024 * 1024,
        fixture_bytes,
    };
    var references: [sizes.len]state.Reference = undefined;
    try writeLargeObjects(a, path, bytes, &sizes, &references);
    try readLargeObjects(a, path, bytes, &sizes, &references);
    try reopenCorruptObject(a, path, bytes);
}

test "object admission matches SQLite at the record header size transitions" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    try std.testing.expect(!try store.objectFits(std.math.maxInt(u64)));
    const limit = try db.blobLimit();
    const bytes = try a.alloc(u8, 1_048_570);
    defer a.free(bytes);
    @memset(bytes, 'z');
    for ([_]struct { body: u31, row: u31 }{
        .{ .body = 57, .row = 92 },
        .{ .body = 58, .row = 94 },
        .{ .body = 8_185, .row = 8_221 },
        .{ .body = 8_186, .row = 8_223 },
        .{ .body = 262_107, .row = 262_144 },
        .{ .body = 1_048_569, .row = 1_048_606 },
        .{ .body = 1_048_570, .row = 1_048_608 },
    }) |size| {
        try store.begin();
        defer store.rollback();
        defer db.limitLength(@intCast(limit)) catch @panic("cannot restore SQLite limit");
        try db.limitLength(size.row - 1);
        try std.testing.expect(!try store.objectFits(size.body));
        try std.testing.expectError(error.RowTooLarge, db.runRow(
            "INSERT OR IGNORE INTO objects VALUES(?,zeroblob(?))",
            &.{ .{ .blob = &digest(bytes[0..size.body]) }, .{ .integer = size.body } },
        ));
        try db.limitLength(size.row);
        try std.testing.expect(try store.objectFits(size.body));
        const ref = try store.putObject(bytes[0..size.body]);
        try db.limitLength(size.row - 1);
        try store.objectRange(ref, 0, &.{});
    }
}

test "actual SQLite storage exhaustion rolls back unpublished objects" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    // Lower SQLite's actual page limit only for this fault-injection fixture.
    try db.exec("PRAGMA max_page_count=32;");
    const bytes = try a.alloc(u8, 256 * 1024);
    defer a.free(bytes);
    @memset(bytes, 0x5a);
    try store.begin();
    try std.testing.expectError(error.Capacity, store.putObject(bytes));
    store.rollback();
    try std.testing.expectEqual(0, store.head.generation);
    try std.testing.expect(!store.transaction);
    try std.testing.expectError(
        error.MissingArtifact,
        store.object(a, .{ .digest = digest(bytes), .bytes = bytes.len }, null),
    );
    // SQLITE_FULL may roll back automatically. The owner stays fenced until
    // reopen; recovery must not turn uncertainty into a fresh admission.
    try std.testing.expect(store.fenced);
    try std.testing.expectError(error.StorageUnavailable, store.begin());
}

test "putContent reports a misnamed reference as InvalidObject and a corrupt row as CorruptState" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    const bytes = "content named by its own digest";
    const resident = "resident object of equal length";
    try std.testing.expectEqual(bytes.len, resident.len);
    const forged = [_]Content{
        .{ .bytes = bytes, .reference = Content.of(resident).reference },
        .{ .bytes = bytes, .reference = .{ .digest = digest(bytes), .bytes = bytes.len + 1 } },
        .{ .bytes = bytes, .reference = Content.of(bytes[0 .. bytes.len - 1]).reference },
    };
    for (forged) |content| {
        try store.begin();
        try std.testing.expectError(error.InvalidObject, store.putContent(content));
        try std.testing.expect(!store.transaction);
        try std.testing.expect(!store.fenced);
        try std.testing.expectError(
            error.MissingArtifact,
            store.object(a, content.reference, null),
        );
    }
    try store.begin();
    const stored = try store.putContent(.of(resident));
    _ = try store.commit("resident-content");
    try store.begin();
    try std.testing.expectError(
        error.InvalidObject,
        store.putContent(.{ .bytes = bytes, .reference = stored }),
    );
    try std.testing.expect(!store.transaction);
    try store.begin();
    try std.testing.expectEqualDeep(Content.of(bytes).reference, try store.putContent(.of(bytes)));
    _ = try store.commit("verified-content");
    for ([_][]const u8{ resident, bytes }) |expected| {
        const actual = try store.object(a, Content.of(expected).reference, null);
        defer a.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
    const location = try store.objectLocation(stored.digest, null);
    var corrupted = try db.openBlob("objects", "body", location.row, true);
    try corrupted.write(&.{resident[0] ^ 1}, 0);
    try corrupted.close();
    try store.begin();
    try std.testing.expectError(error.CorruptState, store.putContent(.of(resident)));
    try std.testing.expect(!store.transaction);
}

test "integrity epochs survive owner appends but require each committed head to be sealed" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    try std.testing.expectError(error.InvalidState, store.publicationEpoch());
    try store.confirmSealed(store.head);
    const epoch = try store.publicationEpoch();
    var facts: std.AutoHashMapUnmanaged(u8, u64) = .empty;
    defer facts.deinit(a);
    try store.rememberValidation(a, &facts, 1);
    for (0..3) |_| {
        try store.begin();
        try std.testing.expectError(error.InvalidState, store.publicationEpoch());
        _ = try store.putObject("unchanged immutable object");
        const head = try store.commit("owner-append");
        try std.testing.expectEqual(epoch, store.integrity_epoch);
        try std.testing.expectError(error.InvalidState, store.publicationEpoch());
        var stale = head;
        stale.generation -= 1;
        try std.testing.expectError(error.InvalidState, store.confirmSealed(stale));
        try store.confirmSealed(head);
        try std.testing.expectEqual(epoch, try store.publicationEpoch());
    }
    try store.begin();
    _ = try store.putObject("unpublished descendant");
    try store.rememberValidation(a, &facts, 1);
    try store.rememberValidation(a, &facts, 2);
    try std.testing.expect(store.acceptsValidation(facts.get(2)));
    store.rollback();
    try std.testing.expect(store.acceptsValidation(facts.get(1)));
    try std.testing.expect(!store.acceptsValidation(facts.get(2)));
    try std.testing.expectEqual(epoch, try store.publicationEpoch());
    store.invalidateIntegrity();
    try std.testing.expect(!store.acceptsValidation(facts.get(1)));
    try std.testing.expectEqual(epoch + 1, store.integrity_epoch);
    try std.testing.expectError(error.InvalidState, store.publicationEpoch());
    store.fence();
    try std.testing.expectEqual(epoch + 2, store.integrity_epoch);
    try std.testing.expectError(error.StorageUnavailable, store.begin());
}

test "projection snapshots exclude writes and release on success rejection and allocation failure" {
    const c = @import("native_c");
    const registry = @import("registry.zig");
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(std.testing.io, &buffer);
    const path = try std.fmt.allocPrintSentinel(
        a,
        "{s}/projection.sqlite",
        .{buffer[0..length]},
        0,
    );
    defer a.free(path);
    const db = try sqlite.Database.open(a, path, true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    try store.begin();
    const ref = try store.putObject("retained");
    _ = try store.commit("fixture");
    try store.confirmSealed(store.head);
    const epoch = try store.publicationEpoch();
    var peer: ?*c.sqlite3 = null;
    try std.testing.expectEqual(
        c.SQLITE_OK,
        c.sqlite3_open_v2(path.ptr, &peer, c.SQLITE_OPEN_READWRITE, null),
    );
    defer std.debug.assert(c.sqlite3_close(peer) == c.SQLITE_OK);
    const binding: registry.ProjectionBinding = .{
        .task = @splat(9),
        .tenant = "tenant",
        .profile = "frozen profile",
        .application = @splat(8),
    };

    try checkProjectionFailures(a, &store, peer, ref, binding, epoch);
    try std.testing.expectEqual(epoch, try store.publicationEpoch());
    // External mutation becomes possible only after the snapshot is released;
    // it must still be rejected by the next authoritative publication fence.
    try std.testing.expectEqual(
        c.SQLITE_OK,
        c.sqlite3_exec(peer, "INSERT INTO objects VALUES(zeroblob(32),x'01')", null, null, null),
    );
    try std.testing.expectError(error.CorruptState, store.begin());
    try std.testing.expect(store.fenced and !store.transaction and !store.projecting);
}

test "projection invalidation prevents returning a usable result" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    const binding: @import("registry.zig").ProjectionBinding = .{
        .task = @splat(9),
        .tenant = "tenant",
        .profile = "profile",
        .application = @splat(8),
    };
    const operation = struct {
        store: *Store,
        pub fn run(this: @This(), ctx: @import("registry.zig").ProjectionContext) !u32 {
            this.store.invalidateIntegrity();
            try std.testing.expectError(
                error.InvalidState,
                ctx.object(.{ .digest = @splat(0), .bytes = 0 }, 0),
            );
            return 42;
        }
    }{ .store = &store };
    var handlers = try @import("registry.zig").Registry.init(a, &.{});
    defer handlers.deinit();
    try std.testing.expectError(
        error.InvalidState,
        store.project(u32, a, handlers, binding, operation),
    );
    try std.testing.expect(!store.projecting and !store.transaction);
    // No leaked SQLite transaction, even when the operation itself succeeded.
    try store.begin();
    store.rollback();
}

test "external SQLite commits fence both validation reuse and the next write transaction" {
    const c = @import("native_c");
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try temporary.dir.realPath(io, &buffer);
    for (0..2) |mode| {
        const path = try std.fmt.allocPrintSentinel(
            a,
            "{s}/external-{d}.sqlite",
            .{ buffer[0..length], mode },
            0,
        );
        defer a.free(path);
        const db = try sqlite.Database.open(a, path, true);
        defer closeTestDatabase(db);
        var store = try Store.init(a, db, true, @splat(7));
        defer store.deinit();
        try store.confirmSealed(store.head);
        const epoch = try store.publicationEpoch();
        // A second raw connection deliberately violates namespace ownership.
        // The production Database wrapper itself still admits one owner only.
        var peer: ?*c.sqlite3 = null;
        try std.testing.expectEqual(
            c.SQLITE_OK,
            c.sqlite3_open_v2(path.ptr, &peer, c.SQLITE_OPEN_READWRITE, null),
        );
        defer std.debug.assert(c.sqlite3_close(peer) == c.SQLITE_OK);
        try store.begin();
        try std.testing.expectEqual(
            c.SQLITE_BUSY,
            c.sqlite3_exec(
                peer,
                "INSERT INTO objects VALUES(zeroblob(32),x'01')",
                null,
                null,
                null,
            ),
        );
        store.rollback();
        try std.testing.expectEqual(epoch, try store.publicationEpoch());
        try std.testing.expectEqual(
            c.SQLITE_OK,
            c.sqlite3_exec(
                peer,
                "INSERT INTO objects VALUES(zeroblob(32),x'01')",
                null,
                null,
                null,
            ),
        );
        if (mode == 0) {
            try std.testing.expectError(error.CorruptState, store.publicationEpoch());
        } else {
            // No prior read poll: begin checks while holding the writer lock.
            try std.testing.expectError(error.CorruptState, store.begin());
        }
        try std.testing.expect(store.fenced and !store.transaction);
        try std.testing.expectEqual(epoch + 1, store.integrity_epoch);
        try std.testing.expectEqual(@as(u64, 0), store.head.generation);
        try std.testing.expectError(error.StorageUnavailable, store.begin());
    }
}

test "a fenced store's connection reads and rolls back but makes nothing durable" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    const staged: Digest = @splat(3);
    const later: Digest = @splat(4);
    const insert = "INSERT INTO unsealed_dispatches(attempt) VALUES(?)";
    try db.exec("BEGIN IMMEDIATE;");
    try db.run(insert, &.{.{ .blob = &staged }});
    store.fence();
    try std.testing.expectError(error.StorageUnavailable, db.exec("COMMIT;"));
    try std.testing.expectError(error.StorageUnavailable, db.run(insert, &.{.{ .blob = &later }}));
    try db.exec("ROLLBACK;");
    try std.testing.expect(!db.inTransaction());
    try std.testing.expectError(error.StorageUnavailable, db.run(insert, &.{.{ .blob = &later }}));
    try std.testing.expectError(error.StorageUnavailable, db.exec(
        "DELETE FROM unsealed_dispatches; DELETE FROM certification;",
    ));
    try std.testing.expect(!try store.dispatchWasUnsealed(staged));
    try std.testing.expect(!try store.dispatchWasUnsealed(later));
}

fn retentionFixtureTask(reference: state.Reference) state.Task {
    var task = std.mem.zeroes(state.Task);
    task.id = @splat(2);
    task.revision = 1;
    task.profile = reference;
    task.image = reference;
    task.input = reference;
    task.checkpoint = reference;
    task.outcome = reference;
    return task;
}

test "typed host roots retain exact dependencies including uninterpreted captures" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    try store.begin();
    const input = try store.putObject("opaque fixture input");
    const raw = try store.putObject("\xff\x00not an interpretable provider response");
    const task = retentionFixtureTask(input);
    try store.putTask(task, null);
    const capture: state.Capture = .{
        .task = task.id,
        .occurrence = @splat(3),
        .attempt = @splat(4),
        .request = input,
        .response = raw,
        .disposition = .complete,
    };
    try store.createRecord(state.Capture, "capture", @splat(4), task.id, capture);
    const captured_body = (try store.recordBytes(a, "capture", @splat(4), task.id)).?;
    defer a.free(captured_body);
    const captured_ref: state.Reference = .{
        .digest = digest(captured_body),
        .bytes = captured_body.len,
    };
    _ = try store.commit("uninterpreted-capture");
    try store.confirmSealed(store.head);
    const epoch = try store.publicationEpoch();
    try std.testing.expectEqual(@as(u64, 3), try store.scalar("SELECT count(*) FROM dependencies"));
    // Retention is private object custody, independent of interpretation or
    // public artifact-disclosure permission.
    try std.testing.expectError(
        error.Constraint,
        db.run("DELETE FROM objects WHERE digest=?", &.{.{ .blob = &raw.digest }}),
    );
    try std.testing.expectError(
        error.Constraint,
        db.run("UPDATE objects SET body=x'00' WHERE digest=?", &.{.{ .blob = &raw.digest }}),
    );
    var wrong = raw;
    wrong.bytes += 1;
    try store.begin();
    try std.testing.expectError(error.Constraint, store.retainReference(captured_ref, wrong));
    store.rollback();
    try std.testing.expectEqual(epoch, try store.publicationEpoch());
    try checkMissingCapture(a, &store, capture, task.id, epoch);
    // Updating the capture index does not release the old audit object's
    // dependencies; both original capture bytes and the new projection remain.
    var projected = capture;
    projected.projection = .{
        .reply = input,
        .objects = .{ .items = &.{raw} },
        .output_tokens = null,
    };
    try store.begin();
    try store.putRecord(state.Capture, "capture", capture.attempt, task.id, projected);
    _ = try store.commit("project-capture");
    try std.testing.expectEqual(@as(u64, 5), try store.scalar("SELECT count(*) FROM dependencies"));
    try std.testing.expectError(
        error.Constraint,
        db.run("DELETE FROM objects WHERE digest=?", &.{.{ .blob = &captured_ref.digest }}),
    );
    const original = try store.object(a, captured_ref, null);
    defer a.free(original);
    try std.testing.expectEqualSlices(u8, captured_body, original);
}

test "occurrence codec retains its digest-only acquired reply" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    try store.begin();
    const input = try store.putObject("request");
    const reply = try store.putObject("reply");
    const task = retentionFixtureTask(input);
    try store.putTask(task, null);
    const saved: occurrence.Occurrence = .{ .id = @splat(
        3,
    ), .task = task.id, .request = input.digest, .request_object = input, .state = .{
        .settled_reply = .{ .attempt = @splat(4), .reply = reply.digest },
    } };
    try store.insertRecord(occurrence.Occurrence, "occurrence", saved.id, task.id, saved);
    _ = try store.commit("acquired-reply");
    try std.testing.expectEqual(@as(u64, 3), try store.scalar("SELECT count(*) FROM dependencies"));
    try std.testing.expectError(
        error.Constraint,
        db.run("DELETE FROM objects WHERE digest=?", &.{.{ .blob = &reply.digest }}),
    );
}

test "registered projection codecs retain nominal references and roll back incomplete closure" {
    const Codec = ProjectionFixtureCodec;
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    try store.begin();
    const child = try store.putObject("retained context history");
    const nominal: Codec.Ref = .{ .digest = child.digest, .bytes = child.bytes };
    var children = [_]Codec.Ref{ nominal, nominal };
    var body: Codec.Body = .{
        .schema = .{ .bytes = "fixture.projection.v1" },
        .children = .{ .items = &children },
        .unrelated = .{ .digest = @splat(1), .bytes = 123 },
    };
    const bytes = try contracts.encodeOwned(Codec.Body, a, body);
    defer a.free(bytes);
    _ = try store.putObject(bytes);
    try store.retainProjection(Codec.decode, &.{bytes});
    _ = try store.commit("context-projection");
    try store.confirmSealed(store.head);
    const epoch = try store.publicationEpoch();
    // Duplicate nominal references coalesce; matching struct shape alone is
    // not enough to claim that the unrelated value is an object dependency.
    try std.testing.expectEqual(@as(u64, 1), try store.scalar("SELECT count(*) FROM dependencies"));
    try std.testing.expectError(
        error.Constraint,
        db.run("DELETE FROM objects WHERE digest=?", &.{.{ .blob = &child.digest }}),
    );
    try std.testing.expectError(
        error.Constraint,
        db.run("UPDATE objects SET body=x'00' WHERE digest=?", &.{.{ .blob = &child.digest }}),
    );
    try checkRejectedProjection(a, &store, &body, &children, nominal, epoch);
    try store.begin();
    try std.testing.expectError(
        error.InvalidProjection,
        store.retainProjection(Codec.forged, &.{bytes}),
    );
    try std.testing.expect(!store.transaction);
    try std.testing.expectEqual(epoch, try store.publicationEpoch());
}

test "old state formats require a fresh namespace without rewriting old records" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    try db.exec(
        "CREATE TABLE meta(singleton INTEGER PRIMARY KEY, format INTE" ++
            "GER, namespace BLOB, generation INTEGER, parent BLOB, head B" ++
            "LOB);",
    );
    const namespace: Digest = @splat(7);
    try db.run(
        "INSERT INTO meta VALUES(1,34,?,0,?,?)",
        &.{ .{ .blob = &namespace }, .{ .blob = &namespace }, .{ .blob = &namespace } },
    );
    try std.testing.expectError(error.UnsupportedStateFormat, Store.init(a, db, false, namespace));
    var query = try db.prepare("SELECT format FROM meta WHERE singleton=1", &.{});
    defer query.deinit();
    try std.testing.expectEqual(.row, try query.step());
    try std.testing.expectEqual(@as(i64, 34), try query.integer(0));
    var tables = try db.prepare("SELECT count(*) FROM sqlite_schema WHERE type='table'", &.{});
    defer tables.deinit();
    try std.testing.expectEqual(.row, try tables.step());
    try std.testing.expectEqual(@as(i64, 1), try tables.integer(0));
}

test "cold retention audit rejects missing dependencies and corrupt bodies" {
    const registry = @import("registry.zig");
    const a = std.testing.allocator;
    var handlers = try registry.Registry.init(a, &.{});
    defer handlers.deinit();
    for (0..4) |scenario| {
        const db = try sqlite.Database.open(a, ":memory:", true);
        defer closeTestDatabase(db);
        var store = try Store.init(a, db, true, @splat(9));
        defer store.deinit();
        try store.begin();
        const input = try store.putObject("shared immutable input");
        const task = retentionFixtureTask(input);
        try store.putTask(task, null);
        const head = try store.commit("fixture");
        try store.confirmSealed(head);
        const statistics = try store.auditRetention(handlers, @splat(0));
        try std.testing.expectEqual(2, statistics.objects);
        try std.testing.expectEqual(1, statistics.edges);
        try std.testing.expectEqual(head.generation, store.sealed_generation.?);
        if (scenario == 0) {
            store.allocator = std.testing.failing_allocator;
            try std.testing.expectError(
                error.OutOfMemory,
                store.auditRetention(handlers, @splat(0)),
            );
            store.allocator = a;
            try std.testing.expect(!store.fenced and !store.transaction);
            try std.testing.expectEqual(head.generation, store.sealed_generation.?);
            continue;
        }
        store.invalidateIntegrity();
        switch (scenario) {
            1 => try db.exec("DELETE FROM dependencies"),
            2 => try db.exec("UPDATE dependencies SET child_bytes=child_bytes+1"),
            3 => {
                try db.exec("DROP TRIGGER retained_object_immutable");
                try db.run("UPDATE objects SET body=? WHERE digest=?", &.{ .{
                    .blob = "altered immutable data",
                }, .{ .blob = &input.digest } });
            },
            else => unreachable,
        }
        try std.testing.expectError(error.CorruptState, store.auditRetention(handlers, @splat(0)));
        try std.testing.expect(store.fenced);
        try std.testing.expect(!store.transaction);
    }
}

test "a warm retention audit reads the stored body even for a cached task" {
    const a = std.testing.allocator;
    var handlers = try @import("registry.zig").Registry.init(a, &.{});
    defer handlers.deinit();
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(9));
    defer store.deinit();
    try store.begin();
    const task = retentionFixtureTask(try store.putObject("shared immutable input"));
    try store.putTask(task, null);
    try store.confirmSealed(try store.commit("cache fixture"));
    const first = try store.taskBytes(a, task.id);
    defer a.free(first);
    try db.exec("DROP TRIGGER retained_object_immutable");
    try db.exec(
        "UPDATE objects SET body=zeroblob(length(body)) WHERE digest IN (SELECT body FROM tasks)",
    );
    const cached = try store.taskBytes(a, task.id);
    defer a.free(cached);
    try std.testing.expectEqualSlices(u8, first, cached);
    try std.testing.expectError(error.CorruptState, store.auditRetention(handlers, @splat(0)));
    try std.testing.expect(store.fenced);
    try std.testing.expectEqual(0, store.object_cache.entries.count());
}

test "fresh and duplicate byte slices each hash once and a rolled back read is evicted" {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(9));
    defer store.deinit();
    const body = "counted object bytes";
    const observation = @import("protean_content").observation;
    observation.watch(&.{body});
    defer observation.watch(&.{});
    try store.begin();
    const reference = try store.putObject(body);
    try std.testing.expectEqual(1, observation.observed(0));
    try std.testing.expectEqual(reference, try store.putObject(body));
    try std.testing.expectEqual(2, observation.observed(0));
    for (0..2) |_| {
        const bytes = try store.object(a, reference, null);
        defer a.free(bytes);
        try std.testing.expectEqualStrings(body, bytes);
    }
    try std.testing.expectEqual(3, observation.observed(0));
    try std.testing.expectError(error.Capacity, store.acquiredObject(a, reference.digest, 1));
    store.rollback();
    try std.testing.expectError(error.MissingArtifact, store.object(a, reference, null));
}

fn closeTestDatabase(db: *sqlite.Database) void {
    db.close() catch |err| {
        std.log.err("test database close failed: {s}", .{@errorName(err)});
    };
    db.destroy() catch |err| {
        std.log.err("test database destroy failed: {s}", .{@errorName(err)});
    };
}

fn writeLargeObjects(
    a: std.mem.Allocator,
    path: []const u8,
    bytes: []u8,
    sizes: []const usize,
    references: []state.Reference,
) !void {
    const fixture_bytes = bytes.len;
    const db = try sqlite.Database.open(a, path, true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    try std.testing.expect(try db.blobLimit() > fixture_bytes);
    try std.testing.expect(
        try store.scalar("PRAGMA max_page_count") > 256 * 1024 * 1024 / 4096,
    );
    for (sizes, references) |size, *reference| {
        try store.begin();
        reference.* = try store.putObject(bytes[0..size]);
        try std.testing.expectEqualDeep(reference.*, try store.putObject(bytes[0..size]));
        _ = try store.commit("large-object");
    }
    bytes[0] ^= 1;
    try store.begin();
    const rolled_back = try store.putObject(bytes[0 .. 9 * 1024 * 1024]);
    store.rollback();
    try std.testing.expectError(
        error.MissingArtifact,
        store.object(a, rolled_back, fixture_bytes),
    );
    bytes[0] ^= 1;
    const invalid: state.Reference = .{ .digest = digest("expected"), .bytes = 8 };
    var bad_source = struct {
        pub fn read(_: *@This(), target: []u8) !void {
            @memset(target, 0);
        }
    }{};
    try store.begin();
    try std.testing.expectError(error.InvalidObject, store.acquireObject(invalid, &bad_source));
    try std.testing.expect(!store.transaction);
    try std.testing.expectError(
        error.InvalidState,
        store.commit("must-not-publish-invalid-object"),
    );
    try std.testing.expectError(error.MissingArtifact, store.object(a, invalid, fixture_bytes));
}

fn readLargeObjects(
    a: std.mem.Allocator,
    path: []const u8,
    bytes: []u8,
    sizes: []const usize,
    references: []state.Reference,
) !void {
    const fixture_bytes = bytes.len;
    const db = try sqlite.Database.open(a, path, false);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, false, @splat(7));
    defer store.deinit();
    for (sizes, references) |size, reference| {
        const actual = try store.object(a, reference, fixture_bytes);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, bytes[0..size], actual);
    }
    const largest = references[references.len - 1];
    var range: [127]u8 = undefined;
    try store.objectRange(largest, 65500, &range);
    try std.testing.expectEqualSlices(u8, bytes[65500..][0..range.len], &range);
    try store.objectRange(largest, largest.bytes, &.{});
    try std.testing.expectError(
        error.InvalidParams,
        store.objectRange(largest, largest.bytes, &range),
    );
    try std.testing.expectError(error.Capacity, store.object(a, largest, fixture_bytes - 1));
    store.invalidateIntegrity();
    try store.begin();
    const location = try store.objectLocation(largest.digest, fixture_bytes);
    var blob = try db.openBlob("objects", "body", location.row, true);
    try blob.write(&.{0xff}, fixture_bytes - 1);
    try blob.close();
    _ = try store.commit("corrupt-last-byte");
    // Corruption outside the requested range must still be rejected.
    try std.testing.expectError(error.CorruptState, store.objectRange(largest, 0, &range));
    try std.testing.expectError(error.CorruptState, store.objectRange(largest, 0, &.{}));
    try std.testing.expectError(error.CorruptState, store.object(a, largest, fixture_bytes));
    try std.testing.expect(store.fenced);
    try std.testing.expectError(error.StorageUnavailable, store.begin());
}

fn reopenCorruptObject(a: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    // Reopening does not make corrupt bytes valid: duplicate admission
    // still checks the entire stored object before trusting it.
    const db = try sqlite.Database.open(a, path, false);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, false, @splat(7));
    defer store.deinit();
    try store.begin();
    try std.testing.expectError(error.CorruptState, store.putObject(bytes));
    store.rollback();
}

const ProjectionSnapshotCheck = struct {
    const c = @import("native_c");
    const registry = @import("registry.zig");
    store: *Store,
    peer: ?*c.sqlite3,
    reference: state.Reference,
    failure: ?anyerror,
    pub fn run(this: @This(), ctx: registry.ProjectionContext) !void {
        try std.testing.expectEqual(@as(state.TaskId, @splat(9)), ctx.task);
        try std.testing.expectEqualStrings("tenant", ctx.tenant);
        try std.testing.expectEqualStrings("frozen profile", ctx.profile);
        try std.testing.expectEqual(@as(Digest, @splat(8)), ctx.application.?);
        const bytes = try ctx.object(this.reference, 8);
        defer ctx.allocator.free(bytes);
        try std.testing.expectEqualStrings("retained", bytes);
        try std.testing.expectError(error.Busy, this.store.begin());
        try std.testing.expectError(error.Busy, this.store.putObject("unpublished"));
        try std.testing.expectError(error.Busy, this.store.commit("forbidden"));
        try std.testing.expectEqual(
            c.SQLITE_BUSY,
            c.sqlite3_exec(
                this.peer,
                "INSERT INTO objects VALUES(zeroblob(32),x'01')",
                null,
                null,
                null,
            ),
        );
        if (this.failure) |failure| return failure;
    }
};

fn checkMissingCapture(
    a: std.mem.Allocator,
    store: *Store,
    capture: state.Capture,
    task_id: state.TaskId,
    epoch: u64,
) !void {
    // A missing child aborts publication and all previously inserted edges
    // from the same attempt. An already committed ancestor stays usable.
    var missing = capture;
    missing.attempt = @splat(5);
    missing.response = .{ .digest = @splat(9), .bytes = 1 };
    const missing_body = try contracts.encodeOwned(state.Capture, a, missing);
    defer a.free(missing_body);
    try store.begin();
    try std.testing.expectError(
        error.Constraint,
        store.createRecord(state.Capture, "capture", missing.attempt, task_id, missing),
    );
    try std.testing.expect(!store.transaction);
    try std.testing.expectEqual(@as(u64, 3), try store.scalar("SELECT count(*) FROM dependencies"));
    try std.testing.expect((try store.recordBytes(a, "capture", missing.attempt, task_id)) == null);
    try std.testing.expectError(
        error.MissingArtifact,
        store.object(a, .{ .digest = digest(missing_body), .bytes = missing_body.len }, null),
    );
    try std.testing.expectEqual(epoch, try store.publicationEpoch());
}

const ProjectionFixtureCodec = struct {
    const registry = @import("registry.zig");
    const Ref = struct { digest: [32]u8, bytes: u64 };
    const Lookalike = struct { digest: [32]u8, bytes: u64 };
    const Body = struct {
        schema: contracts.Utf8,
        children: contracts.Vector(Ref, null),
        unrelated: Lookalike,
    };
    fn decode(a: std.mem.Allocator, objects: []const []const u8) ![]registry.Dependency {
        var references: registry.ProjectionReferences = .{ .allocator = a };
        defer references.deinit();
        for (objects) |bytes| try references.object(Body, Ref, bytes, "fixture.projection.v1");
        return references.finish();
    }
    fn forged(a: std.mem.Allocator, _: []const []const u8) ![]registry.Dependency {
        const edges = try a.alloc(registry.Dependency, 1);
        edges[0] = .{
            .parent = .{ .digest = @splat(9), .bytes = 1 },
            .child = .{ .digest = @splat(8), .bytes = 1 },
        };
        return edges;
    }
};

fn checkRejectedProjection(
    a: std.mem.Allocator,
    store: *Store,
    body: *ProjectionFixtureCodec.Body,
    children: []ProjectionFixtureCodec.Ref,
    nominal: ProjectionFixtureCodec.Ref,
    epoch: u64,
) !void {
    const Codec = ProjectionFixtureCodec;
    for (0..3) |case| {
        children[1] = nominal;
        body.schema.bytes = "fixture.projection.v1";
        switch (case) {
            0 => children[1].bytes += 1,
            1 => children[1].digest = @splat(3),
            2 => body.schema.bytes = "fixture.projection.v0",
            else => unreachable,
        }
        const rejected = try contracts.encodeOwned(Codec.Body, a, body.*);
        defer a.free(rejected);
        try store.begin();
        const reference = try store.putObject(rejected);
        if (case < 2) {
            try std.testing.expectError(
                error.Constraint,
                store.retainProjection(Codec.decode, &.{rejected}),
            );
        } else {
            try std.testing.expectError(
                error.InvalidProjection,
                store.retainProjection(Codec.decode, &.{rejected}),
            );
        }
        try std.testing.expect(!store.transaction);
        try std.testing.expectEqual(
            @as(u64, 1),
            try store.scalar("SELECT count(*) FROM dependencies"),
        );
        try std.testing.expectError(error.MissingArtifact, store.object(a, reference, null));
        try std.testing.expectEqual(epoch, try store.publicationEpoch());
    }
}

fn checkProjectionFailures(
    a: std.mem.Allocator,
    store: *Store,
    peer: ?*@import("native_c").sqlite3,
    ref: state.Reference,
    binding: @import("registry.zig").ProjectionBinding,
    epoch: u64,
) !void {
    const c = @import("native_c");
    const registry = @import("registry.zig");
    for ([_]?anyerror{ null, error.InvalidContext, error.OutOfMemory }) |failure| {
        for ([_]bool{ false, true }) |inside_import| {
            if (inside_import) try store.begin();
            var handlers = try registry.Registry.init(a, &.{});
            defer handlers.deinit();
            const result = store.project(void, a, handlers, binding, ProjectionSnapshotCheck{
                .store = store,
                .peer = peer,
                .reference = ref,
                .failure = failure,
            });
            if (failure) |expected| try std.testing.expectError(expected, result) else try result;
            try std.testing.expectEqual(inside_import, store.transaction);
            try std.testing.expect(!store.projecting and !store.fenced);
            try std.testing.expectEqual(epoch, store.integrity_epoch);
            if (inside_import) {
                // A borrowed transaction survives both ordinary rejection and
                // allocator failure, and is writable again after projection.
                _ = try store.putObject("unpublished");
                store.rollback();
            } else {
                try std.testing.expectEqual(
                    c.SQLITE_OK,
                    c.sqlite3_exec(peer, "BEGIN IMMEDIATE; ROLLBACK;", null, null, null),
                );
            }
        }
    }
}

test "record digests match the Horos record encoding hashed by std, including declared tag values" {
    const data = @import("horos_data");
    const evaluator = @import("protean_evaluator");
    const Driver = evaluator.Driver;
    const Oracle = struct {
        fn expect(comptime T: type, value: T) !void {
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            var writer: data.wire.Writer = .{ .hasher = &hash };
            try data.record.writeAlloc(T, std.testing.allocator, value, &writer);
            try std.testing.expectEqual(hash.finalResult(), evaluator.recordDigest(T, value));
        }
    };
    const Control = data.invocation.Control;
    const repeated: [1031]u8 = @splat(0x5a);
    for ([_][]const u8{ "", "reply bytes", repeated[0..200], &repeated }) |bytes| {
        try Oracle.expect(Control, .{ .reply = bytes });
        try Oracle.expect(Control, .{ .cancel = .{ .text = bytes } });
        try Oracle.expect(Control, .{ .cancel = .{ .bytes = bytes } });
    }
    try Oracle.expect(Control, .none);
    try Oracle.expect(Control, .resume_yield);
    const Wide = enum(u64) { a = 127, b = 128, c = 16383, d = 16384, e = std.math.maxInt(u64) };
    inline for (comptime std.enums.values(Wide)) |tag| try Oracle.expect(Wide, tag);
    const Open = enum(u8) { first = 255, second = 1, _ };
    for ([_]Open{ .first, .second, @fromBackingInt(128) }) |tag| try Oracle.expect(Open, tag);
    const Tag = enum(u16) { later = 300, earlier = 2 };
    const Tagged = union(Tag) { later: []const u8, earlier: u64 };
    try Oracle.expect(Tagged, .{ .later = "payload" });
    try Oracle.expect(Tagged, .{ .earlier = 1 << 40 });
    const Fact = @import("tasks/types.zig").CompilerFact;
    const Reference = state.Reference;
    const Context = struct { execution: Driver.Segment, guest_work: u64, outcome: Reference };
    const naturals = [_]u64{ 0, 1, 127, 128, 16383, 16384, 1 << 40, std.math.maxInt(u64) };
    for (naturals, 0..) |count, index| {
        const segment: Driver.Segment = .{
            .input = .{ .digest = @splat(1), .bytes = count },
            .image = .{ .digest = @splat(2), .bytes = naturals[naturals.len - 1 - index] },
            .runtime = @splat(3),
            .initial = index % 2 == 0,
            .control = @splat(4),
            .quantum = count,
        };
        try Oracle.expect(Driver.Segment, segment);
        try Oracle.expect(Context, .{
            .execution = segment,
            .guest_work = count,
            .outcome = .{ .digest = @splat(5), .bytes = count },
        });
        inline for (comptime std.enums.values(@FieldType(Fact, "kind"))) |kind| {
            try Oracle.expect(Fact, .{
                .kind = kind,
                .input = .{ .digest = @splat(6), .bytes = count },
                .output = .{ .digest = @splat(7), .bytes = count },
                .context = @splat(@truncate(index)),
            });
        }
    }
    for ([_][]const u8{ "", "abc", &repeated }) |bytes| {
        const named = evaluator.referenceOf(bytes);
        var expected: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &expected, .{});
        try std.testing.expectEqual(expected, named.digest);
        try std.testing.expectEqual(bytes.len, named.bytes);
    }
}

fn testBatchHead(labels: []const []const u8) !Head {
    const a = std.testing.allocator;
    const db = try sqlite.Database.open(a, ":memory:", true);
    defer closeTestDatabase(db);
    var store = try Store.init(a, db, true, @splat(7));
    defer store.deinit();
    try store.confirmSealed(store.head);
    for (labels) |label| {
        try store.begin();
        try store.stage(label);
        try std.testing.expectEqual(0, store.head.generation);
        try std.testing.expectError(error.InvalidState, store.confirmSealed(store.head));
        try std.testing.expectError(error.InvalidState, store.publicationEpoch());
    }
    const head = try store.flush();
    try std.testing.expectEqual(1, head.generation);
    try store.confirmSealed(head);
    return head;
}

test "each durable generation binds the order and boundaries of its transitions" {
    const head = try testBatchHead(&.{ "ab", "c" });
    const regrouped = try testBatchHead(&.{ "a", "bc" });
    const reordered = try testBatchHead(&.{ "c", "ab" });
    try std.testing.expectEqual(head, try testBatchHead(&.{ "ab", "c" }));
    try std.testing.expectEqual(head.parent, regrouped.parent);
    try std.testing.expectEqual(head.parent, reordered.parent);
    try std.testing.expect(!contracts.eql(head.digest, regrouped.digest));
    try std.testing.expect(!contracts.eql(head.digest, reordered.digest));
}
