const Cleanup = @import("../store.zig").Cleanup;
const std = @import("std");
const Publish = opaque {};

pub fn publishes(comptime T: type) bool {
    return T == Publish;
}
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const workspace = @import("../workspace_state.zig");
const wp = @import("../workspace_projection.zig");
const task_types = @import("types.zig");
const Work = task_types.Work;
const same = task_types.same;
const cleanupComplete = task_types.cleanupComplete;
const operation = task_types.operation;

pub const CancellationIntent = enum { pending, renewed, retry, stopped };

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const activeObserver = Observers.activeObserver;
        const effectSchedule = Root.effectSchedule;
        const event = Records.event;
        const failRecovery = reconciliation_ops.failRecovery;
        const hasLocalCustody = Lifecycle.hasLocalCustody;
        const parkWorkspaceOnClose = control_ops.parkWorkspaceOnClose;
        const pendingRecovery = reconciliation_ops.pendingRecovery;
        const persist = Records.persist;
        const settleRemoteWork = RemoteWork.settleRemoteWork;
        const stopRemoteObserverOne = RemoteWork.stopRemoteObserverOne;
        const store = Lifecycle.store;
        const subjectAdd = Scheduling.subjectAdd;
        const subjectRemove = Scheduling.subjectRemove;
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const reconciliation_ops = @import("reconciliation.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const RemoteWork = @import("remote_work.zig").Operations(Types, Self);
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const control_ops = @import("workspace_control.zig").Operations(Types, Self);
        const Observers = @import("workspace_observers.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        pub fn workspaceIds(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
        ) ![]state.Digest {
            var query = try store(self).database.prepare(
                "SELECT id FROM records WHERE task=? AND kind='workspace_work' ORDER BY id",
                &.{.{ .blob = &task_id }},
            );
            defer query.deinit();
            var ids: std.ArrayList(state.Digest) = .empty;
            errdefer ids.deinit(a);
            while (try query.step() == .row) {
                const bytes = try query.bytes(0);
                if (bytes.len != 32) return error.CorruptState;
                try ids.append(a, bytes[0..32].*);
            }
            return ids.toOwnedSlice(a);
        }
        pub fn controllerResidualIds(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
        ) ![]state.Digest {
            var query = try store(self).database.prepare(
                "SELECT id FROM records WHERE task=? AND kind='controller_residual' ORDER BY id",
                &.{.{ .blob = &task_id }},
            );
            defer query.deinit();
            var ids: std.ArrayList(state.Digest) = .empty;
            errdefer ids.deinit(a);
            while (try query.step() == .row) {
                const bytes = try query.bytes(0);
                if (bytes.len != 32) return error.CorruptState;
                try ids.append(a, bytes[0..32].*);
            }
            return ids.toOwnedSlice(a);
        }
        pub fn controllerResidualsSettled(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
        ) !bool {
            const ids = try controllerResidualIds(self, a, task_id);
            defer a.free(ids);
            for (ids) |id| {
                var residual = try recoveryRecord(self, state.ControllerResidual, a, task_id, id);
                defer residual.deinit();
                if (residual.value.current_occurrence != null) return false;
                if (residual.value.outcome_kind != .completed and
                    residual.value.outcome_kind != .failed and
                    residual.value.outcome_kind != .cancelled) return false;
                const bytes = try store(self).object(a, residual.value.outcome, null);
                defer a.free(bytes);
                var outcome = try data.invocation.decode(data.invocation.Outcome, a, bytes);
                defer outcome.deinit();
                if (!cleanupComplete(outcome.value)) return false;
            }
            return true;
        }
        pub fn appendControllerResiduals(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            subjects: *std.ArrayList(workspace.Subject),
        ) !void {
            const ids = try controllerResidualIds(self, a, task_id);
            defer a.free(ids);
            for (ids) |id| {
                var residual = try Records.read(self, a, .controller_residual, id, task_id);
                defer residual.deinit();
                if (residual.value.schedule != .parked) try subjects.append(a, .{
                    .task = task_id,
                    .residual = id,
                });
            }
        }
        pub fn recoverControllerResiduals(
            self: *Self,
            a: std.mem.Allocator,
            selected: ?state.TaskId,
        ) !void {
            const tasks = try store(self).taskIds(a, false);
            defer a.free(tasks);
            for (tasks) |task_id| {
                if (selected) |id| if (!std.meta.eql(id, task_id)) continue;
                var authorized = self.task(a, task_id) catch |err| switch (err) {
                    error.Denied => continue,
                    else => return err,
                };
                defer authorized.deinit();
                const parent = authorized.value;
                if (parent.terminal() or parent.cancellation != null) {
                    const stages = @import("request_stage.zig");
                    if (self.certifier) |owner| {
                        if (owner.holds(task_id) and try hasLocalCustody(self, a, task_id, null))
                            try stages.retireStopped(owner, task_id, .recovery);
                    }
                }
                const ids = try controllerResidualIds(self, a, task_id);
                defer a.free(ids);
                for (ids) |id| {
                    try recoverControllerResidual(self, a, task_id, id, selected != null);
                }
            }
        }
        pub fn recoveryRecord(
            self: *Self,
            comptime T: type,
            a: std.mem.Allocator,
            task: state.TaskId,
            id: state.Digest,
        ) !contracts.Decoded(T) {
            if (T == workspace.Work) return Programs.retainedWorkspaceWork(self, a, task, id);
            return try Records.findResidual(self, a, task, id) orelse error.CorruptState;
        }
        fn recoverControllerResidual(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            id: state.Digest,
            imported: bool,
        ) !void {
            var residual = try recoveryRecord(self, state.ControllerResidual, a, task_id, id);
            defer residual.deinit();
            const current = residual.value.current_occurrence orelse return;
            var pending = try Records.read(self, a, .occurrence, current, task_id);
            defer pending.deinit();
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try Cleanup.reopened(store(self), residual.value, pending.value);
            if (pending.value.state == .dispatching) {
                if (try preserveDispatch(self, a, parent.value, pending.value)) return;
                try recoverDispatchedResidual(
                    self,
                    a,
                    task_id,
                    id,
                    current,
                    parent.value,
                    pending.value,
                );
            } else if (pending.value.state == .unknown) {
                const recovery_id = (try pendingRecovery(
                    self,
                    a,
                    task_id,
                    current,
                    pending.value.state.unknown.id,
                )) orelse return;
                var recovery = try Records.read(self, a, .reconciliation, recovery_id, task_id);
                defer recovery.deinit();
                if (!imported and liveRecovery(self, recovery.value)) return;
                const rec = recovery.value;
                try failRecovery(self, a, parent.value, pending.value, rec, .interrupted);
            }
        }
        fn liveRecovery(self: *Self, saved: state.Reconciliation) bool {
            return self.namespace.services.recoveryOwner(&saved) != null;
        }
        fn preserveDispatch(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: occurrence.Occurrence,
        ) !bool {
            const attempt = pending.state.dispatching.id;
            if (self.namespace.services.find(.{
                .task = parent.id,
                .work = pending.work,
                .residual = pending.residual,
            })) |work| {
                if (same(&work.occurrence, &pending.id) and same(&work.attempt, &attempt))
                    return true;
            }
            if (!try store(self).dispatchWasUnsealed(attempt)) return false;
            var value = parent;
            value.revision = try std.math.add(u64, parent.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            const database = store(self);
            _ = try database.markNotSent(Publish, pending.binding(parent.id), attempt);
            var saved = try Records.read(self, a, .attempt, attempt, parent.id);
            defer saved.deinit();
            if (saved.value.operation != .workspace_build) {
                if (saved.value.prepared) |prepared| try database.recordNotSent(
                    parent.id,
                    pending.id,
                    attempt,
                    prepared,
                );
            }
            try database.consumeUnsealedDispatch(attempt);
            try effectSchedule(self, a, &value, pending, .parked, .unavailable_environment);
            if (pending.work == null and pending.residual == null) {
                value.schedule = .parked;
                value.blocker = .unavailable_environment;
                try event(self, &value, .blocked, "{}");
            }
            try persist(self, a, value, parent.revision, "effect.recover-not-sent", .preserve);
            return true;
        }
        fn recoverDispatchedResidual(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            id: state.Digest,
            current: state.Digest,
            parent: state.Task,
            pending: occurrence.Occurrence,
        ) !void {
            var value = parent;
            value.revision = try std.math.add(u64, value.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            _ = try store(self).change(.{
                .id = current,
                .task = task_id,
                .residual = id,
                .request = pending.request,
            }, .{ .unknown = pending.state.dispatching.id });
            try effectSchedule(self, a, &value, pending, .parked, .unavailable_environment);
            try persist(self, a, value, parent.revision, "controller.recover-cleanup", .preserve);
        }
        pub fn recoverWorkspace(self: *Self, a: std.mem.Allocator) !void {
            const tasks = try store(self).taskIds(a, false);
            defer a.free(tasks);
            for (tasks) |task_id| {
                const ids = try workspaceIds(self, a, task_id);
                defer a.free(ids);
                for (ids) |id| {
                    var parent = self.task(a, task_id) catch |err| switch (err) {
                        error.Denied => continue,
                        else => return err,
                    };
                    defer parent.deinit();
                    // Reopening classifies lost delivery before the launch
                    // profile is selected. This transition uses retained task
                    // custody, and grants no new execution authority.
                    var child = try recoveryRecord(self, workspace.Work, a, task_id, id);
                    defer child.deinit();
                    const current = child.value.current_occurrence orelse continue;
                    var pending = try Records.read(self, a, .occurrence, current, task_id);
                    defer pending.deinit();
                    try Cleanup.reopened(store(self), child.value, pending.value);
                    if (pending.value.state != .dispatching) continue;
                    if (try preserveDispatch(self, a, parent.value, pending.value)) continue;
                    try recoverDispatchedChild(self, a, parent.value, child.value, pending.value);
                }
            }
        }
        fn recoverDispatchedChild(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            child: workspace.Work,
            pending: occurrence.Occurrence,
        ) !void {
            const binding: occurrence.Binding = .{
                .id = child.current_occurrence.?,
                .task = parent.id,
                .work = child.id,
                .request = pending.request,
            };
            const attempt_id = pending.state.dispatching.id;
            var saved = try Records.read(self, a, .attempt, attempt_id, parent.id);
            defer saved.deinit();
            const frozen = saved.value.operation == .frozen_capture;
            var value = parent;
            value.revision = try std.math.add(u64, value.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            const next = if (frozen)
                try recoverFrozenCapture(self, a, pending, binding, saved.value)
            else
                try store(self).change(binding, .{ .unknown = attempt_id });
            try effectSchedule(
                self,
                a,
                &value,
                pending,
                if (next.state == .captured) .queued else .parked,
                if (next.state == .captured) null else .unavailable_environment,
            );
            try persist(self, a, value, parent.revision, "work.recover-dispatch", .preserve);
        }
        fn recoverFrozenCapture(
            self: *Self,
            a: std.mem.Allocator,
            pending: occurrence.Occurrence,
            binding: occurrence.Binding,
            attempt: state.Attempt,
        ) !occurrence.Occurrence {
            const id = pending.state.dispatching.id;
            if (!contracts.eql(attempt.id, id) or !contracts.eql(attempt.task, pending.task) or
                !contracts.eql(attempt.occurrence, pending.id) or
                !contracts.eql(attempt.request, pending.request_object) or
                attempt.operation != .frozen_capture) return error.CorruptState;
            const request = attempt.prepared orelse return error.CorruptState;
            const bytes = try store(self).object(a, request, null);
            defer a.free(bytes);
            const instrument = @import("../workspace_instrument.zig");
            const raw = instrument.frozenCapture(a, bytes) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.InvalidPreparedRequest => {
                    try store(self).recordNotSent(pending.task, pending.id, id, request);
                    return store(self).markNotSent(Publish, binding, id);
                },
            };
            defer a.free(raw);
            try store(self).createRecord(state.Capture, "capture", id, pending.task, .{
                .task = pending.task,
                .occurrence = pending.id,
                .attempt = id,
                .request = request,
                .response = try store(self).putObject(raw),
                .disposition = .complete,
            });
            return store(self).change(binding, .{ .captured = id });
        }
        pub fn retainsController(
            self: *Self,
            a: std.mem.Allocator,
            control: @import("../placement.zig").Control,
        ) !bool {
            const p = @import("../placement.zig");
            const journal = @import("../placement_journal.zig");
            var current = try journal.custody(store(self), a, .{
                .task = control.subject.task,
            }) orelse return error.InvalidTransfer;
            defer current.deinit();
            var site = current.value.owner;
            var epoch = current.value.epoch;
            if (std.meta.eql(control.controller, site) and control.controller_epoch == epoch)
                return true;
            const lineage =
                try journal.controllerLineage(store(self), a, control.subject.task);
            defer a.free(lineage);
            var index = lineage.len;
            while (index > 0) {
                index -= 1;
                const transition = lineage[index];
                if (transition == .behavior) {
                    const prior = transition.behavior;
                    if (prior.value.epoch != epoch or !std.meta.eql(prior.value.owner, site))
                        continue;
                    try p.verify(p.Behavior, a, prior, site);
                    if (!std.meta.eql(prior.value.task, control.subject.task) or
                        prior.value.epoch != try std.math.add(u64, prior.value.previous_epoch, 1))
                        return error.InvalidTransfer;
                    epoch = prior.value.previous_epoch;
                    if (std.meta.eql(control.controller, site) and
                        control.controller_epoch == epoch) return true;
                    continue;
                }
                const prior = transition.move;
                const intent = prior.offer.value.intent;
                if (prior.decision.value.epoch != epoch or
                    !std.meta.eql(prior.decision.value.destination, site)) continue;
                try p.verify(p.Offer, a, prior.offer, intent.source);
                try p.matchDecision(a, prior.offer.value, prior.decision);
                if (prior.decision.value.verdict != .accepted or !std.meta.eql(
                    prior.decision.value.destination,
                    intent.destination,
                ) or !std.meta.eql(intent.subject.task, control.subject.task) or
                    intent.subject.work != null) return error.InvalidTransfer;
                site = intent.source;
                epoch = intent.epoch;
                if (std.meta.eql(control.controller, site) and control.controller_epoch == epoch)
                    return true;
            }
            return false;
        }
        const Instruction = enum {
            unchanged,
            step,
            park,
            explicit,
            owner,
            cancel,

            fn parks(self: Instruction, cancelling: bool) ?bool {
                return switch (self) {
                    .unchanged => null,
                    .step => if (cancelling) null else false,
                    .park => true,
                    .explicit => cancelling,
                    .owner, .cancel => false,
                };
            }
        };

        const ChildEvent = struct {
            command: ?state.Reference,
            decided: bool,
            refusal: ?u64,
        };

        pub fn childEvent(event_value: *const state.Event, id: state.Digest) ?ChildEvent {
            for (event_value.workspace_publications.items) |item| {
                if (contracts.eql(item.work, id)) return .{
                    .command = event_value.workspace_command,
                    .decided = state.Blocker.certificationDecided(item.control.blocker),
                    .refusal = if (item.control.blocker == .publication_refused)
                        event_value.childBlockRevision()
                    else
                        null,
                };
            }
            return null;
        }

        pub fn childInstruction(
            self: *Self,
            a: std.mem.Allocator,
            entry: ChildEvent,
        ) !Instruction {
            const ref = entry.command orelse return .unchanged;
            const bytes = try store(self).object(a, ref, null);
            defer a.free(bytes);
            var command = try contracts.decodeOwned(workspace.PublicationCommand, a, bytes);
            defer command.deinit();
            return switch (command.value) {
                .pump => .step,
                .control => |control| switch (control.command) {
                    .advance => .step,
                    .park => .park,
                    .delegate => |policy| if (policy.continuation == .explicit_only)
                        .explicit
                    else
                        .owner,
                    .cancel, .cancel_unknown => .cancel,
                },
                else => .unchanged,
            };
        }
        pub fn workspaceExplicitlyParked(
            self: *Self,
            a: std.mem.Allocator,
            child: workspace.Work,
        ) !bool {
            return workspaceExplicitlyParkedAt(self, a, child, null);
        }
        pub fn workspaceExplicitlyParkedAt(
            self: *Self,
            a: std.mem.Allocator,
            child: workspace.Work,
            watermark: ?u64,
        ) !bool {
            if (child.schedule != .parked) return false;
            if (child.cancellation != null and state.Blocker.certificationDecided(child.blocker))
                return true;
            const limit: i64 = if (watermark) |seq|
                std.math.cast(i64, seq) orelse return error.InvalidArchive
            else
                std.math.maxInt(i64);
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.seq<=? ORDER BY e.seq DESC",
                &.{ .{ .blob = &child.task }, .{ .integer = limit } },
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var event_value = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer event_value.deinit();
                const entry = childEvent(&event_value.value, child.id) orelse continue;
                if (child.cancellation != null and entry.decided) return true;
                const issued = try childInstruction(self, a, entry);
                if (issued.parks(child.cancellation != null)) |parked| return parked;
            }
            return false;
        }
        pub fn settleWorkspaceOne(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            controller: bool,
        ) !bool {
            const ids = try workspaceIds(self, a, parent.id);
            defer a.free(ids);
            if (controller and (parent.cancellation != null or parent.terminal()) and
                try stopWorkspaceObserverOne(self, a, parent.id, parent.observer_heads.items))
                return true;
            for (ids) |id| {
                if (try settleWorkspaceChild(self, a, parent, controller, id)) return true;
            }
            return false;
        }
        fn settleWorkspaceChild(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            controller: bool,
            id: state.Digest,
        ) !bool {
            if (!try hasLocalCustody(self, a, parent.id, id)) {
                if (controller and (parent.cancellation != null or parent.terminal()) and
                    try settleRemoteWork(self, a, parent, id)) return true;
                return false;
            }
            var child = try self.workspaceWork(a, parent.id, id);
            defer child.deinit();
            if (self.shutdown_cancel_requested and
                try stopLocalWorkspaceObserver(self, a, child.value)) return true;
            if (child.value.terminal()) return false;
            if (child.value.cancellation != null and child.value.schedule != .parked) {
                try subjectAdd(self, .{ .task = parent.id, .work = id });
                return false;
            }
            if ((controller and parent.cancellation != null) or
                (child.value.cancellation != null and
                    child.value.blocker == .certification_deferred))
                return settleChildCancellation(self, a, parent, controller, &child.value);
            if (controller and parent.terminal() and child.value.cancellation == null and
                child.value.schedule != .parked)
            {
                try parkWorkspaceOnClose(self, a, parent.id, id);
                subjectRemove(self, .{ .task = parent.id, .work = id });
                return true;
            }
            return false;
        }
        fn settleChildCancellation(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            controller: bool,
            child: *workspace.Work,
        ) !bool {
            const intent = try cancellationIntent(self, a, parent, child.*, null);
            if (intent != .retry and (!controller or parent.cancellation == null)) return false;
            const readiness = try Refusals.cancelReadinessFor(self, a, parent, child, intent);
            if (readiness == .blocked) return false;
            if (readiness == .delayed) {
                if (self.shutdown_cancel_requested) self.scheduling.shutdown_rescan = true;
                return false;
            }
            if (intent == .retry) {
                try subjectAdd(self, .{ .task = parent.id, .work = child.id });
                return false;
            }
            const operation_id = try std.fmt.allocPrint(a, "task-cancel-{s}-{d}", .{
                std.fmt.bytesToHex(child.id, .lower),
                child.control_revision,
            });
            defer a.free(operation_id);
            const prior_issuer = Records.issue(self, operation_id);
            defer self.owner_operation = prior_issuer;
            _ = try self.workspaceControl(
                a,
                operation_id,
                parent.id,
                child.id,
                child.execution_revision,
                child.control_revision,
                .{ .cancel = parent.cancellation.? },
            );
            return true;
        }
        fn stopWorkspaceObserverOne(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            ids: []const state.Digest,
        ) !bool {
            for (ids) |id| {
                if (!try hasLocalCustody(self, a, task_id, id)) {
                    if (try stopRemoteObserverOne(self, a, task_id, id)) return true;
                    continue;
                }
                var child = try self.workspaceWork(a, task_id, id);
                defer child.deinit();
                if (try stopLocalWorkspaceObserver(self, a, child.value)) return true;
            }
            return false;
        }
        pub fn stopLocalWorkspaceObserver(
            self: *Self,
            a: std.mem.Allocator,
            child: workspace.Work,
        ) !bool {
            if (!activeObserver(self, child)) return false;
            const operation_id = try std.fmt.allocPrint(a, "stop-cancelled-observer-{s}-{d}", .{
                std.fmt.bytesToHex(child.id, .lower), child.control_revision,
            });
            defer a.free(operation_id);
            const prior_issuer = Records.issue(self, operation_id);
            defer self.owner_operation = prior_issuer;
            _ = try self.workspaceStopObserving(a, operation_id, child.task, .{
                .work = try wp.reference(a, .work, child.id),
                .execution_revision = child.execution_revision,
                .control_revision = child.control_revision,
            });
            return true;
        }
        pub fn cancellationIntent(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            child: workspace.Work,
            historical: ?u64,
        ) !CancellationIntent {
            if (child.cancellation == null and child.blocker != .publication_refused)
                return .pending;
            const watermark = historical orelse parent.event_high;
            // Only a newer parent cancellation overrides an explicit child park.
            // Capture and execution publications do not acknowledge that intent.
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.seq<=? ORDER BY e.seq DESC",
                &.{ .{ .blob = &child.task }, .{
                    .integer = std.math.cast(i64, watermark) orelse return error.InvalidArchive,
                } },
            );
            defer query.deinit();
            var deferred = child.blocker == .certification_deferred;
            var terminal = parent.terminal();
            var requested = false;
            var refusal: ?u64 = null;
            var paused = false;
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer saved.deinit();
                const e = &saved.value;
                if (e.kind == .cancellation_requested) {
                    if (paused or child.blocker != .publication_refused) return .pending;
                    if (requested or terminal) return .renewed;
                    requested = true;
                    continue;
                }
                if (requested) continue;
                if (e.root_publication != null) terminal = false;
                // A stop-observing publication carries the old blocker. Only the
                // paired blocked event consumes permission to retry this pause.
                if (e.kind == .blocked and refusal == e.revision) paused = true;
                refusal = null;
                const entry = childEvent(e, child.id) orelse continue;
                refusal = entry.refusal;
                if (child.cancellation == null) continue;
                if (entry.decided) deferred = false;
                const issued = try childInstruction(self, a, entry);
                const parked = issued.parks(true) orelse continue;
                return if (parked or !deferred) .stopped else .retry;
            }
            return if (requested or child.cancellation == null) .pending else .stopped;
        }
        pub fn recover(self: *Self, a: std.mem.Allocator, selected: ?state.TaskId) !void {
            const ids = try store(self).taskIds(a, true);
            defer a.free(ids);
            for (ids) |id| {
                if (selected) |task_id| if (!std.meta.eql(id, task_id)) continue;
                try recoverDispatchedTask(self, a, id);
            }
            for (ids) |id| {
                if (selected) |task_id| if (!std.meta.eql(id, task_id)) continue;
                try recoverUnknownTask(self, a, id, selected != null);
            }
        }
        fn recoverUnknownTask(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            imported: bool,
        ) !void {
            var decoded = self.task(a, id) catch |err| switch (err) {
                error.Denied => return,
                else => return err,
            };
            defer decoded.deinit();
            const current = decoded.value.current_occurrence orelse return;
            var saved = try Records.read(self, a, .occurrence, current, id);
            defer saved.deinit();
            if (saved.value.state != .unknown) return;
            const pending = try pendingRecovery(
                self,
                a,
                id,
                current,
                saved.value.state.unknown.id,
            ) orelse return;
            var item = try Records.read(self, a, .reconciliation, pending, id);
            defer item.deinit();
            if (!imported and liveRecovery(self, item.value)) return;
            try failRecovery(self, a, decoded.value, saved.value, item.value, .interrupted);
        }
        fn recoverDispatchedTask(self: *Self, a: std.mem.Allocator, id: state.TaskId) !void {
            var decoded = self.task(a, id) catch |err| switch (err) {
                error.Denied => return,
                else => return err,
            };
            defer decoded.deinit();
            var value = decoded.value;
            const current = value.current_occurrence orelse return;
            var saved = try Records.read(self, a, .occurrence, current, id);
            defer saved.deinit();
            try Cleanup.reopened(store(self), value, saved.value);
            if (saved.value.state != .dispatching) return;
            if (try preserveDispatch(self, a, value, saved.value)) return;
            const binding: occurrence.Binding = .{
                .id = current,
                .task = id,
                .request = saved.value.request,
            };
            const attempt_id = saved.value.state.dispatching.id;
            var attempt = try Records.read(self, a, .attempt, attempt_id, id);
            defer attempt.deinit();
            const compiling = attempt.value.operation == .workspace_build;
            const previous = value.revision;
            value.revision = try std.math.add(u64, previous, 1);
            value.schedule = .parked;
            value.blocker = .unavailable_environment;
            try store(self).begin();
            defer store(self).rollback();
            _ = if (compiling)
                try store(self).markNotSent(Publish, binding, attempt_id)
            else
                try store(self).change(binding, .{ .unknown = attempt_id });
            try event(self, &value, if (compiling) .blocked else .delivery_unknown, "{}");
            try persist(self, a, value, previous, "process.recover-dispatched", .preserve);
        }
    };
}
