const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("../state.zig");
const workspace = @import("../workspace_state.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const task_types = @import("types.zig");
const RemoteWorkState = task_types.RemoteWorkState;
const ControlRecord = @import("../placement.zig").ControlRecord;
const Work = task_types.Work;
const operation = task_types.operation;

const Settlement = union(enum) {
    pending: ?state.Digest,
    unknown,
    disposed,
    parked: contracts.Decoded(ControlRecord),
    active: contracts.Decoded(ControlRecord),

    pub fn deinit(self: *Settlement) void {
        switch (self.*) {
            .parked, .active => |*saved| saved.deinit(),
            .pending, .disposed, .unknown => {},
        }
    }
};

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const activeObserver = Observers.activeObserver;
        const placementControlExpanded = PlacementControl.placementControlExpanded;
        const placementQueue = Transport.placementQueue;
        const record = Records.record;
        const retainedWorkspaceDisposed = Tasks.retainedWorkspaceDisposed;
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
            const journal = @import("../placement_journal.zig");
            return journal.remoteWorkState(store(self), a, task_id, work_id);
        }
        pub fn remoteSettlement(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !Settlement {
            var remote = try remoteWorkState(self, a, task_id, work_id);
            defer remote.deinit();
            if (remote.pending) return .{ .pending = remote.retry_pending };
            if (try retainedWorkspaceDisposed(self, a, task_id, work_id)) return .disposed;
            const saved = remote.latest orelse return .unknown;
            const current = saved.value.report.?.value.work_state.?;
            if (remoteDisposed(current)) return .disposed;
            remote.latest = null;
            if (current.parkSettled()) return .{ .parked = saved };
            return .{ .active = saved };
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
            var settlement = try remoteSettlement(self, a, parent.id, work_id);
            defer settlement.deinit();
            if (settlement == .pending) {
                if (settlement.pending) |id| {
                    try self.placement_pending.ensureUnusedCapacity(self.allocator, 1);
                    placementQueue(self, .{
                        .subject = .{ .task = parent.id, .work = work_id },
                        .id = id,
                        .kind = .control,
                    });
                }
                return false;
            }
            if (settlement == .disposed) return false;
            const reference = try wp.reference(a, .work, work_id);
            var predecessor: state.Digest = @splat(0);
            const command = try remoteSettlementCommand(
                self,
                a,
                parent,
                reference,
                cancellation_revision,
                &settlement,
                &predecessor,
            ) orelse return false;
            return publishRemoteSettlement(
                self,
                a,
                parent,
                work_id,
                cancellation_revision,
                predecessor,
                command,
            );
        }
        fn remoteSettlementCommand(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            reference: wc.Ref,
            cancellation_revision: ?u64,
            settlement: *const Settlement,
            predecessor: *state.Digest,
        ) !?wc.Work {
            const p = @import("../placement.zig");
            const saved = switch (settlement.*) {
                .pending, .disposed => return null,
                .unknown => return .{ .inspect = .{ .work = reference } },
                .parked, .active => |*item| &item.value,
            };
            const control = saved.control.value;
            const report = saved.report.?;
            const current = report.value.work_state.?;
            predecessor.* = try p.digest(p.Report, a, report.value);
            const expected: wc.Expected = .{
                .work = reference,
                .execution_revision = current.execution_revision,
                .control_revision = current.control_revision,
            };
            // A signed rejection at unchanged revisions needs operator
            // reconciliation; do not generate an unbounded retry stream.
            if (report.value.reply.disposition == .rejected and
                control.cleanup_request == cancellation_revision)
            {
                const prior = switch (control.command) {
                    .cancel => |v| v.expected,
                    .pump => |v| v.expected,
                    .park, .stop_observing => |v| v,
                    else => null,
                };
                if (prior == null) return null;
                if (prior) |revision|
                    if (revision.execution_revision == expected.execution_revision and
                        revision.control_revision == expected.control_revision)
                        return null;
            }
            if (current.observer_active) return .{ .stop_observing = expected };
            if (cancellation_revision) |revision| {
                const acknowledged = try remoteCancellationAcknowledged(
                    self,
                    a,
                    parent.id,
                    control.subject.work.?,
                    revision,
                );
                if (acknowledged and current.explicitly_parked) return null;
                if (current.cancellation == null or !acknowledged) return .{ .cancel = .{
                    .expected = expected,
                    .reason = parent.cancellation.?,
                } };
            } else if (current.explicitly_parked) {
                if (current.cancellation != null or settlement.* == .parked) return null;
                return .{ .inspect = .{ .work = reference } };
            } else if (current.cancellation == null) return .{ .park = expected };
            return .{ .pump = .{ .expected = expected, .base_quantum = 65536 } };
        }
        fn publishRemoteSettlement(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work_id: state.Digest,
            cancellation_revision: ?u64,
            predecessor: state.Digest,
            command: wc.Work,
        ) !bool {
            const p = @import("../placement.zig");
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
                cancellation_revision,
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
            placementQueue(self, .{
                .subject = saved.value.control.value.subject,
                .id = id,
                .kind = .control,
            });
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
                const entry = Recovery.childEvent(&event_value.value, work_id) orelse continue;
                if (try Recovery.childInstruction(self, a, entry) == .cancel) return true;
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
