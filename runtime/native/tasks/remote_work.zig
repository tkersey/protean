const std = @import("std");
const contracts = @import("protean_contracts");
const json = @import("../json.zig");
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
            cleanup: ?u64,
        ) !RemoteWorkState {
            var result: RemoteWorkState = .{ .cleanup = cleanup };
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
            if (!std.meta.eql(control.subject.work, work_id)) {
                saved.deinit();
                return;
            }
            const local = std.meta.eql(control.controller, controller_custody.owner) and
                control.controller_epoch == controller_custody.epoch;
            if (saved.value.report) |report| {
                const same_executor = std.meta.eql(report.value.executor, custody.owner) and
                    report.value.custody_epoch == custody.epoch;
                const current = local and same_executor;
                if (!current and (result.cleanup == null or
                    (control.command != .pump and control.command != .cancel and
                        control.command != .park) or
                    (!local and !try retainsController(self, a, control))))
                {
                    saved.deinit();
                    return;
                }
                if (report.value.work_state) |observed| {
                    try p.matchReport(a, control, saved.value.route.items, report);
                    if (report.value.reply.disposition == .observed)
                        result.observe(id, control, observed, current, same_executor);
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
                cancellation_revision orelse parent.execution_revision,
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
                if (closing_trial) observed.cleanup else cancellation_revision,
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
            // A signed rejection at unchanged revisions needs operator
            // reconciliation; do not generate an unbounded retry stream.
            if (report.value.reply.disposition == .rejected and
                (saved.value.control.value.cleanup_request == cancellation_revision or
                    saved.value.control.value.cleanup_request == observed.cleanup))
            {
                const prior = switch (saved.value.control.value.command) {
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
            const paused = if (observed.pause) |pinned| pinned.matches(current) else false;
            const parked = current.explicitly_parked and !paused;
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
                switch (try trialSettlement(self, a, observed, paused)) {
                    .inspect => return inspect,
                    .wait => return null,
                    .pause => return .{ .park = expected },
                    .pump => if (parked) return null,
                }
            }
            if (parked) return inspect;
            return .{ .pump = .{ .expected = expected, .base_quantum = 65536 } };
        }
        fn trialSettlement(
            self: *Self,
            a: std.mem.Allocator,
            facts: RemoteWorkState,
            paused: bool,
        ) !enum { inspect, wait, pause, pump } {
            const p = @import("../placement.zig");
            const latest = facts.latest.?.value;
            const inspection = facts.inspection.?.id;
            var prior: ?contracts.Decoded(p.ControlRecord) = null;
            if (!std.meta.eql(latest.id, inspection)) prior = try record(
                self,
                p.ControlRecord,
                a,
                "placement_control",
                inspection,
                latest.task,
            );
            defer if (prior) |*item| item.deinit();
            const saved = if (prior) |item| item.value else latest;
            const report = saved.report orelse return error.CorruptState;
            const bytes = report.value.reply.observation_json.bytes;
            var observed = try json.parseAsset(a, bytes, bytes.len);
            defer observed.deinit();
            const delivery = json.get(observed.value, "delivery") orelse return .wait;
            const tag = try json.text(delivery);
            // A worker can still settle a park without changing either work revision.
            if (std.mem.eql(u8, tag, "dispatching")) return .inspect;
            if (std.mem.eql(u8, tag, "settled_reply")) return .pump;
            const blocked = json.get(observed.value, "blocker") != null;
            if (std.mem.eql(u8, tag, "not_sent")) return if (blocked) .wait else .pump;
            if (!std.mem.eql(u8, tag, "ready")) return .wait;
            const schedule = json.get(observed.value, "schedule") orelse return .wait;
            const parked = std.mem.eql(u8, try json.text(schedule), "parked");
            if (!parked and !std.mem.eql(u8, try json.text(schedule), "queued")) return .wait;
            const runnable = json.get(observed.value, "trial_runnable");
            if (!parked and runnable != null and runnable.? == .bool and runnable.?.bool)
                return .inspect;

            // A suspended pump still owes the prior operation. Only a pump that
            // reached the queue at this guest cut could spend its activation.
            const cut = json.get(observed.value, "available_cut") orelse return .wait;
            if (std.mem.eql(u8, try json.text(cut), "outer_execution")) return .pump;
            if (facts.activation == facts.inspection.?.execution_revision)
                return if (!parked and runnable == null) .inspect else .wait;
            if (blocked and !try inheritedDiagnostic(self, a, facts, observed.value, paused))
                return .wait;
            // Legacy executors may still be running and cannot condition a pump
            // on delivery. Park first so a racing failure remains observable.
            return if (!parked and runnable == null) .pause else .pump;
        }
        fn inheritedDiagnostic(
            self: *Self,
            a: std.mem.Allocator,
            facts: RemoteWorkState,
            live: json.Value,
            paused: bool,
        ) !bool {
            const created = facts.creation orelse return false;
            const seen = facts.inspection.?;
            if (created.execution_revision != seen.execution_revision or
                created.control_revision != seen.control_revision -| @as(u64, @intFromBool(paused)))
                return false;
            const task_id = facts.latest.?.value.task;
            var frozen = try controlObservation(self, a, task_id, created.id);
            defer frozen.deinit();
            for ([_][]const u8{ "occurrence", "delivery", "blocker" }) |key| {
                const old = json.get(frozen.value, key) orelse return false;
                const current = json.get(live, key) orelse return false;
                if (!std.mem.eql(u8, try json.text(old), try json.text(current))) return false;
            }
            const schedule = try json.text(json.get(frozen.value, "schedule") orelse return false);
            if (!paused) return std.mem.eql(u8, schedule, try json.text(
                json.get(live, "schedule") orelse return false,
            ));
            if (!std.mem.eql(u8, schedule, "queued")) return false;

            // The old peer can park a second time after failing with exactly the
            // inherited diagnostic. Only adjacent publications exclude that race.
            const prior = facts.before_pause orelse return false;
            if (prior.execution_revision != created.execution_revision or
                prior.control_revision != created.control_revision) return false;
            var previous = try controlObservation(self, a, task_id, prior.id);
            defer previous.deinit();
            const before = json.get(previous.value, "schedule") orelse return false;
            if (!std.mem.eql(u8, try json.text(before), "queued")) return false;
            var stopped = try controlObservation(self, a, task_id, facts.pause.?.id);
            defer stopped.deinit();
            return try eventWatermark(stopped.value) -| try eventWatermark(previous.value) == 1;
        }

        fn eventWatermark(observation: json.Value) !u64 {
            const event = json.get(observation, "event_watermark") orelse return error.CorruptState;
            if (event != .number_string) return error.CorruptState;
            return json.numberInteger(u64, event.number_string);
        }
        fn controlObservation(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            id: state.Digest,
        ) !std.json.Parsed(json.Value) {
            var saved = try record(
                self,
                @import("../placement.zig").ControlRecord,
                a,
                "placement_control",
                id,
                task_id,
            );
            defer saved.deinit();
            const reply = saved.value.report.?.value.reply.observation_json.bytes;
            return json.parseAsset(a, reply, reply.len);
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
                cleanup_request,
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
