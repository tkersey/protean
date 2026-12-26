const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const kosmos = @import("kosmos");
const state = @import("../state.zig");
const Cleanup = @import("../store.zig").Cleanup;
const types = @import("types.zig");

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Protocol = @import("controller_protocol.zig").Operations(Types, Self);
        const Obligation = @import("controller_obligation.zig").Operations(Types, Self);
        const Checkpoint = @import("checkpoint.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const store = @import("lifecycle.zig").Operations(Types, Self).store;

        pub fn permits(
            self: *Self,
            allocator: std.mem.Allocator,
            parent: state.Task,
            initial: state.ControllerSuccession,
        ) !bool {
            const db = store(self);
            if (!try Cleanup.active(db, parent)) return true;
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            var pending = try Records.read(self, a, .occurrence, initial.handoff, parent.id);
            defer pending.deinit();
            if (pending.value.state != .ready or pending.value.residual != null or
                pending.value.work != null) return false;
            const interaction = try Cleanup.inheritedInteraction(db, pending.value, initial) orelse
                return false;
            if (!contracts.eql(interaction.handoff, initial.handoff) or
                interaction.model == null) return false;
            if (!contracts.eql(parent.controller_interaction, interaction.id) or
                !contracts.eql(initial.outcome, parent.outcome)) return error.CorruptState;
            if (initial.operator_admission) |admission|
                if (!contracts.eql(admission.occurrence, pending.value)) return false;
            if (initial.phase == .preparing) return true;
            const encoded = try db.object(a, pending.value.request_object, null);
            var request = try data.invocation.decode(data.invocation.Request, a, encoded);
            defer request.deinit();
            const handoff = contracts.controller.handoff_identity;
            if (!types.same(request.value.binding.semantic_identity, handoff) or
                !contracts.eql(request.value.request_identity, pending.value.request))
                return error.CorruptState;
            _ = try Protocol.controllerReply(self, a, parent, pending.value, request.value);
            return finishes(self, a, parent, initial, interaction, request.value);
        }

        fn finishes(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: state.ControllerSuccession,
            interaction: state.ControllerInteraction,
            original: data.invocation.Request,
        ) !bool {
            const binding = try Controller.controllerBinding(self, a, parent, initial.predecessor);
            const host = self.recordingHost();
            const executable = try Controller.prepareController(
                self,
                a,
                parent.id,
                binding.image,
                parent.controller_runtime,
            );
            defer types.releasePrepared(host, executable.prepared);
            const candidate = try host.restore(
                executable.prepared,
                self.allocator,
                try store(self).object(a, initial.checkpoint, null),
                executable.producer,
            );
            defer host.discardResident(candidate) catch @panic("invalid preview candidate");
            const rebound = try advance(self, a, candidate, Cleanup.superseded) orelse return false;
            if (rebound != .requested) return false;
            var request = try data.invocation.decode(
                data.invocation.Request,
                a,
                rebound.requested.request,
            );
            defer request.deinit();
            if (!Cleanup.sameRebound(original, request.value)) return false;
            const reply = try Obligation.answer(
                self,
                a,
                parent,
                initial,
                interaction,
                interaction.model.?,
                request.value,
            );
            const bytes = try data.invocation.encodeOwned(data.invocation.Result, a, reply);
            const result = try advance(self, a, candidate, .{ .reply = bytes }) orelse return false;
            return result == .cancelled or result == .failed;
        }

        fn advance(
            self: *Self,
            a: std.mem.Allocator,
            candidate: kosmos.Resident,
            control: data.invocation.Control,
        ) !?data.invocation.Outcome {
            const limit = try store(self).database.blobLimit();
            if (control == .reply and control.reply.len > limit) return null;
            const published = try self.recordingHost().publish(
                candidate,
                .{ .encoded = a },
                control,
                .{ .quantum = Cleanup.residual_quantum, .checkpoint = .receipt },
            );
            const receipt = published.checkpoint orelse return null;
            defer self.allocator.free(receipt.state);
            if (published.outcome.encoded.len > limit or receipt.state.len > limit) return null;
            const outcome = (try data.invocation.decode(
                data.invocation.Outcome,
                a,
                published.outcome.encoded,
            )).value;
            if (outcome == .needs_capacity or outcome == .completed) return null;
            try Checkpoint.validateCancellation(a, .{
                .cancellation_applied = true,
                .cancellation = @as(?state.Reason, .{ .bytes = Cleanup.superseded.cancel.text }),
            }, outcome, receipt.state);
            return outcome;
        }
    };
}
