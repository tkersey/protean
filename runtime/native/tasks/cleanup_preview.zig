const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const kosmos = @import("kosmos");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const Cleanup = @import("../store.zig").Cleanup;
const types = @import("types.zig");
const destroyHost = @import("../workspace_build.zig").destroyHost;

const Result = enum { permitted, pending, refused };

fn matchesAdmission(
    admitted: occurrence.Occurrence,
    pending: occurrence.Occurrence,
) bool {
    const expected = if (admitted.state == .not_sent and pending.state == .ready)
        occurrence.rearm(admitted, pending.binding(pending.task)) catch return false
    else
        admitted;
    return contracts.eql(expected, pending);
}

pub const Pending = struct {
    allocator: std.mem.Allocator,
    host: *kosmos.Host,
    resident: kosmos.Resident,
    key: state.Digest,
    phase: enum { immediate, rebound, answer },

    pub fn destroy(self: *Pending) void {
        self.host.discardResident(self.resident) catch @panic("invalid preview candidate");
        if (self.phase != .immediate) destroyHost(self.host);
        self.allocator.destroy(self);
    }
};

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const Guest = @import("workspace_guest_validation.zig").Operations(Types, Self);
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
        ) !Result {
            const db = store(self);
            const protected = try Cleanup.active(db, parent);
            if (!protected and (initial.phase == .preparing or
                (parent.controller_runtime == null and self.roots.producer() != .authored)))
                return .permitted;
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            var pending = try Records.read(self, a, .occurrence, initial.handoff, parent.id);
            defer pending.deinit();
            if (pending.value.residual != null or pending.value.work != null) return .refused;
            if (pending.value.state != .ready and (protected or pending.value.state != .not_sent))
                return .refused;
            const interaction = try Cleanup.inheritedInteraction(db, pending.value, initial) orelse
                return .refused;
            if (protected and (!contracts.eql(interaction.handoff, initial.handoff) or
                interaction.model == null)) return .refused;
            if (!contracts.eql(parent.controller_interaction, interaction.id) or
                !contracts.eql(initial.outcome, parent.outcome)) return error.CorruptState;
            if (initial.operator_admission) |admission|
                if (!matchesAdmission(admission.occurrence, pending.value)) return .refused;
            if (initial.phase == .preparing) return .permitted;
            const encoded = try db.object(a, pending.value.request_object, null);
            var request = try data.invocation.decode(data.invocation.Request, a, encoded);
            defer request.deinit();
            if (!contracts.eql(request.value.request_identity, pending.value.request))
                return error.CorruptState;
            if (protected) {
                const handoff = contracts.controller.handoff_identity;
                if (!types.same(request.value.binding.semantic_identity, handoff))
                    return error.CorruptState;
                _ = try Protocol.controllerReply(self, a, parent, pending.value, request.value);
            }
            var held = self.runnable.takePreview(parent.id);
            defer if (held) |turn| turn.destroy();
            const proof: Proof = .{
                .service = self,
                .a = a,
                .parent = parent,
                .initial = initial,
                .interaction = interaction,
                .original = request.value,
                .protected = protected,
            };
            const result = proof.advance(&held) catch |err| {
                if (err != error.CapturedWorkspaceRefusal) return err;
                switch (kosmos.Scope.code(err)) {
                    error.OutOfMemory,
                    error.InvalidHandle,
                    error.PublicationUncertain,
                    => return err,
                    else => return .refused,
                }
            };
            if (result == .pending) {
                const queue = self.runnable;
                const index = queue.find(.{ .task = parent.id }, 0) orelse
                    return error.CorruptState;
                if (index >= queue.len) return error.CorruptState;
                queue.items(.preview)[index] = held.?;
                held = null;
            }
            return result;
        }

        const Proof = struct {
            service: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: state.ControllerSuccession,
            interaction: state.ControllerInteraction,
            original: data.invocation.Request,
            protected: bool,

            fn identity(proof: *const Proof, image: state.Reference) state.Digest {
                const inputs = .{
                    .operation = proof.initial.id,
                    .operator = proof.initial.operator_admission != null,
                    .controller = proof.initial.predecessor,
                    .image = image,
                    .checkpoint = proof.initial.checkpoint,
                    .handoff = proof.initial.handoff,
                    .model = proof.interaction.model orelse proof.initial.handoff,
                    .protected = proof.protected,
                    .offered = proof.interaction.offered,
                    .request = proof.original.request_identity,
                    .selected = proof.parent.controller_runtime != null,
                    .runtime = proof.parent.controller_runtime orelse image,
                };
                return @import("protean_evaluator").recordDigest(@TypeOf(inputs), inputs);
            }

            fn restoreSliced(
                proof: *const Proof,
                host: *kosmos.Host,
                image: state.Reference,
                executable: types.Executable,
                checkpoint: []const u8,
            ) !kosmos.Resident {
                const self = proof.service;
                const owner = self.recordingHost();
                const source = try owner.retainRuntime(executable.prepared);
                defer types.releaseRuntime(owner, source);
                const code = try owner.encodeRuntime(source, proof.a);
                const root = executable.producer.authored.identity;
                const runtime = try host.admitRuntime(self.allocator, code, root);
                defer types.releaseRuntime(host, runtime);
                const program = try store(self).object(proof.a, image, null);
                const prepared = try host.prepareWithRuntime(
                    self.allocator,
                    program,
                    runtime,
                    .{ .approved_roots = &.{root} },
                );
                defer types.releasePrepared(host, prepared);
                return host.restore(prepared, self.allocator, checkpoint, executable.producer);
            }

            fn open(proof: *const Proof, image: state.Reference, key: state.Digest) !?*Pending {
                const self = proof.service;
                const owner = self.recordingHost();
                const executable = try Controller.prepareController(
                    self,
                    proof.a,
                    proof.parent.id,
                    image,
                    proof.parent.controller_runtime,
                    if (proof.protected) .all else .authored,
                ) orelse return null;
                defer types.releasePrepared(owner, executable.prepared);
                const bytes = try store(self).object(proof.a, proof.initial.checkpoint, null);
                const sliced = executable.sliced();
                const host = if (sliced) try kosmos.Host.createWithChecks(
                    self.allocator,
                    .{ .prepared = 1, .resident = 1, .runtime = 1 },
                    self.roots.checks(),
                ) else owner;
                errdefer if (sliced) destroyHost(host);
                const resident = if (sliced)
                    try proof.restoreSliced(host, image, executable, bytes)
                else
                    try host.restore(
                        executable.prepared,
                        self.allocator,
                        bytes,
                        executable.producer,
                    );
                errdefer host.discardResident(resident) catch @panic("invalid preview candidate");
                if (sliced) try host.beginAdvance(
                    resident,
                    Cleanup.superseded,
                    Cleanup.residual_quantum,
                );
                const turn = try self.allocator.create(Pending);
                turn.* = .{
                    .allocator = self.allocator,
                    .host = host,
                    .resident = resident,
                    .key = key,
                    .phase = if (sliced) .rebound else .immediate,
                };
                return turn;
            }

            fn advance(proof: *const Proof, held: *?*Pending) !Result {
                const self = proof.service;
                const a = proof.a;
                const binding = try Controller.controllerBinding(
                    self,
                    a,
                    proof.parent,
                    proof.initial.predecessor,
                );
                const key = proof.identity(binding.image);
                if (held.*) |turn| {
                    if (!types.same(&turn.key, &key)) return error.CorruptState;
                    const runtime = try Controller.controllerRuntime(
                        self,
                        a,
                        proof.parent.id,
                        binding.image,
                        proof.parent.controller_runtime,
                    );
                    types.releaseRuntime(self.recordingHost(), runtime);
                } else held.* = try proof.open(binding.image, key) orelse return .permitted;
                const turn = held.*.?;
                const limit = try store(self).database.blobLimit();
                const cut = if (turn.phase == .immediate)
                    try publish(turn, a, Cleanup.superseded)
                else
                    try Guest.sliceTurn(turn.host, turn.resident, a) orelse return .pending;
                const outcome = try validate(self, a, cut, limit) orelse return .refused;
                if (!proof.protected) return .permitted;
                if (turn.phase == .answer) return finished(outcome);
                if (outcome != .requested) return .refused;
                const bytes = try proof.answer(outcome.requested.request) orelse return .refused;
                if (bytes.len > limit) return .refused;
                const control: data.invocation.Control = .{ .reply = bytes };
                if (turn.phase == .immediate) {
                    const reply = try publish(turn, a, control);
                    return finished(try validate(self, a, reply, limit) orelse return .refused);
                }
                try turn.host.beginAdvance(turn.resident, control, Cleanup.residual_quantum);
                turn.phase = .answer;
                return .pending;
            }

            fn answer(proof: *const Proof, encoded: []const u8) !?[]const u8 {
                var request = try data.invocation.decode(data.invocation.Request, proof.a, encoded);
                defer request.deinit();
                if (!Cleanup.sameRebound(proof.original, request.value)) return null;
                const reply = try Obligation.answer(
                    proof.service,
                    proof.a,
                    proof.parent,
                    proof.initial,
                    proof.interaction,
                    proof.interaction.model.?,
                    request.value,
                );
                return try data.invocation.encodeOwned(data.invocation.Result, proof.a, reply);
            }
        };

        fn finished(outcome: data.invocation.Outcome) Result {
            return if (outcome == .cancelled or outcome == .failed) .permitted else .refused;
        }

        fn publish(
            turn: *Pending,
            a: std.mem.Allocator,
            control: data.invocation.Control,
        ) !kosmos.Publication {
            return turn.host.publish(
                turn.resident,
                .{ .encoded = a },
                control,
                .{ .quantum = Cleanup.residual_quantum, .checkpoint = .receipt },
            );
        }

        fn validate(
            self: *Self,
            a: std.mem.Allocator,
            published: kosmos.Publication,
            limit: usize,
        ) !?data.invocation.Outcome {
            const receipt = published.checkpoint orelse return null;
            defer self.allocator.free(receipt.state);
            if (published.outcome.encoded.len > limit or receipt.state.len > limit) return null;
            const outcome = (try data.invocation.decode(
                data.invocation.Outcome,
                a,
                published.outcome.encoded,
            )).value;
            if (outcome == .needs_capacity or outcome == .completed) return null;
            Checkpoint.validateCancellation(a, .{
                .cancellation_applied = true,
                .cancellation = @as(?state.Reason, .{ .bytes = Cleanup.superseded.cancel.text }),
            }, outcome, receipt.state) catch |err| switch (err) {
                error.InvalidArchive => return null,
                else => return err,
            };
            return outcome;
        }
    };
}
