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
            const journal = @import("../placement_journal.zig");
            var custody = try journal.custody(store(self), a, .{
                .task = task_id,
                .work = work_id,
            }) orelse return result;
            defer custody.deinit();
            if (custody.value.phase != .away) return result;
            if (cleanup != null)
                result.origin = try journal.workOrigin(store(self), a, custody.value);
            var controller_custody = try journal.custody(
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
            const local = std.meta.eql(control.controller, controller_custody.owner) and
                control.controller_epoch == controller_custody.epoch;
            if (!std.meta.eql(control.subject.work, work_id)) {
                if (result.cleanup != null) if (saved.value.report) |report| {
                    if (report.value.work_state != null and
                        (local or try retainsController(self, a, control)))
                        try result.siblingPublication(a, saved.value, custody.owner);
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
            if (observed.localPrefix(child.value)) |published| {
                var prior = published;
                if (prior.beforeRequest() or prior.blocker == null or
                    try Observations.publishedTrialBlocker(self, child.value))
                {
                    try sharedThrough(self, a, parent.id, &observed, &prior);
                    observed.remember(prior);
                }
            }
            if (child.value.trial != null) try observed.orderEvents();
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
                (command == .pump or command == .park or command == .cancel) and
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
        fn sharedThrough(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            observed: *const RemoteWorkState,
            prior: anytype,
        ) !void {
            const journal = @import("../placement_journal.zig");
            const lineage = try journal.controllerLineage(store(self), a, task_id);
            defer a.free(lineage);
            for (lineage) |transition| {
                if (transition != .move) continue;
                const end = try exportEvent(self, a, task_id, transition.move);
                if (end < prior.event) continue;
                const intent = transition.move.offer.value.intent;
                if (std.meta.eql(prior.executor, intent.source))
                    prior.move = .{ .through = end, .controller = intent.epoch };
                if (observed.exported_by) |epoch| prior.frozen = epoch <= intent.epoch;
                if (observed.original_executor) |source| {
                    if (source.controller > intent.epoch and
                        std.meta.eql(source.site, intent.source))
                    {
                        prior.event = end;
                    }
                }
                return;
            }
            prior.frozen = observed.exported_by != null;
        }

        fn exportEvent(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            move: @import("../placement.zig").Succession,
        ) !u64 {
            const offer = move.offer.value;
            const intent = offer.intent;
            const p = @import("../placement.zig");
            try p.matchDecision(a, offer, move.decision);
            if (move.decision.value.verdict != .accepted) return error.CorruptState;
            const archive = offer.archive_digest;
            var origin = try record(self, state.Origin, a, "origin", archive, task_id);
            defer origin.deinit();
            if (!std.meta.eql(origin.value.transfer, intent.transfer))
                return error.CorruptState;
            const previous = std.math.cast(i64, origin.value.source_revision) orelse
                return error.CorruptState;
            var rows = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body " ++
                    "WHERE e.task=? AND e.revision=?",
                &.{ .{ .blob = &task_id }, .{
                    .integer = try std.math.add(i64, previous, 1),
                } },
            );
            defer rows.deinit();
            while (try rows.step() == .row) {
                var event = try contracts.decodeOwned(state.Event, a, try rows.bytes(0));
                defer event.deinit();
                if (event.value.kind != .imported) continue;
                return event.value.seq - 1;
            }
            return error.CorruptState;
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
            const dispatchable = child.trial != null or child.delegation != null;
            const poll = passiveInspection(self, &observed, inspect);
            if (rejectedCleanup(saved.value, observed.cleanup.?, expected)) {
                // An observer can release the request without a work revision.
                // Never repeat the rejected operation on the strength of that reply.
                if (try rejectedWait(a, saved.value, dispatchable)) return poll;
                return null;
            }
            if (current.observer_active) return .{ .stop_observing = expected };
            const parked = current.explicitly_parked and !observed.internalPause(current);
            if (cancellation_revision) |revision| {
                const acknowledged =
                    try remoteCancellationAcknowledged(self, a, parent.id, child.id, revision);
                if (current.cancellation == null or !acknowledged) return .{ .cancel = .{
                    .expected = expected,
                    .reason = parent.cancellation.?,
                } };
            } else if (parked) {
                if (current.parkSettled()) return null;
            } else if (current.cancellation == null) return .{ .park = expected };
            // A park cannot finish cancellation. Only a dispatch already
            // in flight can still change what that park permits us to do.
            if (parked and current.cancellation != null and observed.parkedAfterStop(current))
                return null;
            // Delivery can change at fixed revisions. A plain guest yield,
            // however, already authorizes the next quantum unless blocked.
            if (parked or (current.outcome == .requested and dispatchable)) {
                const seen = observed.inspection orelse return inspect;
                if (!seen.matches(current)) return inspect;
                if (parked) return if (seen.delivery == .dispatching) poll else null;
                // A later page or rejection cannot undo an explicit hold.
                // It cannot authorize another mutation from an old read either.
                const action = requestSettlement(&observed, child.trial != null);
                if (action != .wait and observed.inspected_at != current.observed_at)
                    return inspect;
                switch (action) {
                    .inspect => return poll,
                    .wait => return null,
                    .pause => return .{ .park = expected },
                    .resume_capture => return .{ .cancel = .{
                        .expected = expected,
                        .reason = current.cancellation orelse return null,
                    } },
                    .pump => {},
                }
            } else if (observed.observationBlocked(current)) return poll;
            return .{ .pump = .{ .expected = expected, .base_quantum = 65536 } };
        }
        fn passiveInspection(
            self: *Self,
            observed: *const RemoteWorkState,
            inspect: wc.Work,
        ) ?wc.Work {
            // A shutdown drain must reach idle to disclose unfinished work. Still
            // refresh after a mutation, including a sibling reclaiming the executor.
            const saved = observed.latest.?.value;
            const control = saved.control.value;
            if (self.shutdown_cancel_requested and control.parent_stopped and
                control.command == .inspect and
                observed.sibling_claim_at <= saved.report.?.value.work_state.?.observed_at)
                return null;
            return inspect;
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

        fn rejectedWait(
            a: std.mem.Allocator,
            saved: @import("../placement.zig").ControlRecord,
            dispatchable: bool,
        ) !bool {
            const json = @import("../json.zig");
            const bytes = saved.report.?.value.reply.observation_json.bytes;
            var parsed = try json.parseAsset(a, bytes, bytes.len);
            defer parsed.deinit();
            const name = json.get(parsed.value, "error") orelse return false;
            const reason = try json.text(name);
            if (std.mem.eql(u8, reason, "ObservationBlocked")) return true;
            return dispatchable and saved.control.value.command == .pump and
                (std.mem.eql(u8, reason, "UnresolvedDelivery") or
                    std.mem.eql(u8, reason, "WaitingInput"));
        }

        fn requestSettlement(facts: *const RemoteWorkState, trial: bool) enum {
            inspect,
            wait,
            pause,
            pump,
            resume_capture,
        } {
            const seen = facts.inspection.?;
            // A worker can still settle a park without changing either work revision.
            const delivery = seen.delivery orelse return .wait;
            if (seen.waiting) return .inspect;
            if (!trial and (delivery == .ready or delivery == .not_sent))
                return if (seen.pending_cancel or seen.outer) .pump else .wait;
            const queued = seen.schedule == .queued;
            const reclaimed = facts.sibling_claim_at > facts.inspected_at;
            switch (delivery) {
                .captured => {
                    if (queued and (seen.runnable != false or reclaimed)) return .inspect;
                    // An internal pause can strand a reply before interpretation.
                    // Reasserting the existing cancellation queues it on both peers.
                    return if (trial and facts.pausedDispatch()) .resume_capture else .wait;
                },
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
            if (queued and (seen.runnable == true or
                (seen.runnable == false and reclaimed))) return .inspect;
            if (seen.outer) return .pump;
            // Explicit delegation can requeue a failed request with the old
            // diagnostic. A legacy owner may run it even when we cannot retry it.
            const held = seen.blocker != null and !seen.discounted and !seen.pending_cancel and
                !facts.inheritedDiagnostic();
            if (facts.activated() or held)
                return if (queued and seen.runnable == null) .inspect else .wait;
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

test "observe delegated delivery through cancellation without retrying a held reply" {
    const settle = Operations(void, void).requestSettlement;
    var facts = RemoteWorkState.init(std.testing.allocator, .{ .cancellation = 3 });
    defer facts.deinit();
    facts.inspection = .{
        .execution_revision = 1,
        .control_revision = 2,
        .event = 10,
        .epoch = 0,
        .schedule = .active,
        .outcome = .requested,
        .delivery = .dispatching,
        .request = @splat(1),
        .blocker = null,
        .outer = false,
        .runnable = null,
        .pending_cancel = true,
    };
    try std.testing.expectEqual(.inspect, settle(&facts, false));
    const seen = &facts.inspection.?;
    seen.schedule = .queued;
    seen.delivery = .captured;
    try std.testing.expectEqual(.inspect, settle(&facts, false));
    seen.runnable = true;
    try std.testing.expectEqual(.inspect, settle(&facts, false));
    seen.runnable = false;
    try std.testing.expectEqual(.wait, settle(&facts, false));
    facts.sibling_claim_at = 8;
    try std.testing.expectEqual(.inspect, settle(&facts, false));
    facts.inspected_at = 8;
    try std.testing.expectEqual(.wait, settle(&facts, false));
    seen.delivery = .settled_reply;
    try std.testing.expectEqual(.pump, settle(&facts, false));
    seen.delivery = .not_sent;
    try std.testing.expectEqual(.pump, settle(&facts, false));
    seen.schedule = .parked;
    seen.blocker = .unavailable_environment;
    seen.delivery = .captured;
    try std.testing.expectEqual(.wait, settle(&facts, false));
    seen.delivery = .unknown;
    try std.testing.expectEqual(.wait, settle(&facts, false));
}

fn readyTrialFacts() RemoteWorkState {
    var facts = RemoteWorkState.init(std.testing.allocator, .{ .completion = 3 });
    facts.inspection = .{
        .execution_revision = 4,
        .control_revision = 2,
        .event = 16,
        .epoch = 0,
        .schedule = .queued,
        .outcome = .requested,
        .delivery = .ready,
        .request = @splat(1),
        .blocker = null,
        .outer = false,
        .runnable = null,
        .pending_cancel = false,
        .executor = .{ .key = @splat(2), .namespace = @splat(3) },
    };
    return facts;
}

test "independent moves leave no attempt only when both event histories exclude one" {
    var facts = readyTrialFacts();
    defer facts.deinit();
    const seen = &facts.inspection.?;
    seen.blocker = .unavailable_environment;
    var prefix = seen.*;
    prefix.event = 14;
    prefix.move = .{ .through = 15, .controller = 0 };
    facts.remember(prefix);
    seen.epoch = 1;
    seen.executor.?.key = @splat(9);
    seen.event = 17;
    seen.control_revision += 1;
    seen.schedule = .parked;
    try facts.cuts.append(facts.allocator, .{
        .command = .delegate,
        .receipt = seen.*,
        .destination = .{ .generation = 3, .controller = 1 },
    });
    const step = &facts.cuts.items[0];
    try std.testing.expect(facts.inheritedDiagnostic());
    step.destination.?.generation = 4;
    try std.testing.expect(facts.inheritedDiagnostic());
    step.destination.?.generation = 5;
    try std.testing.expect(!facts.inheritedDiagnostic());
    step.destination.?.generation = 4;
    step.destination.?.controller = 0;
    try std.testing.expect(!facts.inheritedDiagnostic());
    step.destination.?.controller = 1;
    seen.event += 1;
    step.receipt = seen.*;
    try std.testing.expect(!facts.inheritedDiagnostic());
}

test "a sibling cannot reuse the event that produced a new trial request" {
    var facts = readyTrialFacts();
    defer facts.deinit();
    const seen = &facts.inspection.?;
    seen.blocker = .unavailable_environment;
    var prefix = seen.*;
    prefix.event = 15;
    prefix.execution_revision -= 1;
    prefix.request = null;
    prefix.outcome = .yielded;
    facts.remember(prefix);
    try facts.cuts.append(facts.allocator, .{ .command = .inspect, .receipt = seen.* });
    for ([_]u64{ 15, 17 }) |event| {
        try facts.siblings.append(facts.allocator, .{
            .work = @splat(4),
            .site = seen.executor.?,
            .epoch = 0,
            .event = event,
            .execution = 1,
            .control = if (event == 15) 1 else 2,
        });
    }
    seen.event = 18;
    seen.control_revision += 1;
    seen.schedule = .parked;
    try facts.cuts.append(facts.allocator, .{
        .command = .park,
        .receipt = seen.*,
        .before = .{ .execution = 4, .control = 2 },
    });
    try facts.orderEvents();
    try std.testing.expect(facts.inheritedDiagnostic());
    facts.prefix.?.event = 14;
    try facts.orderEvents();
    try std.testing.expect(!facts.inheritedDiagnostic());
    facts.prefix.?.event = 15;
    facts.cuts.items[1].receipt.event = 19;
    seen.event = 19;
    try facts.orderEvents();
    try std.testing.expect(!facts.inheritedDiagnostic());

    // A second sibling needs one of the same slots. Its read can even
    // follow the park, whose own event is already spoken for.
    for ([_]u64{ 15, 19 }) |event| {
        try facts.siblings.append(facts.allocator, .{
            .work = @splat(5),
            .site = seen.executor.?,
            .epoch = 0,
            .event = event,
            .execution = 1,
            .control = if (event == 15) 1 else 2,
        });
    }
    try facts.orderEvents();
    try std.testing.expect(facts.inheritedDiagnostic());
    facts.siblings.items[3].event = 20;
    try facts.orderEvents();
    try std.testing.expect(!facts.inheritedDiagnostic());
}

test "legacy automatic pause retains queued evidence through dispatch and capture reads" {
    const settle = Operations(void, void).requestSettlement;
    var facts = readyTrialFacts();
    defer facts.deinit();
    const seen = &facts.inspection.?;
    try facts.cuts.append(facts.allocator, .{ .command = .inspect, .receipt = seen.* });
    try std.testing.expectEqual(.pause, settle(&facts, true));
    seen.event += 1;
    seen.delivery = .dispatching;
    seen.schedule = .active;
    try facts.cuts.append(facts.allocator, .{ .command = .inspect, .receipt = seen.* });
    seen.event += 1;
    seen.delivery = .captured;
    seen.schedule = .queued;
    try facts.cuts.append(facts.allocator, .{ .command = .inspect, .receipt = seen.* });
    seen.event += 1;
    seen.control_revision += 1;
    seen.schedule = .parked;
    try facts.cuts.append(facts.allocator, .{
        .command = .park,
        .receipt = seen.*,
        .automatic = true,
    });
    try std.testing.expectEqual(.resume_capture, settle(&facts, true));
    seen.blocker = .unavailable_environment;
    try std.testing.expectEqual(.wait, settle(&facts, true));
    seen.blocker = null;
    facts.cuts.items[3].automatic = false;
    try std.testing.expectEqual(.wait, settle(&facts, true));
    facts.cuts.items[3].automatic = true;
    facts.cuts.items[0].receipt.request = @splat(9);
    try std.testing.expectEqual(.wait, settle(&facts, true));
}

test "only distinct sibling events on this executor can exclude a hidden trial failure" {
    var facts = readyTrialFacts();
    defer facts.deinit();
    const seen = &facts.inspection.?;
    const site = seen.executor.?;
    try facts.cuts.append(facts.allocator, .{ .command = .pump, .receipt = seen.* });
    for ([_]u8{ 4, 5 }) |id| {
        for ([_]u64{ 19, 16, 19 }) |event| {
            try facts.siblings.append(facts.allocator, .{
                .work = @splat(id),
                .site = site,
                .epoch = 0,
                .event = event,
                .execution = 1,
                .control = if (event == 16) 1 else 2,
            });
        }
    }
    seen.event = 19;
    seen.control_revision += 1;
    seen.blocker = .observation_blocked;
    try facts.cuts.append(facts.allocator, .{ .command = .cancel, .receipt = seen.* });
    try facts.orderEvents();
    try std.testing.expect(facts.inheritedDiagnostic());
    facts.siblings.items[0].site.key = @splat(8);
    try facts.orderEvents();
    try std.testing.expect(!facts.inheritedDiagnostic());
    facts.siblings.items[0].site = site;
    seen.event = 20;
    facts.cuts.items[1].receipt = seen.*;
    try facts.orderEvents();
    try std.testing.expect(!facts.inheritedDiagnostic());
    try facts.siblings.append(facts.allocator, .{
        .work = @splat(6),
        .site = site,
        .epoch = 0,
        .event = 18,
        .execution = 1,
        .control = 1,
        .before = .{ .execution = 1, .control = 1 },
    });
    try facts.orderEvents();
    try std.testing.expect(facts.inheritedDiagnostic());
    facts.cuts.items[0].command = .advance;
    try std.testing.expect(facts.inheritedDiagnostic());
    facts.cuts.items[0].command = .pump;
    facts.cuts.items[0].automatic = true;
    try std.testing.expectEqual(.inspect, Operations(void, void).requestSettlement(&facts, true));
}

test "cleanup evidence survives a preserving park but not another waiting cancellation" {
    const settle = Operations(void, void).requestSettlement;
    var facts = readyTrialFacts();
    defer facts.deinit();
    const seen = &facts.inspection.?;
    try facts.cuts.append(facts.allocator, .{ .command = .inspect, .receipt = seen.* });
    seen.blocker = .observation_blocked;
    seen.control_revision += 1;
    seen.event += 1;
    seen.waiting = true;
    try facts.cuts.append(facts.allocator, .{ .command = .cancel, .receipt = seen.* });
    try std.testing.expectEqual(.inspect, settle(&facts, true));
    seen.waiting = false;
    seen.event += 1;
    try facts.cuts.append(facts.allocator, .{ .command = .inspect, .receipt = seen.* });
    try std.testing.expectEqual(.pause, settle(&facts, true));
    seen.control_revision += 1;
    seen.event += 2;
    try facts.cuts.append(facts.allocator, .{ .command = .cancel, .receipt = seen.* });
    try std.testing.expect(!facts.inheritedDiagnostic());
    try std.testing.expectEqual(.inspect, settle(&facts, true));
    seen.runnable = false;
    try std.testing.expectEqual(.wait, settle(&facts, true));
    seen.runnable = null;
    seen.schedule = .parked;
    const step = &facts.cuts.items[3];
    step.* = .{ .command = .park, .receipt = seen.*, .automatic = true };
    try std.testing.expectEqual(.pump, settle(&facts, true));
    seen.blocker = .unavailable_environment;
    step.receipt = seen.*;
    try std.testing.expectEqual(.wait, settle(&facts, true));
}

test "a legacy owner can run a requeued trial that cleanup cannot retry" {
    const settle = Operations(void, void).requestSettlement;
    var facts = readyTrialFacts();
    defer facts.deinit();
    const seen = &facts.inspection.?;
    seen.blocker = .unavailable_environment;
    try std.testing.expectEqual(.inspect, settle(&facts, true));
    try facts.cuts.append(facts.allocator, .{ .command = .delegate, .receipt = seen.* });
    try std.testing.expectEqual(.inspect, settle(&facts, true));
    seen.runnable = false;
    try std.testing.expectEqual(.wait, settle(&facts, true));
    seen.runnable = null;
    seen.schedule = .parked;
    try std.testing.expectEqual(.wait, settle(&facts, true));
}

test "cleanup evidence of idle ownership expires on a later claim without granting a retry" {
    const settle = Operations(void, void).requestSettlement;
    var facts = readyTrialFacts();
    defer facts.deinit();
    const seen = &facts.inspection.?;
    seen.runnable = false;
    facts.inspected_at = 20;
    try facts.cuts.append(facts.allocator, .{
        .command = .pump,
        .receipt = seen.*,
        .automatic = true,
    });
    for ([_]u64{ 19, 20, 21 }) |claim| {
        facts.sibling_claim_at = claim;
        for ([_]bool{ false, true }) |captured| {
            seen.delivery = if (captured) .captured else .ready;
            const action = settle(&facts, true);
            try std.testing.expectEqual(claim > 20, action == .inspect);
            try std.testing.expectEqual(claim <= 20, action == .wait);
        }
    }
    seen.delivery = .ready;
    facts.inspected_at = 22;
    try std.testing.expectEqual(.wait, settle(&facts, true));
    seen.runnable = true;
    try std.testing.expectEqual(.inspect, settle(&facts, true));

    facts.cuts.clearRetainingCapacity();
    facts.sibling_claim_at = 23;
    seen.runnable = false;
    try std.testing.expectEqual(.inspect, settle(&facts, true));
    seen.runnable = null;
    try std.testing.expectEqual(.pause, settle(&facts, true));
}
