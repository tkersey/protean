const Cleanup = @import("../store.zig").Cleanup;
const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("../state.zig");
const kosmos = @import("kosmos");
const workspace = @import("../workspace_state.zig");
const instrument = @import("../workspace_instrument.zig");
const wp = @import("../workspace_projection.zig");
const task_types = @import("types.zig");
const turn_verdict = @import("turn_verdict.zig");
const WorkspaceAdmission = task_types.WorkspaceAdmission;
const same = task_types.same;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const delegatedControl = Access.delegatedControl;
        const guardProgress = Guards.guardProgress;
        const guardSchedule = Guards.guardSchedule;
        const observationBlockedAt = Observers.observationBlockedAt;
        const publicationSchedule = Access.publicationSchedule;
        const store = Lifecycle.store;
        const trialControlReady = Execution.trialControlReady;
        const validateGuardProgress = Guards.validateGuardProgress;
        const validateGuardSelection = Guards.validateGuardSelection;
        const validateObserverPreparationProgress = Observers.validateObserverPreparationProgress;
        const validateObserverPublication = Observers.validateObserverPublication;
        const validateObserverSuccessionPublication =
            Observers.validateObserverSuccessionPublication;
        const validateRuntimeSwitch = Realization.validateRuntimeSwitch;
        const validateWorkspaceGuestWork = GuestValidation.validateWorkspaceGuestWork;
        const slicedWork = GuestValidation.slicedWork;
        const abandonedTurn = GuestValidation.abandonedTurn;
        const refusedUnderCancel = GuestValidation.refusedUnderCancel;
        const workspaceRuntime = Programs.workspaceRuntimeMetadata;
        const workspaceStoppedAt = Access.workspaceStoppedAt;
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Succession = @import("controller_succession.zig").Operations(Types, Self);
        const Refusals = turn_verdict.Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Execution = @import("workspace_execution.zig").Operations(Types, Self);
        const Guards = @import("workspace_guards.zig").Operations(Types, Self);
        const GuestValidation = @import("workspace_guest_validation.zig").Operations(Types, Self);
        const Observers = @import("workspace_observers.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Realization = @import("workspace_realization.zig").Operations(Types, Self);
        pub fn validateWorkspaceControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            event_value: state.Event,
            item: state.WorkPublication,
            prior: ?state.WorkPublication,
            command: ?workspace.PublicationCommand,
            admission: ?WorkspaceAdmission,
            outer_observed: bool,
            prefix: *@import("../workspace_observers.zig").PublicationPrefix,
            histories: *Observers.ObserverHistories,
        ) !?state.Digest {
            var saved = try decodeObservation(self, a, item.observation);
            defer saved.deinit();
            const observed = &saved.value;
            const published = Access.publicationOf(observed.*, item.observation);
            if (!contracts.eql(observed.work.task, parent.id) or
                observed.work.event_watermark != event_value.seq or
                !try Access.samePublication(a, item, published))
                return error.InvalidArchive;
            var original = if (prior) |before|
                try decodeObservation(self, a, before.observation)
            else
                null;
            defer if (original) |*held| held.deinit();
            var validation = WorkspaceControlValidation{
                .self = self,
                .a = a,
                .parent = parent,
                .event_value = event_value,
                .item = item,
                .observed = observed,
                .initial = if (original) |*held| &held.value else null,
                .prior = prior,
                .command = command,
                .admission = admission,
                .outer_observed = outer_observed,
                .prefix = prefix,
                .histories = histories,
                .actual = item.control,
                .expected = item.control,
                .execution_changed = false,
                .guarded_progress = false,
                .observer_progress = false,
                .sliced_work = null,
                .cut_rule = .carried,
                .abandoned_pending = false,
            };
            try validation.run();
            return validation.executable;
        }
        fn decodeObservation(
            self: *Self,
            a: std.mem.Allocator,
            digest: state.Digest,
        ) !contracts.Decoded(workspace.WorkObservation) {
            const bytes = try store(self).acquiredObject(a, digest, null);
            defer a.free(bytes);
            var saved = try contracts.decodeOwned(workspace.WorkObservation, a, bytes);
            errdefer saved.deinit();
            try saved.value.work.validateGuardExclusion();
            if (saved.value.work.cut) |*cut| try cut.validateNames();
            return saved;
        }
        const WorkspaceControlValidation = workspaceControlValidationType();
        fn workspaceControlValidationType() type {
            return struct {
                self: *Self,
                a: std.mem.Allocator,
                parent: state.Task,
                event_value: state.Event,
                item: state.WorkPublication,
                observed: *workspace.WorkObservation,
                initial: ?*workspace.WorkObservation,
                prior: ?state.WorkPublication,
                command: ?workspace.PublicationCommand,
                admission: ?WorkspaceAdmission,
                outer_observed: bool,
                prefix: *@import("../workspace_observers.zig").PublicationPrefix,
                histories: *Observers.ObserverHistories,
                actual: workspace.ControlObservation,
                expected: workspace.ControlObservation,
                execution_changed: bool,
                guarded_progress: bool,
                observer_progress: bool,
                sliced_work: ?bool,
                cut_rule: enum { carried, refused, reopened },
                executable: ?state.Digest = null,
                abandoned_pending: bool,
                retrying_cleanup: bool = false,
                fn sliced(ctx: *@This()) !bool {
                    if (ctx.sliced_work == null) ctx.sliced_work =
                        try slicedWork(ctx.self, ctx.a, ctx.parent.id, ctx.item.runtime);
                    return ctx.sliced_work.?;
                }
                fn suspension(ctx: *@This()) !state.Schedule {
                    if (state.Blocker.certification(ctx.expected.blocker)) return .parked;
                    if (ctx.expected.cancellation != null or
                        ctx.expected.policy.continuation == .owner_scheduled) return .queued;
                    const pumped = if (ctx.command) |issued| issued == .pump else false;
                    return if (!pumped and try ctx.sliced()) .queued else .parked;
                }
                fn begins(ctx: *@This()) !bool {
                    const issued = ctx.command orelse return ctx.sliced();
                    return issued == .pump or (issued == .control and try ctx.sliced());
                }
                fn carriesDeferredCancel(ctx: *@This()) !bool {
                    const before = ctx.prior orelse return false;
                    if (before.control.blocker != .observation_blocked or
                        before.control.cancellation == null or
                        before.control.cancellation_applied or
                        before.outer_operation == null) return false;
                    const stopping = if (ctx.command) |issued| switch (issued) {
                        .stop_observing => true,
                        .control => |control| switch (control.command) {
                            .park, .delegate => false,
                            else => return false,
                        },
                        else => return false,
                    } else if (ctx.actual.schedule == .parked) false else return false;
                    const prior = ctx.initial.?;
                    var carried = ctx.observed.*;
                    if (stopping) {
                        const observer = prior.work.observer orelse return false;
                        if (carried.work.observer == null or !carried.work.observer.?.stopped)
                            return false;
                        carried.work.observer.?.stopped = observer.stopped;
                    }
                    carried.work.policy = prior.work.policy;
                    carried.work.schedule = prior.work.schedule;
                    carried.work.control_revision = prior.work.control_revision;
                    carried.work.event_watermark = prior.work.event_watermark;
                    return contracts.eql(carried, prior.*);
                }
                fn checkParkedTurn(ctx: *@This()) !void {
                    const before = ctx.prior orelse return;
                    if (ctx.command != null or before.control.schedule != .parked) return;
                    const prior = ctx.initial.?.work;
                    if (prior.blocker == .certification_deferred and
                        ctx.event_value.kind == .workspace_progress and
                        ctx.item.control_revision == before.control_revision and
                        (if (prior.cancellation != null)
                            try Recovery.cancellationIntent(
                                ctx.self,
                                ctx.a,
                                prior,
                                ctx.event_value.seq - 1,
                            ) == .retry
                        else
                            try Succession.deferredConversionAt(
                                ctx.self,
                                ctx.a,
                                ctx.parent,
                                prior,
                                ctx.event_value.seq - 1,
                            )))
                    {
                        ctx.retrying_cleanup = true;
                        return;
                    }
                    var carried = ctx.observed.work;
                    carried.event_watermark = prior.event_watermark;
                    carried.blocker = prior.blocker;
                    if (ctx.event_value.kind == .resumed) {
                        carried.cut = prior.cut;
                    } else {
                        carried.observer = prior.observer;
                    }
                    if (!contracts.eql(carried, prior)) return error.InvalidArchive;
                }

                fn run(ctx: *@This()) !void {
                    try ctx.checkParkedTurn();
                    try ctx.checkDisposition();
                    if (!try ctx.carriesDeferredCancel())
                        try refusedUnderCancel(ctx.self, ctx.a, ctx.item, ctx.observed, ctx.prefix);
                    if (try validateObserverSuccessionPublication(
                        ctx.self,
                        ctx.a,
                        ctx.event_value,
                        ctx.item,
                        ctx.prior,
                        ctx.command,
                    )) return ctx.cutTransition();
                    if (try ctx.abandoned()) return ctx.droppedFloor();
                    if (try ctx.lifted()) return;

                    ctx.execution_changed =
                        if (ctx.prior) |before|
                            ctx.item.execution_revision !=
                                before.execution_revision
                        else
                            true;
                    try ctx.runtimeProgress();
                    try ctx.outerProgress();
                    if ((ctx.actual.outcome == .requested) != (ctx.actual.delivery != null) or
                        (ctx.actual.port and ctx.actual.delivery == null))
                        return error.InvalidArchive;

                    try ctx.expectedInitial();
                    try validateGuardProgress(ctx.item, ctx.prior, ctx.command);
                    ctx.guarded_progress = if (ctx.prior) |before|
                        guardProgress(ctx.item, before)
                    else
                        false;
                    if (ctx.guarded_progress and ctx.expected.blocker == .publication_refused)
                        ctx.expected.blocker = null;
                    try validateObserverPublication(ctx.a, ctx.item, ctx.prior, ctx.command);
                    ctx.observer_progress = try validateObserverPreparationProgress(
                        ctx.self,
                        ctx.a,
                        ctx.parent.id,
                        ctx.event_value.seq,
                        ctx.item,
                        ctx.prior,
                        ctx.command,
                        ctx.histories,
                    );
                    if (ctx.command) |decoded| try ctx.selectedCommand(
                        decoded,
                    ) else try ctx.spontaneous();
                    try ctx.cutTransition();

                    try ctx.equalObservation();
                    try validateWorkspaceGuestWork(
                        ctx.self,
                        ctx.parent.id,
                        ctx.item,
                        ctx.prior,
                        ctx.observed,
                        ctx.initial,
                        ctx.command,
                        ctx.prefix,
                    );
                }

                fn checkDisposition(ctx: *@This()) !void {
                    const command = ctx.command orelse return;
                    if (command != .control or command.control.command != .cancel_unknown) return;
                    const prior = ctx.initial orelse return error.InvalidArchive;
                    if (!try Execution.authorizesUnknown(
                        ctx.self,
                        ctx.a,
                        prior.*,
                        command,
                        ctx.event_value.seq,
                    )) return error.InvalidArchive;
                }

                fn lifted(ctx: *@This()) !bool {
                    const issued = ctx.command orelse return false;
                    const lift = switch (issued) {
                        .lift => |selected| selected,
                        else => return false,
                    };
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (lift.execution != before.execution_revision or
                        lift.control != before.control_revision or
                        ctx.item.execution_revision != before.execution_revision or
                        ctx.item.control_revision != before.control_revision)
                        return error.InvalidArchive;
                    const prior = ctx.initial.?;
                    const record = ctx.observed.work.cut orelse return error.InvalidArchive;
                    var unlifted = ctx.observed.*;
                    if (try ctx.waitsForPort(before.control)) {
                        if (unlifted.work.schedule != .parked) return error.InvalidArchive;
                        unlifted.work.schedule = prior.work.schedule;
                        if (prior.work.blocker == .observation_blocked) {
                            if (unlifted.work.blocker != null) return error.InvalidArchive;
                            unlifted.work.blocker = prior.work.blocker;
                        }
                    }
                    unlifted.work.cut = prior.work.cut;
                    unlifted.work.event_watermark = prior.work.event_watermark;
                    if (prior.work.blocker == .publication_refused and
                        ctx.observed.work.blocker == null)
                        unlifted.work.blocker = .publication_refused;
                    if (!contracts.eql(unlifted, prior.*)) return error.InvalidArchive;
                    const turn: turn_verdict.Turn = .{ .work = &ctx.observed.work };
                    const prior_cut = prior.work.cut;
                    try Refusals.liftAdmitted(ctx.self, ctx.parent, turn, prior_cut, record);
                    ctx.executable = record.executable;
                    return true;
                }

                fn abandoned(ctx: *@This()) !bool {
                    const before = ctx.prior orelse return false;
                    const issued = ctx.command orelse return ctx.refusalAbandoned(before, 0);
                    if (issued == .pump) return ctx.refusalAbandoned(before, 1);
                    if (issued == .control and issued.control.command == .advance)
                        return (before.outer_operation != null or
                            ctx.initial.?.work.cut != null) and
                            issued.control.execution == before.execution_revision and
                            issued.control.control == before.control_revision and
                            try ctx.refusalAbandoned(before, 0);
                    if (issued != .control or !issued.control.command.isCancellation())
                        return false;
                    const control = issued.control;
                    const unknown = control.command == .cancel_unknown;
                    if (unknown and (before.control.delivery != .unknown or
                        before.outer_operation != null)) return false;
                    const record = ctx.initial.?.work.cut;
                    if (record != null and unknown and try ctx.pendingCleanup()) return false;
                    if (record == null or record.?.class == null) {
                        const replaces = ctx.replacesTurn(before, unknown) or
                            (!unknown and try ctx.pendingNonCancel(before));
                        return replaces and try ctx.cancelAbandoned(before, control);
                    }
                    const can_cancel = turn_verdict.cancelReplaces(
                        before.control,
                        before.control.delivery,
                        unknown,
                    ) or try ctx.endsResponseTurn(before);
                    const facts: turn_verdict.Facts =
                        .{ .cancelling = can_cancel, .cancel = record.?.cancel };
                    if (turn_verdict.Verdict.validate(record.?, facts, .reopen) != .abandons)
                        return false;
                    if (ctx.item.outer_operation != null or
                        ctx.actual.blocker == .observation_blocked) return false;
                    if (!try ctx.cancelAbandoned(before, control)) return error.InvalidArchive;
                    return true;
                }
                fn replacesTurn(ctx: *@This(), before: state.WorkPublication, unknown: bool) bool {
                    const record = ctx.initial.?.work.cut orelse return false;
                    return record.class == null and before.outer_operation == null and
                        before.control.cancellation == null and turn_verdict.cancelReplaces(
                        before.control,
                        before.control.delivery,
                        unknown,
                    );
                }
                fn endsResponseTurn(ctx: *@This(), before: state.WorkPublication) !bool {
                    if (before.control.cancellation_applied) return false;
                    const work = ctx.initial.?.work;
                    const delivery = before.control.delivery;
                    if (work.outer_operation) |turn|
                        return turn_verdict.ordinaryReply(delivery, turn);
                    return try turn_verdict.responseRefusal(
                        store(ctx.self),
                        ctx.a,
                        work,
                        delivery,
                    ) != .retained;
                }
                fn pendingNonCancel(ctx: *@This(), before: state.WorkPublication) !bool {
                    if (before.outer_operation == null) return false;
                    if (before.control.delivery == .settled_reply)
                        return ctx.endsResponseTurn(before);
                    if (!turn_verdict.deliveryCanCancel(before.control.delivery)) return false;
                    const pending = ctx.initial.?.work.outer_operation orelse
                        return error.InvalidArchive;
                    return !try turn_verdict.pendingCancel(store(ctx.self), ctx.a, pending);
                }

                fn cancelAbandoned(
                    ctx: *@This(),
                    before: state.WorkPublication,
                    control: @FieldType(workspace.PublicationCommand, "control"),
                ) !bool {
                    if (control.execution != before.execution_revision or
                        control.control != before.control_revision or
                        ctx.item.outer_operation != null or
                        ctx.item.control_revision != before.control_revision +| 1 or
                        !ctx.abandonKeeps(before)) return false;
                    var expected = before.control;
                    if (control.command == .cancel and expected.cancellation != null and
                        expected.delivery == .not_sent and try ctx.pendingCleanup())
                    {
                        var pending = ctx.initial.?.occurrence.?;
                        pending.state = .ready;
                        if (!contracts.eql(ctx.observed.occurrence, pending))
                            return error.InvalidArchive;
                        expected.delivery = .ready;
                    }
                    if (expected.cancellation == null)
                        expected.cancellation = switch (control.command) {
                            .cancel => |reason| reason,
                            .cancel_unknown => |selected| selected.reason,
                            else => return false,
                        };
                    expected.cancellation_applied = false;
                    expected.blocker = null;
                    expected.schedule = try ctx.abandonedSchedule(before);
                    return contracts.eql(expected, ctx.item.control);
                }

                fn refusalAbandoned(
                    ctx: *@This(),
                    before: state.WorkPublication,
                    bump: u64,
                ) !bool {
                    if (bump != 0) {
                        const selection = ctx.command.?.pump;
                        if (selection.expected.execution_revision != before.execution_revision or
                            selection.expected.control_revision != before.control_revision or
                            !contracts.eql(
                                try wp.identity(selection.expected.work, .work),
                                ctx.item.work,
                            )) return false;
                    }
                    const cancelling = before.control.cancellation != null and
                        !before.control.cancellation_applied and
                        (turn_verdict.deliveryCanCancel(before.control.delivery) or
                            try ctx.endsResponseTurn(before));
                    if (!cancelling or ctx.item.outer_operation != null or
                        ctx.item.control_revision != before.control_revision +| bump or
                        !ctx.abandonKeeps(before)) return false;
                    if (ctx.event_value.kind == .resumed) {
                        const prior = ctx.initial.?.work.cut orelse return false;
                        if (turn_verdict.reopened(prior, null).class == null) return false;
                        if (try observationBlockedAt(before, ctx.prefix)) return false;
                    }
                    if (try ctx.priorCancel()) |cancel| {
                        if (cancel) return false;
                    } else {
                        const cut = ctx.initial.?.work.cut orelse return false;
                        if (cut.class == null or cut.cancel) return false;
                    }
                    var expected = before.control;
                    expected.blocker = null;
                    expected.schedule = try ctx.abandonedSchedule(before);
                    return contracts.eql(expected, ctx.item.control);
                }

                fn abandonedSchedule(ctx: *@This(), before: state.WorkPublication) !state.Schedule {
                    if (!before.control.port or before.control.delivery != .ready) return .queued;
                    const prior = ctx.initial.?;
                    if (!contracts.eql(prior.work.current_port, ctx.observed.work.current_port) or
                        !contracts.eql(prior.occurrence, ctx.observed.occurrence))
                        return error.InvalidArchive;
                    return if (try ctx.pendingCleanup()) .parked else .queued;
                }

                fn abandonKeeps(ctx: *@This(), before: state.WorkPublication) bool {
                    return ctx.item.execution_revision == before.execution_revision +| 1 and
                        contracts.eql(ctx.item.checkpoint, before.checkpoint) and
                        ctx.item.guest_work == before.guest_work and
                        ctx.item.guard == null and
                        contracts.eql(ctx.item.observer, before.observer) and
                        contracts.eql(ctx.item.outer_cursor, before.outer_cursor) and
                        contracts.eql(ctx.item.runtime, before.runtime) and
                        ctx.item.realization_revision == before.realization_revision and
                        ctx.item.runtime_capsule == null and
                        ctx.item.runtime_trace == before.runtime_trace and
                        ctx.observed.work.cut == null;
                }

                fn runtimeProgress(ctx: *@This()) !void {
                    if (!ctx.execution_changed and ctx.item.guest_work != ctx.prior.?.guest_work)
                        return error.InvalidArchive;
                    if (ctx.execution_changed) {
                        var required = false;
                        if (ctx.item.runtime) |runtime| {
                            var selected = try workspaceRuntime(
                                ctx.self,
                                ctx.a,
                                ctx.parent.id,
                                runtime.digest,
                                null,
                            );
                            defer selected.deinit();
                            required = selected.hooks.enabled();
                        }
                        if (ctx.item.runtime_trace != required) return error.InvalidArchive;
                    } else if (ctx.command != null and ctx.command.? == .realize) {
                        if (ctx.item.runtime_trace) return error.InvalidArchive;
                    } else if (ctx.item.runtime_trace != ctx.prior.?.runtime_trace)
                        return error.InvalidArchive;
                }

                fn floorAfterDrop(ctx: *@This()) !?u64 {
                    const initial: turn_verdict.Turn = .{ .work = &ctx.initial.?.work };
                    return Refusals.abandonFloor(ctx.self, ctx.a, initial);
                }

                fn droppedFloor(ctx: *@This()) !void {
                    if (ctx.observed.work.floor != try ctx.floorAfterDrop())
                        return error.InvalidArchive;
                }

                fn startedAt(ctx: *@This(), origin: u64) !void {
                    if (origin < (try ctx.floorAfterDrop() orelse 0)) return error.InvalidArchive;
                }

                fn retainedFloor(ctx: *@This(), previous: state.OuterOperation) !void {
                    if (ctx.observed.work.floor == ctx.initial.?.work.floor) return;
                    const omission = previous.omission orelse return error.InvalidArchive;
                    if (omission.dropped == null) return error.InvalidArchive;
                    try ctx.droppedFloor();
                }

                fn outerProgress(ctx: *@This()) !void {
                    const turn: turn_verdict.Turn = .{ .work = &ctx.observed.work };
                    const current = turn.pending();
                    if (ctx.execution_changed) {
                        if (current != null or ctx.observed.work.floor != null)
                            return error.InvalidArchive;
                        return;
                    }
                    const before = ctx.prior orelse return error.InvalidArchive;
                    const initial: turn_verdict.Turn = .{ .work = &ctx.initial.?.work };
                    if (current) |next| {
                        const previous = initial.pending();
                        const starting = ctx.item.outer_operation != null and
                            before.outer_operation == null;
                        if (previous != null and contracts.eql(next.capsule, previous.?.capsule)) {
                            if (next.origin != previous.?.origin or starting)
                                return error.InvalidArchive;
                            return ctx.retainedFloor(previous.?);
                        }
                        if (ctx.observed.work.floor != null) return error.InvalidArchive;
                        if (starting) {
                            if (!try ctx.begins()) return error.InvalidArchive;
                            return ctx.startedAt(next.origin);
                        }
                        const prior = previous orelse return ctx.startedAt(next.origin);
                        if (try abandonedTurn(
                            ctx.self,
                            ctx.a,
                            ctx.parent.id,
                            ctx.item,
                            before,
                            prior,
                        )) {
                            if (!try ctx.begins()) return error.InvalidArchive;
                            ctx.abandoned_pending = true;
                            return ctx.startedAt(next.origin);
                        }
                        try ctx.continued(prior, next);
                    } else {
                        if (!state.Blocker.certification(ctx.actual.blocker) and
                            before.outer_operation != null and !try ctx.clearedOuter(before))
                            return error.InvalidArchive;
                        try ctx.droppedFloor();
                    }
                }

                fn continued(
                    ctx: *@This(),
                    previous: state.OuterOperation,
                    current: state.OuterOperation,
                ) !void {
                    var first = try Refusals.position(ctx.self, ctx.a, previous.capsule, 0);
                    defer first.deinit();
                    var last = try Refusals.position(ctx.self, ctx.a, current.capsule, 0);
                    defer last.deinit();
                    const prior = first.record().?;
                    const next = last.record().?;
                    if (next.outer_revision <= prior.outer_revision or
                        !contracts.eql(next.artifact, prior.artifact) or
                        !contracts.eql(next.provenance, prior.provenance) or
                        !same(first.decoded.?.value.command, last.decoded.?.value.command))
                        return error.InvalidArchive;
                    if (next.guest_revision == prior.guest_revision and
                        current.origin == previous.origin) return;
                    try ctx.fencedRestart(previous, current, prior, next);
                }

                fn clearedOuter(ctx: *@This(), before: state.WorkPublication) !bool {
                    if (ctx.item.outer_operation != null or
                        before.outer_operation == null) return false;
                    const after = ctx.observed.work.cut orelse return false;
                    const prior = ctx.initial.?.work.cut;
                    const changed = !contracts.eql(@as(?state.CutRecord, after), prior);
                    const previous = ctx.initial.?.work.outer_operation orelse return false;
                    if (!contracts.eql(previous.capsule, before.outer_operation.?)) return false;
                    if (try Refusals.fencedOperation(ctx.self, previous))
                        return ctx.actual.blocker == .publication_refused or changed;
                    return changed and after.cancel and ctx.actual.cancellation != null and
                        !ctx.actual.cancellation_applied and
                        !try turn_verdict.pendingCancel(store(ctx.self), ctx.a, previous);
                }

                fn fencedRestart(
                    ctx: *@This(),
                    previous: state.OuterOperation,
                    current: state.OuterOperation,
                    prior: kosmos.Capsule.Record,
                    next: kosmos.Capsule.Record,
                ) !void {
                    const floor = @max(ctx.initial.?.work.floor orelse 0, prior.outer_revision + 1);
                    if (next.guest_revision != 0 or
                        current.origin < floor or current.origin - floor > 1 or
                        next.outer_revision -| current.origin != 2 or
                        !try Refusals.fencedOperation(ctx.self, previous) or
                        !contracts.eql(current.control, previous.control) or
                        current.guest_quantum != previous.guest_quantum)
                        return error.InvalidArchive;
                    const blocked = turn_verdict.pendingPair(previous);
                    if (contracts.eql(blocked, turn_verdict.pendingPair(current)))
                        return error.InvalidArchive;
                    const saved = previous.omission orelse return;
                    if (saved.dropped == null) return;
                    const carried = current.omission orelse return error.InvalidArchive;
                    if (!contracts.eql(carried.dropped, saved.dropped)) return error.InvalidArchive;
                    if (carried.reason == .unpaired_drop and
                        !contracts.eql(carried.pair, saved.pair))
                        return error.InvalidArchive;
                }

                fn retainedCapsule(ctx: *@This(), before: state.WorkPublication) !void {
                    if (!contracts.eql(ctx.item.outer_operation, before.outer_operation)) {
                        if (ctx.item.runtime_capsule != null) return error.InvalidArchive;
                        return;
                    }
                    if (ctx.event_value.kind == .workspace) if (ctx.command) |issued| {
                        if (issued == .realize or issued == .request_cut) return;
                    };
                    if (!contracts.eql(ctx.item.runtime_capsule, before.runtime_capsule))
                        return error.InvalidArchive;
                }

                fn expectedInitial(ctx: *@This()) !void {
                    if (ctx.prior) |before| {
                        if (ctx.command == null or ctx.command.? != .realize) {
                            if (!std.meta.eql(ctx.item.runtime, before.runtime) or
                                ctx.item.realization_revision != before.realization_revision)
                                return error.InvalidArchive;
                        }
                        if (ctx.item.execution_revision == before.execution_revision) {
                            if (!std.meta.eql(ctx.item.checkpoint, before.checkpoint))
                                return error.InvalidArchive;
                            try ctx.retainedCapsule(before);
                        } else if (ctx.item.runtime_capsule != null and !ctx.outer_observed)
                            return error.InvalidArchive;
                        ctx.expected.policy = before.control.policy;
                        ctx.expected.cancellation = before.control.cancellation;
                        ctx.expected.blocker = before.control.blocker;
                        const cleared = ctx.expected.blocker == .observation_blocked or
                            state.Blocker.held(ctx.expected.blocker);
                        if (ctx.execution_changed and cleared)
                            ctx.expected.blocker = null;
                        ctx.expected.schedule = before.control.schedule;
                        if (ctx.actual.instrument != before.control.instrument or
                            ctx.actual.trial != before.control.trial)
                            return error.InvalidArchive;
                        if (ctx.item.execution_revision == before.execution_revision and
                            (ctx.actual.outcome != before.control.outcome or
                                ctx.actual.port != before.control.port or
                                ctx.actual.cancellation_applied !=
                                    before.control.cancellation_applied))
                            return error.InvalidArchive;
                    } else {
                        if (ctx.item.execution_revision != 1 or ctx.item.control_revision != 1 or
                            ctx.command == null)
                            return error.InvalidArchive;
                        if (ctx.item.realization_revision != 0 or ctx.item.runtime_capsule != null)
                            return error.InvalidArchive;
                        ctx.expected.cancellation = null;
                        ctx.expected.blocker = null;
                        if (ctx.actual.cancellation_applied) return error.InvalidArchive;
                    }
                }

                fn commandDelegate(
                    ctx: *@This(),
                    selection: @FieldType(workspace.PublicationCommand, "delegate"),
                ) !void {
                    if (selection.interpretation == .none) return error.InvalidArchive;
                    const target = try wp.identity(selection.expected.work, .work);
                    if (std.meta.eql(ctx.item.work, target)) {
                        const before = ctx.prior orelse return error.InvalidArchive;
                        if (selection.expected.execution_revision != before.execution_revision or
                            selection.expected.control_revision != before.control_revision or
                            ctx.item.execution_revision != before.execution_revision or
                            ctx.item.control_revision -| before.control_revision != 1 or
                            ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        ctx.expected.policy = selection.policy;
                        ctx.expected.schedule = .parked;
                    } else {
                        if (ctx.prior != null or !ctx.actual.instrument or !std.meta.eql(
                            (ctx.admission orelse return error.InvalidArchive).work,
                            ctx.item.work,
                        )) return error.InvalidArchive;
                        if (ctx.item.runtime != null) return error.InvalidArchive;
                        ctx.expected.policy = .{
                            .stop = .terminal,
                            .continuation = .owner_scheduled,
                        };
                        ctx.expected.schedule = publicationSchedule(ctx.expected);
                    }
                }

                fn commandInteract(
                    ctx: *@This(),
                    interaction: @FieldType(workspace.PublicationCommand, "interact"),
                ) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (!std.meta.eql(
                        try wp.identity(interaction.expected.work, .work),
                        ctx.item.work,
                    ) or
                        interaction.expected.execution_revision != before.execution_revision or
                        interaction.expected.control_revision != before.control_revision or
                        ctx.item.execution_revision != before.execution_revision or
                        ctx.item.control_revision -| before.control_revision != 1 or
                        ctx.actual.delivery != .settled_reply) return error.InvalidArchive;
                    ctx.expected.schedule = if (before.control.blocker == .publication_refused or
                        state.Blocker.certification(before.control.blocker))
                        .parked
                    else
                        .queued;
                }

                fn commandControl(
                    ctx: *@This(),
                    control: @FieldType(workspace.PublicationCommand, "control"),
                ) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (control.execution != before.execution_revision or
                        control.control != before.control_revision)
                        return error.InvalidArchive;
                    if (before.control.outcome == .completed or before.control.outcome == .failed or
                        before.control.outcome == .cancelled)
                        return error.InvalidArchive;
                    const advanced = ctx.item.execution_revision > before.execution_revision;
                    if (control.command == .advance) {
                        try ctx.advanceControl(before, advanced);
                    } else {
                        if (ctx.item.control_revision -| before.control_revision != 1)
                            return error.InvalidArchive;
                        try ctx.changeControl(before, advanced, control);
                    }
                }

                fn commandStart(
                    ctx: *@This(),
                    start: @FieldType(workspace.PublicationCommand, "start"),
                ) !void {
                    if (ctx.prior != null or ctx.actual.instrument) return error.InvalidArchive;
                    if (!std.meta.eql(ctx.item.runtime, start.runtime)) return error.InvalidArchive;
                    ctx.expected.policy = start.policy;
                    ctx.expected.schedule =
                        if (try ctx.sliced()) .queued else publicationSchedule(ctx.expected);
                }

                fn commandRequestCut(
                    ctx: *@This(),
                    selection: @FieldType(workspace.PublicationCommand, "request_cut"),
                ) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (selection.expected.execution_revision != before.execution_revision or
                        selection.expected.control_revision != before.control_revision or
                        !std.meta.eql(
                            try wp.identity(selection.expected.work, .work),
                            ctx.item.work,
                        ) or
                        ctx.item.execution_revision != before.execution_revision or
                        ctx.actual.delivery == .dispatching or
                        ctx.actual.delivery == .unknown or
                        ctx.actual.delivery != before.control.delivery)
                        return error.InvalidArchive;
                    if (ctx.event_value.kind == .workspace_progress) {
                        if (ctx.item.control_revision != before.control_revision or
                            (selection.level == .guest_cut and before.outer_operation != null) or
                            !contracts.eql(ctx.item.guard, before.guard))
                            return error.InvalidArchive;
                        if (state.Blocker.certification(before.control.blocker)) {
                            const same_outer =
                                contracts.eql(ctx.item.outer_operation, before.outer_operation);
                            if (ctx.actual.blocker != before.control.blocker or
                                (!same_outer and !try ctx.clearedOuter(before)))
                                return error.InvalidArchive;
                            ctx.cut_rule = .refused;
                        } else if (!try ctx.held(before) or ctx.cut_rule != .refused)
                            return error.InvalidArchive;
                        if (ctx.actual.blocker != .publication_refused and
                            ctx.actual.schedule != before.control.schedule)
                            return error.InvalidArchive;
                        return;
                    }
                    if (ctx.item.control_revision -| before.control_revision != 1 or
                        ctx.item.runtime_capsule == null)
                        return error.InvalidArchive;
                    const capsule_bytes =
                        try store(ctx.self).object(ctx.a, ctx.item.runtime_capsule.?, null);
                    defer ctx.a.free(capsule_bytes);
                    var capsule = try task_types.readCapsule(ctx.a, capsule_bytes);
                    defer capsule.deinit();
                    if (!same(@tagName(capsule.value.record.kind), @tagName(selection.level)))
                        return error.InvalidArchive;
                }

                fn commandPump(
                    ctx: *@This(),
                    selection: @FieldType(workspace.PublicationCommand, "pump"),
                ) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (selection.expected.execution_revision != before.execution_revision or
                        selection.expected.control_revision != before.control_revision or
                        !std.meta.eql(
                            try wp.identity(selection.expected.work, .work),
                            ctx.item.work,
                        ) or ctx.item.control_revision -| before.control_revision != 1 or
                        selection.base_quantum == 0 or
                        selection.base_quantum > 1048576)
                        return error.InvalidArchive;
                    if (try ctx.held(before)) return;
                    if (ctx.execution_changed) {
                        ctx.expected.schedule = publicationSchedule(ctx.expected);
                    } else if (ctx.guarded_progress) {
                        if (ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        if (ctx.expected.blocker == .publication_refused or
                            state.Blocker.certification(ctx.expected.blocker))
                            ctx.expected.blocker = null;
                        ctx.expected.schedule = guardSchedule(
                            ctx.item.guard.?,
                            ctx.expected.policy,
                            ctx.expected.blocker,
                        );
                    } else if (before.outer_operation == null and
                        try trialControlReady(
                            ctx.self,
                            ctx.initial.?.work,
                            before.control.delivery,
                        ))
                    {
                        if (ctx.item.outer_operation != null or ctx.actual.delivery != .ready)
                            return error.InvalidArchive;
                        ctx.expected.delivery = .ready;
                        ctx.expected.schedule = .queued;
                        ctx.expected.blocker = null;
                    } else {
                        if (ctx.item.outer_operation == null or
                            ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        ctx.expected.schedule = try ctx.suspension();
                    }
                }

                fn commandRealize(
                    ctx: *@This(),
                    selection: @FieldType(workspace.PublicationCommand, "realize"),
                ) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (before.outer_operation != null or
                        selection.execution != before.execution_revision or
                        selection.control != before.control_revision or
                        selection.realization != before.realization_revision or
                        ctx.item.execution_revision != before.execution_revision or
                        ctx.item.control_revision -| before.control_revision != 1 or
                        ctx.item.realization_revision -| before.realization_revision != 1 or
                        !std.meta.eql(ctx.item.runtime, selection.runtime) or
                        !std.meta.eql(ctx.item.runtime_capsule, selection.target) or
                        ctx.actual.delivery == .dispatching or
                        ctx.actual.delivery == .unknown or
                        ctx.actual.delivery != before.control.delivery)
                        return error.InvalidArchive;
                    try validateRuntimeSwitch(
                        ctx.self,
                        ctx.a,
                        ctx.parent.id,
                        ctx.item,
                        before,
                        selection,
                    );
                }

                fn commandGuard(ctx: *@This(), decoded: workspace.PublicationCommand) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    try validateGuardSelection(
                        ctx.self,
                        ctx.a,
                        ctx.parent.id,
                        ctx.item,
                        before,
                        decoded,
                    );
                    if (decoded == .unguard and
                        state.Blocker.certification(ctx.expected.blocker))
                        ctx.expected.blocker = null;
                }

                fn spontaneous(ctx: *@This()) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (ctx.event_value.kind == .resumed) return ctx.reopened(before);
                    if (before.control.schedule == .parked and !ctx.retrying_cleanup) {
                        if (ctx.observer_progress) return;
                        if (before.control.delivery != .dispatching) return error.InvalidArchive;
                        return ctx.deliveryProgress(before);
                    }
                    if (ctx.item.control_revision == before.control_revision and
                        try ctx.held(before)) return;
                    if (ctx.item.execution_revision > before.execution_revision) {
                        if (ctx.item.control_revision != before.control_revision)
                            return error.InvalidArchive;
                        ctx.expected.schedule = publicationSchedule(ctx.expected);
                    } else if (ctx.guarded_progress) {
                        if (ctx.item.control_revision != before.control_revision or
                            ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        if (ctx.expected.blocker == .publication_refused or
                            state.Blocker.certification(ctx.expected.blocker))
                            ctx.expected.blocker = null;
                        ctx.expected.schedule = guardSchedule(
                            ctx.item.guard.?,
                            ctx.expected.policy,
                            ctx.expected.blocker,
                        );
                    } else if (ctx.item.outer_operation != null and
                        ctx.item.control_revision == before.control_revision and
                        (before.outer_operation != null or try ctx.sliced()))
                    {
                        if (ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        ctx.expected.schedule = try ctx.suspension();
                    } else if (ctx.observer_progress) {
                        if (ctx.item.control_revision != before.control_revision or
                            ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                    } else if (ctx.item.control_revision > before.control_revision) {
                        if (ctx.item.execution_revision != before.execution_revision or
                            !try workspaceStoppedAt(
                                ctx.self,
                                ctx.a,
                                ctx.parent.id,
                                ctx.event_value.seq - 1,
                            ) or ctx.actual.delivery !=
                            before.control.delivery) return error.InvalidArchive;
                        ctx.expected.schedule = .parked;
                    } else {
                        try ctx.deliveryProgress(before);
                    }
                }

                fn selectedCommand(ctx: *@This(), decoded: workspace.PublicationCommand) !void {
                    switch (decoded) {
                        .stop_observing => {},
                        .build,
                        .context,
                        .specialize,
                        .semantic,
                        .residual,
                        .realize_controller,
                        .lift,
                        => return error.InvalidArchive,
                        .guard, .unguard => try ctx.commandGuard(decoded),
                        .realize => |selection| try ctx.commandRealize(selection),
                        .pump => |selection| try ctx.commandPump(selection),
                        .request_cut => |selection| try ctx.commandRequestCut(selection),
                        .start => |start| try ctx.commandStart(start),
                        .control => |control| try ctx.commandControl(control),
                        .interact => |interaction| try ctx.commandInteract(interaction),
                        .delegate => |selection| try ctx.commandDelegate(selection),
                    }
                }

                fn clearedReference(ctx: *@This(), before: state.WorkPublication) !bool {
                    var previous = before.guard orelse return false;
                    const reference = previous.reference_operation orelse return false;
                    const current = ctx.item.guard orelse return false;
                    if (current.reference_operation != null or before.outer_operation != null or
                        ctx.item.outer_operation != null) return false;
                    previous.reference_operation = null;
                    previous.revision = current.revision;
                    if (!contracts.eql(previous, current)) return false;
                    if (state.Blocker.certificationDecided(ctx.actual.blocker)) return true;
                    if (ctx.actual.blocker != null and
                        ctx.actual.blocker != .publication_refused) return false;
                    return Refusals.fencedOperation(ctx.self, reference);
                }

                fn held(ctx: *@This(), before: state.WorkPublication) !bool {
                    if (ctx.guarded_progress and !try ctx.clearedReference(before)) return false;
                    if (ctx.actual.blocker == null or
                        (!state.Blocker.held(ctx.actual.blocker) and
                            ctx.actual.blocker == before.control.blocker))
                        return ctx.kept(before);
                    const refused = ctx.actual.blocker == .publication_refused;
                    const deferred = ctx.actual.blocker == .certification_deferred;
                    const turn = if (refused or deferred) before.outer_operation else null;
                    const ok_turn = contracts.eql(ctx.item.outer_operation, turn) or
                        (refused and try ctx.clearedOuter(before));
                    if (!state.Blocker.held(ctx.actual.blocker) or ctx.execution_changed or
                        !ok_turn or
                        ctx.actual.delivery != before.control.delivery) return false;
                    if (!refused and !deferred and ctx.observed.work.cut == null and
                        ctx.actual.cancellation != null and !ctx.actual.cancellation_applied)
                    {
                        if (ctx.initial.?.work.cut) |record|
                            ctx.abandoned_pending = record.class == null and
                                try ctx.pendingNonCancel(before);
                    }
                    ctx.cut_rule = if (refused) .refused else .carried;
                    ctx.expected.blocker = ctx.actual.blocker;
                    ctx.expected.schedule = .parked;
                    return true;
                }

                fn kept(ctx: *@This(), before: state.WorkPublication) !bool {
                    const same_turn = contracts.eql(
                        ctx.item.outer_operation,
                        before.outer_operation,
                    ) or try ctx.clearedOuter(before);
                    if (ctx.execution_changed or ctx.actual.delivery != before.control.delivery or
                        !same_turn)
                        return false;
                    const after = ctx.observed.work.cut orelse return false;
                    const prior = ctx.initial.?.work.cut;
                    const same_cut = contracts.eql(@as(?state.CutRecord, after), prior);
                    if (same_cut or !try ctx.refusal(prior, after) or
                        ctx.blocks(after, .refusal)) return false;
                    ctx.cut_rule = .refused;
                    const command = if (ctx.command) |issued| std.meta.activeTag(issued) else null;
                    turn_verdict.retryWork(&ctx.expected, command);
                    return true;
                }

                fn requestedCut(ctx: *@This()) bool {
                    return ctx.event_value.kind == .workspace_progress and
                        ctx.command != null and ctx.command.? == .request_cut;
                }

                fn priorCancel(ctx: *@This()) !?bool {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (before.outer_operation == null) return null;
                    const turn = ctx.initial.?.work.outer_operation orelse
                        return error.InvalidArchive;
                    return try turn_verdict.pendingCancel(store(ctx.self), ctx.a, turn);
                }

                fn refusedCancel(ctx: *@This(), prior: ?state.CutRecord) !bool {
                    if (ctx.requestedCut()) {
                        if (try ctx.priorCancel()) |cancel| return cancel;
                        const previous = prior orelse return false;
                        return previous.class != null and previous.cancel;
                    }
                    if (ctx.actual.cancellation == null) return false;
                    if (ctx.actual.delivery == .unknown) {
                        if (try ctx.priorCancel()) |cancel| return cancel;
                        return Execution.authorizesUnknown(
                            ctx.self,
                            ctx.a,
                            ctx.initial.?.*,
                            ctx.command,
                            ctx.event_value.seq,
                        );
                    }
                    const explicit = if (ctx.command) |issued|
                        issued == .control and issued.control.command.isCancellation()
                    else
                        false;
                    if (ctx.actual.cancellation_applied) {
                        if (try ctx.priorCancel()) |cancel| return cancel;
                        if (!explicit) return false;
                    }
                    return turn_verdict.deliveryCanCancel(ctx.actual.delivery);
                }

                fn refusal(ctx: *@This(), prior: ?state.CutRecord, after: state.CutRecord) !bool {
                    var work = ctx.observed.work;
                    var initial = ctx.initial.?.work;
                    if (ctx.requestedCut()) {
                        work.guard = null;
                        initial.guard = null;
                    }
                    const turn: turn_verdict.Turn = .{ .work = &work };
                    const before: turn_verdict.Turn = .{ .work = &initial };
                    const base = if (prior) |cut| cut.at else null;
                    const named = if (after.at) |at| at.capsule != null else false;
                    const retired = turn.pending() == null and named and
                        !contracts.eql(base, after.at);
                    if (retired or (ctx.requestedCut() and before.pending() != null)) {
                        const pending = before.pending() orelse return false;
                        const stamp = try Refusals.stampTurn(ctx.self, ctx.a, base, pending);
                        if (!contracts.eql(stamp, after.at)) return false;
                    }
                    const cancel = try ctx.refusedCancel(prior);
                    if (!ctx.requestedCut() and cancel and !after.cancel) return false;
                    const moment = Refusals.cutPublished(
                        ctx.self,
                        ctx.a,
                        ctx.parent,
                        turn,
                        prior,
                        after,
                        false,
                        cancel,
                    ) catch |err| switch (err) {
                        error.InvalidArchive => return false,
                        else => return err,
                    };
                    return moment == .refusal;
                }

                fn cutTransition(ctx: *@This()) !void {
                    const after = ctx.observed.work.cut;
                    if (ctx.prior == null or ctx.execution_changed or ctx.abandoned_pending) {
                        if (after != null) return error.InvalidArchive;
                        return;
                    }
                    const initial: turn_verdict.Turn = .{ .work = &ctx.initial.?.work };
                    const prior = initial.stored();
                    if (ctx.cut_rule == .carried) {
                        const turn: turn_verdict.Turn = .{ .work = &ctx.observed.work };
                        const previous = initial.pending();
                        var expected = prior;
                        if (turn.pending()) |operation| {
                            if (previous == null or
                                !contracts.eql(previous.?.capsule, operation.capsule))
                                expected = try Refusals.progressedAt(
                                    ctx.self,
                                    ctx.a,
                                    prior,
                                    operation,
                                    null,
                                );
                        }
                        if (!contracts.eql(after, expected)) return error.InvalidArchive;
                        return;
                    }
                    const record = after orelse return error.InvalidArchive;
                    ctx.executable = record.executable;
                    if (ctx.cut_rule == .reopened) return;
                    if (contracts.eql(after, prior) or !try ctx.refusal(prior, record))
                        return error.InvalidArchive;
                    if (ctx.requestedCut() and
                        state.Blocker.certification(ctx.prior.?.control.blocker)) return;
                    if (ctx.blocks(record, .refusal) !=
                        (ctx.actual.blocker == .publication_refused)) return error.InvalidArchive;
                }

                fn reopened(ctx: *@This(), before: state.WorkPublication) !void {
                    if (ctx.execution_changed or
                        !contracts.eql(ctx.item.guard, before.guard) or
                        ctx.item.control_revision != before.control_revision or
                        ctx.actual.delivery != before.control.delivery or
                        !contracts.eql(ctx.item.outer_operation, before.outer_operation))
                        return error.InvalidArchive;
                    const work = &ctx.observed.work;
                    const after = work.cut orelse return error.InvalidArchive;
                    const previous = ctx.initial.?.work;
                    if (before.control.schedule == .parked and
                        !turn_verdict.parkedRetry(previous)) return error.InvalidArchive;
                    const prior = previous.cut;
                    const moment = try Refusals.cutPublished(
                        ctx.self,
                        ctx.a,
                        ctx.parent,
                        .{ .work = work },
                        prior,
                        after,
                        false,
                        null,
                    );
                    if (moment != .reopen) return error.InvalidArchive;
                    ctx.cut_rule = .reopened;
                    if (!ctx.blocks(after, .reopen)) return;
                    ctx.expected.blocker = .publication_refused;
                    ctx.expected.schedule = .parked;
                }

                fn blocks(
                    ctx: *@This(),
                    record: state.CutRecord,
                    moment: turn_verdict.Moment,
                ) bool {
                    const facts: turn_verdict.Facts = .{
                        .cancelling = !ctx.requestedCut() and ctx.actual.cancellation != null and
                            !ctx.actual.cancellation_applied and
                            turn_verdict.deliveryCanCancel(ctx.actual.delivery),
                        .cancel = record.cancel,
                    };
                    return turn_verdict.Verdict.validate(record, facts, moment) == .blocks;
                }

                fn waitsForPort(ctx: *@This(), control: workspace.ControlObservation) !bool {
                    const work = ctx.observed.work;
                    return control.delivery == .ready and
                        turn_verdict.mayWaitForPort(work, control.schedule, control.blocker) and
                        try Cleanup.active(store(ctx.self), work);
                }

                fn equalObservation(ctx: *@This()) !void {
                    if (try ctx.waitsForPort(ctx.expected)) {
                        ctx.expected.schedule = .parked;
                        if (ctx.expected.blocker == .observation_blocked)
                            ctx.expected.blocker = null;
                    }
                    if (ctx.prior == null and state.Blocker.certification(ctx.actual.blocker)) {
                        if (ctx.actual.outcome != .progressed or ctx.item.guest_work != 0 or
                            ctx.actual.delivery != null) return error.InvalidArchive;
                        ctx.expected.blocker = ctx.actual.blocker;
                        ctx.expected.schedule = .parked;
                    }
                    const expected_bytes = try contracts.encodeOwned(
                        workspace.ControlObservation,
                        ctx.a,
                        ctx.expected,
                    );
                    defer ctx.a.free(expected_bytes);
                    const actual_bytes =
                        try contracts.encodeOwned(workspace.ControlObservation, ctx.a, ctx.actual);
                    defer ctx.a.free(actual_bytes);
                    if (!same(expected_bytes, actual_bytes)) return error.InvalidArchive;
                }
                fn advanceControl(
                    ctx: *@This(),
                    before: state.WorkPublication,
                    advanced: bool,
                ) !void {
                    if (ctx.item.control_revision == before.control_revision and
                        try ctx.held(before)) return;
                    if (!advanced and ctx.guarded_progress) {
                        if (ctx.item.control_revision != before.control_revision or
                            ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        if (ctx.expected.blocker == .publication_refused or
                            state.Blocker.certification(ctx.expected.blocker))
                            ctx.expected.blocker = null;
                        ctx.expected.schedule = guardSchedule(
                            ctx.item.guard.?,
                            ctx.expected.policy,
                            ctx.expected.blocker,
                        );
                    } else if (!advanced and before.outer_operation == null and
                        try trialControlReady(
                            ctx.self,
                            ctx.initial.?.work,
                            before.control.delivery,
                        ))
                    {
                        if (ctx.item.control_revision -| before.control_revision != 1 or
                            ctx.item.outer_operation != null or ctx.actual.delivery != .ready)
                            return error.InvalidArchive;
                        ctx.expected.delivery = .ready;
                        ctx.expected.schedule = .queued;
                        ctx.expected.blocker = null;
                    } else if (advanced) {
                        if (ctx.item.control_revision != before.control_revision)
                            return error.InvalidArchive;
                        ctx.expected.schedule = publicationSchedule(ctx.expected);
                    } else {
                        if (ctx.item.control_revision != before.control_revision or
                            ctx.item.outer_operation == null or
                            ctx.actual.delivery != before.control.delivery or
                            (before.outer_operation == null and !try ctx.sliced()))
                            return error.InvalidArchive;
                        ctx.expected.schedule = try ctx.suspension();
                    }
                }
                fn changeControl(
                    ctx: *@This(),
                    before: state.WorkPublication,
                    advanced: bool,
                    control: @FieldType(workspace.PublicationCommand, "control"),
                ) !void {
                    if (control.command == .park or control.command == .delegate) {
                        if (ctx.guarded_progress or
                            !contracts.eql(ctx.item.outer_operation, before.outer_operation) or
                            ctx.observed.work.floor != ctx.initial.?.work.floor)
                            return error.InvalidArchive;
                    }
                    switch (control.command) {
                        .park => {
                            if (advanced or ctx.actual.delivery != before.control.delivery)
                                return error.InvalidArchive;
                            ctx.expected.schedule = .parked;
                        },
                        .delegate => |policy| {
                            if (advanced) return error.InvalidArchive;
                            const delegated = delegatedControl(
                                before.control,
                                before.outer_operation != null,
                                before.guard,
                                policy,
                            );
                            ctx.expected.policy = delegated.policy;
                            ctx.expected.delivery = delegated.delivery;
                            ctx.expected.schedule = delegated.schedule;
                        },
                        .cancel_unknown => |selected| try ctx.selectedCancellation(
                            before,
                            advanced,
                            selected.reason,
                        ),
                        .cancel => |reason| {
                            if (before.control.delivery == .refused and
                                try ctx.pendingCleanup() and
                                (advanced or ctx.item.outer_operation != null))
                                return error.InvalidArchive;
                            ctx.expected.cancellation = ctx.expected.cancellation orelse reason;
                            if (before.control.delivery == .captured and
                                ctx.expected.blocker == .publication_refused)
                                ctx.expected.blocker = null;
                            if (try ctx.held(before)) return;
                            if (advanced) {
                                ctx.expected.schedule = publicationSchedule(ctx.expected);
                            } else if (try observationBlockedAt(before, ctx.prefix)) {
                                try ctx.deferCancellation(before);
                            } else {
                                if (try ctx.continueCleanup()) return;
                                if (ctx.actual.delivery != before.control.delivery)
                                    return error.InvalidArchive;
                                ctx.expected.schedule = try ctx.pendingCancelSchedule();
                            }
                        },
                        .advance => unreachable,
                    }
                }
                fn selectedCancellation(
                    ctx: *@This(),
                    before: state.WorkPublication,
                    advanced: bool,
                    reason: state.Reason,
                ) !void {
                    if (before.control.delivery != .unknown) return error.InvalidArchive;
                    if (ctx.expected.cancellation == null)
                        ctx.expected.cancellation = reason;
                    if (try ctx.pendingCleanup()) {
                        const prior = ctx.initial.?.occurrence;
                        if (advanced or ctx.item.outer_operation != null or
                            !contracts.eql(prior, ctx.observed.occurrence))
                            return error.InvalidArchive;
                        ctx.expected.schedule = .parked;
                        return;
                    }
                    if (try ctx.held(before)) return;
                    if (advanced) {
                        ctx.expected.schedule = publicationSchedule(ctx.expected);
                    } else {
                        if (ctx.item.outer_operation == null or
                            (before.outer_operation == null and !try ctx.sliced()) or
                            ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        ctx.expected.schedule = .queued;
                    }
                }
                fn deferCancellation(ctx: *@This(), before: state.WorkPublication) !void {
                    if (ctx.actual.delivery != before.control.delivery or
                        !std.meta.eql(ctx.item.outer_operation, before.outer_operation))
                        return error.InvalidArchive;
                    if (ctx.observed.work.cut == null and ctx.replacesTurn(before, false))
                        ctx.abandoned_pending = true;
                    ctx.expected.schedule = .queued;
                    ctx.expected.blocker = .observation_blocked;
                }
                fn pendingCleanup(ctx: *@This()) !bool {
                    const p = ctx.initial.?.occurrence orelse return error.InvalidArchive;
                    return Cleanup.protectedAt(store(ctx.self), ctx.initial.?.work, p);
                }
                fn continueCleanup(ctx: *@This()) !bool {
                    if (ctx.item.outer_operation != null) return false;
                    const initial = ctx.initial.?;
                    const prior = initial.occurrence orelse return false;
                    const next = try Execution.continueCleanup(ctx.self, initial.work, prior) orelse
                        return false;
                    var pending = prior;
                    if (next.rearm) {
                        pending.state = .ready;
                        ctx.expected.delivery = .ready;
                    }
                    if (!contracts.eql(ctx.observed.occurrence, pending))
                        return error.InvalidArchive;
                    ctx.expected.schedule = next.schedule;
                    if (next.schedule == .queued) ctx.expected.blocker = null;
                    return true;
                }
                fn pendingCancelSchedule(ctx: *@This()) !state.Schedule {
                    if (ctx.item.outer_operation != null) return .queued;
                    return switch (ctx.actual.delivery orelse return error.InvalidArchive) {
                        .dispatching => .active,
                        .captured => .queued,
                        .unknown => try ctx.unknownCancelSchedule(),
                        .refused => if (try ctx.pendingCleanup())
                            .parked
                        else
                            error.InvalidArchive,
                        else => error.InvalidArchive,
                    };
                }
                fn unknownCancelSchedule(ctx: *@This()) !state.Schedule {
                    if (ctx.actual.schedule != .queued) return .parked;
                    const prior = ctx.initial.?;
                    const pending = prior.occurrence orelse return error.InvalidArchive;
                    if (prior.work.outer_operation != null or pending.state != .unknown or
                        !contracts.eql(prior.work.current_occurrence, pending.id) or
                        !contracts.eql(ctx.observed.work.current_occurrence, pending.id) or
                        !contracts.eql(prior.occurrence, ctx.observed.occurrence))
                        return error.InvalidArchive;
                    if (!try Execution.cancelDelivery(
                        ctx.self,
                        ctx.a,
                        prior.work,
                        pending,
                        ctx.event_value.seq,
                    )) return error.InvalidArchive;
                    ctx.expected.blocker = null;
                    return .queued;
                }
                fn unsentWait(ctx: *@This(), before: state.WorkPublication) !void {
                    const prior = ctx.initial orelse return error.InvalidArchive;
                    const pending = prior.occurrence orelse return error.InvalidArchive;
                    if (before.control.schedule != .queued or
                        (before.control.blocker != .observation_blocked and
                            before.control.blocker != null) or
                        before.control.cancellation == null or before.outer_operation != null or
                        pending.state != .not_sent or
                        !contracts.eql(pending.work, prior.work.id) or
                        !contracts.eql(ctx.observed.work.current_occurrence, pending.id) or
                        !contracts.eql(prior.occurrence, ctx.observed.occurrence) or
                        !try ctx.pendingCleanup()) return error.InvalidArchive;
                    ctx.expected.schedule = .parked;
                    ctx.expected.blocker = Execution.deliveryBlocker(pending) orelse
                        return error.InvalidArchive;
                }

                fn unsuccessfulDelivery(ctx: *@This(), before: state.WorkPublication) !void {
                    const prior = ctx.initial orelse return error.InvalidArchive;
                    const pending = prior.occurrence orelse return error.InvalidArchive;
                    const next = ctx.observed.occurrence orelse return error.InvalidArchive;
                    const binding = pending.binding(ctx.parent.id);
                    const transition = @import("../occurrence.zig");
                    const expected = switch (next.state) {
                        .not_sent => |attempt| transition.notSent(pending, binding, attempt.id),
                        .refused => |attempt| transition.refused(pending, binding, attempt.id),
                        else => return error.InvalidArchive,
                    } catch return error.InvalidArchive;
                    if (!contracts.eql(expected, next) or
                        !contracts.eql(pending.work, prior.work.id) or
                        !contracts.eql(prior.work.current_occurrence, pending.id) or
                        !contracts.eql(ctx.observed.work.current_occurrence, pending.id))
                        return error.InvalidArchive;

                    const pending_cancel = before.control.cancellation != null and
                        !before.control.cancellation_applied;
                    if (ctx.actual.blocker == null) {
                        if (!pending_cancel) return error.InvalidArchive;
                        ctx.expected.schedule =
                            if (before.control.schedule == .parked) .parked else .queued;
                        ctx.expected.blocker = null;
                        return;
                    }
                    if (try Cleanup.preempts(store(ctx.self), prior.work))
                        return error.InvalidArchive;
                    ctx.expected.schedule = .parked;
                    if (next.state == .refused) {
                        ctx.expected.blocker = Execution.deliveryBlocker(next);
                        return;
                    }
                    ctx.expected.blocker = switch (ctx.actual.blocker.?) {
                        .unavailable_environment,
                        .helper_unavailable,
                        .credential_unavailable,
                        .credential_binding_mismatch,
                        .model_unavailable,
                        .unsupported_inference_capability,
                        .chatgpt_sign_in_required,
                        .chatgpt_plan_usage_disabled,
                        => ctx.actual.blocker,
                        else => return error.InvalidArchive,
                    };
                }
                fn deliveryProgress(ctx: *@This(), before: state.WorkPublication) !void {
                    if (ctx.item.execution_revision != before.execution_revision or
                        ctx.item.control_revision != before.control_revision or
                        ctx.actual.delivery == null)
                        return error.InvalidArchive;
                    if (ctx.actual.delivery == .not_sent and before.control.delivery == .not_sent)
                        return ctx.unsentWait(before);
                    if (ctx.actual.delivery == .settled_reply and
                        before.control.delivery == .settled_reply and
                        before.control.trial and
                        before.control.policy.continuation == .explicit_only and
                        before.control.cancellation == null)
                    {
                        ctx.expected.schedule = .parked;
                    } else if (ctx.actual.delivery == before.control.delivery and
                        ctx.actual.blocker != null)
                    {
                        // A dispatch/interpretation rejection records an actual
                        // environmental diagnostic, not an execution result.
                        if (ctx.actual.delivery != .ready and ctx.actual.delivery != .captured and
                            ctx.actual.delivery != .unknown and ctx.actual.delivery != .refused)
                            return error.InvalidArchive;
                        ctx.expected.blocker = ctx.actual.blocker;
                        ctx.expected.schedule = .parked;
                    } else switch (ctx.actual.delivery.?) {
                        .dispatching => {
                            ctx.expected.schedule = .active;
                            ctx.expected.blocker = null;
                        },
                        .not_sent, .refused => try ctx.unsuccessfulDelivery(before),
                        .captured, .settled_reply => {
                            ctx.expected.schedule =
                                if (before.control.schedule == .parked) .parked else .queued;
                            ctx.expected.blocker = null;
                        },
                        .unknown => {
                            ctx.expected.schedule = .parked;
                            ctx.expected.blocker = .unavailable_environment;
                        },
                        else => return error.InvalidArchive,
                    }
                }
            };
        }
    };
}
