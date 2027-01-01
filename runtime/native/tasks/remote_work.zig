const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("../state.zig");
const workspace = @import("../workspace_state.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const task_types = @import("types.zig");
const RemoteWorkState = task_types.RemoteWorkState;
const operation = task_types.operation;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const activeObserver = Observers.activeObserver;
        const placementControlExpanded = PlacementControl.placementControlExpanded;
        const placementQueue = Transport.placementQueue;
        const record = Records.record;
        const retainedWorkspaceWork = Programs.retainedWorkspaceWork;
        const retainsController = Recovery.retainsController;
        const store = Lifecycle.store;
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const PlacementControl = @import("placement_control.zig").Operations(Types, Self);
        const Transport = @import("placement_transport.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Observers = @import("workspace_observers.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        pub fn remoteDisposed(value: @import("../placement.zig").WorkState) bool {
            return !value.observer_active and (value.outcome == .completed or
                value.outcome == .failed or value.outcome == .cancelled) and value.cleanup_complete;
        }
        pub fn stopRemoteObserverOne(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !bool {
            var child = try retainedWorkspaceWork(self, a, task_id, work_id);
            defer child.deinit();
            if (!activeObserver(self, child.value)) return false;
            var remote = try remoteWorkState(self, a, task_id, work_id);
            defer remote.deinit();
            if (remote.latest) |saved| if (!saved.value.report.?.value.work_state.?.observer_active)
                return false;
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            return settleRemoteWork(self, a, parent.value, work_id);
        }
        pub fn remoteWorkState(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !RemoteWorkState {
            return scanRemoteWork(self, a, task_id, work_id, null);
        }
        fn scanRemoteWork(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
            cleanup: ?RemoteWorkState.Grant,
        ) !RemoteWorkState {
            var result = RemoteWorkState.init(a, cleanup);
            errdefer result.deinit();
            var custody =
                try @import("../placement_journal.zig").custody(store(self), a, .{
                    .task = task_id,
                    .work = work_id,
                }) orelse return result;
            defer custody.deinit();
            if (custody.value.phase != .away) return result;
            var controller_custody = try @import("../placement_journal.zig").custody(
                store(self),
                a,
                .{ .task = task_id },
            ) orelse return result;
            defer controller_custody.deinit();
            result.executor_epoch = custody.value.epoch;
            result.original_controller = controller_custody.value.epoch == 0;
            var query = try store(self).database.prepare(
                "SELECT id FROM records WHERE task=? AND kind='placement_control' ORDER BY id",
                &.{.{ .blob = &task_id }},
            );
            defer query.deinit();
            while (try query.step() == .row) {
                const bytes = try query.bytes(0);
                if (bytes.len != 32) return error.CorruptState;
                try observeRemoteControl(
                    self,
                    a,
                    task_id,
                    work_id,
                    bytes[0..32].*,
                    custody.value,
                    controller_custody.value,
                    &result,
                );
            }
            result.orderEvents();
            return result;
        }
        fn observeRemoteControl(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
            id: state.Digest,
            custody: @import("../placement.zig").Custody,
            controller_custody: @import("../placement.zig").Custody,
            result: *RemoteWorkState,
        ) !void {
            const p = @import("../placement.zig");
            var saved =
                try record(self, p.ControlRecord, a, "placement_control", id, task_id);
            errdefer saved.deinit();
            const control = saved.value.control.value;
            const local = std.meta.eql(control.controller, controller_custody.owner) and
                control.controller_epoch == controller_custody.epoch;
            if (!std.meta.eql(control.subject.work, work_id)) {
                if (result.cleanup != null) if (saved.value.report) |report| {
                    if (report.value.work_state != null and
                        std.meta.eql(report.value.executor, custody.owner) and
                        (local or try retainsController(self, a, control)))
                        try result.siblingPublication(a, saved.value);
                };
                saved.deinit();
                return;
            }
            if (saved.value.report) |report| {
                const same_executor = std.meta.eql(report.value.executor, custody.owner) and
                    report.value.custody_epoch == custody.epoch;
                const current = local and same_executor;
                if (!current and (result.cleanup == null or
                    (!local and !try retainsController(self, a, control))))
                {
                    saved.deinit();
                    return;
                }
                if (report.value.work_state) |observed| {
                    try p.matchReport(a, control, saved.value.route.items, report);
                    if (report.value.reply.disposition == .observed)
                        try result.observe(a, control, report.value, current, same_executor);
                    if (!current) {
                        saved.deinit();
                        return;
                    }
                    if (result.latest == null or
                        observed.observed_at >=
                            result.latest.?.value.report.?.value.work_state.?.observed_at)
                    {
                        if (result.latest) |*old| old.deinit();
                        result.latest = saved;
                        return;
                    }
                }
            } else if (local) {
                result.pending = true;
                if (saved.value.last_error == null) result.retry_pending = saved.value.id;
            }
            saved.deinit();
        }
        pub fn settleRemoteWork(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work_id: state.Digest,
        ) !bool {
            const cancellation_revision: ?u64 =
                if (parent.cancellation !=
                null) try parentCancellationRevision(self, a, parent.id) else null;
            var observed = try scanRemoteWork(
                self,
                a,
                parent.id,
                work_id,
                if (cancellation_revision) |r| .{ .cancellation = r } else .{
                    .completion = parent.execution_revision,
                },
            );
            defer observed.deinit();
            if (observed.pending) {
                if (observed.retry_pending) |id| {
                    try self.placement_pending.ensureUnusedCapacity(self.allocator, 1);
                    placementQueue(self, parent.id, id, .control);
                }
                return false;
            }
            var child = try retainedWorkspaceWork(self, a, parent.id, work_id);
            defer child.deinit();
            if (try Tasks.workspaceWorkSettled(self, a, child.value, true, false)) return false;
            const Observations = @import("workspace_observations.zig").Operations(Types, Self);
            if (observed.localPrefix(child.value)) |prior| {
                if (prior.beforeRequest() or prior.blocker == null or
                    try Observations.inheritedTrialBlocker(self, child.value))
                    observed.remember(prior);
            }
            const reference = try wp.reference(a, .work, work_id);
            var predecessor: state.Digest = @splat(0);
            const command = try remoteSettlementCommand(
                self,
                a,
                parent,
                child.value,
                reference,
                cancellation_revision,
                observed,
                &predecessor,
            ) orelse return false;
            const closing_trial = child.value.trial != null and
                (command == .pump or command == .park) and
                observed.latest.?.value.report.?.value.work_state.?.cancellation != null;
            return publishRemoteSettlement(
                self,
                a,
                parent,
                work_id,
                if (closing_trial) observed.cleanup.?.revision() else cancellation_revision,
                predecessor,
                command,
            );
        }
        fn remoteSettlementCommand(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            child: workspace.Work,
            reference: anytype,
            cancellation_revision: ?u64,
            observed: RemoteWorkState,
            predecessor: *state.Digest,
        ) !?wc.Work {
            const p = @import("../placement.zig");
            const inspect: wc.Work = .{ .inspect = .{ .work = reference } };
            const saved = observed.latest orelse return inspect;
            const report = saved.value.report.?;
            const current = report.value.work_state.?;
            if (remoteDisposed(current)) return null;
            predecessor.* = try p.digest(p.Report, a, report.value);
            const expected: wc.Expected = .{
                .work = reference,
                .execution_revision = current.execution_revision,
                .control_revision = current.control_revision,
            };
            if (rejectedCleanup(saved.value, observed.cleanup.?, expected)) {
                // An observer can release the request without a work revision.
                // Never repeat the rejected operation on the strength of that reply.
                if (try rejectedWait(a, report.value)) return inspect;
                return null;
            }
            if (current.observer_active) return .{ .stop_observing = expected };
            const parked = current.explicitly_parked and !observed.internalPause(current);
            if (cancellation_revision) |revision| {
                const acknowledged =
                    try remoteCancellationAcknowledged(self, a, parent.id, child.id, revision);
                if (acknowledged and parked) return null;
                if (current.cancellation == null or !acknowledged) return .{ .cancel = .{
                    .expected = expected,
                    .reason = parent.cancellation.?,
                } };
            } else if (parked) {
                if (current.parkSettled()) return null;
            } else if (current.cancellation == null) return .{ .park = expected };

            // A mutation receipt may predate the lifecycle it accompanies. Only
            // an inspection at the current revisions can authorize a trial pump.
            if (current.outcome == .requested and child.trial != null) {
                const seen = observed.inspection orelse return inspect;
                if (!seen.matches(current)) return inspect;
                switch (trialSettlement(&observed)) {
                    .inspect => return inspect,
                    .wait => return null,
                    .pause => return .{ .park = expected },
                    .pump => if (parked) return null,
                }
            }
            if (parked) return inspect;
            return .{ .pump = .{ .expected = expected, .base_quantum = 65536 } };
        }
        fn rejectedCleanup(
            saved: @import("../placement.zig").ControlRecord,
            grant: RemoteWorkState.Grant,
            expected: wc.Expected,
        ) bool {
            if (saved.report.?.value.reply.disposition != .rejected) return false;
            const control = saved.control.value;
            if (!grant.admits(control)) {
                if (grant != .completion or control.cleanup_request != null or
                    !control.closeOperation()) return false;
                switch (control.command) {
                    .inspect, .park, .stop_observing => {},
                    else => return false,
                }
            }
            const prior = switch (control.command) {
                .cancel => |v| v.expected,
                .pump => |v| v.expected,
                .park, .stop_observing => |v| v,
                .inspect => return true,
                else => return false,
            };
            return prior.execution_revision == expected.execution_revision and
                prior.control_revision == expected.control_revision;
        }

        fn rejectedWait(a: std.mem.Allocator, report: @import("../placement.zig").Report) !bool {
            const json = @import("../json.zig");
            const bytes = report.reply.observation_json.bytes;
            var parsed = try json.parseAsset(a, bytes, bytes.len);
            defer parsed.deinit();
            const name = json.get(parsed.value, "error") orelse return false;
            return std.mem.eql(u8, try json.text(name), "ObservationBlocked");
        }

        fn trialSettlement(facts: *const RemoteWorkState) enum { inspect, wait, pause, pump } {
            const seen = facts.inspection.?;
            // A worker can still settle a park without changing either work revision.
            const delivery = seen.delivery orelse return .wait;
            if (seen.waiting and (delivery == .ready or delivery == .not_sent or
                delivery == .settled_reply)) return .inspect;
            switch (delivery) {
                .captured => return if (seen.schedule == .queued and seen.runnable == true)
                    .inspect
                else
                    .wait,
                .dispatching => return .inspect,
                .settled_reply => return .pump,
                .not_sent => return if (seen.pending_cancel or seen.blocker == null)
                    .pump
                else
                    .wait,
                .ready => {},
                else => return .wait,
            }
            if (seen.schedule == .active) return .wait;
            const queued = seen.schedule == .queued;
            if (queued and seen.runnable == true) return .inspect;
            if (seen.outer) return .pump;
            if (facts.activated())
                return if (queued and seen.runnable == null) .inspect else .wait;
            if (seen.blocker != null and !seen.pending_cancel and !facts.inheritedDiagnostic())
                return .wait;
            // Legacy executors cannot condition the pump on delivery. Pause a
            // running queue first so a racing failure remains observable.
            return if (queued and seen.runnable == null) .pause else .pump;
        }
        fn publishRemoteSettlement(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work_id: state.Digest,
            cleanup_request: ?u64,
            predecessor: state.Digest,
            command: wc.Work,
        ) !bool {
            const p = @import("../placement.zig");
            const cancellation_revision =
                if (parent.cancellation != null) cleanup_request else null;
            const identity = if (cancellation_revision) |revision|
                try operation(struct {
                    work: state.Digest,
                    cancellation: state.Reason,
                    request_revision: u64,
                    predecessor: state.Digest,
                }, a, .{
                    .work = work_id,
                    .cancellation = parent.cancellation.?,
                    .request_revision = revision,
                    .predecessor = predecessor,
                })
            else
                try operation(struct {
                    work: state.Digest,
                    completion_revision: u64,
                    predecessor: state.Digest,
                }, a, .{
                    .work = work_id,
                    .completion_revision = parent.execution_revision,
                    .predecessor = predecessor,
                });
            const operation_name = try std.fmt.allocPrint(a, "{s}-{s}", .{
                if (cancellation_revision != null) "cleanup" else "close",
                std.fmt.bytesToHex(identity, .lower),
            });
            defer a.free(operation_name);
            try self.placement_pending.ensureUnusedCapacity(self.allocator, 1);
            const bytes = placementControlExpanded(
                self,
                a,
                operation_name,
                parent.id,
                command,
                null,
                true,
                .{ .cleanup = cleanup_request },
            ) catch |err| switch (err) {
                error.CustodyNotRemote, error.UnsupportedCapability, error.Denied => return false,
                else => return err,
            };
            defer a.free(bytes);
            var signed = try contracts.decodeOwned(p.Signed(p.Control), a, bytes);
            defer signed.deinit();
            const id = p.controlId(signed.value.value);
            var saved =
                try record(self, p.ControlRecord, a, "placement_control", id, parent.id);
            defer saved.deinit();
            if (saved.value.report != null) return false;
            placementQueue(self, parent.id, id, .control);
            return true;
        }
        fn parentCancellationRevision(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
        ) !u64 {
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? ORDER BY e.seq DESC",
                &.{.{ .blob = &task_id }},
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var event_value = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer event_value.deinit();
                if (event_value.value.kind == .cancellation_requested)
                    return event_value.value.revision;
            }
            return error.CorruptState;
        }
        fn remoteCancellationAcknowledged(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
            revision: u64,
        ) !bool {
            const p = @import("../placement.zig");
            var events = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.revision>? ORDER BY e.seq DESC",
                &.{ .{ .blob = &task_id }, .{ .integer = @intCast(revision) } },
            );
            defer events.deinit();
            while (try events.step() == .row) {
                var event_value = try contracts.decodeOwned(state.Event, a, try events.bytes(0));
                defer event_value.deinit();
                const concerns_child = for (event_value.value.workspace_publications.items) |item| {
                    if (std.meta.eql(item.work, work_id)) break true;
                } else false;
                if (!concerns_child) continue;
                const reference = event_value.value.workspace_command orelse continue;
                const bytes = try store(self).object(a, reference, null);
                defer a.free(bytes);
                var command = try contracts.decodeOwned(workspace.PublicationCommand, a, bytes);
                defer command.deinit();
                if (command.value == .control and command.value.control.command == .cancel)
                    return true;
            }
            var query = try store(self).database.prepare(
                "SELECT o.body FROM records r JOIN objects o ON o.digest=r.body W" ++
                    "HERE r.task=? AND r.kind='placement_control'",
                &.{.{ .blob = &task_id }},
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(p.ControlRecord, a, try query.bytes(0));
                defer saved.deinit();
                const control = saved.value.control.value;
                if (control.command != .cancel or control.cleanup_request != revision or
                    !std.meta.eql(control.subject.work, work_id)) continue;
                if (saved.value.report) |report| {
                    try p.matchReport(a, control, saved.value.route.items, report);
                    if (report.value.reply.disposition == .observed and
                        try retainsController(self, a, control)) return true;
                }
            }
            return false;
        }
    };
}
