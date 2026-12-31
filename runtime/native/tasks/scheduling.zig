const Cleanup = @import("../store.zig").Cleanup;
const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const json = @import("../json.zig");
const workspace = @import("../workspace_state.zig");
const task_types = @import("types.zig");
const root_turns = @import("../root_turns.zig");
const turn_verdict = @import("turn_verdict.zig");
const Step = task_types.Step;
const same = task_types.same;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const allowed = Lifecycle.allowed;
        const blocked = Messages.blocked;
        const compatible = Controller.compatible;
        const controllerResidualControl = Residuals.controllerResidualControl;
        const controllerResidualIds = Recovery.controllerResidualIds;
        const dispatch = Worker.dispatch;
        const hasLocalCustody = Lifecycle.hasLocalCustody;
        const interpretCapture = Worker.interpretCapture;
        const pendingRecovery = reconciliation_ops.pendingRecovery;
        const pumpControllerResidual = Residuals.pumpControllerResidual;
        const pumpControllerSuccession = Succession.pumpControllerSuccession;
        const pumpPlacement = Transport.pumpPlacement;
        const pumpRecheck = GuestValidation.pumpRecheck;
        const pumpRoot = Root.pumpRoot;
        const pumpWorkspace = Execution.pumpWorkspace;
        const recoveryWork = reconciliation_ops.recoveryWork;
        const requireCustody = Lifecycle.requireCustody;
        const requireRuntimePolicy = Observations.requireRuntimePolicy;
        const retire = Lifecycle.retire;
        const rootOperation = Controller.rootOperation;
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);
        const settleWorkspaceOne = Recovery.settleWorkspaceOne;
        const store = Lifecycle.store;
        const Residuals = @import("controller_residuals.zig").Operations(Types, Self);
        const GuestValidation = @import("workspace_guest_validation.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Succession = @import("controller_succession.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Messages = @import("messages.zig").Operations(Types, Self);
        const Transport = @import("placement_transport.zig").Operations(Types, Self);
        const reconciliation_ops = @import("reconciliation.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Realization = @import("workspace_realization.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Worker = @import("worker_execution.zig").Operations(Types, Self);
        const Execution = @import("workspace_execution.zig").Operations(Types, Self);
        const Observations = @import("workspace_observations.zig").Operations(Types, Self);
        const Waits = @import("workspace_waits.zig").Operations(Types, Self);
        fn runnableAdd(self: *Self, id: state.TaskId) !void {
            return subjectAdd(self, .{ .task = id });
        }
        pub fn subjectAdd(self: *Self, subject: workspace.Subject) !void {
            if (self.runnable.find(subject, 0)) |i| {
                if (i < self.runnable.len) return;
            } else try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            subjectAppendAssumeCapacity(self, subject);
        }
        pub fn subjectAddAssumeCapacity(self: *Self, subject: workspace.Subject) void {
            for (self.runnable.items(.subject)) |item| if (contracts.eql(item, subject)) return;
            subjectAppendAssumeCapacity(self, subject);
        }
        pub fn admitPublished(
            self: *Self,
            subject: workspace.Subject,
            current: ?state.Digest,
        ) void {
            const queue = self.runnable;
            for (queue.items(.subject), 0..) |item, index| {
                if (!contracts.eql(item, subject)) continue;
                const expected = queue.items(.authored_wait)[index] orelse return;
                if (subject.residual != null or contracts.eql(current, expected)) {
                    queue.items(.authored_wait)[index] = null;
                    return;
                }
                queue.remove(subject);
                break;
            }
            subjectAppendAssumeCapacity(self, subject);
        }
        pub fn runnableAppendAssumeCapacity(self: *Self, id: state.TaskId) void {
            subjectAppendAssumeCapacity(self, .{ .task = id });
        }
        pub fn wakeWait(
            self: *Self,
            wake: @import("workspace_waits.zig").Operations(Types, Self).Wakeup,
        ) void {
            if (wake.queue == self.runnable) {
                subjectAddAssumeCapacity(self, wake.subject);
                if (wake.suspended) self.runnable.suspendWait(wake.subject, wake.occurrence_id);
            } else {
                appendTo(self, wake.queue, wake.subject, wake.occurrence_id);
            }
        }
        fn subjectAppendAssumeCapacity(self: *Self, subject: workspace.Subject) void {
            appendTo(self, self.runnable, subject, null);
        }
        fn appendTo(
            self: *Self,
            queue: *task_types.RunnableQueue,
            subject: workspace.Subject,
            authored_wait: ?state.Digest,
        ) void {
            const services = &self.namespace.services;
            var entry: task_types.Runnable = if (services.delayed(subject)) |index|
                services.delays.items[index]
            else
                .{ .subject = subject };
            entry.authored_wait = authored_wait;
            if (queue.find(subject, queue.len)) |i| queue.rows.swapRemove(i);
            queue.appendAssumeCapacity(entry);
        }
        pub fn rejoinWorker(
            self: *Self,
            subject: workspace.Subject,
            occurrence_id: state.Digest,
        ) void {
            const worker = self.attempts.find(subject) orelse return;
            if (!same(&worker.occurrence, &occurrence_id)) return;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) pool.runnable.rejoin(subject);
        }
        pub fn ensureOwnershipCapacity(self: *Self, id: ?state.TaskId) !void {
            if (id) |existing| for (self.owned.items) |prior| {
                if (same(&prior, &existing)) return;
            };
            try self.owned.ensureUnusedCapacity(self.allocator, 1);
        }
        pub fn claim(self: *Self, id: state.TaskId) void {
            for (self.owned.items) |prior| if (same(&prior, &id)) return;
            // Capacity is reserved before durable admission.
            self.owned.appendAssumeCapacity(id);
        }
        pub fn unclaim(self: *Self, id: state.TaskId) void {
            for (self.owned.items, 0..) |prior, i| if (same(&prior, &id)) {
                _ = self.owned.orderedRemove(i);
                if (i < self.cleanup_cursor) self.cleanup_cursor -= 1;
                if (self.cleanup_cursor >= self.owned.items.len) self.cleanup_cursor = 0;
                return;
            };
        }
        pub fn runnableRemove(self: *Self, id: state.TaskId) void {
            subjectRemove(self, .{ .task = id });
        }
        pub fn reserveWait(self: *Self, subject: workspace.Subject) !bool {
            const queue = self.runnable;
            try self.namespace.services.reserveDelay(self.namespace.allocator, now(self));
            if (queue.find(subject, 0) != null) return false;
            try queue.rows.append(self.allocator, .{ .subject = subject });
            return true;
        }
        pub fn parkAll(self: *Self) void {
            self.runnable.clearPreparations();
            self.runnable.len = 0;
            self.runnable.rows.clearRetainingCapacity();
            self.shutdown_pending.clearRetainingCapacity();
            self.scheduling.shutdown_rescan = false;
            self.runnable.cursor = 0;
            self.resident_turns = 0;
        }
        pub fn subjectRemove(self: *Self, subject: workspace.Subject) void {
            self.runnable.remove(subject);
        }
        pub fn removeRoot(self: *Self, id: state.TaskId) void {
            withdraw(self, .{ .task = id });
        }
        pub fn withdraw(self: *Self, subject: workspace.Subject) void {
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) pool.runnable.remove(subject);
        }
        pub fn waiting(self: *Self, subject: workspace.Subject) bool {
            if (self.runnable.find(subject, 0)) |i| return waitingAt(self, i);
            const services = &self.namespace.services;
            const index = services.delayed(subject) orelse return false;
            const entry = services.delays.items[index];
            if (now(self) < entry.until and !(Refusals.fenced(self, entry.pair) catch false))
                return true;
            unpace(self, subject);
            return false;
        }
        fn waitingAt(self: *Self, index: usize) bool {
            const until = self.runnable.rows.items(.until)[index];
            if (until == 0) return false;
            if (now(self) < until) {
                const pair = self.runnable.rows.items(.pair)[index];
                if (!(Refusals.fenced(self, pair) catch false)) return true;
            }
            unpace(self, self.runnable.rows.items(.subject)[index]);
            return false;
        }
        fn clearDeadline(queue: *task_types.RunnableQueue, index: usize) void {
            if (index < queue.len) {
                queue.items(.until)[index] = 0;
                queue.items(.pair)[index] = null;
            } else if (queue.rows.items(.authored_wait)[index] == null)
                queue.rows.swapRemove(index);
        }
        pub fn pace(self: *Self, subject: workspace.Subject, cut: state.CutRecord) void {
            const step: u6 = @intCast((cut.refusals -| 1) % turn_verdict.retries);
            const base: i96 = 100 * std.time.ns_per_ms;
            const wait = @min(5 * std.time.ns_per_s, base << step);
            const entry: task_types.Runnable = .{
                .subject = subject,
                .until = now(self) + wait,
                .pair = cut.pair,
            };
            const services = &self.namespace.services;
            if (services.delayed(subject)) |index| {
                services.delays.items[index] = entry;
            } else services.delays.appendAssumeCapacity(entry);
            var next = services.first;
            while (next) |pool| : (next = pool.next) {
                const queue = &pool.runnable;
                const index = queue.find(subject, 0) orelse continue;
                if (index < queue.len) {
                    queue.items(.until)[index] = entry.until;
                    queue.items(.pair)[index] = entry.pair;
                } else if (queue.rows.items(.authored_wait)[index] == null)
                    queue.rows.swapRemove(index);
            }
        }
        pub fn cancelWaitReservation(self: *Self, subject: workspace.Subject) void {
            const queue = self.runnable;
            if (queue.find(subject, queue.len)) |i| clearDeadline(queue, i);
        }
        pub fn unpace(self: *Self, subject: workspace.Subject) void {
            const services = &self.namespace.services;
            if (services.delayed(subject)) |index| _ = services.delays.swapRemove(index);
            var next = services.first;
            while (next) |pool| : (next = pool.next) {
                const queue = &pool.runnable;
                if (queue.find(subject, 0)) |i| clearDeadline(queue, i);
            }
        }
        pub fn deferComparison(self: *Self, subject: workspace.Subject) void {
            const deadline = now(self) + 100 * std.time.ns_per_ms;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                const queue = &pool.runnable;
                const index = queue.find(subject, 0) orelse continue;
                if (index < queue.len) queue.items(.comparison_after)[index] = deadline;
            }
        }
        pub fn retryComparison(self: *Self, subject: workspace.Subject) Step {
            if (self.session_attached and !self.verifying(subject)) deferComparison(self, subject);
            return .progressed;
        }
        fn automaticWait(self: *Self, index: usize) bool {
            const deadline = self.runnable.items(.comparison_after)[index];
            return (deadline != 0 and now(self) < deadline) or waitingAt(self, index);
        }
        pub fn shutdownWaiting(self: *Self) bool {
            if (self.scheduling.shutdown_rescan or self.shutdown_pending.count() != 0) return true;
            for (self.runnable.items(.subject), 0..) |id, index| {
                if (self.preparations.blocks(id) or self.realizations.blocks(id) or
                    self.verifying(id) or automaticWait(self, index)) return true;
            }
            return false;
        }
        fn now(self: *Self) i96 {
            return std.Io.Clock.awake.now(self.io).nanoseconds;
        }
        pub fn pump(self: *Self, a: std.mem.Allocator) !Step {
            // At most one bounded Kosmos quantum or one durable environmental
            // transition. The caller services its control channel between calls.
            try allowed(self);
            if (!self.session_attached and Realization.serveOneRealization(self, a))
                return .progressed;
            const reaper = self.roots.reaper();
            if (!reaper.empty()) _ = reaper.reapOne() catch false;
            if (try pumpPlacement(self, a)) return .progressed;
            if (self.rechecks.due() and try pumpRecheck(self, a)) return .progressed;
            const step = try pumpScheduled(self, a);
            if (step != .idle) return step;
            return if (try pumpRecheck(self, a)) .progressed else .idle;
        }
        fn pumpScheduled(self: *Self, a: std.mem.Allocator) !Step {
            self.scheduling.shutdown_rescan = false;
            if (try Tasks.pumpShutdownCancellation(self, a)) return .progressed;
            const cleanup_count = self.owned.items.len;
            if (try pumpOwnedCleanup(self, a, @min(cleanup_count, 1))) return .progressed;
            const step = try pumpRunnable(self, a);
            if (step == .waiting and cleanup_count > 1 and self.shutdown_cancel_requested)
                self.scheduling.shutdown_rescan = true;
            var result = step;
            if (result != .idle and result != .waiting) return result;
            if (result == .idle and cleanup_count > 1) {
                if (try pumpOwnedCleanup(self, a, cleanup_count - 1)) return .progressed;
                result = try pumpRunnable(self, a);
                if (result != .idle and result != .waiting) return result;
            }
            return if (try wakeWaitingResiduals(self, a, result == .idle)) .progressed else result;
        }
        pub fn hasConsumableRealization(self: *Self) bool {
            if (self.realizations.queued() != 0) return true;
            for (self.realizations.jobs) |slot| {
                const job = slot orelse continue;
                if (!job.finished()) continue;
                const index = self.runnable.find(job.issuer, 0) orelse return true;
                if (index >= self.runnable.len) return true;
                if (self.runnable.items(.policy_denied)[index]) continue;
                if (blockedAt(self, index, .advance) or self.verifying(job.issuer)) continue;
                if ((job.issuer.work != null or job.issuer.residual != null) and
                    store(self).request_holds.comparingRoot(job.issuer.task)) continue;
                return true;
            }
            return false;
        }
        fn blockedAt(self: *Self, index: usize, check: enum { advance, priority }) bool {
            const id = self.runnable.items(.subject)[index];
            if (self.preparations.blocks(id) or self.realizations.blocks(id)) return true;
            if (id.work == null and self.namespace.services.freezePriority(id.task, .controller))
                return true;
            if (self.shutdown_pending.count() != 0 and self.shutdown_pending.contains(id))
                return true;
            const delayed = switch (check) {
                .advance => automaticWait(self, index),
                .priority => waitingAt(self, index),
            };
            if (!delayed) return false;
            if (self.shutdown_cancel_requested) self.scheduling.shutdown_rescan = true;
            return true;
        }
        fn rootAllowed(
            self: *Self,
            a: std.mem.Allocator,
            pool: *task_types.Residents,
            index: usize,
        ) !bool {
            if (!pool.runnable.items(.policy_denied)[index]) return true;
            const id = pool.runnable.items(.subject)[index].task;
            var parent = try self.task(a, id);
            defer parent.deinit();
            if (parent.value.cancellation != null) return true;
            const runtime = if (parent.value.controller_succession) |active| boot: {
                var saved = try Records.read(self, a, .controller_succession, active, id);
                defer saved.deinit();
                if (saved.value.phase == .preparing) {
                    const work = saved.value.conversion_work orelse return true;
                    var conversion = try self.workspaceWork(a, id, work);
                    defer conversion.deinit();
                    if (conversion.value.outcome_kind != .completed) return true;
                } else if (saved.value.phase != .ready) return error.CorruptState;
                break :boot try Controller.successionRuntime(self, a, saved.value);
            } else parent.value.controller_runtime;
            const policy = pool.profile.semantic_construction;
            Observations.requireRuntimePolicyFor(self, a, id, runtime, policy) catch |err|
                return if (err == error.SemanticPolicyDenied) false else err;
            return true;
        }
        fn rootHoldsChildren(self: *Self, a: std.mem.Allocator, task_id: state.TaskId) !bool {
            if (!store(self).request_holds.comparingRoot(task_id)) return false;
            const root: workspace.Subject = .{ .task = task_id };
            const services = &self.namespace.services;
            if (services.freezePriority(root.task, .controller)) return false;
            var next = services.first;
            while (next) |pool| : (next = pool.next) {
                const queue = &pool.runnable;
                const index = queue.find(root, 0) orelse continue;
                if (index >= queue.len) continue;
                if (queue == self.runnable) {
                    if (blockedAt(self, index, .priority)) continue;
                } else if (queue.items(.until)[index] != 0) continue;
                if (try rootAllowed(self, a, pool, index)) return true;
            }
            return false;
        }
        fn rootHasPriority(self: *Self, a: std.mem.Allocator, subject: workspace.Subject) !bool {
            if (subject.work == null and subject.residual == null) return false;
            return rootHoldsChildren(self, a, subject.task);
        }
        fn reclaimRealizations(self: *Self, a: std.mem.Allocator) !void {
            for (self.realizations.jobs) |slot| {
                const job = slot orelse continue;
                if (!job.finished() or try Realization.realizationPending(self, a, job)) continue;
                self.realizations.remove(job);
            }
        }
        fn pumpRunnable(self: *Self, a: std.mem.Allocator) !Step {
            // Scan one round, without charging or preparing blocked leaves.
            // Each actual transition yields back to the host control channel.
            self.preparations.retain(self.runnable.items(.subject));
            self.realizations.retain(self.runnable.items(.subject));
            try reclaimRealizations(self, a);
            const count = self.runnable.len;
            for (0..count) |_| {
                if (self.runnable.len == 0) break;
                const index = self.runnable.cursor;
                const id = self.runnable.items(.subject)[index];
                self.runnable.cursor += 1;
                if (self.runnable.cursor == self.runnable.len) self.runnable.cursor = 0;
                if (blockedAt(self, index, .advance) or self.verifying(id)) continue;
                if (try rootHasPriority(self, a, id)) continue;
                if (self.runnable.items(.authored_wait)[index]) |expected| {
                    var parent = try self.task(a, id.task);
                    defer parent.deinit();
                    compatible(self, parent.value) catch continue;
                    const current = parent.value.current_occurrence;
                    if (id.residual == null and !contracts.eql(current, expected)) {
                        subjectRemove(self, id);
                        continue;
                    }
                    self.runnable.items(.authored_wait)[index] = null;
                }
                self.runnable.items(.policy_denied)[index] = false;
                const step = (if (id.residual) |residual_id|
                    pumpControllerResidual(self, a, id.task, residual_id)
                else if (id.work) |work_id|
                    pumpWorkspace(self, a, id.task, work_id)
                else
                    pumpTask(self, a, id.task)) catch |err| switch (err) {
                    error.SemanticPolicyDenied => denied: {
                        if (id.work == null and id.residual == null) {
                            const row = self.runnable.find(id, 0) orelse continue;
                            self.runnable.rows.items(.policy_denied)[row] = true;
                        }
                        break :denied .idle;
                    },
                    error.ObservationBlocked,
                    error.GuardPolicyDenied,
                    error.PreparationPending,
                    => .idle,
                    else => return err,
                };
                retainResidentTurn(self, id, step);
                if (step != .idle) return step;
            }
            return .idle;
        }
        fn retainResidentTurn(self: *Self, subject: workspace.Subject, step: Step) void {
            const active = self.residents.active orelse {
                self.resident_turns = 0;
                return;
            };
            if (step != .progressed or subject.work != null or subject.residual != null or
                active.subject != .root or !same(&active.task, &subject.task) or
                active.root_control == null or active.driver.root.awaitingPublication() or
                self.resident_turns == 7)
            {
                self.resident_turns = 0;
                return;
            }
            for (self.runnable.items(.subject), 0..) |candidate, position| {
                if (!std.meta.eql(candidate, subject)) continue;
                self.runnable.cursor = position;
                self.resident_turns += 1;
                return;
            }
            self.resident_turns = 0;
        }
        fn pumpOwnedCleanup(self: *Self, a: std.mem.Allocator, count: usize) !bool {
            // Cancellation is a retained obligation, independent of root runnable
            // membership. Custody changes need no producer-specific wake-up.
            for (0..count) |_| {
                if (self.owned.items.len == 0) break;
                const id = self.owned.items[self.cleanup_cursor];
                self.cleanup_cursor = (self.cleanup_cursor + 1) % self.owned.items.len;
                const controller = try hasLocalCustody(self, a, id, null);
                var parent = try self.task(a, id);
                defer parent.deinit();
                compatible(self, parent.value) catch continue;
                if (!try rootHoldsChildren(self, a, id)) {
                    if (try settleWorkspaceOne(self, a, parent.value, controller)) return true;
                    if (controller and
                        try settleControllerResiduals(self, a, parent.value)) return true;
                }
                if (!controller) continue;
                if (try rootCleanupRunnable(self, a, parent.value)) try runnableAdd(self, id);
                if (parent.value.terminal() and
                    try self.taskCleanupComplete(a, parent.value)) unclaim(self, id);
            }
            return false;
        }
        fn readyWaitingResidual(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
        ) !bool {
            if (residual.schedule != .parked or residual.blocker != .waiting_workspace or
                !residual.cancellation_applied) return false;
            const current = residual.current_occurrence orelse return false;
            return Waits.workspaceWaitReadyAt(self, a, parent, current);
        }
        fn rootIdleForResidualWait(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            visited_all: bool,
        ) !bool {
            const db = store(self);
            const held = db.request_holds.comparingRoot(parent.id) or
                try db.root_stages.contains(db, parent.id);
            const root: workspace.Subject = .{ .task = parent.id };
            if (!held and (parent.schedule == .parked or parent.blocker != null or
                self.namespace.services.find(root) != null)) return true;
            var denied = false;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                const queue = &pool.runnable;
                const index = queue.find(root, 0) orelse continue;
                if (index >= queue.len) continue;
                if (!try rootAllowed(self, a, pool, index)) {
                    denied = true;
                    continue;
                }
                if (held) return false;
                if (queue == self.runnable) {
                    if (!visited_all or self.verifying(root) or blockedAt(self, index, .advance))
                        return false;
                } else if (queue.items(.until)[index] == 0) return false;
            }
            return !held or denied;
        }
        fn wakeWaitingResiduals(
            self: *Self,
            a: std.mem.Allocator,
            visited_all: bool,
        ) !bool {
            for (self.owned.items) |id| {
                if (!try hasLocalCustody(self, a, id, null)) continue;
                var parent = try self.task(a, id);
                defer parent.deinit();
                compatible(self, parent.value) catch continue;
                const ids = try controllerResidualIds(self, a, id);
                defer a.free(ids);
                for (ids) |residual_id| {
                    var saved = try Records.read(self, a, .controller_residual, residual_id, id);
                    defer saved.deinit();
                    const residual = saved.value;
                    if (residual.outcome_kind == .completed or residual.outcome_kind == .failed or
                        residual.outcome_kind == .cancelled) continue;
                    if (!try readyWaitingResidual(self, a, parent.value, residual)) continue;
                    if (!try rootIdleForResidualWait(self, a, parent.value, visited_all)) break;
                    if (try wakeWaitingResidual(self, a, parent.value)) return true;
                }
            }
            return false;
        }
        fn settleControllerResiduals(self: *Self, a: std.mem.Allocator, parent: state.Task) !bool {
            const ids = try controllerResidualIds(self, a, parent.id);
            defer a.free(ids);
            for (ids) |id| {
                var saved = try Records.read(self, a, .controller_residual, id, parent.id);
                defer saved.deinit();
                const residual = saved.value;
                if (residual.outcome_kind == .completed or residual.outcome_kind == .failed or
                    residual.outcome_kind == .cancelled)
                    continue;
                if (residual.schedule != .parked) {
                    try subjectAdd(self, .{ .task = parent.id, .residual = id });
                } else if (parent.schedule == .parked and
                    try readyWaitingResidual(self, a, parent, residual))
                {
                    if (try wakeWaitingResidual(self, a, parent)) return true;
                } else if (residual.blocker != .waiting_workspace and
                    parent.cancellation != null and
                    try residualCancellationPending(self, a, parent, residual))
                {
                    const operation_id = try std.fmt.allocPrint(a, "residual-cancel-{s}-{d}", .{
                        std.fmt.bytesToHex(id, .lower),
                        residual.control_revision,
                    });
                    defer a.free(operation_id);
                    const prior_issuer = Records.issue(self, operation_id);
                    defer self.owner_operation = prior_issuer;
                    const issued = controllerResidualControl(
                        self,
                        a,
                        operation_id,
                        parent.id,
                        id,
                        residual.execution_revision,
                        residual.control_revision,
                        .{ .cancel = parent.cancellation.? },
                    );
                    if (try Refusals.cleanup(self, a, parent, residual, issued)) return true;
                }
            }
            return false;
        }
        fn wakeWaitingResidual(self: *Self, a: std.mem.Allocator, parent: state.Task) !bool {
            try store(self).begin();
            defer store(self).rollback();
            var latest = try store(self).decodedTask(a, parent.id);
            defer latest.deinit();
            if (latest.value.revision != parent.revision) return false;
            if (!try hasLocalCustody(self, a, parent.id, null)) return false;
            compatible(self, latest.value) catch return false;
            var value = latest.value;
            value.revision = try std.math.add(u64, value.revision, 1);
            try Records.persist(
                self,
                a,
                value,
                latest.value.revision,
                "controller.residual-wake",
                .preserve,
            );
            return true;
        }
        fn residualEventStops(
            self: *Self,
            a: std.mem.Allocator,
            saved: state.Event,
            id: state.Digest,
            paused_refusal: bool,
        ) !bool {
            for (saved.subject_publications.items) |item| {
                const published = item.residualOf() orelse continue;
                if (!contracts.eql(published.value.id, id)) continue;
                if (state.Blocker.certification(published.value.blocker) or
                    published.value.blocker == .denied) return true;
                if (paused_refusal and published.value.blocker == .publication_refused)
                    return true;
            }
            const ref = saved.workspace_command orelse return false;
            const bytes = try store(self).object(a, ref, null);
            defer a.free(bytes);
            var command = try contracts.decodeOwned(workspace.PublicationCommand, a, bytes);
            defer command.deinit();
            if (command.value != .residual or (command.value.residual.command != .park and
                command.value.residual.command != .cancel)) return false;
            const items = saved.subject_publications.items;
            if (items.len != 1) return error.CorruptState;
            const published = items[0].residualOf() orelse return error.CorruptState;
            return contracts.eql(published.value.id, id);
        }
        fn reconciledResidual(
            self: *Self,
            a: std.mem.Allocator,
            event: state.Event,
            task_id: state.TaskId,
        ) !?state.Digest {
            var data_value = try json.parse(a, event.data.bytes, .{});
            defer data_value.deinit();
            const text = try json.text(
                json.get(data_value.value, "reconciliation_id") orelse
                    return error.CorruptState,
            );
            var recovery_id: state.Digest = undefined;
            if (text.len != 64) return error.CorruptState;
            _ = try std.fmt.hexToBytes(&recovery_id, text);
            var recovery = try Records.read(self, a, .reconciliation, recovery_id, task_id);
            defer recovery.deinit();
            var pending =
                try Records.read(self, a, .occurrence, recovery.value.occurrence, task_id);
            defer pending.deinit();
            return pending.value.residual;
        }
        fn residualCancellationPending(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
        ) !bool {
            const task_id = parent.id;
            const id = residual.id;
            var row = residual;
            const input: turn_verdict.Input = .{ .cancel_command = true };
            const scoped = try Refusals.current(self, a, parent, .{ .residual = &row }, input);
            const paused_refusal = residual.blocker == .publication_refused and
                scoped.lift() == null and
                turn_verdict.Verdict.plan(scoped, .reopen) != .blocks;
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? ORDER BY e.seq DESC",
                &.{.{ .blob = &task_id }},
            );
            defer query.deinit();
            var renewed = false;
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer saved.deinit();
                if (saved.value.kind == .cancellation_requested) {
                    if (turn_verdict.Verdict.plan(scoped, .reopen) != .blocks) return true;
                    renewed = true;
                }
                if (saved.value.kind == .blocked and
                    try turn_verdict.cleanupRecorded(a, saved.value, residual, scoped.record))
                    return false;
                if (saved.value.kind == .reconciled and
                    contracts.eql(try reconciledResidual(self, a, saved.value, task_id), id))
                    return renewed;
                if (try residualEventStops(self, a, saved.value, id, paused_refusal))
                    return renewed;
            }
            return renewed;
        }
        fn rootCleanupRunnable(self: *Self, a: std.mem.Allocator, value: state.Task) !bool {
            if (value.cancellation == null or value.terminal() or value.schedule == .parked)
                return false;
            if (try Cleanup.preempts(store(self), value)) return true;
            const id = value.current_occurrence orelse return true;
            var pending = try Records.read(self, a, .occurrence, id, value.id);
            defer pending.deinit();
            return pending.value.state != .awaiting and pending.value.state != .not_sent;
        }
        fn pumpTask(self: *Self, a: std.mem.Allocator, id: state.TaskId) !Step {
            requireCustody(self, a, id, null) catch |err| {
                if (err != error.CustodyNotLocal) return err;
                runnableRemove(self, id);
                return .idle;
            };
            var decoded = try self.task(a, id);
            defer decoded.deinit();
            var value = decoded.value;
            if (value.terminal()) {
                runnableRemove(self, id);
                if (try self.taskCleanupComplete(a, value)) unclaim(self, id);
                return .progressed;
            }
            compatible(self, value) catch
                return blocked(self, a, value, .incompatible_profile);
            if (try Lifecycle.yieldController(self, a, .{ .task = id })) return .progressed;
            if (value.controller_succession) |succession| return pumpControllerSuccession(
                self,
                a,
                value,
                succession,
            );
            if (try rootOperation(self, a, value)) |held| {
                var saved = held;
                defer saved.deinit();
                const root: turn_verdict.Turn = .{ .root = &saved.value };
                const cut = try Refusals.scope(self, a, &value, root, .{});
                switch (turn_verdict.Verdict.plan(cut, .reopen)) {
                    .abandons => return Refusals.abandonRoot(self, a, value, saved.value),
                    .blocks => {
                        runnableRemove(self, id);
                        return .progressed;
                    },
                    .runs, .retries => {},
                }
            }
            if (self.residents.active) |active| {
                if (active.subject == .root and std.meta.eql(active.task, id) and
                    active.root_control != null) return pumpRoot(self, a, value);
            }
            var saved_operation = try rootOperation(self, a, value);
            defer if (saved_operation) |*saved| saved.deinit();
            if (saved_operation != null and saved_operation.?.value.pending != null)
                return pumpRoot(self, a, value);
            return pumpTaskOccurrence(self, a, value);
        }
        fn pumpTaskOccurrence(self: *Self, a: std.mem.Allocator, value: state.Task) !Step {
            const id = value.id;
            var current: ?contracts.Decoded(occurrence.Occurrence) = null;
            defer if (current) |*item| item.deinit();
            if (value.current_occurrence) |identity| current =
                try Records.read(self, a, .occurrence, identity, id);
            var control: data.invocation.Control = .none;
            if (current) |item| {
                return pumpPendingOccurrence(self, a, value, item.value);
            } else if (value.cancellation != null and !value.cancellation_applied) {
                control = .{ .cancel = .{ .text = value.cancellation.?.bytes } };
            } else if (value.outcome_kind == .yielded) {
                control = .resume_yield;
            }
            return advance(self, a, value, control);
        }
        fn pumpPendingOccurrence(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            pending: occurrence.Occurrence,
        ) !Step {
            const id = value.id;
            var control: data.invocation.Control = .none;
            var reply: ?[]u8 = null;
            defer if (reply) |bytes| a.free(bytes);

            const binding: occurrence.Binding = .{
                .id = pending.id,
                .task = id,
                .request = pending.request,
            };
            switch (pending.state) {
                .captured => return interpretCapture(self, a, value, pending),
                .unknown => |attempt| return pumpUnknownOccurrence(
                    self,
                    a,
                    value,
                    pending,
                    attempt,
                ),
                .dispatching => |attempt| {
                    // This worker still owns the attempt even when another
                    // task now owns the sole physical Kosmos resident.
                    if (self.namespace.services.find(.{ .task = id })) |work| {
                        if (same(&work.occurrence, &pending.id) and
                            same(&work.attempt, &attempt.id)) return .idle;
                    }
                    return blocked(self, a, value, .unavailable_environment);
                },
                .settled_reply => |acquired| {
                    reply = try store(self).acquiredObject(a, acquired.reply, null);
                    _ = try Cleanup.consumeAt(
                        store(self),
                        value,
                        pending,
                        binding,
                        .{ .reply = acquired.reply },
                        value.cancellation != null,
                    );
                    control = .{ .reply = reply.? };
                },
                .ready, .awaiting, .not_sent, .refused => {
                    const cancelling = try Cleanup.preempts(store(self), value);
                    if (pending.state == .refused and !cancelling)
                        return blocked(self, a, value, .unavailable_environment);
                    if (cancelling) {
                        _ = try Cleanup.consumeAt(
                            store(self),
                            value,
                            pending,
                            binding,
                            .cancel,
                            true,
                        );
                        control = .{ .cancel = .{ .text = value.cancellation.?.bytes } };
                    } else if (pending.state == .awaiting or pending.state == .not_sent) {
                        runnableRemove(self, id);
                        try retire(self, a);
                        return .waiting;
                    } else return dispatch(self, a, value, pending);
                },
                .admitted => return error.CorruptState,
            }
            return advance(self, a, value, control);
        }
        fn pumpUnknownOccurrence(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            pending: occurrence.Occurrence,
            attempt: anytype,
        ) !Step {
            if (self.namespace.services.find(.{ .task = value.id })) |work| {
                if (work.recovery != null and same(&work.occurrence, &pending.id) and
                    same(&work.attempt, &attempt.id)) return .idle;
            }
            if (try pendingRecovery(
                self,
                a,
                value.id,
                pending.id,
                attempt.id,
            )) |recovery_id| return recoveryWork(self, a, value, pending, recovery_id);
            if (value.schedule == .parked and value.blocker == .unavailable_environment) {
                runnableRemove(self, value.id);
                return .idle;
            }
            return blocked(self, a, value, .unavailable_environment);
        }
        fn advance(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            control: data.invocation.Control,
        ) !Step {
            if (initial.cancellation == null) try requireRuntimePolicy(
                self,
                a,
                initial.id,
                initial.controller_runtime,
            );
            try requireCustody(self, a, initial.id, null);
            var latest = initial;
            const root = switch (try Lifecycle.acquireRootTurn(self, a, &latest)) {
                .ready => |ready| ready,
                .refused => |step| return step,
            };
            const cancelling = latest.cancellation != null and !latest.cancellation_applied;
            const applied = root_turns.request(control, cancelling);
            std.debug.assert(self.residents.active.?.driver.root == root);
            const encoded_control =
                try contracts.encodeOwned(data.invocation.Control, self.allocator, applied.control);
            root.begin(applied) catch |err| {
                self.allocator.free(encoded_control);
                return err;
            };
            self.residents.active.?.root_control = encoded_control;
            self.residents.active.?.root_quantum = applied.quantum;
            return pumpRoot(self, a, latest);
        }
    };
}
