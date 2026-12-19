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
        const Refusals = turn_verdict.Operations(Types, Self);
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
            var validation = WorkspaceControlValidation{
                .self = self,
                .a = a,
                .parent = parent,
                .event_value = event_value,
                .item = item,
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
        const WorkspaceControlValidation = workspaceControlValidationType();
        fn workspaceControlValidationType() type {
            return struct {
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
                actual: workspace.ControlObservation,
                expected: workspace.ControlObservation,
                execution_changed: bool,
                guarded_progress: bool,
                observer_progress: bool,
                sliced_work: ?bool,
                cut_rule: enum { carried, refused, reopened },
                executable: ?state.Digest = null,
                abandoned_pending: bool,
                fn sliced(ctx: *@This()) !bool {
                    if (ctx.sliced_work == null) ctx.sliced_work =
                        try slicedWork(ctx.self, ctx.a, ctx.parent.id, ctx.item.runtime);
                    return ctx.sliced_work.?;
                }
                fn suspension(ctx: *@This()) !state.Schedule {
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
                    var prior = try ctx.observation(before);
                    defer prior.deinit();
                    var after = try ctx.observation(ctx.item);
                    defer after.deinit();
                    var carried = after.value;
                    if (stopping) {
                        const observer = prior.value.work.observer orelse return false;
                        if (carried.work.observer == null or !carried.work.observer.?.stopped)
                            return false;
                        carried.work.observer.?.stopped = observer.stopped;
                    }
                    carried.work.policy = prior.value.work.policy;
                    carried.work.schedule = prior.value.work.schedule;
                    carried.work.control_revision = prior.value.work.control_revision;
                    carried.work.event_watermark = prior.value.work.event_watermark;
                    return contracts.eql(carried, prior.value);
                }
                fn run(ctx: *@This()) !void {
                    if (!try ctx.carriesDeferredCancel())
                        try refusedUnderCancel(ctx.self, ctx.a, ctx.item, ctx.prefix);
                    if (try validateObserverSuccessionPublication(
                        ctx.self,
                        ctx.a,
                        ctx.event_value,
                        ctx.item,
                        ctx.prior,
                        ctx.command,
                    )) return ctx.cutTransition();
                    if (try ctx.abandoned()) return;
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
                        ctx.command,
                        ctx.prefix,
                    );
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
                    var after = try ctx.observation(ctx.item);
                    defer after.deinit();
                    var prior = try ctx.observation(before);
                    defer prior.deinit();
                    const record = after.value.work.cut orelse return error.InvalidArchive;
                    var unlifted = after.value;
                    unlifted.work.cut = prior.value.work.cut;
                    unlifted.work.event_watermark = prior.value.work.event_watermark;
                    if (prior.value.work.blocker == .publication_refused and
                        after.value.work.blocker == null)
                        unlifted.work.blocker = .publication_refused;
                    if (!contracts.eql(unlifted, prior.value)) return error.InvalidArchive;
                    const turn: turn_verdict.Turn = .{ .work = &after.value.work };
                    const prior_cut = prior.value.work.cut;
                    try Refusals.liftAdmitted(ctx.self, ctx.parent, turn, prior_cut, record);
                    ctx.executable = record.executable;
                    return true;
                }

                fn abandoned(ctx: *@This()) !bool {
                    const before = ctx.prior orelse return false;
                    const issued = ctx.command orelse return ctx.refusalAbandoned(before, 0);
                    if (issued == .pump) return ctx.refusalAbandoned(before, 1);
                    if (issued == .control and issued.control.command == .advance)
                        return (before.outer_operation != null or try ctx.cutOf(before) != null) and
                            issued.control.execution == before.execution_revision and
                            issued.control.control == before.control_revision and
                            try ctx.refusalAbandoned(before, 0);
                    if (issued != .control or (issued.control.command != .cancel and
                        issued.control.command != .cancel_unknown)) return false;
                    const control = issued.control;
                    const unknown = control.command == .cancel_unknown;
                    if (unknown and (before.control.delivery != .unknown or
                        before.outer_operation != null)) return false;
                    const record = try ctx.cutOf(before);
                    if (record == null or record.?.class == null)
                        return !unknown and try ctx.pendingNonCancel(before) and
                            try ctx.cancelAbandoned(before, control);
                    const can_cancel = !before.control.cancellation_applied and
                        (turn_verdict.deliveryCanCancel(before.control.delivery) or
                            (unknown and before.control.delivery == .unknown));
                    const facts: turn_verdict.Facts =
                        .{ .cancelling = can_cancel, .cancel = record.?.cancel };
                    if (turn_verdict.Verdict.validate(record.?, facts, .reopen) != .abandons)
                        return false;
                    if (ctx.item.outer_operation != null or
                        ctx.actual.blocker == .observation_blocked) return false;
                    if (!try ctx.cancelAbandoned(before, control)) return error.InvalidArchive;
                    return true;
                }
                fn pendingNonCancel(ctx: *@This(), before: state.WorkPublication) !bool {
                    if (before.outer_operation == null or
                        !turn_verdict.deliveryCanCancel(before.control.delivery))
                        return false;
                    var decoded = try ctx.observation(before);
                    defer decoded.deinit();
                    const pending = decoded.value.work.outer_operation orelse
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
                        !try ctx.abandonKeeps(before)) return false;
                    var expected = before.control;
                    if (expected.cancellation == null)
                        expected.cancellation = switch (control.command) {
                            .cancel => |reason| reason,
                            .cancel_unknown => |selected| selected.reason,
                            else => return false,
                        };
                    expected.cancellation_applied = false;
                    expected.blocker = null;
                    expected.schedule = .queued;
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
                        turn_verdict.deliveryCanCancel(before.control.delivery);
                    if (!cancelling or ctx.item.outer_operation != null or
                        ctx.item.control_revision != before.control_revision +| bump or
                        !try ctx.abandonKeeps(before)) return false;
                    var expected = before.control;
                    expected.blocker = null;
                    expected.schedule = .queued;
                    return contracts.eql(expected, ctx.item.control);
                }

                fn abandonKeeps(ctx: *@This(), before: state.WorkPublication) !bool {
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
                        try ctx.cutOf(ctx.item) == null;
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

                fn outerProgress(ctx: *@This()) !void {
                    if (ctx.execution_changed and ctx.item.outer_operation != null)
                        return error.InvalidArchive;
                    if (ctx.item.outer_operation) |current_capsule| {
                        if (ctx.prior) |before| {
                            if (before.outer_operation) |previous_capsule| {
                                if (!contracts.eql(current_capsule, previous_capsule) and
                                    try abandonedTurn(
                                        ctx.self,
                                        ctx.a,
                                        ctx.parent.id,
                                        ctx.item,
                                        before,
                                    ))
                                {
                                    if (!try ctx.begins()) return error.InvalidArchive;
                                    ctx.abandoned_pending = true;
                                } else if (!contracts.eql(current_capsule, previous_capsule)) {
                                    const before_bytes =
                                        try store(ctx.self).object(ctx.a, previous_capsule, null);
                                    defer ctx.a.free(before_bytes);
                                    const after_bytes =
                                        try store(ctx.self).object(ctx.a, current_capsule, null);
                                    defer ctx.a.free(after_bytes);
                                    var previous =
                                        try task_types.readCapsule(ctx.a, before_bytes);
                                    defer previous.deinit();
                                    var current =
                                        try task_types.readCapsule(ctx.a, after_bytes);
                                    defer current.deinit();
                                    const prior = previous.value.record;
                                    const next = current.value.record;
                                    if (next.outer_revision <= prior.outer_revision or
                                        !contracts.eql(next.artifact, prior.artifact) or
                                        !contracts.eql(next.provenance, prior.provenance) or
                                        !same(current.value.command, previous.value.command))
                                        return error.InvalidArchive;
                                    if (next.guest_revision != prior.guest_revision)
                                        try ctx.fencedRestart(before, prior, next);
                                }
                            } else if (!try ctx.begins()) return error.InvalidArchive;
                        } else return error.InvalidArchive;
                    } else if (!ctx.execution_changed and
                        !state.Blocker.certification(ctx.actual.blocker) and ctx.prior != null and
                        ctx.prior.?.outer_operation != null and !try ctx.clearedOuter(ctx.prior.?))
                        return error.InvalidArchive;
                }

                fn clearedOuter(ctx: *@This(), before: state.WorkPublication) !bool {
                    if (ctx.item.outer_operation != null or
                        before.outer_operation == null) return false;
                    const after = try ctx.cutOf(ctx.item) orelse return false;
                    const prior = try ctx.cutOf(before);
                    const changed = !contracts.eql(@as(?state.CutRecord, after), prior);
                    var original = try ctx.observation(before);
                    defer original.deinit();
                    const previous = original.value.work.outer_operation orelse return false;
                    if (!contracts.eql(previous.capsule, before.outer_operation.?)) return false;
                    if (try Refusals.fencedOperation(ctx.self, previous))
                        return ctx.actual.blocker == .publication_refused or changed;
                    return changed and after.cancel and ctx.actual.cancellation != null and
                        !ctx.actual.cancellation_applied and
                        !try turn_verdict.pendingCancel(store(ctx.self), ctx.a, previous);
                }

                fn fencedRestart(
                    ctx: *@This(),
                    before: state.WorkPublication,
                    prior: kosmos.Capsule.Record,
                    next: kosmos.Capsule.Record,
                ) !void {
                    if (next.guest_revision != 0 or
                        next.outer_revision - prior.outer_revision <= 1)
                        return error.InvalidArchive;
                    var original = try ctx.observation(before);
                    defer original.deinit();
                    const previous = original.value.work.outer_operation orelse
                        return error.InvalidArchive;
                    if (!contracts.eql(previous.capsule, before.outer_operation.?) or
                        !try Refusals.fencedOperation(ctx.self, previous))
                        return error.InvalidArchive;
                    var resumed = try ctx.observation(ctx.item);
                    defer resumed.deinit();
                    const current = resumed.value.work.outer_operation orelse
                        return error.InvalidArchive;
                    if (!contracts.eql(current.capsule, ctx.item.outer_operation.?) or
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
                            const pumping = ctx.item.outer_operation != null and
                                !std.meta.eql(ctx.item.outer_operation, before.outer_operation);
                            if (!pumping and (ctx.command == null or (ctx.command.? != .realize and
                                ctx.command.? != .request_cut)))
                                if (!std.meta.eql(ctx.item.runtime_capsule, before.runtime_capsule))
                                    return error.InvalidArchive;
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
                    ctx.expected.schedule = if (before.control.blocker == .publication_refused)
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
                            !contracts.eql(ctx.item.runtime_capsule, before.runtime_capsule) or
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
                        ctx.expected.schedule =
                            guardSchedule(ctx.item.guard.?, ctx.expected.policy);
                    } else if (before.outer_operation == null and
                        trialControlReady(before.control))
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
                }

                fn spontaneous(ctx: *@This()) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (ctx.event_value.kind == .resumed) return ctx.reopened(before);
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
                        ctx.expected.schedule =
                            guardSchedule(ctx.item.guard.?, ctx.expected.policy);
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
                    const after = try ctx.cutOf(ctx.item) orelse return false;
                    const prior = try ctx.cutOf(before);
                    const same_cut = contracts.eql(@as(?state.CutRecord, after), prior);
                    if (same_cut or !try ctx.refusal(prior, after) or
                        ctx.blocks(after, .refusal)) return false;
                    ctx.cut_rule = .refused;
                    if (ctx.actual.blocker == null and
                        (before.control.blocker == null or
                            state.Blocker.held(before.control.blocker) or
                            ctx.actual.schedule == .queued))
                    {
                        ctx.expected.blocker = null;
                        ctx.expected.schedule = if (ctx.actual.schedule == before.control.schedule)
                            before.control.schedule
                        else
                            .queued;
                    }
                    return true;
                }

                fn requestedCut(ctx: *@This()) bool {
                    return ctx.event_value.kind == .workspace_progress and
                        ctx.command != null and ctx.command.? == .request_cut;
                }

                fn priorCancel(ctx: *@This()) !?bool {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (before.outer_operation == null) return null;
                    var original = try ctx.observation(before);
                    defer original.deinit();
                    const turn = original.value.work.outer_operation orelse
                        return error.InvalidArchive;
                    return try turn_verdict.pendingCancel(store(ctx.self), ctx.a, turn);
                }

                fn refusedCancel(
                    ctx: *@This(),
                    observed: workspace.WorkObservation,
                    prior: ?state.CutRecord,
                ) !bool {
                    if (ctx.requestedCut()) {
                        if (try ctx.priorCancel()) |cancel| return cancel;
                        const previous = prior orelse return false;
                        return previous.class != null and previous.cancel;
                    }
                    if (ctx.actual.cancellation == null) return false;
                    const explicit = if (ctx.command) |issued|
                        issued == .control and (issued.control.command == .cancel or
                            issued.control.command == .cancel_unknown)
                    else
                        false;
                    if (ctx.actual.cancellation_applied) {
                        if (try ctx.priorCancel()) |cancel| return cancel;
                        if (!explicit) return false;
                    }
                    if (ctx.actual.delivery != .unknown)
                        return turn_verdict.deliveryCanCancel(ctx.actual.delivery);
                    const pending = observed.occurrence orelse return error.InvalidArchive;
                    if (pending.state != .unknown) return error.InvalidArchive;
                    if (ctx.command) |issued| {
                        if (issued != .control or issued.control.command != .cancel_unknown)
                            return false;
                        const control = issued.control.command.cancel_unknown;
                        return contracts.eql(pending.id, control.occurrence) and
                            contracts.eql(pending.state.unknown.id, control.attempt);
                    }
                    _ = Execution.unknownCancellationEvent(
                        ctx.self,
                        ctx.a,
                        observed.work,
                        pending.id,
                        pending.state.unknown.id,
                        ctx.event_value.seq,
                    ) catch |err| switch (err) {
                        error.StaleOccurrence => return false,
                        else => return err,
                    };
                    return true;
                }

                fn refusal(ctx: *@This(), prior: ?state.CutRecord, after: state.CutRecord) !bool {
                    var decoded = try ctx.observation(ctx.item);
                    defer decoded.deinit();
                    var work = decoded.value.work;
                    if (ctx.requestedCut()) work.guard = null;
                    const turn: turn_verdict.Turn = .{ .work = &work };
                    const cancel = try ctx.refusedCancel(decoded.value, prior);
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
                    const after = try ctx.cutOf(ctx.item);
                    const before = ctx.prior orelse {
                        if (after != null) return error.InvalidArchive;
                        return;
                    };
                    if (ctx.execution_changed or ctx.abandoned_pending) {
                        if (after != null) return error.InvalidArchive;
                        return;
                    }
                    const prior = try ctx.cutOf(before);
                    if (contracts.eql(after, prior)) {
                        if (ctx.cut_rule == .refused) return error.InvalidArchive;
                        return;
                    }
                    if (ctx.cut_rule != .carried) {
                        const cut = after orelse return error.InvalidArchive;
                        ctx.executable = cut.executable;
                    }
                    switch (ctx.cut_rule) {
                        .reopened => return,
                        .refused => if (after) |record| {
                            if (!try ctx.refusal(prior, record)) return error.InvalidArchive;
                            if (ctx.requestedCut() and
                                state.Blocker.certification(before.control.blocker)) return;
                            if (ctx.blocks(record, .refusal) ==
                                (ctx.actual.blocker == .publication_refused)) return;
                        },
                        .carried => {},
                    }
                    const current = pendingCapsule(ctx.item);
                    const pending = current orelse return error.InvalidArchive;
                    if (contracts.eql(current, pendingCapsule(before)))
                        return error.InvalidArchive;
                    const next = try Refusals.progressedAt(ctx.self, ctx.a, prior, pending, null);
                    if (contracts.eql(after, next)) return;
                    return error.InvalidArchive;
                }

                fn pendingCapsule(item: state.WorkPublication) ?state.Reference {
                    if (item.outer_operation) |primary| return primary;
                    const guard = item.guard orelse return null;
                    const reference = guard.reference_operation orelse return null;
                    return reference.capsule;
                }

                fn reopened(ctx: *@This(), before: state.WorkPublication) !void {
                    if (ctx.execution_changed or
                        !contracts.eql(ctx.item.guard, before.guard) or
                        ctx.item.control_revision != before.control_revision or
                        ctx.actual.delivery != before.control.delivery or
                        !contracts.eql(ctx.item.outer_operation, before.outer_operation))
                        return error.InvalidArchive;
                    var decoded = try ctx.observation(ctx.item);
                    defer decoded.deinit();
                    const work = &decoded.value.work;
                    const after = work.cut orelse return error.InvalidArchive;
                    var original = try ctx.observation(before);
                    defer original.deinit();
                    const previous = original.value.work;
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

                fn cutOf(ctx: *@This(), publication: state.WorkPublication) !?state.CutRecord {
                    var decoded = try ctx.observation(publication);
                    defer decoded.deinit();
                    return decoded.value.work.cut;
                }

                fn observation(
                    ctx: *@This(),
                    publication: state.WorkPublication,
                ) !contracts.Decoded(workspace.WorkObservation) {
                    const bytes =
                        try store(ctx.self).acquiredObject(ctx.a, publication.observation, null);
                    defer ctx.a.free(bytes);
                    var saved = try contracts.decodeOwned(workspace.WorkObservation, ctx.a, bytes);
                    errdefer saved.deinit();
                    if (saved.value.work.cut) |*cut| try cut.validateNames();
                    return saved;
                }

                fn equalObservation(ctx: *@This()) !void {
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
                        ctx.expected.schedule =
                            guardSchedule(ctx.item.guard.?, ctx.expected.policy);
                    } else if (!advanced and before.outer_operation == null and
                        trialControlReady(before.control))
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
                        .cancel_unknown => |selected| {
                            if (before.control.delivery != .unknown) return error.InvalidArchive;
                            if (ctx.expected.cancellation == null)
                                ctx.expected.cancellation = selected.reason;
                            if (try ctx.held(before)) return;
                            if (advanced) {
                                ctx.expected.schedule = publicationSchedule(ctx.expected);
                            } else {
                                if (ctx.item.outer_operation == null or !try ctx.sliced() or
                                    ctx.actual.delivery != before.control.delivery)
                                    return error.InvalidArchive;
                                ctx.expected.schedule = .queued;
                            }
                        },
                        .cancel => |reason| {
                            ctx.expected.cancellation = ctx.expected.cancellation orelse reason;
                            if (before.control.delivery == .captured and
                                ctx.expected.blocker == .publication_refused)
                                ctx.expected.blocker = null;
                            if (try ctx.held(before)) return;
                            if (advanced) {
                                ctx.expected.schedule = publicationSchedule(ctx.expected);
                            } else if (ctx.actual.blocker == .observation_blocked) {
                                if (ctx.actual.delivery != before.control.delivery or
                                    !std.meta.eql(ctx.item.outer_operation, before.outer_operation))
                                    return error.InvalidArchive;
                                if (!try observationBlockedAt(before, ctx.prefix))
                                    return error.InvalidArchive;
                                ctx.expected.schedule = .queued;
                                ctx.expected.blocker = .observation_blocked;
                            } else {
                                if (ctx.actual.delivery != before.control.delivery)
                                    return error.InvalidArchive;
                                ctx.expected.schedule = try ctx.pendingCancelSchedule();
                            }
                        },
                        .advance => unreachable,
                    }
                }
                fn pendingCancelSchedule(ctx: *@This()) !state.Schedule {
                    if (ctx.item.outer_operation != null) return .queued;
                    return switch (ctx.actual.delivery orelse return error.InvalidArchive) {
                        .dispatching => .active,
                        .captured => .queued,
                        .unknown => .parked,
                        else => error.InvalidArchive,
                    };
                }
                fn deliveryProgress(ctx: *@This(), before: state.WorkPublication) !void {
                    if (ctx.item.execution_revision != before.execution_revision or
                        ctx.item.control_revision != before.control_revision or
                        ctx.actual.delivery == null)
                        return error.InvalidArchive;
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
                        .refused => {
                            if (before.control.delivery != .captured) return error.InvalidArchive;
                            const cancel = ctx.actual.cancellation != null and
                                !ctx.actual.cancellation_applied;
                            ctx.expected.schedule =
                                if (cancel and before.control.schedule != .parked)
                                    .queued
                                else
                                    .parked;
                            ctx.expected.blocker = if (cancel) null else .unavailable_environment;
                        },
                        .captured, .settled_reply => {
                            ctx.expected.schedule =
                                if (before.control.schedule == .parked) .parked else .queued;
                            ctx.expected.blocker = null;
                        },
                        .unknown => {
                            ctx.expected.schedule = .parked;
                            ctx.expected.blocker = .unavailable_environment;
                        },
                        .not_sent => {
                            const cancelling = ctx.actual.cancellation != null and
                                !ctx.actual.cancellation_applied;
                            ctx.expected.schedule = if (cancelling and
                                before.control.schedule != .parked) .queued else .parked;
                            if (!cancelling) switch (ctx.actual.blocker orelse
                                return error.InvalidArchive) {
                                .unavailable_environment,
                                .helper_unavailable,
                                .credential_unavailable,
                                .credential_binding_mismatch,
                                .model_unavailable,
                                .unsupported_inference_capability,
                                .chatgpt_sign_in_required,
                                .chatgpt_plan_usage_disabled,
                                => {},
                                else => return error.InvalidArchive,
                            };
                            ctx.expected.blocker = if (cancelling) null else ctx.actual.blocker;
                        },
                        else => return error.InvalidArchive,
                    }
                }
            };
        }
    };
}
