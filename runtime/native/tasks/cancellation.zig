const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const workspace = @import("../workspace_state.zig");
const task_types = @import("types.zig");
const turn_verdict = @import("turn_verdict.zig");
const Admission = task_types.Admission;
const cancelDigest = task_types.cancelDigest;
const operation = task_types.operation;
const same = task_types.same;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const reconciliation_ops = @import("reconciliation.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Execution = @import("workspace_execution.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Refusals = turn_verdict.Operations(Types, Self);
        const ArrayList = std.ArrayList;
        const appendControllerResiduals = Recovery.appendControllerResiduals;
        const associatedWorkDisposed = Tasks.associatedWorkDisposed;
        const claim = Scheduling.claim;
        const compatible = Controller.compatible;
        const decodeOwned = contracts.decodeOwned;
        const ensureOwnershipCapacity = Scheduling.ensureOwnershipCapacity;
        const event = Records.event;
        const finishRecovery = reconciliation_ops.finishRecovery;
        const hasLocalCustody = Lifecycle.hasLocalCustody;
        const persistScheduled = Records.persistScheduled;
        const rearm = occurrence.rearm;
        const receipt = Records.receipt;
        const record = Records.record;
        const replay = Records.replay;
        const requireCustody = Lifecycle.requireCustody;
        const retainedWorkspaceWork = Programs.retainedWorkspaceWork;
        const store = Lifecycle.store;
        const task = Tasks.task;
        const workspaceIds = Recovery.workspaceIds;
        const workspaceRunnable = Execution.workspaceRunnable;
        const workspaceWork = Programs.workspaceWork;
        fn retainProgress(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            resuming: ?*state.Task,
        ) !bool {
            const local = self.residents;
            defer self.residents = local;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                self.residents = pool;
                if (resuming) |value| try Execution.flushTurns(self, a, value);
                const active = pool.active orelse continue;
                if (active.root_control == null or !same(&active.task, &id)) continue;
                if (active.subject != .root and
                    !(resuming != null and active.subject == .residual)) continue;
                if (active.advanced or active.outer_operation == null) {
                    if (try Lifecycle.retainActive(self, a)) return true;
                    pool.active.?.advanced = false;
                }
                if (pool != local) try Lifecycle.endActive(self, .retire);
            }
            return false;
        }

        pub fn requestCancel(
            self: *Self,
            a: std.mem.Allocator,
            id: []const u8,
            task_id: state.TaskId,
            reason: []const u8,
        ) !Admission {
            if (reason.len > 256 or !std.unicode.utf8ValidateSlice(
                reason,
            )) return error.InvalidParams;
            const request = try cancelDigest(a, task_id, .{ .bytes = reason });
            if (try replay(self, a, id, request)) |prior| return prior;
            try requireCustody(self, a, task_id, null);
            _ = try retainProgress(self, a, task_id, null);
            var decoded = try task(self, a, task_id);
            defer decoded.deinit();
            var value = decoded.value;
            const needs_cancellation =
                !value.terminal() or !try associatedWorkDisposed(self, a, task_id);
            const queue_root = self.namespace.services.find(.{ .task = task_id }) == null;
            const executable = compatible: {
                compatible(self, value) catch |err| switch (err) {
                    error.IncompatibleProfile => break :compatible false,
                };
                break :compatible true;
            };
            var root = if (!value.terminal())
                try Refusals.reopenRoot(self, a, &value, if (executable) .cancel else .defer_cancel)
            else
                null;
            defer if (root) |*held| held.deinit();
            const previous = value.revision;
            var cleanup: ArrayList(workspace.Subject) = .empty;
            defer cleanup.deinit(a);
            if (needs_cancellation) try ensureOwnershipCapacity(self, task_id);
            if (needs_cancellation and executable)
                try cancellationCleanup(self, a, task_id, queue_root, &cleanup);
            try applyCancellation(&value, reason, needs_cancellation, executable, queue_root);
            try store(self).begin();
            defer store(self).rollback();
            if (root) |*held| try Refusals.cancelRoot(self, a, &value, &held.value);
            if (self.certifier) |owner|
                try @import("request_stage.zig").retireStopped(owner, task_id, .stop);
            try event(self, &value, .cancellation_requested, "{}");
            const admitted = try receipt(
                self,
                a,
                .cancel,
                id,
                request,
                value,
                .cancellation_requested,
                null,
                null,
            );
            try persistScheduled(self, a, value, previous, "task.cancel", .preserve, cleanup.items);
            if (value.controller_succession != null or (root != null and root.?.value.cut == null))
                Scheduling.unpace(self, .{ .task = task_id });
            return applyPublishedCancellation(
                self,
                a,
                task_id,
                needs_cancellation,
                admitted,
            );
        }
        fn applyPublishedCancellation(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            needs_cancellation: bool,
            admitted: Admission,
        ) !Admission {
            // The receipt now survives retries. If applying its cancellation
            // fails, only restart recovery may resume this owner's work.
            errdefer self.namespace.fence();
            self.preparations.cancelTaskWaits(task_id);
            if (self.certifier) |owner| owner.clearWaiting(task_id);
            self.namespace.services.cancel(task_id);
            // A new cancellation can also interrupt admitted recovery before
            // it acquires the worker. Prior cancellation intent does not abort
            // a later explicit recovery needed to settle unknown delivery.
            _ = try interruptQueuedRecoveries(self, a, task_id, .cancel);
            if (needs_cancellation) {
                claim(self, task_id);
            }
            return admitted;
        }
        fn cancellationCleanup(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            queue_root: bool,
            cleanup: *ArrayList(workspace.Subject),
        ) !void {
            {
                const children = try workspaceIds(self, a, task_id);
                defer a.free(children);
                for (children) |child_id| {
                    if (!try hasLocalCustody(self, a, task_id, child_id)) continue;
                    var child = try retainedWorkspaceWork(self, a, task_id, child_id);
                    defer child.deinit();
                    // Reopening requires explicit ownership. A new cancel
                    // can continue already admitted cleanup even when the root
                    // has a result and ordinary task resume is unavailable.
                    if (!child.value.terminal() and
                        child.value.cancellation != null and
                        child.value.schedule != .parked)
                        try cleanup.append(a, .{ .task = task_id, .work = child_id });
                }
            }
            try appendControllerResiduals(self, a, task_id, cleanup);
            if (queue_root) try cleanup.append(a, .{ .task = task_id });
        }
        fn applyCancellation(
            value: *state.Task,
            reason: []const u8,
            needs_cancellation: bool,
            executable: bool,
            queue_root: bool,
        ) !void {
            value.*.revision = try std.math.add(u64, value.revision, 1);
            if (needs_cancellation and value.*.cancellation == null) value.*.cancellation = .{
                .bytes = reason,
            };
            if (needs_cancellation and !executable) {
                value.*.blocker = .incompatible_profile;
                value.*.schedule = .parked;
            } else if (executable) {
                if (value.*.blocker == .incompatible_profile) value.*.blocker = null;
                if (!value.terminal() and value.blocker == .publication_refused)
                    value.blocker = null;
                if (!value.*.terminal() and queue_root) value.*.schedule = .queued;
            }
        }
        fn recoveryInFlight(self: *const Self, task_id: state.TaskId, id: state.Digest) bool {
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                for (pool.attempts.items.items) |work| {
                    if (!same(&work.task, &task_id)) continue;
                    const recovery = work.recovery orelse continue;
                    if (same(&recovery.id, &id)) return true;
                }
            }
            return false;
        }
        pub fn interruptQueuedRecoveries(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            cause: enum { cancel, close, park },
        ) !enum { released, peer_root } {
            var query = try store(self).database.prepare(
                "SELECT o.body FROM records r JOIN objects o ON o.digest=r.body W" ++
                    "HERE r.task=? AND r.kind='reconciliation'",
                &.{.{ .blob = &task_id }},
            );
            defer query.deinit();
            var pending_ids: ArrayList(state.Digest) = .empty;
            defer pending_ids.deinit(a);
            var peer_root = false;
            while (try query.step() == .row) {
                var item = try decodeOwned(state.Reconciliation, a, try query.bytes(0));
                defer item.deinit();
                if (item.value.outcome != .pending) continue;
                if (cause != .cancel) {
                    if (item.value.owner_epoch == null) return error.CorruptState;
                    const owner = self.namespace.services.recoveryOwner(&item.value);
                    if (owner != self.residents) {
                        if (cause == .park and !peer_root and owner != null) {
                            var parent = try task(self, a, task_id);
                            defer parent.deinit();
                            const root = parent.value.current_occurrence;
                            peer_root = contracts.eql(root, item.value.occurrence);
                        }
                        continue;
                    }
                }
                if (recoveryInFlight(self, task_id, item.value.id)) continue;
                try pending_ids.append(a, item.value.id);
            }
            for (pending_ids.items) |id| {
                var item = try record(self, state.Reconciliation, a, "reconciliation", id, task_id);
                defer item.deinit();
                var pending = try record(
                    self,
                    occurrence.Occurrence,
                    a,
                    "occurrence",
                    item.value.occurrence,
                    task_id,
                );
                defer pending.deinit();
                var parent = try task(self, a, task_id);
                defer parent.deinit();
                try finishRecovery(
                    self,
                    a,
                    parent.value,
                    pending.value,
                    item.value,
                    null,
                    if (cause == .cancel) .unavailable else .interrupted,
                );
            }
            return if (peer_root) .peer_root else .released;
        }
        pub fn resumeTask(
            self: *Self,
            a: std.mem.Allocator,
            id: []const u8,
            task_id: state.TaskId,
            expected: u64,
        ) !Admission {
            const Request = struct { method: state.Method, task: state.TaskId, revision: u64 };
            const request = try operation(Request, a, .{
                .method = .@"resume",
                .task = task_id,
                .revision = expected,
            });
            if (try replay(self, a, id, request)) |prior| return prior;
            try requireCustody(self, a, task_id, null);
            var decoded = try task(self, a, task_id);
            defer decoded.deinit();
            var value = decoded.value;
            try compatible(self, value);
            if (value.revision != expected) return error.StaleRevision;
            if (value.terminal()) return error.TerminalTask;
            if (try retainProgress(self, a, task_id, &value)) return error.StaleRevision;
            try Refusals.gateResume(self, a, &value);
            var reopened = try Refusals.reopenTask(self, a, &value);
            defer reopened.deinit(a);
            try ensureOwnershipCapacity(self, task_id);
            const rearmed = try resumedOccurrence(self, a, value);
            const children = try workspaceIds(self, a, task_id);
            defer a.free(children);
            var ready: ArrayList(workspace.Subject) = .empty;
            defer ready.deinit(a);
            try ready.append(a, .{ .task = task_id });
            var turns: usize = 0;
            for (children) |child_id| {
                var child = try workspaceWork(self, a, task_id, child_id);
                defer child.deinit();
                if (try workspaceRunnable(self, a, value, child.value)) {
                    try ready.append(a, .{ .task = task_id, .work = child_id });
                } else if (!turn_verdict.parkedRetry(child.value) or
                    !try hasLocalCustody(self, a, task_id, child_id)) continue;
                children[turns] = child_id;
                turns += 1;
            }
            try appendControllerResiduals(self, a, task_id, &ready);
            for (ready.items[1..]) |child| try Refusals.liftSubject(self, a, &value, child);
            const previous = value.revision;
            value.revision = try std.math.add(u64, value.revision, 1);
            value.schedule = .queued;
            value.blocker = null;
            try store(self).begin();
            defer store(self).rollback();
            if (rearmed) |pending| try store(self).putRecord(
                occurrence.Occurrence,
                "occurrence",
                pending.id,
                task_id,
                pending,
            );
            try Refusals.reopenTurns(self, a, &value, &reopened, children[0..turns], &ready);
            const admitted =
                try receipt(self, a, .@"resume", id, request, value, .resumed, null, null);
            try persistScheduled(self, a, value, previous, "task.resume", .preserve, ready.items);
            for (reopened.retired.items) |removed| {
                Scheduling.unpace(self, removed.subject);
                if (removed.blocked) Scheduling.withdraw(self, removed.subject);
            }
            claim(self, task_id);
            return admitted;
        }
        fn resumedOccurrence(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
        ) !?occurrence.Occurrence {
            var rearmed: ?occurrence.Occurrence = null;
            if (value.current_occurrence) |current| {
                var saved = try record(
                    self,
                    occurrence.Occurrence,
                    a,
                    "occurrence",
                    current,
                    value.id,
                );
                defer saved.deinit();
                if (saved.value.state == .unknown or saved.value.state == .dispatching)
                    return error.UnsettledOccurrence;
                if (saved.value.state == .not_sent) rearmed = try rearm(saved.value, .{
                    .id = current,
                    .task = value.id,
                    .request = saved.value.request,
                });
            }
            return rearmed;
        }
    };
}
