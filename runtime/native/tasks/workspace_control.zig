const std = @import("std");
const contracts = @import("protean_contracts");
const evaluator = @import("protean_evaluator");
const state = @import("../state.zig");
const workspace = @import("../workspace_state.zig");
const task_types = @import("types.zig");
const Admission = task_types.Admission;
const Work = task_types.Work;
const operation = task_types.operation;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);
        const compatible = Controller.compatible;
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
        fn workspaceCancelControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            issued: Refusals.Command,
        ) !Admission {
            const prior = try Publication.observe(self, a, initial);
            if (try Publication.commitControl(self, a, parent, prior, issued, .free)) |done|
                return done;
            const publication_command = issued.command.?;
            const reason = publication_command.control.command.cancellationReason().?;
            var value = initial;
            value.floor = try Refusals.floorGuard(self, a, value.floor, value.guard);
            value.guard = null;
            value.cancellation = value.cancellation orelse reason;
            value.control_revision = try std.math.add(u64, value.control_revision, 1);
            const input =
                try Execution.guestInput(self, a, initial, prior.occurrence, publication_command);
            defer if (input == .reply) a.free(input.reply);
            return try Execution.workspaceAdvanceCancel(
                self,
                a,
                parent,
                value,
                input,
                initial.cancellation == null,
                issued.operation_id,
                issued.request,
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
            const input = try Execution.nextWorkControl(self, a, value);
            defer if (input == .reply) a.free(input.reply);
            return try workspaceAdvance(
                self,
                a,
                parent,
                value,
                input,
                operation_id,
                request,
                publication_command,
            ) orelse error.InvalidState;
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
                error.ObservationBlocked => return Publication.commitControl(
                    self,
                    a,
                    parent,
                    .{ .work = value.*, .occurrence = null },
                    issued,
                    if (abandons) .supersedes else .blocked,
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
            verdict: @import("turn_verdict.zig").Verdict,
            operation_id: []const u8,
            request: state.Digest,
            publication_command: workspace.PublicationCommand,
        ) !Admission {
            var value = initial;
            const command = publication_command.control.command;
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
            if (command == .cancel) return workspaceCancelControl(self, a, parent, value, issued);
            if (command == .advance) return workspaceAdvanceControl(
                self,
                a,
                parent,
                value,
                operation_id,
                request,
                publication_command,
            );
            const prior: workspace.WorkObservation = if (command == .park)
                .{ .work = value, .occurrence = null }
            else
                try Publication.observe(self, a, value);
            return try Publication.commitControl(self, a, parent, prior, issued, .free) orelse
                error.InvalidState;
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
                return workspaceCancelControl(self, a, parent, initial, .{
                    .operation_id = operation_id,
                    .request = request,
                    .command = command,
                });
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
                try Execution.guestInput(self, a, initial, null, command),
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
