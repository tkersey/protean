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
        const replay = Records.replay;
        const requireCustody = Lifecycle.requireCustody;
        const snapshotRecord = Records.snapshotRecord;
        const store = Lifecycle.store;
        const workspaceAdvance = Execution.workspaceAdvance;
        const workspaceCommit = Publication.workspaceCommit;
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
            abandons: bool,
        ) !?Admission {
            var value = initial;
            if (value.cancellation == null) value.cancellation = reason;
            value.floor = try Refusals.floorGuard(self, a, value.floor, value.guard);
            value.guard = null;
            if (abandons and value.cut.?.class == null)
                @import("turn_verdict.zig").endOuter(&value, value.floor);
            value.schedule = .queued;
            value.blocker = .observation_blocked;
            value.control_revision = try std.math.add(u64, value.control_revision, 1);
            value.event_watermark = try std.math.add(u64, parent.event_high, 1);
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            try store(self).begin();
            defer store(self).rollback();
            if (initial.cancellation == null or abandons)
                try Execution.clearWorkPendingDrop(self, value.task, value.id);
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
            continuation: ?Execution.Continuation,
            clear_drop: bool,
            operation_id: []const u8,
            request: state.Digest,
            publication_command: workspace.PublicationCommand,
        ) !?Admission {
            var value = initial;
            if (pending.state == .dispatching or pending.state == .unknown or
                pending.state == .captured or continuation != null)
            {
                if (pending.state == .captured and value.blocker == .publication_refused)
                    value.blocker = null;
                value.schedule = if (continuation) |next|
                    next.schedule
                else switch (pending.state) {
                    .captured => .queued,
                    .dispatching => .active,
                    else => .parked,
                };
                if (pending.state == .unknown and publication_command.control.command == .cancel and
                    try Execution.cancelDelivery(self, a, value, pending, null))
                {
                    value.schedule = .queued;
                    value.blocker = null;
                }
                value.event_watermark = try std.math.add(u64, parent.event_high, 1);
                try self.runnable.ensureUnusedCapacity(self.allocator, 2);
                try store(self).begin();
                defer store(self).rollback();
                if (clear_drop) try Execution.clearWorkPendingDrop(self, value.task, value.id);
                if (continuation) |next| {
                    if (next.rearm) _ = try store(self).change(pending.binding(value.task), .rearm);
                    if (next.schedule == .queued) value.blocker = null;
                }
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
            const clear_drop = initial.cancellation == null;
            value.floor = try Refusals.floorGuard(self, a, value.floor, value.guard);
            value.guard = null;
            try task_types.validReason(reason);
            if (value.cancellation == null) value.cancellation = reason;
            value.control_revision = try std.math.add(u64, value.control_revision, 1);
            if (value.current_occurrence) |id| {
                var pending = try Records.read(self, a, .occurrence, id, value.task);
                defer pending.deinit();
                if (try workspaceCancelPending(
                    self,
                    a,
                    parent,
                    value,
                    pending.value,
                    try Execution.continueCleanup(self, initial, pending.value),
                    clear_drop,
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
                    return try Execution.workspaceAdvanceCancel(
                        self,
                        a,
                        parent,
                        value,
                        .{ .reply = reply },
                        clear_drop,
                        operation_id,
                        request,
                        publication_command,
                    ) orelse error.InvalidState;
                }
            }
            return try Execution.workspaceAdvanceCancel(
                self,
                a,
                parent,
                value,
                .{ .cancel = .{ .text = value.cancellation.?.bytes } },
                clear_drop,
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
            var reply: ?[]u8 = null;
            defer if (reply) |bytes| a.free(bytes);
            return try workspaceAdvance(
                self,
                a,
                parent,
                value,
                try Execution.nextWorkControl(self, a, value, &reply),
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
        ) !void {
            var observed: workspace.WorkObservation = .{ .work = value.*, .occurrence = null };
            if (value.current_occurrence) |id| {
                var pending = try Records.read(self, a, .occurrence, id, value.task);
                defer pending.deinit();
                observed.occurrence = pending.value;
            }
            const before = workspace.ControlObservation.from(observed);
            const delegated =
                delegatedControl(before, value.outer_operation != null, value.guard, policy);
            if (delegated.delivery != before.delivery) _ = try store(self).change(.{
                .id = value.current_occurrence.?,
                .task = value.task,
                .work = value.id,
                .request = observed.occurrence.?.request,
            }, .rearm);
            value.policy = delegated.policy;
            value.schedule = delegated.schedule;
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
            try store(self).begin();
            defer store(self).rollback();
            switch (command) {
                .park => value.schedule = .parked,
                .delegate => |policy| try workspaceDelegateControl(self, a, &value, policy),
                .advance, .cancel, .cancel_unknown => unreachable,
            }
            try writeWorkspaceWork(self, &value, .replace);
            return workspaceCommit(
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
        }
        fn cancelFirst(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: *workspace.Work,
            reason: state.Reason,
            issued: Refusals.Command,
            abandons: bool,
        ) !?Admission {
            try task_types.validReason(reason);
            observerAdvanceAllowed(self, a, value.*) catch |err| switch (err) {
                error.ObservationBlocked => return workspaceObservationCancellation(
                    self,
                    a,
                    parent,
                    value.*,
                    reason,
                    issued,
                    abandons,
                ),
                else => return err,
            };
            if (abandons)
                return try Refusals.abandonWork(self, a, parent, value.*, reason, issued);
            if (value.outer_operation == null) return null;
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
            if (command == .cancel) {
                const ends = verdict == .abandons;
                if (try cancelFirst(self, a, parent, &value, command.cancel, issued, ends)) |done|
                    return done;
            }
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
            if (!contracts.eql(initial.current_occurrence, disposition.occurrence))
                return error.StaleOccurrence;
            const reason = disposition.reason;
            if (reason.bytes.len > 256 or !std.unicode.utf8ValidateSlice(reason.bytes))
                return error.InvalidParams;
            {
                var pending =
                    try Records.read(self, a, .occurrence, disposition.occurrence, initial.task);
                defer pending.deinit();
                const prior: workspace.WorkObservation = .{
                    .work = initial,
                    .occurrence = pending.value,
                };
                if (!try Execution.authorizesUnknown(self, a, prior, command, null))
                    return error.StaleOccurrence;
            }
            if (try Execution.pendingCleanup(self, a, initial))
                return workspaceCancelControl(
                    self,
                    a,
                    parent,
                    initial,
                    reason,
                    operation_id,
                    request,
                    command,
                );
            if (verdict == .abandons) {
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
            return try Execution.workspaceAdvanceCancel(
                self,
                a,
                parent,
                child,
                .{ .cancel = .{ .text = child.cancellation.?.bytes } },
                initial.cancellation == null,
                operation_id,
                request,
                command,
            ) orelse error.InvalidState;
        }
        fn validateControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            command: workspace.Command,
            publication_command: workspace.PublicationCommand,
        ) !void {
            if (command != .park and !command.isCancellation() and
                workspaceParentStopped(self, parent)) return error.InvalidState;
            switch (command) {
                .cancel => |reason| try task_types.validReason(reason),
                .cancel_unknown => |disposition| {
                    if (!contracts.eql(initial.current_occurrence, disposition.occurrence))
                        return error.StaleOccurrence;
                    const reason = disposition.reason;
                    if (reason.bytes.len > 256 or !std.unicode.utf8ValidateSlice(reason.bytes))
                        return error.InvalidParams;
                    var pending = try Records.read(
                        self,
                        a,
                        .occurrence,
                        disposition.occurrence,
                        initial.task,
                    );
                    defer pending.deinit();
                    const prior: workspace.WorkObservation = .{
                        .work = initial,
                        .occurrence = pending.value,
                    };
                    if (!try Execution.authorizesUnknown(
                        self,
                        a,
                        prior,
                        publication_command,
                        null,
                    )) return error.StaleOccurrence;
                },
                else => {},
            }
        }
        fn admitControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            value: *workspace.Work,
            command: workspace.Command,
            publication_command: workspace.PublicationCommand,
        ) !@import("turn_verdict.zig").Verdict {
            if (command == .park) return .runs;
            const cancel = command.isCancellation();
            const input: @import("turn_verdict.zig").Input = .{
                .cancel_command = cancel,
                .cancel_unknown = command == .cancel_unknown,
            };
            try Refusals.checkAdmissible(self, a, parent.*, .{ .work = value }, input);
            try validateControl(self, a, parent.*, value.*, command, publication_command);
            const verdict = try Refusals.admit(self, a, parent, .{ .work = value }, input);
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
            const verdict =
                try admitControl(self, a, &parent.value, &value, command, publication_command);
            const admitted = if (command == .cancel_unknown) try cancelUnknownChild(
                self,
                a,
                parent.value,
                value,
                verdict,
                operation_id,
                request,
                publication_command,
            ) else try workspaceControlAdmitted(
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
            if (command.isCancellation()) self.namespace.services.cancelWorkWait(task_id, work_id);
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
