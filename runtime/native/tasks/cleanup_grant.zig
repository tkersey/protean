const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const workspace = @import("../workspace_state.zig");
const operation = @import("types.zig").operation;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const store = @import("lifecycle.zig").Operations(Types, Self).store;
        const Records = @import("records.zig").Operations(Types, Self);
        const Obligation = @import("controller_obligation.zig").Operations(Types, Self);

        pub fn require(
            self: *Self,
            a: std.mem.Allocator,
            residual: anytype,
            pending: occurrence.Occurrence,
            requested: state.Digest,
        ) !void {
            if (!contracts.eql(residual.current_occurrence, requested) or
                !contracts.eql(pending.id, requested) or
                !contracts.eql(pending.task, residual.task) or
                !contracts.eql(pending.residual, residual.id) or pending.work != null)
                return error.StaleOccurrence;
            if (!residual.cancellation_applied or residual.outcome_kind != .requested)
                return error.InvalidControl;
            if (pending.state != .ready and pending.state != .not_sent)
                return error.UnsettledOccurrence;
            var parent = try self.task(a, residual.task);
            defer parent.deinit();
            const proof = try Obligation.lookup(self, a, parent.value, pending) orelse
                return error.InvalidControl;
            if (proof != .model)
                return error.InvalidControl;
        }

        pub fn authorized(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: occurrence.Occurrence,
        ) !bool {
            const id = pending.residual orelse return false;
            if (pending.state != .ready or pending.work != null or
                !contracts.eql(pending.task, parent.id)) return false;
            var saved = try Records.read(self, a, .controller_residual, id, parent.id);
            defer saved.deinit();
            const row = saved.value;
            if (!row.cancellation_applied or row.outcome_kind != .requested or
                row.schedule != .queued or row.blocker != null or
                !contracts.eql(row.current_occurrence, pending.id) or
                !contracts.eql(row.task, parent.id) or !contracts.eql(row.id, id)) return false;
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body " ++
                    "WHERE e.task=? ORDER BY e.seq DESC",
                &.{.{ .blob = &parent.id }},
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var event = try contracts.decodeBorrowed(
                    state.Event,
                    self.allocator,
                    try query.bytes(0),
                );
                defer event.deinit();
                for (event.value.subject_publications.items) |subject| {
                    const item = subject.residualOf() orelse continue;
                    if (!contracts.eql(item.value.id, id)) continue;
                    if (!contracts.eql(item.value, state.ControllerResidualObservation.from(row)) or
                        !contracts.eql(item.occurrence, pending) or
                        !contracts.eql(item.cut, row.cut) or
                        event.value.revision > parent.revision or
                        !contracts.eql(event.value.task, parent.id)) return false;
                    return matches(self, a, row, event.value, pending.id);
                }
            }
            return false;
        }

        fn matches(
            self: *Self,
            a: std.mem.Allocator,
            row: state.ControllerResidual,
            event: state.Event,
            id: state.Digest,
        ) !bool {
            if (event.kind != .workspace or event.subject_publications.items.len != 1)
                return false;
            const ref = event.workspace_command orelse return false;
            const bytes = try store(self).object(a, ref, null);
            defer a.free(bytes);
            var command = try contracts.decodeBorrowed(workspace.PublicationCommand, a, bytes);
            defer command.deinit();
            if (command.value != .residual) return false;
            const control = command.value.residual;
            if (control.command != .infer_once) return false;
            const permission = control.command.infer_once;
            if (!contracts.eql(permission.occurrence, id) or
                control.execution != row.execution_revision or row.control_revision == 0 or
                control.control != row.control_revision - 1) return false;
            const request = try operation(workspace.ResidualControlRequest, a, .{
                .task = row.task,
                .residual = row.id,
                .execution = control.execution,
                .control = control.control,
                .command = control.command,
            });
            const snapshot = try observation(
                self,
                a,
                event,
                row.id,
                permission.operation,
                request,
            ) orelse return false;
            const value = try store(self).object(a, snapshot, null);
            defer a.free(value);
            var admitted = try contracts.decodeBorrowed(state.ControllerResidual, a, value);
            defer admitted.deinit();
            return contracts.eql(admitted.value, row);
        }

        pub fn observation(
            self: *Self,
            a: std.mem.Allocator,
            event: state.Event,
            residual: state.Digest,
            key: [64]u8,
            request: state.Digest,
        ) !?state.Reference {
            const bytes = try store(self).savedReceipt(a, &key) orelse return null;
            defer a.free(bytes);
            var saved = try contracts.decodeBorrowed(state.Receipt, a, bytes);
            defer saved.deinit();
            const receipt = saved.value;
            const expected = try Records.operationKey(self, a, receipt.client_operation_id.bytes);
            if (!contracts.eql(key, expected) or receipt.method != .workspace or
                receipt.disposition != .accepted or receipt.workspace_kind != .residual or
                !contracts.eql(receipt.task, event.task) or receipt.revision != event.revision or
                !contracts.eql(receipt.workspace, residual) or
                !contracts.eql(receipt.request_digest, request)) return null;
            return receipt.workspace_observation;
        }
    };
}
