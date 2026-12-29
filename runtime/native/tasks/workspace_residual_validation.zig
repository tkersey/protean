const Cleanup = @import("../store.zig").Cleanup;
const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const json = @import("../json.zig");
const workspace = @import("../workspace_state.zig");
const build_job = @import("../workspace_build.zig");
const wp = @import("../workspace_projection.zig");
const task_types = @import("types.zig");
const turn_verdict = @import("turn_verdict.zig");
const CompilerReadPosition = task_types.CompilerReadPosition;
const WorkspaceAdmission = task_types.WorkspaceAdmission;
const operation = task_types.operation;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const controllerAt = Controller.controllerAt;
        const occurrenceImage = Root.occurrenceImage;
        const record = Records.record;
        const store = Lifecycle.store;
        const validateControllerReadCut = Replay.validateControllerReadCut;
        const validateResidualObservation = Residuals.validateResidualObservation;
        const workspaceInterruptedAt = Access.workspaceInterruptedAt;
        const Grant = @import("cleanup_grant.zig").Operations(Types, Self);
        const Obligation = @import("controller_obligation.zig").Operations(Types, Self);
        const Residuals = @import("controller_residuals.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const Worker = @import("worker_execution.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Replay = @import("workspace_replay.zig").Operations(Types, Self);
        pub fn workspacePublicationAt(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            id: state.Digest,
            watermark: u64,
        ) !u64 {
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.seq<=? ORDER BY e.seq DESC",
                &.{ .{ .blob = &task_id }, .{
                    .integer = std.math.cast(i64, watermark) orelse return error.InvalidArchive,
                } },
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer saved.deinit();
                for (saved.value.workspace_publications.items) |item| if (std.meta.eql(
                    item.work,
                    id,
                )) return saved.value.seq;
            }
            return error.InvalidArchive;
        }
        pub fn residualPublicationAt(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            id: state.Digest,
            watermark: u64,
        ) !state.ControllerResidualObservation {
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.seq<=? ORDER BY e.seq DESC",
                &.{ .{ .blob = &task_id }, .{
                    .integer = std.math.cast(i64, watermark) orelse return error.InvalidArchive,
                } },
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer saved.deinit();
                for (saved.value.subject_publications.items) |subject| {
                    const item = subject.residualOf() orelse continue;
                    if (contracts.eql(item.value.id, id)) return item.value;
                }
            }
            return error.InvalidArchive;
        }
        fn residualWaitReadyAt(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
            watermark: u64,
        ) !bool {
            var waiting =
                try record(self, workspace.Wait, a, "workspace_wait", id, parent.id);
            defer waiting.deinit();
            if (try workspaceInterruptedAt(self, a, parent.id, watermark)) return true;
            for (waiting.value.selection.works.items) |ref| {
                const work = try wp.identity(ref, .work);
                const seq = try workspacePublicationAt(self, a, parent.id, work, watermark);
                if (seq > waiting.value.selection.after) return true;
                var query = try store(self).database.prepare(
                    "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                        "ERE e.task=? AND e.seq=?",
                    &.{ .{ .blob = &parent.id }, .{ .integer = @intCast(seq) } },
                );
                defer query.deinit();
                if (try query.step() != .row) return error.InvalidArchive;
                var saved = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer saved.deinit();
                for (saved.value.workspace_publications.items) |item| if (std.meta.eql(
                    item.work,
                    work,
                )) {
                    if (item.control.outcome == .completed or item.control.outcome == .failed or
                        item.control.outcome == .cancelled)
                        return true;
                };
            }
            return false;
        }
        fn residualRecoveryAt(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
            revision: u64,
        ) !bool {
            var query = try store(self).database.prepare(
                "SELECT o.body FROM records r JOIN objects o ON o.digest=r.body W" ++
                    "HERE r.task=? AND r.kind='reconciliation'",
                &.{.{ .blob = &parent.id }},
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(state.Reconciliation, a, try query.bytes(0));
                defer saved.deinit();
                if (saved.value.admission_revision == revision and std.meta.eql(
                    saved.value.occurrence,
                    id,
                ) and saved.value.owner_epoch != null) return true;
            }
            return false;
        }
        fn residualRecoveredAt(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: occurrence.Occurrence,
            revision: u64,
        ) !bool {
            const attempt = switch (pending.state) {
                .captured, .not_sent => |value| value.id,
                .settled_reply => |value| value.attempt,
                else => return error.InvalidArchive,
            };
            var query = try store(self).database.prepare(
                "SELECT o.body FROM records r JOIN objects o ON o.digest=r.body W" ++
                    "HERE r.task=? AND r.kind='reconciliation'",
                &.{.{ .blob = &parent.id }},
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(state.Reconciliation, a, try query.bytes(0));
                defer saved.deinit();
                const value = saved.value;
                if (!std.meta.eql(value.occurrence, pending.id) or !std.meta.eql(
                    value.attempt,
                    attempt,
                ) or value.admission_revision > revision) continue;
                const matches = switch (pending.state) {
                    .captured => blk: {
                        if (value.outcome == .capture_admitted) break :blk true;
                        if (value.outcome != .reply_settled) break :blk false;
                        const ref = value.previous orelse break :blk false;
                        var previous = try contracts.decodeOwned(
                            state.Reconciliation,
                            a,
                            try store(self).object(a, ref, null),
                        );
                        defer previous.deinit();
                        break :blk std.meta.eql(previous.value.id, value.id) and
                            std.meta.eql(previous.value.task, parent.id) and std.meta.eql(
                            previous.value.occurrence,
                            pending.id,
                        ) and std.meta.eql(previous.value.attempt, attempt) and
                            previous.value.outcome == .capture_admitted;
                    },
                    .not_sent => value.outcome == .not_sent,
                    .settled_reply => |reply| value.outcome == .reply_settled and
                        std.meta.eql(value.outcome.reply_settled.digest, reply.reply),
                    else => unreachable,
                };
                if (matches) return true;
            }
            return false;
        }
        const ResidualDeliveryValidation = residualDeliveryValidationType();
        fn residualDeliveryValidationType() type {
            return struct {
                self: *Self,
                a: std.mem.Allocator,
                parent: state.Task,
                before: occurrence.Occurrence,
                after: occurrence.Occurrence,
                revision: u64,
                binding: occurrence.Binding,
                fn run(ctx: *@This()) !void {
                    if (std.meta.eql(ctx.before, ctx.after)) return;
                    ctx.binding = .{
                        .id = ctx.before.id,
                        .task = ctx.parent.id,
                        .residual = ctx.before.residual,
                        .request = ctx.before.request,
                    };
                    const expected = switch (ctx.after.state) {
                        .dispatching => |attempt| occurrence.dispatch(
                            ctx.before,
                            ctx.binding,
                            attempt.id,
                            .preserve,
                        ) catch return error.InvalidArchive,
                        .awaiting => |waiting| occurrence.awaiting(
                            ctx.before,
                            ctx.binding,
                            waiting,
                            .preserve,
                        ) catch return error.InvalidArchive,
                        .unknown => |attempt| occurrence.unknown(
                            ctx.before,
                            ctx.binding,
                            attempt.id,
                        ) catch return error.InvalidArchive,
                        .not_sent => |attempt| try ctx.deliveryNotSent(attempt),
                        .captured => |attempt| try ctx.deliveryCaptured(attempt),
                        .refused => |attempt| occurrence.refused(
                            ctx.before,
                            ctx.binding,
                            attempt.id,
                        ) catch return error.InvalidArchive,
                        .settled_reply => |reply| try ctx.deliverySettledReply(reply),
                        .ready, .admitted => return error.InvalidArchive,
                    };
                    if (!std.meta.eql(expected, ctx.after)) return error.InvalidArchive;
                }

                fn deliveryNotSent(
                    ctx: *@This(),
                    attempt: @FieldType(@FieldType(occurrence.Occurrence, "state"), "not_sent"),
                ) !occurrence.Occurrence {
                    if (ctx.before.state == .unknown) {
                        if (!try residualRecoveredAt(
                            ctx.self,
                            ctx.a,
                            ctx.parent,
                            ctx.after,
                            ctx.revision,
                        )) return error.InvalidArchive;
                        return occurrence.recoveredNotSent(
                            ctx.before,
                            ctx.binding,
                            attempt.id,
                        ) catch return error.InvalidArchive;
                    }
                    return occurrence.notSent(ctx.before, ctx.binding, attempt.id) catch
                        return error.InvalidArchive;
                }

                fn deliveryCaptured(
                    ctx: *@This(),
                    attempt: @FieldType(@FieldType(occurrence.Occurrence, "state"), "captured"),
                ) !occurrence.Occurrence {
                    if (ctx.before.state == .unknown) {
                        if (!try residualRecoveredAt(
                            ctx.self,
                            ctx.a,
                            ctx.parent,
                            ctx.after,
                            ctx.revision,
                        )) return error.InvalidArchive;
                        return occurrence.recoveredCapture(
                            ctx.before,
                            ctx.binding,
                            attempt.id,
                        ) catch return error.InvalidArchive;
                    }
                    return occurrence.captured(ctx.before, ctx.binding, attempt.id) catch
                        return error.InvalidArchive;
                }

                fn deliverySettledReply(
                    ctx: *@This(),
                    reply: @FieldType(@FieldType(occurrence.Occurrence, "state"), "settled_reply"),
                ) !occurrence.Occurrence {
                    if (reply.answer) |answer| return occurrence.answered(
                        ctx.before,
                        ctx.binding,
                        answer.question,
                        answer.pending_digest,
                        answer.digest,
                        reply.reply,
                        .preserve,
                    ) catch return error.InvalidArchive;
                    var dispatched = ctx.before;
                    if (ctx.before.state == .ready) {
                        dispatched = occurrence.dispatch(
                            ctx.before,
                            ctx.binding,
                            reply.attempt,
                            .preserve,
                        ) catch return error.InvalidArchive;
                    } else if (ctx.before.state == .unknown and !try residualRecoveredAt(
                        ctx.self,
                        ctx.a,
                        ctx.parent,
                        ctx.after,
                        ctx.revision,
                    )) return error.InvalidArchive;
                    return occurrence.acquired(
                        dispatched,
                        ctx.binding,
                        reply.attempt,
                        reply.reply,
                    ) catch return error.InvalidArchive;
                }
            };
        }
        pub const History = struct {
            publication: ?state.ResidualPublication = null,
            sequence: u64 = 0,
            authorized: ?state.Digest = null,
            turn: turn_verdict.TurnHistory = .{},

            pub fn beforePublication(
                history: *const History,
                self: *Self,
                a: std.mem.Allocator,
                parent: state.Task,
                item: state.ResidualPublication,
                watermark: u64,
            ) !state.ResidualPublication {
                var before = history.publication orelse return error.InvalidArchive;
                const prior = before.occurrence orelse return before;
                const next = item.occurrence orelse return before;
                if (!contracts.eql(prior.id, next.id) or prior.workspace_cut != null)
                    return before;
                const waiting = item.value.blocker == .waiting_workspace and
                    before.value.schedule == .queued;
                const cut = next.workspace_cut orelse if (waiting) watermark else return before;
                if (prior.residual == null or before.value.schedule != .queued or
                    cut < history.sequence or cut > watermark) return error.InvalidArchive;
                const ready = Cleanup.cutAt(prior, cut) catch return error.InvalidArchive;
                try requireBoundary(self, parent.id, cut);
                if (next.state != .settled_reply) {
                    if (next.state != .ready) return error.InvalidArchive;
                    try requireMembership(self, a, parent, ready, next.workspace_cut != null);
                }
                if (next.workspace_cut != null) before.occurrence = ready;
                return before;
            }

            fn requireBoundary(self: *Self, task: state.TaskId, cut: u64) !void {
                var query = try store(self).database.prepare(
                    "SELECT 1 FROM events e LEFT JOIN events n ON n.task=e.task " ++
                        "AND n.seq=e.seq+1 WHERE e.task=? AND e.seq=? " ++
                        "AND (n.seq IS NULL OR e.revision<n.revision)",
                    &.{ .{ .blob = &task }, .{
                        .integer = std.math.cast(i64, cut) orelse return error.InvalidArchive,
                    } },
                );
                defer query.deinit();
                if (try query.step() != .row) return error.InvalidArchive;
            }

            fn requireMembership(
                self: *Self,
                a: std.mem.Allocator,
                parent: state.Task,
                ready: occurrence.Occurrence,
                expected_missing: bool,
            ) !void {
                const bytes = try store(self).object(a, ready.request_object, null);
                defer a.free(bytes);
                var request = try data.invocation.decode(data.invocation.Request, a, bytes);
                defer request.deinit();
                const entry = try self.handlers.resolve(
                    request.value,
                    try occurrenceImage(self, a, parent, ready),
                );
                if (entry.declaration.kind != .workspace or entry.declaration.inference or
                    entry.controller_envelope) return error.InvalidArchive;
                var missing = false;
                const payload = request.value.binding.payload;
                var command =
                    try Access.authorizeAt(self, a, parent, ready, entry, payload, &missing);
                defer command.deinit();
                if (missing != expected_missing) return error.InvalidArchive;
            }

            pub fn requireWake(history: *const History, item: state.ResidualPublication) !void {
                var expected = history.publication orelse return error.InvalidArchive;
                if (expected.value.schedule != .parked or
                    expected.value.blocker != .waiting_workspace) return error.InvalidArchive;
                expected.value.schedule = .queued;
                expected.value.blocker = null;
                if (!contracts.eql(expected, item)) return error.InvalidArchive;
            }
        };

        pub fn validateResidualPublication(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            event_value: state.Event,
            item: state.ResidualPublication,
            history: *History,
            command: ?workspace.PublicationCommand,
            admission: ?WorkspaceAdmission,
        ) !?state.Digest {
            var validation = ResidualPublicationValidation{
                .self = self,
                .a = a,
                .parent = parent,
                .event_value = event_value,
                .item = item,
                .history = history,
                .command = command,
                .admission = admission,
                .value = item.value,
                .expected = undefined,
            };
            try validation.run();
            if (item.value.schedule != .parked) history.turn.hold = .open;
            history.publication = item;
            history.sequence = event_value.seq;
            history.authorized = validation.authorized;
            return validation.recording;
        }
        const ResidualPublicationValidation = residualPublicationValidationType();
        fn residualPublicationValidationType() type {
            return struct {
                self: *Self,
                a: std.mem.Allocator,
                parent: state.Task,
                event_value: state.Event,
                item: state.ResidualPublication,
                history: *History,
                command: ?workspace.PublicationCommand,
                admission: ?WorkspaceAdmission,
                value: state.ControllerResidualObservation,
                expected: state.ControllerResidualObservation,
                recording: ?state.Digest = null,
                authorized: ?state.Digest = null,
                fn run(ctx: *@This()) !void {
                    if (!std.meta.eql(ctx.value.task, ctx.parent.id)) return error.InvalidArchive;
                    try ctx.occurrenceIdentity();
                    if (ctx.history.publication != null) {
                        if (ctx.event_value.seq <= ctx.history.sequence)
                            return error.InvalidArchive;
                        const before = try ctx.history.beforePublication(
                            ctx.self,
                            ctx.a,
                            ctx.parent,
                            ctx.item,
                            ctx.event_value.seq - 1,
                        );
                        if (ctx.command == null and ctx.history.turn.hold != .open and
                            (ctx.value.execution_revision != before.value.execution_revision or
                                !contracts.eql(before.cut, ctx.item.cut)))
                            return error.InvalidArchive;
                        if (ctx.value.execution_revision == before.value.execution_revision)
                            try ctx.history.turn.stamp(before.cut, ctx.item.cut)
                        else if (ctx.command == null)
                            ctx.history.turn = .{};
                        if (before.value.outcome_kind == .completed or
                            before.value.outcome_kind == .failed or
                            before.value.outcome_kind == .cancelled)
                            return error.InvalidArchive;
                        ctx.expected = before.value;
                        if (ctx.command) |selected| switch (selected) {
                            .lift => |lift| try ctx.lifted(before, lift),
                            else => try ctx.selectedCommand(before, selected),
                        } else try ctx.progress(before);
                    } else {
                        try ctx.initialPublication();
                    }
                }

                fn occurrenceIdentity(ctx: *@This()) !void {
                    if (ctx.item.occurrence) |pending| {
                        const residual = if (ctx.value.cancellation_applied) ctx.value.id else null;
                        if (!std.meta.eql(ctx.value.current_occurrence, pending.id) or
                            !std.meta.eql(pending.task, ctx.parent.id) or pending.work != null or
                            !contracts.eql(pending.residual, residual)) return error.InvalidArchive;
                        if (pending.state == .awaiting and (pending.residual == null or
                            ctx.value.schedule != .parked or ctx.value.blocker != null))
                            return error.InvalidArchive;
                        var current = try Records.read(
                            ctx.self,
                            ctx.a,
                            .occurrence,
                            pending.id,
                            ctx.parent.id,
                        );
                        defer current.deinit();
                        occurrence.current(current.value, pending.binding(ctx.parent.id)) catch
                            return error.InvalidArchive;
                        if (!contracts.eql(
                            pending.request_object,
                            current.value.request_object,
                        )) return error.InvalidArchive;
                        if ((pending.state != .ready or pending.workspace_cut != null) and
                            pending.workspace_cut != current.value.workspace_cut)
                            return error.InvalidArchive;
                        if (occurrence.settled(pending.state)) |reply| {
                            if (!contracts.eql(occurrence.settled(current.value.state), reply))
                                return error.InvalidArchive;
                        }
                    } else if (ctx.value.current_occurrence != null) return error.InvalidArchive;
                }

                fn eventsBefore(ctx: *@This(), first: u64) !@import("../sqlite.zig").Statement {
                    return store(ctx.self).database.prepare(
                        "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body " ++
                            "WHERE e.task=? AND e.seq>=? AND e.seq<? ORDER BY e.seq",
                        &.{
                            .{ .blob = &ctx.parent.id },
                            .{ .integer = std.math.cast(i64, first) orelse
                                return error.InvalidArchive },
                            .{ .integer = std.math.cast(i64, ctx.event_value.seq) orelse
                                return error.InvalidArchive },
                        },
                    );
                }

                fn inheritedOccurrence(
                    ctx: *@This(),
                    original: state.ControllerSuccession,
                ) !void {
                    const pending = ctx.item.occurrence orelse return error.InvalidArchive;
                    const admitted = original.operator_admission orelse {
                        if (pending.state != .ready) return error.InvalidArchive;
                        return;
                    };
                    var expected = admitted.occurrence;
                    if (expected.state == .not_sent) {
                        var query = try ctx.eventsBefore(admitted.event);
                        defer query.deinit();
                        while (try query.step() == .row) {
                            const a = ctx.self.allocator;
                            const body = try query.bytes(0);
                            var event = try contracts.decodeOwned(state.Event, a, body);
                            defer event.deinit();
                            if (event.value.kind != .resumed) continue;
                            const binding = expected.binding(ctx.parent.id);
                            expected = occurrence.rearm(expected, binding) catch
                                return error.InvalidArchive;
                            break;
                        }
                    }
                    if (!contracts.eql(pending, expected)) return error.InvalidArchive;
                }

                fn initialPublication(ctx: *@This()) !void {
                    if (ctx.event_value.kind != .controller or
                        ctx.item.cut != null or
                        ctx.command != null or
                        ctx.value.execution_revision == 0 or
                        ctx.value.control_revision != 1 or
                        ctx.value.cancellation_applied or
                        ctx.value.schedule != .queued or
                        ctx.value.blocker != null)
                        return error.InvalidArchive;
                    var succession = try record(
                        ctx.self,
                        state.ControllerSuccession,
                        ctx.a,
                        "controller_succession",
                        ctx.value.succession,
                        ctx.parent.id,
                    );
                    defer succession.deinit();
                    const original = succession.value;
                    try ctx.inheritedOccurrence(original);
                    if (original.phase != .activated or
                        original.activation_event != ctx.event_value.seq or
                        !std.meta.eql(original.residual, ctx.value.id) or !std.meta.eql(
                        original.predecessor,
                        ctx.value.controller,
                    ) or !std.meta.eql(original.checkpoint, ctx.value.initial_checkpoint) or
                        !std.meta.eql(original.checkpoint, ctx.value.checkpoint) or
                        !std.meta.eql(original.outcome, ctx.value.outcome) or
                        !std.meta.eql(ctx.value.current_occurrence, original.handoff))
                        return error.InvalidArchive;
                    const publication = ctx.event_value.root_publication orelse
                        return error.InvalidArchive;
                    const boot = original.boot orelse return error.InvalidArchive;
                    const controller = try controllerAt(
                        ctx.self,
                        ctx.a,
                        ctx.parent,
                        ctx.event_value.seq,
                    );
                    const after = publication.after();
                    if (!contracts.eql(after.controller, controller) or
                        !contracts.eql(after.checkpoint, boot.checkpoint.digest))
                        return error.InvalidArchive;
                    try validateResidualObservation(ctx.self, ctx.a, ctx.value);
                }

                fn receiptObservation(
                    ctx: *@This(),
                    admitted: WorkspaceAdmission,
                    before: state.ResidualPublication,
                    abandoned: bool,
                ) !void {
                    var observed = try contracts.decodeOwned(
                        state.ControllerResidual,
                        ctx.a,
                        try store(ctx.self).object(ctx.a, admitted.observation orelse
                            return error.InvalidArchive, null),
                    );
                    defer observed.deinit();
                    if (!std.meta.eql(
                        ctx.value,
                        state.ControllerResidualObservation.from(observed.value),
                    )) return error.InvalidArchive;
                    if (!contracts.eql(ctx.item.cut, observed.value.cut))
                        return error.InvalidArchive;
                    const Refusals = turn_verdict.Operations(Types, Self);
                    const turn: turn_verdict.Turn = .{ .residual = &observed.value };
                    if (abandoned) {
                        if (observed.value.outer_operation != null or observed.value.cut != null)
                            return error.InvalidArchive;
                        return ctx.history.turn.abandon(observed.value.floor);
                    }
                    try Refusals.observeTurn(ctx.self, ctx.a, &ctx.history.turn, turn);
                    try Refusals.cutCarried(
                        ctx.self,
                        ctx.a,
                        ctx.parent,
                        turn,
                        before.cut,
                        ctx.item.cut,
                    );
                }

                fn lifted(
                    ctx: *@This(),
                    before: state.ResidualPublication,
                    lift: @FieldType(workspace.PublicationCommand, "lift"),
                ) !void {
                    var unlifted = ctx.value;
                    if (before.value.blocker == .publication_refused and ctx.value.blocker == null)
                        unlifted.blocker = .publication_refused;
                    if (lift.execution != before.value.execution_revision or
                        lift.control != before.value.control_revision or
                        !contracts.eql(unlifted, before.value) or
                        !contracts.eql(ctx.item.occurrence, before.occurrence))
                        return error.InvalidArchive;
                    const after = ctx.item.cut orelse return error.InvalidArchive;
                    var row = state.ControllerResidualObservation.retained(ctx.value);
                    const turn: turn_verdict.Turn = .{ .residual = &row };
                    const Refusals = turn_verdict.Operations(Types, Self);
                    const parent = ctx.parent;
                    const last = before.cut;
                    _ = try Refusals.cutAdmitted(ctx.self, ctx.a, parent, turn, last, after, true);
                    ctx.recording = after.executable;
                }

                fn selectedCommand(
                    ctx: *@This(),
                    before: state.ResidualPublication,
                    selected: workspace.PublicationCommand,
                ) !void {
                    const admitted = ctx.admission orelse return error.InvalidArchive;
                    if (ctx.event_value.kind != .workspace or selected != .residual or
                        !std.meta.eql(admitted.work, ctx.value.id) or
                        selected.residual.execution != before.value.execution_revision or
                        selected.residual.control != before.value.control_revision or
                        selected.residual.command == .delegate)
                        return error.InvalidArchive;
                    ctx.expected.control_revision = std.math.add(
                        u64,
                        ctx.expected.control_revision,
                        1,
                    ) catch return error.InvalidArchive;
                    const command = selected.residual.command;
                    const verdict: turn_verdict.Verdict = if (command == .park)
                        .runs
                    else
                        turn_verdict.Verdict.validate(before.cut, .{
                            .cancelling = command == .cancel or !before.value.cancellation_applied,
                            .cancel = false,
                        }, .reopen);
                    if (verdict == .blocks) return error.InvalidArchive;
                    const abandoned = command == .cancel and verdict == .abandons;
                    if (abandoned) {
                        ctx.expected.execution_revision = std.math.add(
                            u64,
                            ctx.expected.execution_revision,
                            1,
                        ) catch return error.InvalidArchive;
                    }
                    const refused = command != .dispose and before.occurrence != null and
                        before.occurrence.?.state == .refused and
                        try Cleanup.protectedAt(store(ctx.self), before.value, before.occurrence.?);
                    const waiting = before.value.cancellation_applied and
                        before.occurrence != null and before.occurrence.?.state == .awaiting;
                    ctx.expected.schedule = if (command == .park or refused or waiting)
                        .parked
                    else
                        .queued;
                    ctx.expected.blocker = if (abandoned)
                        null
                    else
                        Residuals.controlledBlocker(before.value.blocker, command, refused);
                    if (!std.meta.eql(ctx.expected, ctx.value)) return error.InvalidArchive;
                    try ctx.commandOccurrence(before, command);
                    try ctx.receiptObservation(admitted, before, abandoned);
                }

                fn commandOccurrence(
                    ctx: *@This(),
                    before: state.ResidualPublication,
                    command: workspace.ResidualCommand,
                ) !void {
                    if (command == .dispose and before.occurrence == null)
                        return error.InvalidArchive;
                    if (command == .infer_once) {
                        try Grant.require(
                            ctx.self,
                            ctx.a,
                            before.value,
                            before.occurrence orelse return error.InvalidArchive,
                            command.infer_once.occurrence,
                        );
                        ctx.authorized = command.infer_once.occurrence;
                    }
                    var pending = before.occurrence;
                    if (pending) |*old| {
                        if (command == .dispose) old.* = try Residuals.disposedCleanup(
                            ctx.self,
                            ctx.a,
                            before.value,
                            old.*,
                            command.dispose,
                        );
                        if (old.state == .unknown or old.state == .dispatching)
                            return error.InvalidArchive;
                        if (old.state == .not_sent and command != .park) old.* = occurrence.rearm(
                            old.*,
                            old.binding(ctx.parent.id),
                        ) catch return error.InvalidArchive;
                    }
                    if (!std.meta.eql(pending, ctx.item.occurrence)) return error.InvalidArchive;
                }

                fn preceding(
                    ctx: *@This(),
                    kind: state.EventType,
                ) !contracts.Decoded(state.Event) {
                    if (ctx.event_value.seq <= 1) return error.InvalidArchive;
                    const seq = ctx.event_value.seq - 1;
                    var query = try ctx.eventsBefore(seq);
                    defer query.deinit();
                    if (try query.step() != .row) return error.InvalidArchive;
                    var event = try contracts.decodeOwned(state.Event, ctx.a, try query.bytes(0));
                    errdefer event.deinit();
                    const previous = event.value;
                    if (previous.seq != seq or previous.revision != ctx.event_value.revision or
                        !contracts.eql(previous.task, ctx.parent.id) or previous.kind != kind)
                        return error.InvalidArchive;
                    return event;
                }

                fn preparationRejected(
                    ctx: *@This(),
                    pending: occurrence.Occurrence,
                ) !void {
                    var event = try ctx.preceding(.preparation_rejected);
                    defer event.deinit();
                    const rejection = event.value.preparation_rejection orelse
                        return error.InvalidArchive;
                    if (!contracts.eql(rejection.occurrence, pending)) return error.InvalidArchive;
                }

                fn questionRequired(ctx: *@This(), waiting: occurrence.Waiting) !void {
                    var event = try ctx.preceding(.input_required);
                    defer event.deinit();
                    var payload = try json.parse(ctx.a, event.value.data.bytes, .{ .depth = 33 });
                    defer payload.deinit();
                    const id = json.get(payload.value, "question_id") orelse
                        return error.InvalidArchive;
                    if (id != .string or
                        !task_types.same(id.string, &std.fmt.bytesToHex(waiting.question, .lower)))
                        return error.InvalidArchive;
                }

                fn questionAnswered(ctx: *@This(), waiting: occurrence.Waiting) !void {
                    var event = try ctx.preceding(.input_accepted);
                    defer event.deinit();
                    var question = try Records.read(
                        ctx.self,
                        ctx.a,
                        .question,
                        waiting.question,
                        ctx.parent.id,
                    );
                    defer question.deinit();
                    const receipt = question.value.receipt orelse return error.InvalidArchive;
                    if (receipt.revision != event.value.revision) return error.InvalidArchive;
                }

                fn workspaceReply(ctx: *@This(), pending: occurrence.Occurrence) !void {
                    const cut = pending.workspace_cut orelse return;
                    var reply = try Records.read(
                        ctx.self,
                        ctx.a,
                        .workspace_reply,
                        pending.id,
                        ctx.parent.id,
                    );
                    defer reply.deinit();
                    try Replay.validateWorkspaceReplyIdentity(ctx.parent, pending, reply.value);
                    const evidence = reply.value.evidence;
                    const read: ?u64 = if (evidence.authorizationRejected())
                        cut
                    else if (evidence == .read) evidence.read.watermark() else null;
                    if (read) |at| if (at < cut or ctx.event_value.seq < 2 or
                        at != ctx.event_value.seq - 2) return error.InvalidArchive;
                }

                fn acquisition(ctx: *@This(), pending: occurrence.Occurrence) !void {
                    if (pending.residual == null) return error.InvalidArchive;
                    const bytes = try store(ctx.self).object(ctx.a, pending.request_object, null);
                    defer ctx.a.free(bytes);
                    var request = try data.invocation.decode(data.invocation.Request, ctx.a, bytes);
                    defer request.deinit();
                    const identity = request.value.binding.semantic_identity;
                    if (task_types.same(identity, contracts.controller.handoff_identity) or
                        task_types.same(identity, contracts.controller.offer_identity))
                    {
                        if (pending.workspace_cut != null) return error.InvalidArchive;
                        if (pending.state != .settled_reply) return error.InvalidArchive;
                        const proof = try Obligation.lookup(ctx.self, ctx.a, ctx.parent, pending);
                        if ((proof orelse return error.InvalidArchive) == .model)
                            return error.InvalidArchive;
                        return;
                    }
                    const entry = try ctx.self.handlers.resolve(
                        request.value,
                        try occurrenceImage(ctx.self, ctx.a, ctx.parent, pending),
                    );
                    const inference = entry.declaration.inference;
                    if (pending.workspace_cut != null and entry.declaration.kind != .workspace)
                        return error.InvalidArchive;
                    if (inference or entry.controller_envelope) {
                        if (!Worker.isControllerInference(entry) or
                            !contracts.eql(ctx.history.authorized, pending.id))
                            return error.InvalidArchive;
                    }
                    if (pending.state == .awaiting) {
                        if (entry.declaration.kind != .question or !contracts.eql(
                            pending.state.awaiting.pending_digest,
                            request.value.binding.pending_state_digest,
                        )) return error.InvalidArchive;
                        return ctx.questionRequired(pending.state.awaiting);
                    }
                    if (pending.state == .settled_reply) {
                        if (inference) return ctx.preparationRejected(pending);
                        if (entry.declaration.kind == .inbox) return;
                        if (entry.declaration.kind != .workspace) return error.InvalidArchive;
                        return ctx.workspaceReply(pending);
                    }
                    if (entry.declaration.kind == .inbox or entry.declaration.kind == .question)
                        return error.InvalidArchive;
                    const id = pending.state.dispatching.id;
                    var attempt = try Records.read(ctx.self, ctx.a, .attempt, id, ctx.parent.id);
                    defer attempt.deinit();
                    const saved = attempt.value;
                    if (saved.inference != inference or !contracts.eql(saved.id, id) or
                        !contracts.eql(saved.task, ctx.parent.id) or
                        !contracts.eql(saved.occurrence, pending.id) or
                        !contracts.eql(saved.request, pending.request_object))
                        return error.InvalidArchive;
                }

                fn validateDelivery(
                    ctx: *@This(),
                    before: state.ResidualPublication,
                    pending: occurrence.Occurrence,
                ) !void {
                    const prior = before.occurrence orelse return error.InvalidArchive;
                    if (!contracts.eql(pending.id, prior.id)) return error.InvalidArchive;
                    var validation = ResidualDeliveryValidation{
                        .self = ctx.self,
                        .a = ctx.a,
                        .parent = ctx.parent,
                        .before = prior,
                        .after = pending,
                        .revision = ctx.event_value.revision,
                        .binding = undefined,
                    };
                    try validation.run();
                    if (prior.state == .awaiting) {
                        if (pending.state != .settled_reply) return error.InvalidArchive;
                        return ctx.questionAnswered(prior.state.awaiting);
                    }
                    if (before.value.schedule == .parked and prior.state != .unknown and
                        (pending.state != .ready or ctx.value.blocker != null))
                        return error.InvalidArchive;
                    if (prior.state == .ready and pending.state != .ready)
                        return ctx.acquisition(pending);
                }

                fn deliveryProgress(ctx: *@This(), before: state.ResidualPublication) !void {
                    const pending = ctx.item.occurrence orelse return error.InvalidArchive;
                    try ctx.validateDelivery(before, pending);
                    if (ctx.value.blocker != null) {
                        if (pending.state != .ready and pending.state != .captured and
                            pending.state != .unknown and pending.state != .not_sent and
                            pending.state != .refused)
                            return error.InvalidArchive;
                        ctx.expected.schedule = .parked;
                        ctx.expected.blocker = ctx.value.blocker;
                        if (ctx.value.blocker == .waiting_workspace and
                            (pending.state != .ready or
                                !ctx.value.cancellation_applied or
                                try residualWaitReadyAt(
                                    ctx.self,
                                    ctx.a,
                                    ctx.parent,
                                    pending.id,
                                    ctx.event_value.seq - 1,
                                ))) return error.InvalidArchive;
                    } else {
                        ctx.expected.blocker = null;
                        ctx.expected.schedule = switch (pending.state) {
                            .dispatching => .active,
                            .awaiting => .parked,
                            .captured, .settled_reply => .queued,
                            .ready => blk: {
                                if (before.value.blocker != .waiting_workspace or
                                    before.value.schedule != .parked or
                                    !ctx.value.cancellation_applied or
                                    !try residualWaitReadyAt(
                                        ctx.self,
                                        ctx.a,
                                        ctx.parent,
                                        pending.id,
                                        ctx.event_value.seq - 1,
                                    )) return error.InvalidArchive;
                                break :blk .queued;
                            },
                            .unknown => blk: {
                                if (!try residualRecoveryAt(
                                    ctx.self,
                                    ctx.a,
                                    ctx.parent,
                                    pending.id,
                                    ctx.event_value.revision,
                                )) return error.InvalidArchive;
                                break :blk .queued;
                            },
                            else => return error.InvalidArchive,
                        };
                    }
                    if (!std.meta.eql(ctx.expected, ctx.value)) return error.InvalidArchive;
                }

                fn cutChanged(ctx: *@This(), before: state.ResidualPublication) !bool {
                    if (contracts.eql(before.cut, ctx.item.cut)) return false;
                    const after = ctx.item.cut orelse return error.InvalidArchive;
                    var row = state.ControllerResidualObservation.retained(ctx.value);
                    const turn: turn_verdict.Turn = .{ .residual = &row };
                    const Refusals = turn_verdict.Operations(Types, Self);
                    const parent = ctx.parent;
                    const last = before.cut;
                    const a = ctx.a;
                    const admitted =
                        try Refusals.cutAdmitted(ctx.self, a, parent, turn, last, after, false);
                    const moment = admitted orelse return error.InvalidArchive;
                    if (before.value.schedule == .parked and moment == .reopen)
                        return error.InvalidArchive;
                    const held = ctx.value.blocker == .publication_refused;
                    const facts: turn_verdict.Facts =
                        .{ .cancelling = !ctx.value.cancellation_applied, .cancel = after.cancel };
                    const blocks = turn_verdict.Verdict.validate(after, facts, moment) == .blocks;
                    if (held != blocks) return error.InvalidArchive;
                    if (held) ctx.history.turn.blockResidual(last, after, moment);
                    ctx.recording = after.executable;
                    return true;
                }

                fn validateAdvance(ctx: *@This(), before: state.ResidualPublication) !void {
                    if (before.occurrence) |prior| {
                        const db = store(ctx.self);
                        if (!before.value.cancellation_applied and
                            try Cleanup.protectedAt(db, before.value, prior))
                        {
                            const next = ctx.item.occurrence orelse return error.InvalidArchive;
                            const origin = ctx.value.initial_checkpoint;
                            if (prior.residual != null or contracts.eql(prior.id, next.id) or
                                !contracts.eql(before.value.checkpoint, origin))
                                return error.InvalidArchive;
                            try Cleanup.replayCancellation(db, prior);
                        } else try Cleanup.replayAdvance(
                            db,
                            before.value,
                            prior,
                            if (occurrence.settled(prior.state)) |reply|
                                .{ .reply = reply.reply }
                            else
                                .cancel,
                            true,
                        );
                    }
                    try Residuals.validateResidualHistory(
                        ctx.self,
                        ctx.a,
                        ctx.value,
                        .{ .advance = before },
                    );
                }

                fn progress(ctx: *@This(), before: state.ResidualPublication) !void {
                    if (ctx.event_value.kind != .workspace_progress) return error.InvalidArchive;
                    if (ctx.value.execution_revision != before.value.execution_revision) {
                        if (before.value.schedule == .parked or ctx.item.cut != null)
                            return error.InvalidArchive;
                        ctx.expected.execution_revision = std.math.add(
                            u64,
                            ctx.expected.execution_revision,
                            1,
                        ) catch return error.InvalidArchive;
                        ctx.expected.checkpoint = ctx.value.checkpoint;
                        ctx.expected.outcome = ctx.value.outcome;
                        ctx.expected.outcome_kind = ctx.value.outcome_kind;
                        ctx.expected.current_occurrence = ctx.value.current_occurrence;
                        ctx.expected.cancellation_applied = true;
                        ctx.expected.blocker = null;
                        ctx.expected.schedule = if (ctx.value.outcome_kind == .completed or
                            ctx.value.outcome_kind == .failed or
                            ctx.value.outcome_kind == .cancelled) .parked else .queued;
                        if (!std.meta.eql(ctx.expected, ctx.value)) return error.InvalidArchive;
                        if (ctx.item.occurrence) |pending| {
                            if (pending.state != .ready or pending.workspace_cut != null)
                                return error.InvalidArchive;
                        }
                        try ctx.validateAdvance(before);
                    } else if (state.Blocker.held(ctx.value.blocker)) {
                        if (ctx.value.blocker == .publication_refused) {
                            if (!try ctx.cutChanged(before)) return error.InvalidArchive;
                        } else {
                            var row = state.ControllerResidualObservation.retained(ctx.value);
                            const turn: turn_verdict.Turn = .{ .residual = &row };
                            const Refusals = turn_verdict.Operations(Types, Self);
                            try Refusals.cutCarried(
                                ctx.self,
                                ctx.a,
                                ctx.parent,
                                turn,
                                before.cut,
                                ctx.item.cut,
                            );
                        }
                        ctx.expected.schedule = .parked;
                        ctx.expected.blocker = ctx.value.blocker;
                        if (!contracts.eql(ctx.expected, ctx.value) or
                            !contracts.eql(before.occurrence, ctx.item.occurrence))
                            return error.InvalidArchive;
                    } else if (try ctx.cutChanged(before)) {
                        ctx.expected.blocker = null;
                        if (!contracts.eql(ctx.expected, ctx.value) or
                            !contracts.eql(before.occurrence, ctx.item.occurrence))
                            return error.InvalidArchive;
                    } else {
                        try ctx.deliveryProgress(before);
                    }
                }
            };
        }
        pub fn capturedControllerReads(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            records: []const state.ArchiveRecord,
            compiler_reads: *std.AutoHashMap(state.Digest, CompilerReadPosition),
        ) ![]state.ControllerReadCut {
            var captured_reads: std.ArrayList(state.ControllerReadCut) = .empty;
            errdefer captured_reads.deinit(a);
            for (records) |row| {
                if (row.kind != .attempt) continue;
                var attempt = try Records.read(self, self.allocator, .attempt, row.id, task_id);
                defer attempt.deinit();
                if (!std.meta.eql(attempt.value.task, task_id) or
                    !std.meta.eql(attempt.value.id, row.id)) return error.InvalidArchive;
                if (attempt.value.controller_read) |read| try captured_reads.append(a, read);
                try captureCompilerRead(self, task_id, attempt.value, compiler_reads);
            }
            std.mem.sort(state.ControllerReadCut, captured_reads.items, {}, struct {
                fn less(
                    _: void,
                    left: state.ControllerReadCut,
                    right: state.ControllerReadCut,
                ) bool {
                    return left.event_watermark < right.event_watermark;
                }
            }.less);
            return captured_reads.toOwnedSlice(a);
        }
        fn captureCompilerRead(
            self: *Self,
            task_id: state.TaskId,
            attempt: state.Attempt,
            compiler_reads: *std.AutoHashMap(state.Digest, CompilerReadPosition),
        ) !void {
            if (attempt.operation == .workspace_build) {
                const bytes = try store(self).object(
                    self.allocator,
                    attempt.prepared orelse return error.InvalidArchive,
                    null,
                );
                defer self.allocator.free(bytes);
                var input = try contracts.decodeOwned(build_job.Input, self.allocator, bytes);
                defer input.deinit();
                if (input.value == .derive and input.value.derive.basis != .immutable) {
                    try captureMutableCompilerRead(
                        self,
                        task_id,
                        attempt,
                        input.value,
                        compiler_reads,
                    );
                } else if (attempt.dispatch_checkpoint != null)
                    return error.InvalidArchive;
            } else if (attempt.dispatch_checkpoint != null) return error.InvalidArchive;
        }
        fn captureMutableCompilerRead(
            self: *Self,
            task_id: state.TaskId,
            attempt: state.Attempt,
            input: build_job.Input,
            compiler_reads: *std.AutoHashMap(state.Digest, CompilerReadPosition),
        ) !void {
            const at = switch (input.derive.basis) {
                .controller => |read| read.event_watermark,
                .works => |read| read.event_watermark,
                else => return error.InvalidArchive,
            };
            try validateControllerReadCut(input.derive.basis, attempt.controller_read);
            const checkpoint = attempt.dispatch_checkpoint orelse
                return error.InvalidArchive;
            const checkpoint_bytes =
                try store(self).object(self.allocator, checkpoint, null);
            defer self.allocator.free(checkpoint_bytes);
            const request_bytes =
                try store(self).object(self.allocator, attempt.request, null);
            defer self.allocator.free(request_bytes);
            var request =
                try data.invocation.decode(data.invocation.Request, self.allocator, request_bytes);
            defer request.deinit();
            if (!std.meta.eql(
                data.invocation.stateDigest(checkpoint_bytes),
                request.value.binding.pending_state_digest,
            )) return error.InvalidArchive;
            var route = try Records.read(
                self,
                self.allocator,
                .execution_route,
                attempt.occurrence,
                task_id,
            );
            defer route.deinit();
            if (route.value.work != null or route.value.residual != null)
                return error.InvalidArchive;
            const entry = try compiler_reads.getOrPut(attempt.id);
            if (entry.found_existing) return error.InvalidArchive;
            entry.value_ptr.* = .{
                .occurrence = attempt.occurrence,
                .event_watermark = at,
                .controller_read = attempt.controller_read,
                .root = .{
                    .controller = route.value.controller,
                    .checkpoint = checkpoint.digest,
                },
            };
        }
    };
}
