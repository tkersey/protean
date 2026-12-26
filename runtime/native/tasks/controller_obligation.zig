const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const Cleanup = @import("../store.zig").Cleanup;
const same = @import("types.zig").same;
const Request = data.invocation.Request;
const Pending = occurrence.Occurrence;
const controller = contracts.controller;

const Origin = struct {
    interaction: state.Digest,
    controller: state.Digest,
    original_model: state.Digest,
    context: state.ControllerContext,
};

pub const Proof = union(enum) {
    offer,
    model: ?Origin,
    handoff,

    pub fn context(proof: Proof) ?state.ControllerContext {
        if (proof != .model) return null;
        return (proof.model orelse return null).context;
    }
};

const Stage = enum { offer, model, handoff };
const Edge = struct {
    before: state.ResidualPublication,
    issued: Pending,
    adjacent: bool,
};
const Chain = struct {
    previous: ?Edge = null,
    current: Edge,
};

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const store = @import("lifecycle.zig").Operations(Types, Self).store;
        const read = @import("records.zig").Operations(Types, Self).read;
        const Protocol = @import("controller_protocol.zig").Operations(Types, Self);

        pub fn lookup(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: Pending,
        ) !?Proof {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const found = try identify(self, arena.allocator(), parent, pending);
            return (found orelse return null).proof;
        }

        pub fn reply(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: Pending,
        ) !data.invocation.Result {
            return try pendingReply(self, a, parent, pending) orelse error.InvalidRecord;
        }

        pub fn pendingReply(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: Pending,
        ) !?data.invocation.Result {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            const found = try identify(self, scratch, parent, pending) orelse return null;
            if (found.proof == .model) return null;
            const request = try decodeRequest(self, scratch, pending);
            const ordinary = try Protocol.controllerReply(self, scratch, parent, pending, request);
            const bytes = switch (found.proof) {
                .offer => ordinary,
                .handoff => found.value orelse return error.InvalidRecord,
                .model => unreachable,
            };
            return .{ .request_identity = pending.request, .value = try a.dupe(u8, bytes) };
        }

        const Identified = struct { proof: Proof, value: ?[]const u8 = null };

        fn classify(request: Request) ?Stage {
            const name = request.binding.semantic_identity;
            if (same(name, controller.effect_prefix ++ "deliberate")) return .model;
            if (same(name, controller.handoff_identity)) return .handoff;
            if (same(name, controller.offer_identity)) return .offer;
            return null;
        }

        fn decodeRequest(self: *Self, a: std.mem.Allocator, pending: Pending) !Request {
            const bytes = try store(self).object(a, pending.request_object, null);
            const request = (try data.invocation.decode(Request, a, bytes)).value;
            if (!contracts.eql(request.request_identity, pending.request))
                return error.InvalidRecord;
            return request;
        }

        fn identify(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: Pending,
        ) !?Identified {
            const id = pending.residual orelse return null;
            if (pending.work != null or !contracts.eql(parent.id, pending.task)) return null;
            const request = try decodeRequest(self, a, pending);
            const kind = classify(request) orelse return null;
            const row = (try read(self, a, .controller_residual, id, parent.id)).value;
            if (!row.cancellation_applied or !contracts.eql(row.id, id)) return null;
            const op = (try read(self, a, .controller_succession, row.succession, parent.id)).value;
            if (op.phase != .activated or !contracts.eql(op.id, row.succession) or
                !contracts.eql(op.task, parent.id) or !contracts.eql(op.residual, id) or
                !contracts.eql(op.predecessor, row.controller) or
                !contracts.eql(op.checkpoint, row.initial_checkpoint)) return null;
            const chain = try trace(self, op, pending) orelse return null;
            if (kind == .offer) return .{ .proof = .offer };
            const edge = chain.current;
            if (!edge.before.value.cancellation_applied)
                return inherited(self, a, parent, op, edge, request, kind);
            const prior = try delivered(self, edge) orelse return null;
            if (kind == .model) {
                const payload = try offered(self, a, prior) orelse return null;
                if (!same(payload, request.binding.payload)) return null;
                return .{ .proof = .{ .model = null } };
            }
            const previous = chain.previous orelse return null;
            if (!contracts.eql(previous.issued.id, prior.id)) return null;
            const model = try decodeRequest(self, a, prior);
            if (classify(model) != .model) return null;
            const payload = if (previous.before.value.cancellation_applied)
                try offered(self, a, try delivered(self, previous) orelse return null) orelse
                    return null
            else blk: {
                const proof = try inherited(self, a, parent, op, previous, model, .model) orelse
                    return null;
                if (proof.proof != .model) return null;
                break :blk model.binding.payload;
            };
            if (!same(payload, model.binding.payload)) return null;
            const response = try admitted(self, a, parent.id, prior.id);
            return .{ .proof = .handoff, .value = try handoff(
                a,
                request,
                payload,
                response,
                op.id,
            ) };
        }

        fn inherited(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            op: state.ControllerSuccession,
            edge: Edge,
            request: Request,
            kind: Stage,
        ) !?Identified {
            if (!edge.adjacent) return null;
            const prior = edge.before.occurrence orelse return null;
            const db = store(self);
            if (!try Cleanup.protectedAt(db, edge.before.value, prior) or
                !Cleanup.sameRebound(try decodeRequest(self, a, prior), request)) return null;
            const offer = try Cleanup.inherited(db, edge.before.value.retained(), prior, op) orelse
                return null;
            try Cleanup.replayCancellation(db, prior);
            const original = offer.model orelse return null;
            if (kind == .handoff and contracts.eql(offer.handoff, prior.id)) {
                const payload = try answer(self, a, parent, op, offer, original, request);
                return .{ .proof = .handoff, .value = payload.value };
            }
            if (kind != .model or !contracts.eql(original, prior.id)) return null;
            const payload = try db.object(a, offer.offered, null);
            if (!same(payload, request.binding.payload)) return null;
            return .{ .proof = .{ .model = .{
                .interaction = offer.id,
                .controller = offer.controller,
                .original_model = original,
                .context = .{
                    .epoch = offer.epoch,
                    .event_cut = offer.event_cut,
                    .next_message = offer.next_message,
                    .overlay = offer.overlay,
                },
            } } };
        }

        fn trace(
            self: *Self,
            op: state.ControllerSuccession,
            pending: Pending,
        ) !?Chain {
            const at = op.activation_event orelse return null;
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body " ++
                    "WHERE e.task=? AND e.seq>=? ORDER BY e.seq DESC",
                &.{ .{ .blob = &op.task }, .{
                    .integer = std.math.cast(i64, at) orelse return error.InvalidRecord,
                } },
            );
            defer query.deinit();
            var later: ?Pending = null;
            var adjacent = true;
            var result: ?Chain = null;
            var target = pending;
            target.state = .ready;
            while (try query.step() == .row) {
                var event = try contracts.decodeBorrowed(
                    state.Event,
                    self.allocator,
                    try query.bytes(0),
                );
                defer event.deinit();
                for (event.value.subject_publications.items) |subject| {
                    const item = subject.residualOf() orelse continue;
                    if (!contracts.eql(item.value.id, pending.residual.?)) continue;
                    if (!contracts.eql(item.value.succession, op.id)) return null;
                    if (later) |issued| {
                        if (item.occurrence == null and item.value.current_occurrence == null and
                            item.value.cancellation_applied and
                            (item.value.outcome_kind == .progressed or
                                item.value.outcome_kind == .yielded))
                        {
                            adjacent = false;
                            continue;
                        }
                        if (!contracts.eql(item.value.current_occurrence, issued.id)) {
                            const edge: Edge = .{
                                .before = item,
                                .issued = issued,
                                .adjacent = adjacent,
                            };
                            if (result) |*chain| {
                                chain.previous = edge;
                                return result;
                            }
                            result = .{ .current = edge };
                            if (!item.value.cancellation_applied) return result;
                        }
                    }
                    later = null;
                    adjacent = true;
                    if (event.value.kind != .workspace_progress or
                        !item.value.cancellation_applied) continue;
                    const current = item.occurrence orelse continue;
                    if (current.state != .ready or
                        !contracts.eql(item.value.current_occurrence, current.id)) continue;
                    if (result != null or contracts.eql(target, current)) later = current;
                }
            }
            return result;
        }

        fn delivered(self: *Self, edge: Edge) !?Pending {
            const prior = edge.before.occurrence orelse return null;
            if (prior.state != .settled_reply or
                !contracts.eql(prior.residual, edge.issued.residual)) return null;
            try Cleanup.replayAdvance(store(self), edge.before.value, prior, .{
                .reply = prior.state.settled_reply.reply,
            }, true);
            return prior;
        }

        fn offered(self: *Self, a: std.mem.Allocator, prior: Pending) !?[]const u8 {
            if (classify(try decodeRequest(self, a, prior)) != .offer) return null;
            return try admitted(self, a, prior.task, prior.id);
        }

        fn admitted(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            id: state.Digest,
        ) ![]const u8 {
            const issued = (try read(self, a, .occurrence, id, task)).value;
            if (issued.state != .admitted or issued.state.admitted != .reply or
                !contracts.eql(issued.id, id)) return error.InvalidRecord;
            const bytes =
                try store(self).acquiredObject(a, issued.state.admitted.reply.reply, null);
            const result = (try data.invocation.decode(data.invocation.Result, a, bytes)).value;
            if (!contracts.eql(issued.request, result.request_identity)) return error.InvalidRecord;
            return result.value;
        }

        pub fn answer(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            op: state.ControllerSuccession,
            interaction: state.ControllerInteraction,
            model: state.Digest,
            request: Request,
        ) !data.invocation.Result {
            const payload = try store(self).object(a, interaction.offered, null);
            const response = try admitted(self, a, parent.id, model);
            return .{
                .request_identity = request.request_identity,
                .value = try handoff(
                    a,
                    request,
                    payload,
                    response,
                    if (op.operator_admission == null) null else op.id,
                ),
            };
        }

        fn handoff(
            a: std.mem.Allocator,
            request: Request,
            input: []const u8,
            response: []const u8,
            superseded: ?state.Digest,
        ) ![]const u8 {
            const payload = request.binding.payload;
            if (classify(request) != .handoff or payload.len < input.len or
                !same(payload[0..input.len], input) or !same(payload[input.len..], response))
                return error.InvalidRecord;
            const diagnostic: ?controller.Diagnostic = if (superseded) |id| .{
                .operation = id,
                .code = .{ .bytes = "ControllerSuperseded" },
                .observation = .{ .bytes = "Controller superseded" },
            } else null;
            const suffix = try contracts.encodeOwned(?controller.Diagnostic, a, diagnostic);
            defer a.free(suffix);
            return std.mem.concat(a, u8, &.{ response, suffix });
        }
    };
}
