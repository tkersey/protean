const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("../state.zig");
const kosmos = @import("kosmos");
const workspace = @import("../workspace_state.zig");
const instrument = @import("../workspace_instrument.zig");
const wp = @import("../workspace_projection.zig");
const task_types = @import("types.zig");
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
        const queuedTrial = Execution.queuedTrial;
        const validateGuardProgress = Guards.validateGuardProgress;
        const validateGuardSelection = Guards.validateGuardSelection;
        const validateObserverPreparationProgress = Observers.validateObserverPreparationProgress;
        const validateObserverPublication = Observers.validateObserverPublication;
        const validateObserverSuccessionPublication =
            Observers.validateObserverSuccessionPublication;
        const validateRuntimeSwitch = Realization.validateRuntimeSwitch;
        const validateWorkspaceGuestWork = GuestValidation.validateWorkspaceGuestWork;
        const workspaceRuntime = Programs.workspaceRuntime;
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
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
        ) !void {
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
            };
            return validation.run();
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
                fn run(ctx: *@This()) !void {
                    if (ctx.prefix.parent_stopped) {
                        if (ctx.prior == null) return error.InvalidArchive;
                        if (ctx.command) |selected| switch (selected) {
                            .start, .delegate, .guard, .realize, .request_cut => {
                                return error.InvalidArchive;
                            },
                            else => {},
                        };
                    }
                    if (try validateObserverSuccessionPublication(
                        ctx.self,
                        ctx.a,
                        ctx.event_value,
                        ctx.item,
                        ctx.prior,
                        ctx.command,
                    )) return;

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

                fn runtimeProgress(ctx: *@This()) !void {
                    if (!ctx.execution_changed and ctx.item.guest_work != ctx.prior.?.guest_work)
                        return error.InvalidArchive;
                    if (ctx.execution_changed) {
                        if (ctx.actual.delivery != null and ctx.actual.delivery != .ready)
                            return error.InvalidArchive;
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
                            required = selected.admitted.content.value.hooks.enabled();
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
                                if (!std.meta.eql(current_capsule, previous_capsule)) {
                                    const before_bytes =
                                        try store(ctx.self).object(ctx.a, previous_capsule, null);
                                    defer ctx.a.free(before_bytes);
                                    const after_bytes =
                                        try store(ctx.self).object(ctx.a, current_capsule, null);
                                    defer ctx.a.free(after_bytes);
                                    var previous =
                                        try kosmos.RuntimeCapsule.read(ctx.a, before_bytes);
                                    defer previous.deinit();
                                    var current =
                                        try kosmos.RuntimeCapsule.read(ctx.a, after_bytes);
                                    defer current.deinit();
                                    if (current.value.record.outer_revision <=
                                        previous.value.record.outer_revision or
                                        current.value.record.guest_revision !=
                                            previous.value.record.guest_revision or
                                        !std.meta.eql(
                                            current.value.record.artifact,
                                            previous.value.record.artifact,
                                        ) or
                                        !same(current.value.command, previous.value.command))
                                        return error.InvalidArchive;
                                }
                            } else if (ctx.command == null or ctx.command.? != .pump)
                                return error.InvalidArchive;
                        } else return error.InvalidArchive;
                    } else if (!ctx.execution_changed and ctx.prior != null and
                        ctx.prior.?.outer_operation != null)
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
                        if (ctx.execution_changed) {
                            // Older writers carried the exact prior diagnostic across
                            // consumption. Retain that history without granting a new one.
                            if (ctx.expected.blocker == .observation_blocked or
                                (before.control.trial and before.control.delivery != null and
                                    ctx.actual.blocker == null)) ctx.expected.blocker = null;
                        }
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
                        if (!before.control.port or before.control.delivery != .ready or
                            before.control.cancellation != null or
                            selection.expected.execution_revision != before.execution_revision or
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
                    if (!before.control.port or before.control.delivery != .ready or
                        !Access.interactionAllowed(
                            ctx.prefix.parent_stopped,
                            before.control.cancellation != null,
                            before.control.cancellation_applied,
                        )) return error.InvalidArchive;
                    if (!std.meta.eql(
                        try wp.identity(interaction.expected.work, .work),
                        ctx.item.work,
                    ) or
                        interaction.expected.execution_revision != before.execution_revision or
                        interaction.expected.control_revision != before.control_revision or
                        ctx.item.execution_revision != before.execution_revision or
                        ctx.item.control_revision -| before.control_revision != 1 or
                        ctx.actual.delivery != .settled_reply) return error.InvalidArchive;
                    ctx.expected.schedule = .queued;
                }

                fn commandControl(
                    ctx: *@This(),
                    control: @FieldType(workspace.PublicationCommand, "control"),
                ) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (!Access.controlAllowed(ctx.prefix.parent_stopped, control.command) or
                        control.execution != before.execution_revision or
                        control.control != before.control_revision)
                        return error.InvalidArchive;
                    if (terminal(before.control)) return error.InvalidArchive;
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
                    if (ctx.prior != null or ctx.actual.instrument)
                        return error.InvalidArchive;
                    if (!std.meta.eql(ctx.item.runtime, start.runtime)) return error.InvalidArchive;
                    ctx.expected.policy = start.policy;
                    ctx.expected.schedule = publicationSchedule(ctx.expected);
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
                        ctx.item.control_revision -| before.control_revision != 1 or
                        ctx.actual.delivery == .dispatching or
                        ctx.actual.delivery == .unknown or
                        ctx.actual.delivery != before.control.delivery or
                        ctx.item.runtime_capsule == null)
                        return error.InvalidArchive;
                    const capsule_bytes =
                        try store(ctx.self).object(ctx.a, ctx.item.runtime_capsule.?, null);
                    defer ctx.a.free(capsule_bytes);
                    var capsule = try kosmos.RuntimeCapsule.read(ctx.a, capsule_bytes);
                    defer capsule.deinit();
                    if (!same(@tagName(capsule.value.record.kind), @tagName(selection.level)))
                        return error.InvalidArchive;
                }

                fn queueTrial(ctx: *@This(), old: state.WorkPublication) !bool {
                    if (!old.control.trial or old.control.delivery == null) return false;
                    const prior = ctx.prefix.latest.get(old.work) orelse
                        return error.InvalidArchive;
                    var arena = std.heap.ArenaAllocator.init(ctx.self.allocator);
                    defer arena.deinit();
                    const a = arena.allocator();
                    var observed = try Access.publishedWork(
                        ctx.self,
                        a,
                        ctx.parent.id,
                        prior.seq,
                        old,
                    );
                    defer observed.deinit();
                    const queued = try queuedTrial(observed.value, ctx.event_value.seq) orelse
                        return false;
                    const expected = try Access.workPublication(a, queued);
                    if (!try Access.samePublication(a, ctx.item, expected))
                        return error.InvalidArchive;
                    ctx.expected.delivery = expected.control.delivery;
                    ctx.expected.schedule = expected.control.schedule;
                    ctx.expected.blocker = expected.control.blocker;
                    return true;
                }

                fn commandPump(
                    ctx: *@This(),
                    selection: @FieldType(workspace.PublicationCommand, "pump"),
                ) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (terminal(before.control) or before.control.delivery == .dispatching or
                        before.control.delivery == .unknown or !Access.pumpAllowed(
                        ctx.prefix.parent_stopped,
                        before.control.cancellation != null,
                    ) or selection.expected.execution_revision != before.execution_revision or
                        selection.expected.control_revision != before.control_revision or
                        !std.meta.eql(
                            try wp.identity(selection.expected.work, .work),
                            ctx.item.work,
                        ) or ctx.item.control_revision -| before.control_revision != 1 or
                        selection.base_quantum == 0 or
                        selection.base_quantum > 1048576)
                        return error.InvalidArchive;
                    if (try ctx.queueTrial(before)) return;
                    if (ctx.execution_changed) {
                        ctx.expected.schedule = publicationSchedule(ctx.expected);
                    } else if (ctx.guarded_progress) {
                        if (ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        ctx.expected.schedule =
                            guardSchedule(ctx.item.guard.?, ctx.expected.policy);
                    } else {
                        if (ctx.item.outer_operation == null or
                            ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        ctx.expected.schedule = if (ctx.expected.cancellation != null or
                            ctx.expected.policy.continuation == .owner_scheduled)
                            .queued
                        else
                            .parked;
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

                fn terminal(child: workspace.ControlObservation) bool {
                    return child.outcome == .completed or child.outcome == .failed or
                        child.outcome == .cancelled;
                }

                fn commandGuard(ctx: *@This(), decoded: workspace.PublicationCommand) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    if (decoded == .guard and (terminal(before.control) or
                        before.control.cancellation != null or before.outer_operation != null))
                        return error.InvalidArchive;
                    try validateGuardSelection(ctx.item, before, decoded);
                }

                fn spontaneous(ctx: *@This()) !void {
                    const before = ctx.prior orelse return error.InvalidArchive;
                    // A worker may finish after a park or stop. Interpreting its
                    // capture is a separate pump turn at the later publication.
                    const delivery_step = (before.control.trial or before.control.instrument) and
                        ctx.item.control_revision == before.control_revision and
                        before.control.delivery != .dispatching;
                    const outer_step = ctx.item.outer_operation != null and
                        before.outer_operation != null and
                        ctx.item.control_revision == before.control_revision;
                    if (delivery_step or ctx.execution_changed or ctx.guarded_progress or
                        outer_step)
                    {
                        if (terminal(before.control) or before.control.schedule != .queued or
                            !Access.pumpAllowed(
                                ctx.prefix.parent_stopped,
                                before.control.cancellation != null,
                            )) return error.InvalidArchive;
                        if (delivery_step and before.outer_operation == null and
                            Execution.trialReplyNeedsCommand(before.control))
                        {
                            if (ctx.execution_changed or ctx.guarded_progress or
                                ctx.actual.delivery != .settled_reply) return error.InvalidArchive;
                            ctx.expected.schedule = .parked;
                            return;
                        }
                    }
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
                    } else if (outer_step) {
                        if (ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        ctx.expected.schedule = if (ctx.expected.cancellation != null or
                            ctx.expected.policy.continuation == .owner_scheduled)
                            .queued
                        else
                            .parked;
                    } else if (ctx.observer_progress) {
                        if (ctx.prefix.parent_stopped or
                            ctx.item.control_revision != before.control_revision or
                            ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                    } else if (ctx.item.control_revision > before.control_revision) {
                        if (ctx.item.execution_revision != before.execution_revision or
                            !ctx.prefix.parent_stopped or ctx.actual.delivery !=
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

                fn equalObservation(ctx: *@This()) !void {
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
                    if (try ctx.queueTrial(before)) return;
                    if (!advanced and ctx.guarded_progress) {
                        if (ctx.item.control_revision != before.control_revision or
                            ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        ctx.expected.schedule =
                            guardSchedule(ctx.item.guard.?, ctx.expected.policy);
                    } else if (advanced) {
                        if (ctx.item.control_revision != before.control_revision)
                            return error.InvalidArchive;
                        ctx.expected.schedule = publicationSchedule(ctx.expected);
                    } else {
                        if (ctx.item.control_revision != before.control_revision or
                            before.outer_operation == null or
                            ctx.item.outer_operation == null or
                            ctx.actual.delivery != before.control.delivery)
                            return error.InvalidArchive;
                        ctx.expected.schedule = if (ctx.expected.cancellation != null or
                            ctx.expected.policy.continuation ==
                                .owner_scheduled) .queued else .parked;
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
                        .cancel => |reason| {
                            if (ctx.expected.cancellation == null)
                                ctx.expected.cancellation = reason;
                            if (advanced) {
                                ctx.expected.schedule = publicationSchedule(ctx.expected);
                            } else if (try observationBlockedAt(before, ctx.prefix)) {
                                // A stopped observer can leave its diagnostic on pending work.
                                if (ctx.actual.delivery != before.control.delivery or
                                    !std.meta.eql(ctx.item.outer_operation, before.outer_operation))
                                    return error.InvalidArchive;
                                ctx.expected.schedule = .queued;
                                ctx.expected.blocker = .observation_blocked;
                            } else {
                                if (ctx.actual.delivery != before.control.delivery)
                                    return error.InvalidArchive;
                                ctx.expected.schedule =
                                    if (ctx.item.outer_operation !=
                                    null) .queued else switch (ctx.actual.delivery orelse
                                    return error.InvalidArchive) {
                                        .dispatching => .active,
                                        .captured => .queued,
                                        .unknown => .parked,
                                        else => return error.InvalidArchive,
                                    };
                            }
                        },
                        .advance => unreachable,
                    }
                }
                fn deliveryAllowed(ctx: *@This(), before: workspace.ControlObservation) bool {
                    if (before.port or (!before.instrument and !before.trial) or
                        Access.cancelBeforeDelivery(before)) return false;
                    const next = ctx.actual.delivery orelse return false;
                    if (before.delivery == next) return ctx.actual.blocker != null;
                    return switch (before.delivery orelse return false) {
                        // A stopped parent invalidates a delegation even if the child
                        // is cancelling. Trials can dispatch their own cleanup.
                        .ready => (before.trial or !ctx.prefix.parent_stopped) and
                            (next == .dispatching or next == .settled_reply),
                        .captured => next == .settled_reply,
                        .dispatching => switch (next) {
                            .captured, .settled_reply, .unknown, .not_sent => true,
                            else => false,
                        },
                        else => false,
                    };
                }
                fn deliveryProgress(ctx: *@This(), before: state.WorkPublication) !void {
                    if (ctx.item.execution_revision != before.execution_revision or
                        ctx.item.control_revision != before.control_revision or
                        !ctx.deliveryAllowed(before.control))
                        return error.InvalidArchive;
                    if (ctx.actual.delivery == before.control.delivery) {
                        switch (ctx.actual.delivery.?) {
                            .ready, .captured, .unknown => {
                                ctx.expected.blocker = ctx.actual.blocker;
                            },
                            .not_sent => {
                                // A waiting cancel can queue unsent cleanup. The local pump
                                // parks it without rearming or spending another attempt.
                                if (before.control.schedule != .queued or
                                    !before.control.cancellation_applied or
                                    ctx.event_value.kind != .workspace_progress)
                                    return error.InvalidArchive;
                                ctx.expected.blocker = .unavailable_environment;
                            },
                            else => return error.InvalidArchive,
                        }
                        ctx.expected.schedule = .parked;
                    } else switch (ctx.actual.delivery.?) {
                        .dispatching => {
                            ctx.expected.schedule = .active;
                            ctx.expected.blocker = null;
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

const TestPrefix = @import("../workspace_observers.zig").PublicationPrefix;
const TestControl = Operations(void, void).WorkspaceControlValidation;

fn testControl(prefix: *TestPrefix) TestControl {
    const before: state.WorkPublication = .{
        .work = @splat(1),
        .observation = @splat(2),
        .execution_revision = 1,
        .control_revision = 1,
        .control = .{
            .policy = .{ .stop = .terminal, .continuation = .owner_scheduled },
            .schedule = .queued,
            .blocker = null,
            .cancellation = null,
            .cancellation_applied = false,
            .outcome = .yielded,
            .instrument = false,
            .port = false,
            .delivery = null,
        },
    };
    var ctx: TestControl = undefined;
    ctx.a = std.testing.allocator;
    ctx.prefix = prefix;
    ctx.prior = before;
    ctx.item = before;
    ctx.command = null;
    ctx.execution_changed = false;
    ctx.guarded_progress = false;
    ctx.observer_progress = false;
    ctx.actual = before.control;
    ctx.expected = before.control;
    return ctx;
}

test "replay checks a commandless guest step at its own scheduling cut" {
    var prefix = TestPrefix.init(std.testing.allocator);
    defer prefix.deinit();
    var ctx = testControl(&prefix);
    ctx.item.execution_revision += 1;
    ctx.execution_changed = true;
    try ctx.spontaneous();
    ctx.prior.?.control.schedule = .parked;
    try std.testing.expectError(error.InvalidArchive, ctx.spontaneous());
    ctx.prior.?.control.schedule = .queued;
    prefix.parent_stopped = true;
    try std.testing.expectError(error.InvalidArchive, ctx.spontaneous());
    ctx.prior.?.control.cancellation = .{ .bytes = "closing" };
    ctx.expected.cancellation = ctx.prior.?.control.cancellation;
    try ctx.spontaneous();
    ctx.prior.?.control.schedule = .parked;
    try std.testing.expectError(error.InvalidArchive, ctx.spontaneous());
}

fn testDelivery(
    ctx: *TestControl,
    delivery: @FieldType(workspace.ControlObservation, "delivery"),
    schedule: state.Schedule,
    blocker: ?state.Blocker,
) !void {
    ctx.item = ctx.prior.?;
    ctx.item.control.delivery = delivery;
    ctx.item.control.schedule = schedule;
    ctx.item.control.blocker = blocker;
    ctx.actual = ctx.item.control;
    ctx.expected = ctx.actual;
    try ctx.expectedInitial();
    try ctx.spontaneous();
    try ctx.equalObservation();
}

test "replay checks dispatch and interpretation separately from late worker returns" {
    var prefix = TestPrefix.init(std.testing.allocator);
    defer prefix.deinit();
    var ctx = testControl(&prefix);
    const before = &ctx.prior.?.control;
    before.outcome = .requested;
    before.instrument = true;
    before.delivery = .ready;
    const reject = std.testing.expectError;
    try testDelivery(&ctx, .dispatching, .active, null);
    try testDelivery(&ctx, .settled_reply, .queued, null);
    before.schedule = .parked;
    try reject(error.InvalidArchive, testDelivery(&ctx, .dispatching, .active, null));
    try reject(error.InvalidArchive, testDelivery(&ctx, .settled_reply, .queued, null));
    before.schedule = .queued;
    before.cancellation = .{ .bytes = "pending" };
    try reject(error.InvalidArchive, testDelivery(&ctx, .dispatching, .active, null));
    try reject(error.InvalidArchive, testDelivery(&ctx, .settled_reply, .queued, null));
    before.cancellation = null;
    prefix.parent_stopped = true;
    try reject(error.InvalidArchive, testDelivery(&ctx, .dispatching, .active, null));
    try reject(error.InvalidArchive, testDelivery(&ctx, .settled_reply, .queued, null));
    before.delivery = .dispatching;
    before.schedule = .parked;
    try testDelivery(&ctx, .captured, .parked, null);
    try testDelivery(&ctx, .settled_reply, .parked, null);
    try testDelivery(&ctx, .unknown, .parked, .unavailable_environment);
    try testDelivery(&ctx, .not_sent, .parked, .unavailable_environment);
    try reject(error.InvalidArchive, testDelivery(&ctx, .captured, .queued, null));
    before.delivery = .captured;
    before.schedule = .queued;
    try reject(error.InvalidArchive, testDelivery(&ctx, .settled_reply, .queued, null));
    before.cancellation = .{ .bytes = "closing" };
    try testDelivery(&ctx, .settled_reply, .queued, null);
    before.schedule = .parked;
    try reject(error.InvalidArchive, testDelivery(&ctx, .settled_reply, .parked, null));
    before.schedule = .queued;
    before.cancellation_applied = true;
    before.delivery = .ready;
    try reject(error.InvalidArchive, testDelivery(&ctx, .dispatching, .active, null));
    try reject(error.InvalidArchive, testDelivery(&ctx, .settled_reply, .queued, null));
    before.instrument = false;
    before.trial = true;
    try testDelivery(&ctx, .dispatching, .active, null);
}

test "replay checks a fresh port response even on an explicitly parked child" {
    var prefix = TestPrefix.init(std.testing.allocator);
    defer prefix.deinit();
    var ctx = testControl(&prefix);
    const before = &ctx.prior.?.control;
    before.outcome = .requested;
    before.port = true;
    before.delivery = .ready;
    before.schedule = .parked;
    ctx.expected.schedule = before.schedule;
    ctx.item.control_revision += 1;
    ctx.actual.delivery = .settled_reply;
    const id = std.fmt.bytesToHex(ctx.item.work, .lower);
    const command: @FieldType(workspace.PublicationCommand, "interact") = .{
        .expected = .{
            .work = .{ .kind = .work, .id = .{ .bytes = &id } },
            .execution_revision = 1,
            .control_revision = 1,
        },
        .port = .{ .kind = .port, .id = .{ .bytes = &id } },
        .generation = 1,
        .command = .{ .finish = .{} },
    };
    try ctx.commandInteract(command);
    try std.testing.expectEqual(.queued, ctx.expected.schedule);
    prefix.parent_stopped = true;
    try std.testing.expectError(error.InvalidArchive, ctx.commandInteract(command));
    before.cancellation = .{ .bytes = "closing" };
    try std.testing.expectError(error.InvalidArchive, ctx.commandInteract(command));
    prefix.parent_stopped = false;
    try std.testing.expectError(error.InvalidArchive, ctx.commandInteract(command));
    prefix.parent_stopped = true;
    before.cancellation_applied = true;
    try ctx.commandInteract(command);
    before.delivery = .settled_reply;
    try std.testing.expectError(error.InvalidArchive, ctx.commandInteract(command));
}
