const Cleanup = @import("../store.zig").Cleanup;
const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const evaluator = @import("protean_evaluator");
const json = @import("../json.zig");
const values = @import("../values.zig");
const workspace = @import("../workspace_state.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const task_types = @import("types.zig");
const OccurrenceSubject = task_types.OccurrenceSubject;
const Step = task_types.Step;
const name = task_types.name;
const same = task_types.same;
const root_turns = @import("../root_turns.zig");
const certification = @import("../certification.zig");
const cuts = @import("certified_publication.zig");
const turn_verdict = @import("turn_verdict.zig");
const denial = @import("request_stage.zig").rootHoldReason;

const PreparedRequest = struct {
    bytes: []const u8,
    decoded: data.invocation.Request,
    image: state.Reference,
};

fn PreparedRoot(comptime Types: type) type {
    return union(state.Outcome) {
        progressed,
        yielded,
        requested: PreparedRequest,
        completed: struct { bytes: []const u8, output: *const Types.Output },
        failed: *const Types.Failure,
        cancelled,
    };
}

const Publish = opaque {};

pub fn publishes(comptime T: type) bool {
    return T == Publish;
}

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const ControllerProtocol = @import("controller_protocol.zig").Operations(Types, Self);
        const Residuals = @import("controller_residuals.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Messages = @import("messages.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Contexts = @import("workspace_contexts.zig").Operations(Types, Self);
        const control_ops = @import("workspace_control.zig").Operations(Types, Self);
        const Observations = @import("workspace_observations.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Refusals = turn_verdict.Operations(Types, Self);
        const publication_ops = @import("workspace_publication.zig").Operations(Types, Self);
        const blocked = Messages.blocked;
        const canonicalBounded = json.canonicalBounded;
        const controllerRequest = ControllerProtocol.controllerRequest;
        const decodeOwned = contracts.decodeOwned;
        const event = Records.event;
        const hasLocalCustody = Lifecycle.hasLocalCustody;
        const messageEvent = Records.messageEvent;
        const persist = Records.persist;
        const publicationEvent = Records.publicationEvent;
        const putRootOperation = Controller.putRootOperation;
        const record = Records.record;
        const release = Lifecycle.release;
        const residualProgressEvent = Residuals.residualProgressEvent;
        const retainedWorkspaceWork = Programs.retainedWorkspaceWork;
        const rootConsumed = Controller.rootConsumed;
        const rootIdentity = Controller.rootIdentity;
        const rootImage = Controller.rootImage;
        const rootProgramIdentity = Controller.rootProgramIdentity;
        const rootRouteImage = Controller.rootRouteImage;
        const runnableRemove = Scheduling.runnableRemove;
        const store = Lifecycle.store;
        const persistTransition = Records.persistTransition;
        const subjectPublicationEvent = Records.subjectPublicationEvent;
        const subjectRemove = Scheduling.subjectRemove;
        const task = Tasks.task;
        const taskCleanupComplete = Tasks.taskCleanupComplete;
        const toJson = values.toJson;
        const unclaim = Scheduling.unclaim;
        const workspaceContentCustody = Programs.workspaceContentCustody;
        const findCandidateRow = Observations.findCandidateRow;
        const findRuntimeRow = Programs.findRuntimeRow;
        const workspaceIds = Recovery.workspaceIds;
        const workspaceProgram = Programs.workspaceProgram;
        const workspaceValueReference = Contexts.workspaceValueReference;
        const workspaceWork = Programs.workspaceWork;
        const writeWorkspaceWork = publication_ops.writeWorkspaceWork;
        const equal = std.meta.eql;
        pub fn pumpRoot(self: *Self, a: std.mem.Allocator, initial: state.Task) anyerror!Step {
            if (initial.cancellation == null) try Observations.requireRuntimePolicy(
                self,
                a,
                initial.id,
                initial.controller_runtime,
            );
            var latest = initial;
            const root = switch (try Lifecycle.acquireRootTurn(self, a, &latest)) {
                .ready => |ready| ready,
                .refused => |step| return step,
            };
            var decoded = try decodeOwned(
                data.invocation.Control,
                a,
                self.residents.active.?.root_control orelse return error.CorruptState,
            );
            defer decoded.deinit();
            const control = decoded.value;
            _ = try rootConsumed(self, a, latest, control);
            const stepped = try root.stepped(a) orelse {
                self.residents.active.?.advanced = true;
                return .progressed;
            };
            const publication = switch (stepped) {
                .turned => |turned_value| turned_value,
                .refused => |refused| return refuseRoot(self, a, latest, refused, control),
            };
            self.allocator.free(self.residents.active.?.root_control.?);
            self.residents.active.?.root_control = null;
            return finishRoot(self, a, latest, root, control, publication);
        }
        fn gateRoot(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            root: *evaluator.Root,
            publication: evaluator.Turned,
            decided: *cuts.Decided,
            control: data.invocation.Control,
        ) !cuts.Decision {
            const requested = if (decided.outcome) |held| held.value == .requested else false;
            const journal = store(self);
            const inspect = try journal.root_stages.contains(journal, initial.id) or
                (requested and publication.certified != null and self.certifier != null and
                    self.certifier.?.holds(initial.id));
            return cuts.beginCut(Types, self, a, .{ .task = initial.id }, null, .{
                .checkpoint = publication.checkpoint,
                .outcome = publication.outcome,
                .certified = publication.certified,
            }, false, if (inspect) .{
                .revision = initial.execution_revision,
                .control = evaluator.recordDigest(data.invocation.Control, control),
                .control_revision = initial.revision,
                .cancel = control == .cancel or initial.cancellation_applied,
            } else null, try root.source(), decided);
        }
        fn finishRoot(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            root: *evaluator.Root,
            control: data.invocation.Control,
            publication: evaluator.Turned,
        ) anyerror!Step {
            std.debug.assert(self.residents.active.?.driver.root == root);
            std.debug.assert(self.residents.active.?.root_control == null);
            const encoded = publication.outcome;
            defer a.free(encoded);
            // Kosmos may now be ahead of storage. Any failure below fences all
            // further effects; restart uses the old checkpoint and saved reply.
            const fallback = Refusals.guardPublication(self);
            errdefer fallback.failed();
            try probeRootDrive(self);
            var checked: cuts.Result(Types) = .{};
            defer checked.deinit();
            var decided = try cuts.decideRoot(Types, self, a, .{
                .outcome = encoded,
                .checkpoint = publication.checkpoint,
                .certified = publication.certified,
                .owned = publication.owned,
            }, &checked, initial, control);
            defer decided.deinit();
            const ending = if (decided.outcome) |held| endingOf(held.value) else .retire;
            const validation = prepareRootPublication(self, a, initial, &decided, &checked);
            var gated = try gateRoot(self, a, initial, root, publication, &decided, control);
            defer gated.deinit();
            defer store(self).rollback();
            const cert = publication.certified;
            const cut = switch (gated) {
                .release => |released| released,
                .restart => return restartRoot(self, a, initial, root, ending, cert),
                .retry => return retryRoot(self, a, initial.id, root, ending, cert),
                .hold => |b| return rejectRoot(self, a, initial, root, control, ending, denial(b)),
                .refused => |cut_refused| {
                    var refused = cut_refused;
                    if (refused.settles())
                        refused.settlement = root.rejected(publication.certified);
                    return refuseRoot(self, a, initial, refused, control);
                },
            };
            const prepared = validation catch |err| {
                if (err != error.InvalidResultReference) return err;
                const reason = "InvalidResultReference";
                return rejectRoot(self, a, initial, root, control, .close, reason);
            };
            return publishRootCut(
                self,
                a,
                initial,
                root,
                control,
                publication,
                prepared,
                .{
                    .cancellation_applied = cut.decided.cancellation_applied,
                    .certified = cut.publication.certified,
                    .source = try root.source(),
                    .held = cut.comparison,
                },
            );
        }
        fn probeRootDrive(self: *Self) !void {
            if (comptime @import("builtin").is_test) if (self.root_drive_probe) |probe| try probe();
        }
        fn refuseRoot(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            refused: evaluator.Driver.Refused,
            control: data.invocation.Control,
        ) !Step {
            const subject: workspace.Subject = .{ .task = initial.id };
            const cancel = control == .cancel;
            return (try Refusals.refuseCut(self, a, subject, refused, cancel, .{})).step;
        }
        fn prepareRootPublication(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            decided: *const cuts.Decided,
            checked: *const cuts.Result(Types),
        ) !PreparedRoot(Types) {
            if (decided.cause != null) return error.InvalidState;
            const outcome = decided.outcome orelse return error.InvalidState;
            switch (outcome.value) {
                .progressed => return .progressed,
                .yielded => return .yielded,
                .cancelled => return .cancelled,
                .requested => |pending| return .{ .requested = .{
                    .bytes = pending.request,
                    .decoded = (decided.request orelse return error.InvalidState).value,
                    .image = try rootImage(self, a, initial),
                } },
                .completed => |bytes| {
                    const held = if (checked.output) |*v| v else return error.InvalidState;
                    try validateResult(self, Types.Output, a, initial, held.value);
                    return .{ .completed = .{ .bytes = bytes, .output = &held.value } };
                },
                .failed => {
                    const held = if (checked.failure) |*v| v else return error.InvalidState;
                    try validateResult(self, Types.Failure, a, initial, held.value);
                    return .{ .failed = &held.value };
                },
                .needs_capacity => return error.InvalidState,
            }
        }
        pub fn retireQuestion(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            prior: occurrence.Occurrence,
        ) !void {
            const question_id: ?state.Digest = switch (prior.state.admitted) {
                .reply => |acquired| if (acquired.answer) |answer| answer.question else null,
                .cancelled => |waiting| if (waiting) |question| question.question else null,
                .disposed, .cancelled_unknown => null,
            };
            if (question_id) |id| {
                var saved = try record(self, state.Question, a, "question", id, task_id);
                defer saved.deinit();
                saved.value.retired = true;
                try store(self).putRecord(state.Question, "question", id, task_id, saved.value);
            }
        }
        fn consumeRootOccurrence(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            prior: occurrence.Occurrence,
        ) !void {
            try retireQuestion(self, a, value.id, prior);
            if (value.messages.items.len != 0) {
                const message_id = value.messages.items[0];
                var saved =
                    try record(self, state.Message, a, "message", message_id, value.id);
                defer saved.deinit();
                if (saved.value.disposition == .acquired and
                    saved.value.occurrence != null and
                    same(&saved.value.occurrence.?, &prior.id))
                {
                    saved.value.disposition = .consumed;
                    try store(self).putRecord(
                        state.Message,
                        "message",
                        message_id,
                        value.id,
                        saved.value,
                    );
                    value.messages.items = value.messages.items[1..];
                    try messageEvent(self, a, value, .message_consumed, saved.value);
                }
            }
        }
        fn publishRootRequest(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            prepared: PreparedRequest,
        ) !void {
            const request = prepared.decoded;
            var id: state.Digest = undefined;
            try self.io.randomSecure(&id);
            _ = try store(self).issue(Publish, .{
                .id = id,
                .task = value.id,
                .request = request.request_identity,
            }, prepared.bytes);
            const interaction =
                try controllerRequest(self, a, value.*, id, request);
            try store(self).createRecord(
                workspace.ExecutionRoute,
                "execution_route",
                id,
                value.id,
                .{
                    .id = id,
                    .task = value.id,
                    .work = null,
                    .image = prepared.image,
                    .program_identity = request.binding.program_identity,
                    .controller = value.controller,
                    .controller_epoch = value.controller_epoch,
                    .interaction = interaction,
                },
            );
            value.current_occurrence = id;
        }
        fn publishRootOutcome(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            prepared: PreparedRoot(Types),
        ) !void {
            value.outcome_kind = std.meta.activeTag(prepared);
            switch (prepared) {
                .progressed, .yielded => {},
                .requested => |request| try publishRootRequest(self, a, value, request),
                .completed => |result| {
                    value.result = try store(self).putObject(result.bytes);
                    try clientResult(
                        self,
                        Types.Output,
                        a,
                        value,
                        Types.output_schema_id,
                        result.output.*,
                    );
                    try event(self, value, .completed, "{}");
                },
                .failed => |failure| {
                    value.result = value.outcome;
                    try clientResult(
                        self,
                        Types.Failure,
                        a,
                        value,
                        Types.failure_schema_id,
                        failure.*,
                    );
                    try event(self, value, .failed, "{}");
                },
                .cancelled => {
                    value.result = value.outcome;
                    try event(self, value, .cancelled, "{}");
                },
            }
        }
        fn retireRootMessages(self: *Self, a: std.mem.Allocator, value: *state.Task) !void {
            value.schedule = .parked;
            for (value.messages.items) |id| {
                var saved = try record(self, state.Message, a, "message", id, value.id);
                defer saved.deinit();
                saved.value.disposition = .not_consumed;
                try store(self).putRecord(state.Message, "message", id, value.id, saved.value);
                try messageEvent(self, a, value, .message_not_consumed, saved.value);
            }
            value.messages.items = &.{};
        }
        fn settleTerminalRoot(self: *Self, a: std.mem.Allocator, value: state.Task) !void {
            runnableRemove(self, value.id);
            const children = try workspaceIds(self, a, value.id);
            defer a.free(children);
            for (children) |child_id| {
                if (!try hasLocalCustody(self, a, value.id, child_id)) continue;
                var child = try workspaceWork(self, a, value.id, child_id);
                defer child.deinit();
                if (child.value.cancellation == null and !child.value.terminal()) {
                    try control_ops.parkWorkspaceOnClose(self, a, value.id, child_id);
                    subjectRemove(self, .{ .task = value.id, .work = child_id });
                }
            }
            if (try taskCleanupComplete(self, a, value)) unclaim(self, value.id);
        }
        fn publishRootCut(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            root: *evaluator.Root,
            control: data.invocation.Control,
            publication: evaluator.Turned,
            prepared: PreparedRoot(Types),
            settled: Settled,
        ) !Step {
            var value = initial;
            value.revision = try std.math.add(u64, value.revision, 1);
            value.execution_revision = try std.math.add(u64, value.execution_revision, 1);
            value.current_occurrence = null;
            value.schedule = .active;
            value.blocker = null;
            value.cancellation_applied = settled.cancellation_applied;
            const published = try store(self).advance(
                Publish,
                .{ .task = value.id },
                initial.checkpoint,
                control,
                occurrence.controlOf(control),
                publication,
            );
            value.checkpoint = published.checkpoint;
            value.outcome = published.outcome;
            try publishExecution(self, initial, &value);
            const terminal = endingOf(prepared) == .close;
            try settleCertification(self, value, settled);
            // Terminal state has no remaining guest cleanup. Its checkpoint
            // and outcome are now owned by the transaction, so release the
            // physical evaluator before materializing potentially much larger
            // client JSON. Failure below still fences the uncommitted owner;
            // restart uses the prior durable cut and acquired reply.
            if (terminal) {
                std.debug.assert(self.residents.active.?.driver.root == root);
                try release(self, a, .close);
            }
            if (published.consumed) |prior| try consumeRootOccurrence(self, a, &value, prior);
            try publishRootOutcome(self, a, &value, prepared);
            if (value.terminal()) try retireRootMessages(self, a, &value);
            try putRootOperation(self, a, .{
                .id = rootIdentity(value.id),
                .task = value.id,
                .execution_revision = value.execution_revision,
                .pending = null,
            });
            const transition: @import("records.zig").Transition = switch (prepared) {
                .requested, .progressed => .root_cut,
                .completed, .failed, .cancelled => .root_terminal,
                else => .{ .durable = "world.advance" },
            };
            try persistTransition(self, a, value, initial.revision, transition, .preserve, &.{});
            if (published.consumed) |prior|
                self.namespace.services.expireRootWait(self.runnable, &prior);
            if (self.residents.active) |*active| {
                active.outer_operation = null;
                active.execution_revision = value.execution_revision;
                active.driver.revise(try std.math.add(u64, value.execution_revision, 1));
            }
            if (value.terminal()) try settleTerminalRoot(self, a, value);
            return .progressed;
        }
        fn publishExecution(self: *Self, initial: state.Task, value: *state.Task) !void {
            try subjectPublicationEvent(
                self,
                value,
                .execution,
                "{}",
                &.{},
                &.{},
                null,
                null,
                .{
                    .before = .from(initial),
                    .outcome = .{ .committed = .from(value.*) },
                },
            );
        }
        const Settled = struct {
            cancellation_applied: bool,
            certified: ?evaluator.Certified,
            source: evaluator.Source,
            held: ?certification.Held,
        };
        fn settleCertification(
            self: *Self,
            value: state.Task,
            settled: Settled,
        ) !void {
            const owner = self.certifier orelse return;
            try owner.settle(
                .{ .task = value.id },
                value.execution_revision,
                settled.certified,
                settled.source,
                settled.held,
            );
        }
        fn endingOf(outcome: anytype) task_types.Release {
            return switch (outcome) {
                .completed, .failed, .cancelled => .close,
                else => .retire,
            };
        }
        fn releaseRoot(
            self: *Self,
            a: std.mem.Allocator,
            root: *evaluator.Root,
            ending: task_types.Release,
        ) !void {
            std.debug.assert(self.residents.active.?.driver.root == root);
            std.debug.assert(self.residents.active.?.root_control == null);
            try release(self, a, ending);
        }
        fn syncRootDrop(
            self: *Self,
            task_id: state.TaskId,
            certified: ?evaluator.Certified,
        ) !void {
            const owner = self.certifier orelse return;
            const dropped = if (certified) |held| held.droppedOmission() else null;
            const recaptured = if (certified) |held| held.evidence() != null else false;
            try owner.syncPendingDrop(.{ .task = task_id }, dropped, recaptured);
        }
        fn retryRoot(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            root: *evaluator.Root,
            ending: task_types.Release,
            certified: ?evaluator.Certified,
        ) !Step {
            try syncRootDrop(self, task_id, certified);
            try releaseRoot(self, a, root, ending);
            return Scheduling.retryComparison(self, .{ .task = task_id });
        }
        fn restartRoot(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            root: *evaluator.Root,
            ending: task_types.Release,
            certified: ?evaluator.Certified,
        ) !Step {
            try syncRootDrop(self, initial.id, certified);
            try releaseRoot(self, a, root, ending);
            var saved = try Controller.rootOperation(self, a, initial);
            defer if (saved) |*held| held.deinit();
            const live_dropped = if (certified) |held| held.droppedOmission() else null;
            if (saved) |held| if (held.value.pending != null) {
                _ = try Lifecycle.restartRetained(self, a, initial, held.value, live_dropped);
            };
            return .progressed;
        }
        fn rejectRoot(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            root: *evaluator.Root,
            control: data.invocation.Control,
            ending: task_types.Release,
            reason: []const u8,
        ) !Step {
            store(self).rollback();
            try releaseRoot(self, a, root, ending);
            var value = initial;
            value.revision = try std.math.add(u64, value.revision, 1);
            value.blocker = .denied;
            value.schedule = .parked;
            var saved = try Controller.rootOperation(self, a, initial);
            defer if (saved) |*held| held.deinit();
            const kept: ?state.RootOperation = if (saved) |held|
                if (held.value.execution_revision == value.execution_revision) held.value else null
            else
                null;
            var operation: state.RootOperation = .{
                .id = rootIdentity(value.id),
                .task = value.id,
                .execution_revision = value.execution_revision,
                .pending = null,
                .cut = if (kept) |row| row.cut else null,
                .floor = if (kept) |row|
                    try Refusals.floorOf(self, a, row.floor, row.pending)
                else
                    null,
            };
            const had_refusal = operation.cut != null and operation.cut.?.class != null;
            const turn: turn_verdict.Turn = .{ .root = &operation };
            const ends = operation.cut != null and
                try Refusals.cancellationTakesOver(self, a, value, control, kept.?.pending);
            try store(self).begin();
            defer store(self).rollback();
            if (self.certifier) |owner| try owner.clearPendingDrop(.{ .task = initial.id });
            const detail = try std.fmt.allocPrint(a, "{{\"reason\":\"{s}\"}}", .{reason});
            defer a.free(detail);
            try event(self, &value, .blocked, detail);
            var previous = initial.revision;
            if (ends) {
                try store(self).putTask(value, previous);
                previous = value.revision;
                value.revision = try std.math.add(u64, previous, 1);
                try turn_verdict.abandon(&value, turn, operation.floor);
                try Refusals.cancelRoot(self, a, &value, &operation, had_refusal);
            } else try putRootOperation(self, a, operation);
            try persist(self, a, value, previous, "task.blocked", .preserve);
            runnableRemove(self, value.id);
            return .waiting;
        }
        fn clientResult(
            self: *Self,
            comptime T: type,
            a: std.mem.Allocator,
            value: *state.Task,
            schema_id: []const u8,
            result: T,
        ) !void {
            const bytes = try canonicalBounded(
                self.allocator,
                try toJson(T, a, result),
                try store(self).database.blobLimit(),
            );
            defer self.allocator.free(bytes);
            value.client_result = try store(self).putObject(bytes);
            if (bytes.len > 60 * 1024) {
                var id: state.Digest = undefined;
                try self.io.randomSecure(&id);
                const artifact: state.Artifact = .{
                    .id = id,
                    .task = value.id,
                    .value = value.client_result.?,
                    .media_type = .{ .bytes = "application/json" },
                    .schema_id = try name(schema_id),
                };
                try store(self).createRecord(state.Artifact, "artifact", id, value.id, artifact);
                value.result_artifact = id;
            }
        }
        const ResultAdmission = resultAdmissionType();
        fn resultAdmissionType() type {
            return struct {
                service: *Self,
                allocator: std.mem.Allocator,
                task: state.TaskId,
                profile: state.Digest,

                pub fn projected(this: @This(), reference: anytype, identity: []const u8) ![]u8 {
                    const host = this.service;
                    const a = this.allocator;
                    const owners =
                        try store(host).projectionOwners(a, this.task, reference.digest);
                    defer a.free(owners);
                    var parent = try task(host, a, this.task);
                    defer parent.deinit();
                    for (owners) |owner| {
                        if (owner.object.bytes != reference.bytes) continue;
                        var attempt = try Records.read(host, a, .attempt, owner.attempt, this.task);
                        defer attempt.deinit();
                        if (!equal(
                            attempt.value.profile,
                            parent.value.profile,
                        )) return error.CorruptState;
                        const bytes =
                            try store(host).object(a, attempt.value.request, null);
                        defer a.free(bytes);
                        var request = try data.invocation.decode(data.invocation.Request, a, bytes);
                        defer request.deinit();
                        var pending = try Records.read(
                            host,
                            a,
                            .occurrence,
                            attempt.value.occurrence,
                            this.task,
                        );
                        defer pending.deinit();
                        const entry = try host.handlers.resolve(
                            request.value,
                            try occurrenceImage(host, a, parent.value, pending.value),
                        );
                        if (same(
                            entry.declaration.identity,
                            identity,
                        )) return store(host).object(a, owner.object, null);
                    }
                    return error.InvalidResultReference;
                }
                pub fn workspaceReference(
                    this: @This(),
                    ref: wc.Ref,
                    kind: @FieldType(wc.Ref, "kind"),
                ) !void {
                    const id = wp.identity(ref, kind) catch return error.InvalidResultReference;
                    const a = this.allocator;
                    const host = this.service;
                    if (kind == .program) {
                        try this.requireContentRecord("workspace_program", id);
                        var program = try workspaceProgram(host, a, this.task, id);
                        defer program.deinit();
                        return;
                    }
                    switch (try ref.evidenceKind()) {
                        .value => {
                            try this.requireContentRecord("workspace_value", id);
                            _ = try workspaceValueReference(host, a, this.task, ref);
                        },
                        .runtime => {
                            var row = (findRuntimeRow(host, a, this.task, id) catch |err|
                                switch (err) {
                                    error.InvalidRuntime => return error.InvalidResultReference,
                                    else => return err,
                                }) orelse return error.InvalidResultReference;
                            row.deinit();
                        },
                        .candidate => {
                            var row = (findCandidateRow(host, a, this.task, id) catch |err|
                                switch (err) {
                                    error.InvalidCandidate => return error.InvalidResultReference,
                                    else => return err,
                                }) orelse return error.InvalidResultReference;
                            row.deinit();
                        },
                    }
                }
                fn requireContentRecord(
                    this: @This(),
                    comptime record_kind: []const u8,
                    id: state.Digest,
                ) !void {
                    const a = this.allocator;
                    const key = try workspaceContentCustody(a, this.task, id);
                    const db = store(this.service);
                    const bytes = try db.recordBytes(a, record_kind, key, this.task) orelse
                        return error.InvalidResultReference;
                    a.free(bytes);
                }
            };
        }
        pub fn validateResult(
            self: *Self,
            comptime T: type,
            a: std.mem.Allocator,
            value: state.Task,
            result: T,
        ) !void {
            if (comptime T == Types.Output and @hasDecl(Types, "validateOutput")) {
                try Types.validateOutput(
                    ResultAdmission{
                        .service = self,
                        .allocator = a,
                        .task = value.id,
                        .profile = value.profile.digest,
                    },
                    result,
                );
            }
        }
        pub fn occurrenceImage(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: occurrence.Occurrence,
        ) !state.Digest {
            var route = try Records.read(self, a, .execution_route, pending.id, parent.id);
            defer route.deinit();
            if (!equal(route.value.work, pending.work) or
                !equal(route.value.residual, pending.residual) or
                !equal(route.value.task, parent.id) or
                !equal(route.value.id, pending.id))
                return error.CorruptState;
            if (pending.work) |id| {
                var work = try workspaceWork(self, a, parent.id, id);
                defer work.deinit();
                var program = try workspaceProgram(self, a, parent.id, work.value.program);
                defer program.deinit();
                if (!equal(program.value.description.image, route.value.image) or !equal(
                    work.value.delegation,
                    route.value.delegation,
                )) return error.CorruptState;
            } else if (!equal(
                try rootRouteImage(self, a, parent, route.value),
                route.value.image,
            )) return error.CorruptState;
            return route.value.program_identity;
        }
        pub fn occurrenceSubject(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: occurrence.Occurrence,
        ) !OccurrenceSubject {
            var route = try Records.read(self, a, .execution_route, pending.id, parent.id);
            defer route.deinit();
            if (!equal(route.value.work, pending.work) or
                !equal(route.value.residual, pending.residual) or
                !equal(route.value.task, parent.id) or
                !equal(route.value.id, pending.id))
                return error.CorruptState;
            if (pending.work != null) return workspaceOccurrenceSubject(
                self,
                a,
                parent,
                pending,
                route.value,
            );
            if (pending.residual) |id| {
                if (pending.work != null) return error.CorruptState;
                var residual = try Records.read(self, a, .controller_residual, id, parent.id);
                defer residual.deinit();
                if (!residual.value.cancellation_applied or !equal(
                    residual.value.current_occurrence,
                    pending.id,
                ) or !equal(route.value.controller, residual.value.controller) or !equal(
                    try rootRouteImage(self, a, parent, route.value),
                    route.value.image,
                )) return error.StaleOccurrence;
                return .{
                    .image = route.value.program_identity,
                    .cancellation = .preserve,
                };
            }
            if (!equal(parent.current_occurrence, pending.id) or !equal(
                parent.controller,
                route.value.controller,
            )) return error.StaleOccurrence;
            if (!equal(try rootImage(self, a, parent), route.value.image) or !equal(
                route.value.program_identity,
                try rootProgramIdentity(self, a, parent),
            )) return error.CorruptState;
            return .{
                .image = route.value.program_identity,
                .cancellation = try Cleanup.cancellation(store(self), parent),
            };
        }
        fn workspaceOccurrenceSubject(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: occurrence.Occurrence,
            route: workspace.ExecutionRoute,
        ) !OccurrenceSubject {
            const id = pending.work.?;

            var work = try workspaceWork(self, a, parent.id, id);
            defer work.deinit();
            if (!equal(work.value.current_occurrence, pending.id))
                return error.StaleOccurrence;
            var program = try workspaceProgram(self, a, parent.id, work.value.program);
            defer program.deinit();
            if (!equal(
                program.value.description.image,
                route.image,
            )) return error.CorruptState;
            return .{
                .image = route.program_identity,
                .cancellation = try Cleanup.cancellation(store(self), work.value),
            };
        }
        pub fn effectSchedule(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            pending: occurrence.Occurrence,
            schedule: state.Schedule,
            blocker: ?state.Blocker,
        ) !void {
            // Inside the same transaction as its occurrence. Child accounting is
            // visible in the task journal without changing the root continuation.
            if (pending.residual) |id| {
                var residual = try Records.read(self, a, .controller_residual, id, parent.id);
                defer residual.deinit();
                if (!equal(residual.value.current_occurrence, pending.id))
                    return error.StaleOccurrence;
                residual.value.schedule = schedule;
                residual.value.blocker = blocker;
                try Controller.putResidual(self, residual.value);
                try residualProgressEvent(self, a, parent, residual.value);
                return;
            }
            const id = pending.work orelse return;
            var work = try retainedWorkspaceWork(self, a, parent.id, id);
            defer work.deinit();
            if (!equal(work.value.current_occurrence, pending.id))
                return error.StaleOccurrence;
            var published = try Records.read(self, a, .occurrence, pending.id, parent.id);
            defer published.deinit();
            const cancelling = pending.state == .dispatching and
                published.value.state == .not_sent and
                try Cleanup.preempts(store(self), work.value);
            const eligible: state.Schedule = if (cancelling) .queued else schedule;
            // Completion makes work eligible; it does not revoke a later park.
            if (eligible != .queued or
                work.value.schedule != .parked) work.value.schedule = eligible;
            work.value.blocker = if (cancelling) null else blocker;
            work.value.event_watermark = try std.math.add(u64, parent.event_high, 1);
            try writeWorkspaceWork(self, &work.value, .replace);
            const event_data = try std.fmt.allocPrint(a, "{{\"workspace_id\":\"{s}\"}}", .{
                std.fmt.bytesToHex(id, .lower),
            });
            defer a.free(event_data);
            const observed: workspace.WorkObservation = .{
                .work = work.value,
                .occurrence = published.value,
            };
            const snapshot = try contracts.encodeOwned(workspace.WorkObservation, a, observed);
            defer a.free(snapshot);
            _ = try store(self).putObject(snapshot);
            try publicationEvent(
                self,
                parent,
                .workspace_progress,
                event_data,
                &.{try Access.workPublication(a, observed)},
                null,
            );
        }
        pub fn persistOccurrence(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            previous: u64,
            transition: @import("records.zig").Transition,
            pending: occurrence.Occurrence,
            wake: bool,
        ) !void {
            var subject: ?workspace.Subject = null;
            if (wake) if (pending.residual) |id| {
                var residual = try Records.read(self, a, .controller_residual, id, parent.id);
                defer residual.deinit();
                if (residual.value.schedule != .parked) subject = .{
                    .task = parent.id,
                    .residual = id,
                };
            } else if (pending.work) |id| {
                var work = try workspaceWork(self, a, parent.id, id);
                defer work.deinit();
                if (work.value.schedule != .parked) subject = .{ .task = parent.id, .work = id };
            } else {
                subject = .{ .task = parent.id };
            };
            try Records.persistTransition(
                self,
                a,
                parent,
                previous,
                transition,
                .preserve,
                if (subject) |value| &.{value} else &.{},
            );
            if (subject) |value| Scheduling.rejoinWorker(self, value, pending.id);
        }
        pub fn blockedOccurrence(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: occurrence.Occurrence,
            reason: state.Blocker,
        ) !Step {
            if (pending.work == null and pending.residual == null) return blocked(
                self,
                a,
                initial,
                reason,
            );
            var parent = initial;
            parent.revision = try std.math.add(u64, parent.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            try effectSchedule(self, a, &parent, pending, .parked, reason);
            try persist(self, a, parent, initial.revision, "effect.blocked", .preserve);
            Scheduling.withdraw(self, .{
                .task = parent.id,
                .work = pending.work,
                .residual = pending.residual,
            });
            return .waiting;
        }
    };
}
