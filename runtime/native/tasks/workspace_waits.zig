const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const json = @import("../json.zig");
const workspace = @import("../workspace_state.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const task_types = @import("types.zig");
const Ownership = task_types.Ownership;
const Step = task_types.Step;
const Work = task_types.Work;

const Publish = opaque {};

pub fn publishes(comptime T: type) bool {
    return T == Publish;
}

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const compatible = Controller.compatible;
        const controllerResidualIds = Recovery.controllerResidualIds;
        const effectSchedule = Root.effectSchedule;
        const hasLocalCustody = Lifecycle.hasLocalCustody;
        const persistOccurrence = Root.persistOccurrence;
        const residualProgressEvent = Residuals.residualProgressEvent;
        const store = Lifecycle.store;
        const subjectPublicationEvent = Records.subjectPublicationEvent;
        const validateControllerReadCut = Replay.validateControllerReadCut;
        const Residuals = @import("controller_residuals.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Replay = @import("workspace_replay.zig").Operations(Types, Self);
        // Format 40 could park this request. Preserve its authorization cut so an
        // explicit advance can settle the same occurrence with an operation refusal.
        pub fn requireWaitSource(
            selection: @FieldType(wc.Work, "wait"),
            residual: bool,
        ) error{Denied}!void {
            if (residual and selection.works.items.len == 0) return error.Denied;
        }
        pub fn workspaceWaitReady(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            selection: @FieldType(wc.Work, "wait"),
            residual: bool,
        ) !bool {
            const selected = try selectedWorkReady(self, a, parent.id, selection);
            if (residual) return selected;
            return selected or parent.messages.items.len != 0 or parent.cancellation != null;
        }
        fn selectedWorkReady(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            selection: @FieldType(wc.Work, "wait"),
        ) !bool {
            var ready = false;
            for (selection.works.items) |ref| {
                const id = try wp.identity(ref, .work);
                var work = try Programs.retainedWorkspaceWork(self, a, task_id, id);
                defer work.deinit();
                ready = ready or
                    work.value.event_watermark > selection.after or
                    work.value.terminal();
            }
            return ready;
        }
        pub const Wakeup = struct {
            queue: *task_types.RunnableQueue,
            subject: workspace.Subject,
            occurrence_id: state.Digest,
            suspended: bool = false,
        };
        fn ownsWait(self: *Self, parent: state.Task, ownership: Ownership) bool {
            compatible(self, parent) catch return false;
            if (ownership == .acquire) return true;
            for (self.owned.items) |id| if (contracts.eql(id, parent.id)) return true;
            return false;
        }
        fn prepareWakeups(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            subject: workspace.Subject,
            id: state.Digest,
            owned: bool,
            wake: *std.ArrayList(Wakeup),
        ) !bool {
            const start = wake.items.len;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                const queue = &pool.runnable;
                if (queue == self.runnable) {
                    if (!owned) continue;
                } else if (!queue.awaits(subject, id)) continue;
                if (start == wake.items.len and
                    !try workspaceWaitReadyAt(self, a, parent, id)) return false;
                try wake.append(a, .{ .queue = queue, .subject = subject, .occurrence_id = id });
            }
            return start != wake.items.len;
        }
        pub fn workspaceWaitWakeups(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            ownership: Ownership,
            wake: *std.ArrayList(Wakeup),
        ) !void {
            if (!try hasLocalCustody(self, a, parent.id, null)) return;
            const owned = ownsWait(self, parent.*, ownership);
            if (!owned and ownership != .restore and
                self.namespace.services.first == self.residents and
                self.residents.next == null) return;
            if (!parent.terminal() and parent.blocker == null) {
                if (parent.current_occurrence) |id| _ = try prepareWakeups(
                    self,
                    a,
                    parent.*,
                    .{ .task = parent.id },
                    id,
                    owned,
                    wake,
                );
            }
            const ids = try controllerResidualIds(self, a, parent.id);
            defer a.free(ids);
            for (ids) |id| {
                var residual = try Records.read(self, a, .controller_residual, id, parent.id);
                defer residual.deinit();
                if (residual.value.schedule != .parked or
                    residual.value.blocker != .waiting_workspace or
                    !residual.value.cancellation_applied)
                    continue;
                const current = residual.value.current_occurrence orelse continue;
                const subject: workspace.Subject = .{ .task = parent.id, .residual = id };
                if (!try prepareWakeups(self, a, parent.*, subject, current, owned, wake)) {
                    if (ownership != .restore) continue;
                    const ready = !owned and
                        try workspaceWaitReadyAt(self, a, parent.*, current);
                    if (ready or !self.runnable.awaits(subject, current)) try wake.append(a, .{
                        .queue = self.runnable,
                        .subject = subject,
                        .occurrence_id = current,
                        .suspended = !ready,
                    });
                    if (!ready) continue;
                }
                residual.value.schedule = .queued;
                residual.value.blocker = null;
                try Controller.putResidual(self, residual.value);
                try residualProgressEvent(self, a, parent, residual.value);
            }
        }
        pub fn workspaceWaitReadyAt(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
        ) !bool {
            const bytes = (try store(self).recordBytes(
                a,
                "workspace_wait",
                id,
                parent.id,
            )) orelse return false;
            defer a.free(bytes);
            var waiting = try contracts.decodeOwned(workspace.Wait, a, bytes);
            defer waiting.deinit();
            var pending = try Records.read(self, a, .occurrence, id, parent.id);
            defer pending.deinit();
            if (pending.value.state != .ready) return false;
            return workspaceWaitReady(
                self,
                a,
                parent,
                waiting.value.selection,
                pending.value.residual != null,
            );
        }
        pub fn settleWorkspaceReply(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: occurrence.Occurrence,
            observation: wc.Reply,
            evidence: workspace.ReplyEvidence,
        ) !Step {
            const reply = try observation.encodeOwned(a);
            defer a.free(reply);
            const bound = try data.invocation.encodeOwned(data.invocation.Result, a, .{
                .request_identity = pending.request,
                .value = reply,
            });
            defer a.free(bound);
            // Workspace mutation may have advanced only the parent's control
            // journal. Its root occurrence and checkpoint remain unchanged.
            var fresh = try self.task(a, initial.id);
            defer fresh.deinit();
            var parent = fresh.value;
            if (!std.meta.eql(parent.current_occurrence, initial.current_occurrence))
                return error.StaleOccurrence;
            const attempt = switch (pending.state) {
                .dispatching => |dispatching| dispatching.id,
                else => return error.UnsettledOccurrence,
            };
            parent.revision = try std.math.add(u64, parent.revision, 1);
            const db = store(self);
            try db.begin();
            defer db.rollback();
            const saved = try db.putObject(bound);
            try db.createRecord(
                workspace.ReplyObservation,
                "workspace_reply",
                pending.id,
                initial.id,
                .{
                    .id = pending.id,
                    .task = initial.id,
                    .attempt = attempt,
                    .request = pending.request_object,
                    .evidence = evidence,
                },
            );
            const acquired = try db.settle(Publish, pending.binding(initial.id), .immediate, .{
                .attempt = attempt,
                .reply = saved.digest,
                .cut = pending.workspace_cut,
            });
            try publishWorkspaceRead(self, a, &parent, fresh.value, acquired, evidence);
            try effectSchedule(self, a, &parent, acquired, .queued, null);
            try persistOccurrence(
                self,
                a,
                parent,
                fresh.value.revision,
                .{ .durable = "workspace.reply" },
                acquired,
                true,
            );
            return .progressed;
        }
        fn publishWorkspaceRead(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            fresh: state.Task,
            pending: occurrence.Occurrence,
            evidence: workspace.ReplyEvidence,
        ) !void {
            const rejection = evidence.authorizationRejected() and pending.workspace_cut != null;
            if (rejection or (evidence == .read and evidence.read.watermark() != null)) {
                var event_data = json.object();
                try json.put(
                    a,
                    &event_data,
                    "occurrence_id",
                    json.string(try a.dupe(u8, &std.fmt.bytesToHex(pending.id, .lower))),
                );
                var cut: ?state.ControllerReadCut = null;
                if (rejection) {
                    if (pending.workspace_cut.? != fresh.event_high) return error.StaleOccurrence;
                } else {
                    if (evidence.read == .controller or evidence.read == .consumer)
                        cut = .from(fresh);
                    try validateControllerReadCut(evidence.read, cut);
                }
                try subjectPublicationEvent(
                    self,
                    parent,
                    .workspace_read,
                    try json.canonical(a, event_data),
                    &.{},
                    &.{},
                    null,
                    cut,
                    null,
                );
            }
        }
    };
}
