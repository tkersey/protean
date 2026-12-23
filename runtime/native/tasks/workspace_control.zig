const std = @import("std");
const contracts = @import("protean_contracts");
const evaluator = @import("protean_evaluator");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const workspace = @import("../workspace_state.zig");
const task_types = @import("types.zig");
const Admission = task_types.Admission;
const Work = task_types.Work;
const operation = task_types.operation;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);
        const compatible = Controller.compatible;
        const delegatedControl = Access.delegatedControl;
        const observerAdvanceAllowed = Observers.observerAdvanceAllowed;
        const queueControllerTrial = Execution.queueControllerTrial;
        const record = Records.record;
        const replay = Records.replay;
        const requireCustody = Lifecycle.requireCustody;
        const snapshotRecord = Records.snapshotRecord;
        const store = Lifecycle.store;
        const workspaceAdvance = Execution.workspaceAdvance;
        const workspaceCommit = Publication.workspaceCommit;
        const workspaceContinuation = Execution.workspaceContinuation;
        const workspaceParentStopped = Access.workspaceParentStopped;
        const workspacePumpWork = Execution.workspacePumpWork;
        const writeWorkspaceWork = Publication.writeWorkspaceWork;
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Execution = @import("workspace_execution.zig").Operations(Types, Self);
        const Observers = @import("workspace_observers.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Publication = @import("workspace_publication.zig").Operations(Types, Self);
        fn workspaceObservationCancellation(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            reason: state.Reason,
            issued: Refusals.Command,
        ) !?Admission {
            try task_types.validReason(reason);
            const observation_waiting = waiting: {
                observerAdvanceAllowed(self, a, initial) catch |err| switch (err) {
                    error.ObservationBlocked => break :waiting true,
                    else => return err,
                };
                break :waiting false;
            };
            if (!observation_waiting) return null;
            var value = initial;
            if (value.cancellation == null) value.cancellation = reason;
            value.floor = try Refusals.floorGuard(self, a, value.floor, value.guard);
            value.guard = null;
            value.schedule = .queued;
            value.blocker = .observation_blocked;
            value.control_revision = try std.math.add(u64, value.control_revision, 1);
            value.event_watermark = try std.math.add(u64, parent.event_high, 1);
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            try store(self).begin();
            defer store(self).rollback();
            try writeWorkspaceWork(self, &value, .replace);
            const admitted = try workspaceCommit(
                self,
                a,
                parent,
                issued.operation_id,
                issued.request,
                value.id,
                .work,
                try snapshotRecord(self, workspace.Work, a, "workspace_work", value.id, value.task),
                issued.command,
            );
            if (self.namespace.services.find(.{ .task = value.task, .work = value.id })) |active|
                active.cancel_requested = true;
            return admitted;
        }
        fn workspaceCancelPending(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            pending: occurrence.Occurrence,
            operation_id: []const u8,
            request: state.Digest,
            publication_command: workspace.PublicationCommand,
        ) !?Admission {
            var value = initial;
            if (pending.state == .dispatching or pending.state == .unknown or
                pending.state == .captured)
            {
                if (pending.state == .captured and value.blocker == .publication_refused)
                    value.blocker = null;
                value.schedule = switch (pending.state) {
                    .captured => .queued,
                    .dispatching => .active,
                    else => .parked,
                };
                if (pending.state == .unknown and !value.cancellation_applied) {
                    if (Execution.unknownCancellationEvent(
                        self,
                        a,
                        value,
                        pending.id,
                        pending.state.unknown.id,
                        null,
                    )) |_| {
                        value.schedule = .queued;
                        value.blocker = null;
                    } else |err| switch (err) {
                        error.StaleOccurrence => {},
                        else => return err,
                    }
                }
                value.event_watermark = try std.math.add(u64, parent.event_high, 1);
                try self.runnable.ensureUnusedCapacity(self.allocator, 2);
                try store(self).begin();
                defer store(self).rollback();
                try writeWorkspaceWork(self, &value, .replace);
                const admitted = try workspaceCommit(
                    self,
                    a,
                    parent,
                    operation_id,
                    request,
                    value.id,
                    .work,
                    try snapshotRecord(
                        self,
                        workspace.Work,
                        a,
                        "workspace_work",
                        value.id,
                        value.task,
                    ),
                    publication_command,
                );
                const subject: workspace.Subject = .{ .task = value.task, .work = value.id };
                if (self.namespace.services.find(subject)) |active| active.cancel_requested = true;
                return admitted;
            }
            return null;
        }
        fn workspaceCancelControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            reason: state.Reason,
            operation_id: []const u8,
            request: state.Digest,
            publication_command: workspace.PublicationCommand,
        ) !Admission {
            var value = initial;
            value.floor = try Refusals.floorGuard(self, a, value.floor, value.guard);
            value.guard = null;
            try task_types.validReason(reason);
            if (value.cancellation == null) value.cancellation = reason;
            value.control_revision = try std.math.add(u64, value.control_revision, 1);
            if (value.current_occurrence) |id| {
                var pending =
                    try record(self, occurrence.Occurrence, a, "occurrence", id, value.task);
                defer pending.deinit();
                if (try workspaceCancelPending(
                    self,
                    a,
                    parent,
                    value,
                    pending.value,
                    operation_id,
                    request,
                    publication_command,
                )) |admitted| return admitted;
                if (pending.value.state == .settled_reply) {
                    const reply = try store(self).acquiredObject(
                        a,
                        pending.value.state.settled_reply.reply,
                        null,
                    );
                    defer a.free(reply);
                    return try workspaceAdvance(
                        self,
                        a,
                        parent,
                        value,
                        .{ .reply = reply },
                        operation_id,
                        request,
                        publication_command,
                    ) orelse error.InvalidState;
                }
            }
            return try workspaceAdvance(
                self,
                a,
                parent,
                value,
                .{ .cancel = .{ .text = value.cancellation.?.bytes } },
                operation_id,
                request,
                publication_command,
            ) orelse error.InvalidState;
        }
        fn workspaceAdvanceControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: workspace.Work,
            operation_id: []const u8,
            request: state.Digest,
            publication_command: workspace.PublicationCommand,
        ) !Admission {
            if (try queueControllerTrial(
                self,
                a,
                parent,
                value,
                operation_id,
                request,
                publication_command,
            )) |admitted| return admitted;
            if (value.current_occurrence) |id| {
                var pending =
                    try record(self, occurrence.Occurrence, a, "occurrence", id, value.task);
                defer pending.deinit();
                if (pending.value.state != .settled_reply) return error.WaitingInput;
                const reply = try store(self).acquiredObject(
                    a,
                    pending.value.state.settled_reply.reply,
                    null,
                );
                defer a.free(reply);
                return try workspaceAdvance(
                    self,
                    a,
                    parent,
                    value,
                    .{ .reply = reply },
                    operation_id,
                    request,
                    publication_command,
                ) orelse error.InvalidState;
            }
            return try workspaceAdvance(
                self,
                a,
                parent,
                value,
                workspaceContinuation(value),
                operation_id,
                request,
                publication_command,
            ) orelse error.InvalidState;
        }
        fn workspaceDelegateControl(
            self: *Self,
            a: std.mem.Allocator,
            value: *workspace.Work,
            policy: workspace.RunPolicy,
        ) !?occurrence.Occurrence {
            var rearmed: ?occurrence.Occurrence = null;
            var before =
                workspace.ControlObservation.from(.{
                    .work = value.*,
                    .occurrence = null,
                });
            if (value.current_occurrence) |id| {
                var pending =
                    try record(self, occurrence.Occurrence, a, "occurrence", id, value.task);
                defer pending.deinit();
                before.delivery = std.meta.activeTag(pending.value.state);
                const delegated =
                    delegatedControl(before, value.outer_operation != null, value.guard, policy);
                if (delegated.delivery != before.delivery) {
                    rearmed = try occurrence.rearm(pending.value, .{
                        .id = id,
                        .task = value.task,
                        .work = value.id,
                        .request = pending.value.request,
                    });
                }
            }
            const delegated =
                delegatedControl(before, value.outer_operation != null, value.guard, policy);
            value.policy = delegated.policy;
            value.schedule = delegated.schedule;
            return rearmed;
        }
        fn workspaceScheduleControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            command: workspace.Command,
            operation_id: []const u8,
            request: state.Digest,
            publication_command: workspace.PublicationCommand,
        ) !Admission {
            var value = initial;
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            value.control_revision = try std.math.add(u64, value.control_revision, 1);
            value.event_watermark = try std.math.add(u64, parent.event_high, 1);
            var rearmed: ?occurrence.Occurrence = null;
            switch (command) {
                .park => value.schedule = .parked,
                .delegate => |policy| {
                    rearmed = try workspaceDelegateControl(self, a, &value, policy);
                },
                .advance, .cancel, .cancel_unknown => unreachable,
            }
            try store(self).begin();
            defer store(self).rollback();
            if (rearmed) |pending| try store(self).putRecord(
                occurrence.Occurrence,
                "occurrence",
                pending.id,
                value.task,
                pending,
            );
            try writeWorkspaceWork(self, &value, .replace);
            const admitted = try workspaceCommit(
                self,
                a,
                parent,
                operation_id,
                request,
                value.id,
                .work,
                try snapshotRecord(self, workspace.Work, a, "workspace_work", value.id, value.task),
                publication_command,
            );
            return admitted;
        }
        fn cancelFirst(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: *workspace.Work,
            reason: state.Reason,
            issued: Refusals.Command,
        ) !?Admission {
            const cancelled =
                try workspaceObservationCancellation(self, a, parent, value.*, reason, issued);
            if (cancelled) |admitted| return admitted;
            if (try Refusals.cancelVerdict(self, a, parent, value) == .abandons)
                return try Refusals.abandonWork(self, a, parent, value.*, reason, issued);
            if (value.outer_operation == null) return null;
            try task_types.validReason(reason);
            if (value.cancellation == null) value.cancellation = reason;
            value.control_revision = try std.math.add(u64, value.control_revision, 1);
            return null;
        }
        fn workspaceControlAdmitted(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            command: workspace.Command,
            verdict: @import("turn_verdict.zig").Verdict,
            operation_id: []const u8,
            request: state.Digest,
            publication_command: workspace.PublicationCommand,
        ) !Admission {
            var value = initial;
            const issued: Refusals.Command = .{
                .operation_id = operation_id,
                .request = request,
                .command = publication_command,
            };
            if (command == .cancel)
                if (try cancelFirst(self, a, parent, &value, command.cancel, issued)) |admitted|
                    return admitted;
            if (command == .advance and verdict == .abandons) {
                try observerAdvanceAllowed(self, a, value);
                return Refusals.abandonWork(self, a, parent, value, value.cancellation.?, issued);
            }
            if (value.outer_operation != null and (command == .advance or command == .cancel))
                return try workspacePumpWork(
                    self,
                    a,
                    parent,
                    value,
                    evaluator.turn_slice,
                    operation_id,
                    request,
                    publication_command,
                ) orelse error.InvalidState;
            if (command == .cancel) return workspaceCancelControl(
                self,
                a,
                parent,
                value,
                command.cancel,
                operation_id,
                request,
                publication_command,
            );
            if (command == .advance) return workspaceAdvanceControl(
                self,
                a,
                parent,
                value,
                operation_id,
                request,
                publication_command,
            );
            return workspaceScheduleControl(
                self,
                a,
                parent,
                value,
                command,
                operation_id,
                request,
                publication_command,
            );
        }
        fn cancelUnknownChild(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            verdict: @import("turn_verdict.zig").Verdict,
            operation_id: []const u8,
            request: state.Digest,
            command: workspace.PublicationCommand,
        ) !Admission {
            const disposition = command.control.command.cancel_unknown;
            if (!contracts.eql(initial.current_occurrence, disposition.occurrence) or
                initial.outer_operation != null) return error.StaleOccurrence;
            const reason = disposition.reason;
            if (reason.bytes.len > 256 or !std.unicode.utf8ValidateSlice(reason.bytes))
                return error.InvalidParams;
            if (verdict == .abandons) {
                var pending = try record(
                    self,
                    occurrence.Occurrence,
                    a,
                    "occurrence",
                    disposition.occurrence,
                    initial.task,
                );
                defer pending.deinit();
                if (pending.value.state != .unknown or
                    !contracts.eql(pending.value.state.unknown.id, disposition.attempt))
                    return error.StaleOccurrence;
                try observerAdvanceAllowed(self, a, initial);
                return Refusals.abandonWork(self, a, parent, initial, reason, .{
                    .operation_id = operation_id,
                    .request = request,
                    .command = command,
                });
            }
            var child = initial;
            child.floor = try Refusals.floorGuard(self, a, child.floor, child.guard);
            child.guard = null;
            if (child.cancellation == null) child.cancellation = reason;
            child.control_revision = try std.math.add(u64, child.control_revision, 1);
            return try workspaceAdvance(
                self,
                a,
                parent,
                child,
                .{ .cancel = .{ .text = child.cancellation.?.bytes } },
                operation_id,
                request,
                command,
            ) orelse error.InvalidState;
        }
        fn admitControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            value: *workspace.Work,
            command: workspace.Command,
        ) !@import("turn_verdict.zig").Verdict {
            if (command == .park) return .runs;
            const cancel = command == .cancel or command == .cancel_unknown;
            const verdict = try Refusals.admit(self, a, parent, .{ .work = value }, .{
                .cancel_command = cancel,
                .cancel_unknown = command == .cancel_unknown,
            });
            if (command == .advance or (cancel and verdict != .abandons))
                try Refusals.requireWorkReady(self, value);
            return verdict;
        }
        pub fn workspaceControl(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            work_id: state.Digest,
            expected_execution: u64,
            expected_control: u64,
            command: workspace.Command,
        ) !Admission {
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try compatible(self, parent.value);
            const Request = workspace.ControlRequest;
            const request = try operation(Request, a, .{
                .task = task_id,
                .work = work_id,
                .execution = expected_execution,
                .control = expected_control,
                .command = command,
            });
            const publication_command: workspace.PublicationCommand = .{ .control = .{
                .execution = expected_execution,
                .control = expected_control,
                .command = command,
            } };
            if (try replay(self, a, operation_id, request)) |prior| return prior;
            try requireCustody(self, a, task_id, work_id);
            var saved = try self.workspaceWork(a, task_id, work_id);
            defer saved.deinit();
            var value = saved.value;
            if (value.execution_revision != expected_execution or
                value.control_revision != expected_control) return error.StaleRevision;
            if (value.terminal()) {
                if (command == .cancel_unknown) return error.TerminalTask;
                return error.InvalidState;
            }
            const verdict = try admitControl(self, a, &parent.value, &value, command);
            if (command == .cancel_unknown) return cancelUnknownChild(
                self,
                a,
                parent.value,
                value,
                verdict,
                operation_id,
                request,
                publication_command,
            );
            if (command != .park and command != .cancel and
                workspaceParentStopped(self, parent.value)) return error.InvalidState;
            const admitted = try workspaceControlAdmitted(
                self,
                a,
                parent.value,
                value,
                command,
                verdict,
                operation_id,
                request,
                publication_command,
            );
            if (command == .cancel)
                self.preparations.cancelWait(.{ .task = task_id, .work = work_id });
            return admitted;
        }
        pub fn parkWorkspaceOnClose(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !void {
            try requireCustody(self, a, task_id, work_id);
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            var saved = try self.workspaceWork(a, task_id, work_id);
            defer saved.deinit();
            if (saved.value.schedule == .parked) return;
            saved.value.schedule = .parked;
            saved.value.control_revision = try std.math.add(u64, saved.value.control_revision, 1);
            saved.value.event_watermark = try std.math.add(u64, parent.value.event_high, 1);
            try store(self).begin();
            defer store(self).rollback();
            try writeWorkspaceWork(self, &saved.value, .replace);
            _ = try workspaceCommit(
                self,
                a,
                parent.value,
                null,
                @splat(0),
                work_id,
                .work,
                try snapshotRecord(self, workspace.Work, a, "workspace_work", work_id, task_id),
                null,
            );
        }
    };
}
