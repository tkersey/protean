const Cleanup = @import("../store.zig").Cleanup;
const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const discovery = @import("../discovery.zig");
const workspace = @import("../workspace_state.zig");
const archive_api = @import("../archive.zig");
const task_types = @import("types.zig");
const turn_verdict = @import("turn_verdict.zig");
const FrozenInputs = task_types.FrozenInputs;
const Status = task_types.Status;
const Work = task_types.Work;
const cleanupComplete = task_types.cleanupComplete;
const operation = task_types.operation;
const readFrozenInputs = task_types.readFrozenInputs;
const same = task_types.same;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const allowed = Lifecycle.allowed;
        const compatibleApplication = Admission.compatibleApplication;
        const controllerResidualsSettled = Recovery.controllerResidualsSettled;
        const hasFrozenCustody = Lifecycle.hasFrozenCustody;
        const hasLocalCustody = Lifecycle.hasLocalCustody;
        const occurrenceImage = Root.occurrenceImage;
        const record = Records.record;
        const recoveryRecord = Recovery.recoveryRecord;
        const remoteDisposed = RemoteWork.remoteDisposed;
        const remoteWorkState = RemoteWork.remoteWorkState;
        const stopLocalWorkspaceObserver = Recovery.stopLocalWorkspaceObserver;
        const store = Lifecycle.store;
        const workspaceIds = Recovery.workspaceIds;
        const Admission = @import("admission.zig").Operations(Types, Self);
        const Cancellation = @import("cancellation.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const RemoteWork = @import("remote_work.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Control = @import("workspace_control.zig").Operations(Types, Self);
        pub fn task(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
        ) !contracts.Decoded(state.Task) {
            try allowed(self);
            var decoded = try store(self).decodedTask(a, id);
            errdefer decoded.deinit();
            if (!same(decoded.value.principal.bytes, self.profile.authority.principal) or !same(
                decoded.value.tenant.bytes,
                self.profile.authority.tenant,
            )) return error.Denied;
            return decoded;
        }
        pub fn schemaArtifact(self: *Self, id: state.Digest) !discovery.Artifact {
            try allowed(self);
            return self.application.schemaArtifact(id);
        }
        pub fn operationLookup(
            self: *Self,
            a: std.mem.Allocator,
            id: []const u8,
        ) !?contracts.Decoded(state.Receipt) {
            try allowed(self);
            const key = try Records.issuedKey(self, a, id);
            const bytes = try store(self).findReceipt(a, key.bytes(), null, true) orelse
                return null;
            defer a.free(bytes);
            var receipt = try Records.decodeReceipt(self, a, id, key, bytes);
            errdefer receipt.deinit();
            var value = try task(self, a, receipt.value.task);
            defer value.deinit();
            return receipt;
        }
        pub fn applicationValue(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            result: bool,
        ) !?task_types.ApplicationValue {
            var value = try task(self, a, id);
            defer value.deinit();
            if (!same(value.value.application_id.bytes, Types.application_id))
                return error.IncompatibleProfile;
            const reference = if (result)
                value.value.client_result orelse return null
            else
                value.value.input;
            const outcome = value.value.outcome_kind;
            const schema = if (!result) value.value.input_schema_id else switch (outcome) {
                .completed => value.value.output_schema_id,
                .failed => value.value.failure_schema_id,
                else => return null,
            };
            const schema_id = try a.dupe(u8, schema.bytes);
            errdefer a.free(schema_id);
            return .{
                .allocator = a,
                .task = id,
                .revision = value.value.revision,
                .schema_id = schema_id,
                .reference = reference,
                .encoding = if (result) .json else .contract,
                .bytes = try store(self).object(a, reference, null),
            };
        }
        pub fn notificationHistory(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            capability: []const u8,
        ) !task_types.NotificationHistory {
            var value = try task(self, a, id);
            defer value.deinit();
            if (!std.mem.startsWith(u8, capability, "agent.notification."))
                return error.InvalidCapability;
            for (self.handlers.entries) |entry| {
                if (same(entry.declaration.identity, capability)) break;
            } else return error.UnsupportedCapability;
            var query = try store(self).database.prepare(
                "SELECT id FROM records WHERE task=? AND kind='attempt' ORDER BY id",
                &.{.{ .blob = &id }},
            );
            defer query.deinit();
            var history: task_types.NotificationHistory = .{
                .complete = try notificationHistoryComplete(self, a, id),
            };
            while (try query.step() == .row) {
                const bytes = try query.bytes(0);
                if (bytes.len != 32) return error.CorruptState;
                var attempt = try Records.read(self, a, .attempt, bytes[0..32].*, id);
                defer attempt.deinit();
                if (!same(attempt.value.capability.bytes, capability)) continue;
                if (attempt.value.operation != .environment) return error.CorruptState;
                try includeNotificationAttempt(self, a, &history, attempt.value);
            }
            return history;
        }
        fn notificationHistoryComplete(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
        ) !bool {
            if (!try hasLocalCustody(self, a, id, null)) return false;
            const children = try workspaceIds(self, a, id);
            defer a.free(children);
            for (children) |child| {
                if (!try hasLocalCustody(self, a, id, child)) return false;
            }
            return true;
        }
        pub fn taskPage(
            self: *Self,
            a: std.mem.Allocator,
            after: ?state.TaskId,
            limit: u32,
        ) !task_types.TaskPage {
            try allowed(self);
            if (limit == 0) return error.InvalidParams;
            const cursor = after orelse @as(state.TaskId, @splat(0));
            var query = if (after != null) try store(self).database.prepare(
                "SELECT id FROM tasks WHERE id>? ORDER BY id LIMIT ?",
                &.{ .{ .blob = &cursor }, .{ .integer = limit } },
            ) else try store(self).database.prepare(
                "SELECT id FROM tasks ORDER BY id LIMIT ?",
                &.{.{ .integer = limit }},
            );
            defer query.deinit();
            var ids: std.ArrayList(state.TaskId) = .empty;
            errdefer ids.deinit(a);
            var scanned: u32 = 0;
            var last: ?state.TaskId = null;
            while (try query.step() == .row) {
                const bytes = try query.bytes(0);
                if (bytes.len != 16) return error.CorruptState;
                const id = bytes[0..16].*;
                last = id;
                scanned = try std.math.add(u32, scanned, 1);
                var value = task(self, a, id) catch |err| switch (err) {
                    error.Denied => continue,
                    else => return err,
                };
                defer value.deinit();
                if (!same(value.value.application_id.bytes, Types.application_id)) continue;
                try ids.append(a, id);
            }
            return .{
                .allocator = a,
                .tasks = try ids.toOwnedSlice(a),
                .next = if (scanned == limit) last else null,
            };
        }
        fn includeNotificationAttempt(
            self: *Self,
            a: std.mem.Allocator,
            history: *task_types.NotificationHistory,
            attempt: state.Attempt,
        ) !void {
            history.attempts = try std.math.add(u64, history.attempts, 1);
            const bytes = (try store(self).recordBytes(
                a,
                "capture",
                attempt.id,
                attempt.task,
            )) orelse {
                try includeUncapturedNotification(self, a, history, attempt);
                return;
            };
            defer a.free(bytes);
            var decoded = try contracts.decodeOwned(state.Capture, a, bytes);
            defer decoded.deinit();
            const capture = decoded.value;
            if (!same(&capture.task, &attempt.task) or !same(&capture.attempt, &attempt.id) or
                !same(&capture.occurrence, &attempt.occurrence) or
                attempt.prepared == null or
                !std.meta.eql(capture.request, attempt.prepared.?)) return error.CorruptState;
            switch (capture.disposition) {
                .definitely_not_sent => history.definitely_not_sent = try std.math.add(
                    u64,
                    history.definitely_not_sent,
                    1,
                ),
                .unknown => try includeUncapturedNotification(self, a, history, attempt),
                .complete, .operator_disposed => {
                    history.complete_captures = try std.math.add(u64, history.complete_captures, 1);
                    history.captured = if (history.complete_captures == 1) .{
                        .attempt = attempt.id,
                        .occurrence = attempt.occurrence,
                        .response = capture.response,
                        .reply = if (capture.projection) |projection| projection.reply else null,
                    } else null;
                },
            }
        }
        fn includeUncapturedNotification(
            self: *Self,
            a: std.mem.Allocator,
            history: *task_types.NotificationHistory,
            attempt: state.Attempt,
        ) !void {
            const count = if (try notificationRecoveredNotSent(self, a, attempt))
                &history.definitely_not_sent
            else
                &history.unresolved;
            count.* = try std.math.add(u64, count.*, 1);
        }
        fn notificationRecoveredNotSent(
            self: *Self,
            a: std.mem.Allocator,
            attempt: state.Attempt,
        ) !bool {
            var rows = try store(self).database.prepare(
                "SELECT id FROM records WHERE task=? AND kind='reconciliation' ORDER BY id",
                &.{.{ .blob = &attempt.task }},
            );
            defer rows.deinit();
            while (try rows.step() == .row) {
                const id = try rows.bytes(0);
                if (id.len != 32) return error.CorruptState;
                var saved = try Records.read(self, a, .reconciliation, id[0..32].*, attempt.task);
                defer saved.deinit();
                const item = saved.value;
                if (!same(&item.attempt, &attempt.id) or item.outcome != .not_sent) continue;
                if (!same(&item.id, id) or !same(&item.task, &attempt.task) or
                    !same(&item.occurrence, &attempt.occurrence) or
                    !std.meta.eql(item.request, attempt.request) or
                    !std.meta.eql(item.prepared, attempt.prepared) or
                    !std.meta.eql(item.profile, attempt.profile) or
                    !same(item.capability.bytes, attempt.capability.bytes))
                    return error.CorruptState;
                try state.visitReconciliationHistory(a, store(self), item, struct {
                    pub fn typed(_: @This(), comptime T: type, _: state.Reference, _: T) !void {}
                }{});
                return true;
            }
            return false;
        }
        pub fn projectedArtifact(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            id: state.Digest,
        ) !state.Reference {
            var value = try task(self, a, task_id);
            defer value.deinit();
            try compatibleApplication(self, value.value);
            if (!same(&value.value.runtime_identity, &self.profile.runtime_identity))
                return error.ArtifactUnavailable;
            const owners = try store(self).projectionOwners(a, task_id, id);
            defer a.free(owners);
            for (owners) |owner| {
                var attempt = try Records.read(self, a, .attempt, owner.attempt, task_id);
                defer attempt.deinit();
                if (!std.meta.eql(attempt.value.profile, value.value.profile))
                    return error.CorruptState;
                const bytes = try store(self).object(a, attempt.value.request, null);
                defer a.free(bytes);
                var request = try data.invocation.decode(data.invocation.Request, a, bytes);
                defer request.deinit();
                var pending =
                    try Records.read(self, a, .occurrence, attempt.value.occurrence, task_id);
                defer pending.deinit();
                const entry = try self.handlers.resolve(
                    request.value,
                    try occurrenceImage(self, a, value.value, pending.value),
                );
                if (entry.declaration.public_outputs) return owner.object;
            }
            return error.ArtifactUnavailable;
        }
        pub fn frozenInputs(self: *Self, a: std.mem.Allocator, id: state.TaskId) !FrozenInputs {
            // Rebuild adapter state from owned immutable data, never from the
            // original filesystem paths. This read does not resume or grant work.
            var decoded = try task(self, a, id);
            defer decoded.deinit();
            return readFrozenInputs(a, decoded.value, store(self));
        }
        pub fn frozenArchiveInputs(
            self: *Self,
            a: std.mem.Allocator,
            path: []const u8,
        ) !FrozenInputs {
            // Supply only the owned launch data needed to configure an import.
            // This preview admits no task, grant, resident or external operation.
            try allowed(self);
            var reader = try archive_api.Reader.open(a, path);
            defer reader.deinit();
            const bytes = try reader.object(a, reader.manifest.value.task, null);
            defer a.free(bytes);
            var decoded = try contracts.decodeOwned(state.Task, a, bytes);
            defer decoded.deinit();
            if (!same(decoded.value.principal.bytes, self.profile.authority.principal) or !same(
                decoded.value.tenant.bytes,
                self.profile.authority.tenant,
            )) return error.Denied;
            return readFrozenInputs(a, decoded.value, &reader);
        }
        pub fn pendingControllerQuestion(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            residual: ?state.Digest,
        ) !?contracts.Decoded(state.Question) {
            var value = try task(self, a, id);
            defer value.deinit();
            return controllerQuestion(self, a, value.value, residual);
        }
        pub fn checkQuestionReferences(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
        ) !void {
            var root = try controllerQuestion(self, a, value, null);
            if (root) |*question| question.deinit();
            const ids = try Recovery.controllerResidualIds(self, a, value.id);
            defer a.free(ids);
            for (ids) |id| {
                var current = try controllerQuestion(self, a, value, id);
                if (current) |*question| question.deinit();
            }
        }
        fn controllerQuestion(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            residual: ?state.Digest,
        ) !?contracts.Decoded(state.Question) {
            const id = value.id;
            const current = if (residual) |selected| blk: {
                var item = try Records.findResidual(self, a, id, selected) orelse
                    return error.NotFound;
                defer item.deinit();
                if (!item.value.cancellation_applied) return null;
                break :blk item.value.current_occurrence orelse return null;
            } else value.current_occurrence orelse return null;
            var saved = try Records.read(self, a, .occurrence, current, id);
            defer saved.deinit();
            const pending = saved.value;
            if (pending.state != .awaiting) return null;
            if (pending.work != null or !contracts.eql(pending.residual, residual) or
                !same(&pending.id, &current) or !same(&pending.task, &id))
                return error.CorruptState;
            const question_id = pending.state.awaiting.question;
            var question = try Records.read(self, a, .question, question_id, id);
            errdefer question.deinit();
            const q = question.value;
            if (!same(&q.task, &id) or !same(&q.id, &question_id) or
                !same(&q.occurrence, &current) or !same(&q.request_digest, &pending.request) or
                !same(&q.pending_digest, &pending.state.awaiting.pending_digest) or
                q.retired or q.answer != null) return error.CorruptState;
            return question;
        }
        fn occurrenceInFlight(self: *const Self, task_id: state.TaskId, id: state.Digest) bool {
            const work = self.namespace.services.find(.{ .task = task_id }) orelse return false;
            return same(&work.occurrence, &id);
        }
        pub fn status(self: *Self, a: std.mem.Allocator, value: state.Task) !Status {
            switch (value.outcome_kind) {
                .completed => return .completed,
                .failed => return .failed,
                .cancelled => return .cancelled,
                else => {},
            }
            if (value.current_occurrence) |id| {
                var saved = try Records.read(self, a, .occurrence, id, value.id);
                defer saved.deinit();
                if (saved.value.state == .unknown or (saved.value.state == .dispatching and
                    !occurrenceInFlight(self, value.id, id))) return .unknown;
                if (saved.value.state == .awaiting and
                    !try Cleanup.preempts(store(self), value))
                    return .waiting_input;
            }
            if (value.blocker != null) return .blocked;
            if (value.cancellation != null) return .cancelling;
            // Worker-owned execution is active while ineligible for another turn.
            if (self.namespace.services.busy(value.id)) return .running;
            for (self.runnable.items(.subject)) |subject| if (subject.work == null and same(
                &subject.task,
                &value.id,
            )) return if (value.schedule == .queued) .queued else .running;
            return .parked;
        }
        pub fn taskCleanupComplete(self: *Self, a: std.mem.Allocator, value: state.Task) !bool {
            if (!value.terminal() or value.current_occurrence != null) return false;
            const bytes = try store(self).object(a, value.outcome, null);
            defer a.free(bytes);
            var outcome = try data.invocation.decode(data.invocation.Outcome, a, bytes);
            defer outcome.deinit();
            return cleanupComplete(outcome.value) and try associatedWorkDisposed(self, a, value.id);
        }
        pub fn associatedWorkDisposed(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
        ) !bool {
            return try controllerResidualsSettled(self, a, task_id) and
                try workspaceSettled(self, a, task_id, true, true, false);
        }
        pub fn workspaceSettled(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            require_disposal: bool,
            include_remote: bool,
            require_park: bool,
        ) !bool {
            var query = try store(self).database.prepare(
                "SELECT id FROM records WHERE task=? AND kind='workspace_work' ORDER BY id",
                &.{.{ .blob = &task_id }},
            );
            defer query.deinit();
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            while (try query.step() == .row) {
                const bytes = try query.bytes(0);
                if (bytes.len != 32) return error.CorruptState;
                const id = bytes[0..32].*;
                _ = arena.reset(.retain_capacity);
                const temporary = arena.allocator();
                if (!try hasLocalCustody(self, temporary, task_id, id)) {
                    if (try hasFrozenCustody(self, temporary, task_id, id)) {
                        var frozen =
                            try recoveryRecord(self, workspace.Work, temporary, task_id, id);
                        defer frozen.deinit();
                        if (require_disposal or require_park or frozen.value.cancellation != null)
                            return false;
                    }
                    if (!include_remote) continue;
                    var remote = try remoteWorkState(self, temporary, task_id, id);
                    defer remote.deinit();
                    if (remote.pending) return false;
                    if (try retainedWorkspaceDisposed(self, temporary, task_id, id)) continue;
                    if (require_disposal) {
                        const observed =
                            if (remote.latest) |saved|
                                saved.value.report.?.value.work_state.?
                            else
                                return false;
                        if (!remoteDisposed(observed)) return false;
                    } else if (require_park) {
                        const observed =
                            if (remote.latest) |saved|
                                saved.value.report.?.value.work_state.?
                            else
                                return false;
                        if (!remoteDisposed(observed) and !observed.parkSettled())
                            return false;
                    }
                    continue;
                }
                var child = try recoveryRecord(self, workspace.Work, temporary, task_id, id);
                defer child.deinit();
                if (!try workspaceWorkSettled(
                    self,
                    temporary,
                    child.value,
                    require_disposal,
                    require_park,
                )) return false;
            }
            return true;
        }
        pub fn workspaceWorkSettled(
            self: *Self,
            a: std.mem.Allocator,
            child: workspace.Work,
            require_disposal: bool,
            require_park: bool,
        ) !bool {
            if (require_disposal and child.observer != null and !child.observer.?.stopped and
                child.observer.?.successor == null) return false;
            if (child.terminal()) {
                if (child.current_occurrence != null) return false;
                const outcome_bytes = try store(self).object(a, child.outcome, null);
                defer a.free(outcome_bytes);
                var outcome = try data.invocation.decode(data.invocation.Outcome, a, outcome_bytes);
                defer outcome.deinit();
                return cleanupComplete(outcome.value);
            }
            if (require_disposal or child.cancellation != null or (require_park and
                child.schedule != .parked))
                return false;
            if (child.current_occurrence) |current| {
                var pending = try Records.read(self, a, .occurrence, current, child.task);
                defer pending.deinit();
                switch (pending.value.state) {
                    .dispatching, .unknown, .captured, .refused, .settled_reply => return false,
                    else => {},
                }
            }
            return true;
        }
        pub fn retainedWorkspaceDisposed(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !bool {
            var child = try recoveryRecord(self, workspace.Work, a, task_id, work_id);
            defer child.deinit();
            return child.value.terminal() and
                try workspaceWorkSettled(self, a, child.value, true, false);
        }
        pub fn shutdownIncomplete(self: *Self, a: std.mem.Allocator) !bool {
            for (self.owned.items) |id| {
                var decoded = try task(self, a, id);
                defer decoded.deinit();
                const value = decoded.value;
                const controller = try hasLocalCustody(self, a, id, null) or
                    try hasFrozenCustody(self, a, id, null);
                if (controller) {
                    if (value.terminal()) {
                        if (value.current_occurrence != null) return true;
                        const bytes = try store(self).object(a, value.outcome, null);
                        defer a.free(bytes);
                        var outcome = try data.invocation.decode(data.invocation.Outcome, a, bytes);
                        defer outcome.deinit();
                        if (!cleanupComplete(outcome.value)) return true;
                    } else if (self.shutdown_cancel_requested or try status(
                        self,
                        a,
                        value,
                    ) == .unknown or value.cancellation != null) return true;
                }
                if (controller and !try controllerResidualsSettled(self, a, id))
                    return true;
                if (!try workspaceSettled(
                    self,
                    a,
                    id,
                    self.shutdown_cancel_requested or (controller and value.cancellation != null),
                    controller,
                    controller and value.terminal(),
                )) return true;
            }
            return false;
        }
        pub fn cancelOwned(
            self: *Self,
            a: std.mem.Allocator,
            instance: []const u8,
            reason: []const u8,
        ) !void {
            // Launch ownership names recovery tasks. Actual cancellation authority
            // is the local controller or the independently held local work subjects.
            self.shutdown_cancel_requested = true;
            const owned = try a.dupe(state.TaskId, self.owned.items);
            defer a.free(owned);
            for (owned) |id| {
                var root_admitted = false;
                if (try hasLocalCustody(self, a, id, null)) {
                    const operation_id = try std.fmt.allocPrint(a, "shutdown-{s}-{s}", .{
                        instance,
                        std.fmt.bytesToHex(id, .lower),
                    });
                    defer a.free(operation_id);
                    const prior_issuer = Records.issue(self, operation_id);
                    defer self.owner_operation = prior_issuer;
                    const admitted = self.requestCancel(a, operation_id, id, reason) catch |err|
                        if (turn_verdict.isRefusal(err)) null else return err;
                    root_admitted = admitted != null;
                }
                var parent = try self.task(a, id);
                defer parent.deinit();
                Controller.compatible(self, parent.value) catch |err| switch (err) {
                    error.IncompatibleProfile => continue,
                };
                const children = try workspaceIds(self, a, id);
                defer a.free(children);
                for (children) |work_id| {
                    if (!try hasLocalCustody(self, a, id, work_id)) continue;
                    var child = try self.workspaceWork(a, id, work_id);
                    defer child.deinit();
                    if (root_admitted and child.value.blocker != .publication_refused) continue;
                    if (try stopLocalWorkspaceObserver(self, a, child.value)) {
                        const updated = try self.workspaceWork(a, id, work_id);
                        child.deinit();
                        child = updated;
                    }
                    if (child.value.terminal()) continue;
                    const Identity = struct {
                        instance: contracts.Bytes(null),
                        task: state.TaskId,
                        work: state.Digest,
                    };
                    const identity = try operation(Identity, a, .{
                        .instance = .{ .bytes = instance },
                        .task = id,
                        .work = work_id,
                    });
                    const subject: workspace.Subject = .{ .task = id, .work = work_id };
                    if (try cancelForShutdown(self, a, &child.value, identity, reason)) {
                        _ = self.shutdown_pending.swapRemove(subject);
                        continue;
                    }
                    const pending = try task_types.ShutdownCancellation.init(
                        identity,
                        child.value.control_revision,
                        reason,
                    );
                    try self.shutdown_pending.put(self.allocator, subject, pending);
                }
            }
        }
        fn cancelForShutdown(
            self: *Self,
            a: std.mem.Allocator,
            child: *const workspace.Work,
            identity: state.Digest,
            reason: []const u8,
        ) !bool {
            const operation_id = "shutdown-work-" ++ std.fmt.bytesToHex(identity, .lower);
            const prior_issuer = Records.issue(self, operation_id);
            defer self.owner_operation = prior_issuer;
            _ = self.workspaceControl(
                a,
                operation_id[0..],
                child.task,
                child.id,
                child.execution_revision,
                child.control_revision,
                .{ .cancel = .{ .bytes = reason } },
            ) catch |err| {
                if (err == error.Overloaded) return false;
                if (err == error.IncompatibleProfile or turn_verdict.isRefusal(err)) return true;
                if (err == error.OperationConflict and try repeatedShutdown(
                    self,
                    a,
                    child,
                    operation_id,
                    reason,
                )) return true;
                return err;
            };
            return true;
        }
        fn repeatedShutdown(
            self: *Self,
            a: std.mem.Allocator,
            child: *const workspace.Work,
            operation_id: []const u8,
            reason: []const u8,
        ) !bool {
            var saved = try operationLookup(self, a, operation_id) orelse return false;
            defer saved.deinit();
            const receipt = saved.value;
            if (receipt.method != .workspace or receipt.workspace_kind != .work or
                !contracts.eql(receipt.task, child.task) or
                !contracts.eql(receipt.workspace, child.id)) return false;
            const reference = receipt.workspace_observation orelse return false;
            const bytes = try store(self).object(a, reference, null);
            defer a.free(bytes);
            var observation = try contracts.decodeBorrowed(workspace.WorkObservation, a, bytes);
            defer observation.deinit();
            const frozen = observation.value.work;
            if (frozen.control_revision == 0 or frozen.cancellation == null) return false;
            for ([_]u64{ frozen.execution_revision, frozen.execution_revision -| 1 }) |execution| {
                const request = try operation(workspace.ControlRequest, a, .{
                    .task = child.task,
                    .work = child.id,
                    .execution = execution,
                    .control = frozen.control_revision - 1,
                    .command = .{ .cancel = .{ .bytes = reason } },
                });
                if (contracts.eql(receipt.request_digest, request)) return true;
            }
            return false;
        }
        pub fn pumpShutdownCancellation(self: *Self, a: std.mem.Allocator) !bool {
            const pending = &self.shutdown_pending;
            for (pending.keys(), 0..) |subject, index| {
                if (self.runnableWaits(subject)) continue;
                const request = pending.values()[index];
                for (self.owned.items) |id| {
                    if (!same(&id, &subject.task)) continue;
                    if (!try hasLocalCustody(self, a, id, subject.work)) break;
                    var child = try self.workspaceWork(a, id, subject.work.?);
                    defer child.deinit();
                    if (child.value.terminal() or
                        child.value.control_revision != request.control_revision) break;
                    if (!try cancelForShutdown(
                        self,
                        a,
                        &child.value,
                        request.identity,
                        request.reason[0..request.reason_len],
                    )) return false;
                    break;
                }
                pending.swapRemoveAt(index);
                return true;
            }
            return false;
        }
        pub fn placementActive(self: *const Self) bool {
            return self.placement_job != null or self.placement_pending.items.len != 0;
        }
    };
}
