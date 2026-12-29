const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const Occurrence = occurrence.Occurrence;
const storage = @import("../store.zig");
const registry = @import("../registry.zig");
const json = @import("../json.zig");
const workspace = @import("../workspace_state.zig");
const build_job = @import("../workspace_build.zig");
const task_types = @import("types.zig");
const OccurrenceSubject = task_types.OccurrenceSubject;
const RecoveryCompletion = task_types.RecoveryCompletion;
const Step = task_types.Step;
const Work = task_types.Work;
const WorkResult = task_types.WorkResult;
const name = task_types.name;
const operation = task_types.operation;
const same = task_types.same;
const OwnerFailure = @import("../sqlite.zig").Error ||
    error{ MissingArtifact, IncompatibleProfile, InvalidState };
const Publish = opaque {};

pub fn publishes(comptime T: type) bool {
    return T == Publish;
}

fn captureFault(err: anyerror) anyerror!void {
    inline for (comptime @typeInfo(OwnerFailure).error_set.error_names.?) |owned|
        if (err == @field(OwnerFailure, owned)) return err;
}

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const controller_context_ops = @import("controller_context.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Obligation = @import("controller_obligation.zig").Operations(Types, Self);
        const Residuals = @import("controller_residuals.zig").Operations(Types, Self);
        const Grant = @import("cleanup_grant.zig").Operations(Types, Self);
        const Succession = @import("controller_succession.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const reconciliation_ops = @import("reconciliation.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Builds = @import("workspace_builds.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Replay = @import("workspace_replay.zig").Operations(Types, Self);
        const Decoded = contracts.Decoded;
        const InboxReply = contracts.InboxReply;
        const blockedOccurrence = Root.blockedOccurrence;
        const controllerAt = Controller.controllerAt;
        const controllerBinding = Controller.controllerBinding;
        const controllerEpochAt = Controller.controllerEpochAt;
        const controllerInternal = controller_context_ops.controllerInternal;
        const controllerOverlay = controller_context_ops.controllerOverlay;
        const decodeOwned = contracts.decodeOwned;
        const digest = storage.digest;
        const dispatchWorkspace = Builds.dispatchWorkspace;
        const effectSchedule = Root.effectSchedule;
        const encodeOwned = contracts.encodeOwned;
        const event = Records.event;
        const interpretWorkspaceBuild = Builds.interpretWorkspaceBuild;
        const occurrenceImage = Root.occurrenceImage;
        const occurrenceSubject = Root.occurrenceSubject;
        const persist = Records.persist;
        const persistOccurrence = Root.persistOccurrence;
        const record = Records.record;
        const refreshControllerOverlay = Succession.refreshControllerOverlay;
        const requireCustody = Lifecycle.requireCustody;
        const retire = Lifecycle.retire;
        const snapshotRecord = Records.snapshotRecord;
        const store = Lifecycle.store;
        const subjectPublicationEvent = Records.subjectPublicationEvent;
        const subjectRemove = Scheduling.subjectRemove;
        const task = Tasks.task;
        const validateSemanticReadPosition = Builds.validateSemanticReadPosition;
        const workspaceWork = Programs.workspaceWork;
        fn occurrenceAttemptSubject(pending: Occurrence) workspace.Subject {
            return .{ .task = pending.task, .work = pending.work, .residual = pending.residual };
        }
        pub fn dispatch(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
        ) !Step {
            const owner = storage.Cleanup;
            try owner.requireReady(store(self), pending);
            const request_bytes = try store(self).object(a, pending.request_object, null);
            defer a.free(request_bytes);
            var request = try data.invocation.decode(data.invocation.Request, a, request_bytes);
            defer request.deinit();
            const subject = try occurrenceSubject(self, a, initial, pending);
            if (!same(&request.value.request_identity, &pending.request)) return error.CorruptState;
            if (controllerInternal(request.value.binding.semantic_identity)) {
                if (pending.residual != null)
                    return Residuals.answerCleanupRequest(self, a, initial, pending);
                return Succession.dispatchController(self, a, initial, pending, request.value);
            }
            const entry = self.handlers.admit(
                request.value,
                self.profile.authority,
                subject.image,
                registry.resourceIdentity(
                    self.application.image_identity,
                    initial.profile.digest,
                    initial.resources.items,
                ),
            ) catch |err|
                return blockedOccurrence(
                    self,
                    a,
                    initial,
                    pending,
                    if (err == error.Denied) .denied else .missing_capability,
                );
            if (pending.work != null and entry.declaration.kind != .leaf)
                return blockedOccurrence(self, a, initial, pending, .missing_capability);
            if (pending.residual != null and
                !try permitsResidual(self, a, initial, pending, entry))
                return blockedOccurrence(self, a, initial, pending, .denied);
            if (entry.declaration.kind == .leaf and
                !self.attempts.admits(occurrenceAttemptSubject(pending))) return .idle;
            return dispatchAdmitted(
                self,
                a,
                initial,
                pending,
                request.value,
                request_bytes,
                subject,
                entry,
            );
        }
        fn permitsResidual(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
            entry: registry.Entry,
        ) !bool {
            if (!entry.declaration.inference and !entry.controller_envelope) return true;
            if (!isControllerInference(entry)) return false;
            if (!try Grant.authorized(self, a, initial, pending)) return false;
            const proof = try Obligation.lookup(self, a, initial, pending) orelse return false;
            return proof == .model;
        }
        pub fn isControllerInference(entry: registry.Entry) bool {
            return entry.declaration.kind == .leaf and entry.declaration.inference and
                entry.controller_envelope;
        }
        fn dispatchQuestion(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            value: *state.Task,
            pending: Occurrence,
            attempt: state.Digest,
            entry: registry.Entry,
            request: data.invocation.Request,
            request_bytes: []const u8,
        ) !Step {
            const task_name = std.fmt.bytesToHex(value.id, .lower);
            const ctx: registry.Context = .{
                .allocator = a,
                .io = self.io,
                .authority = &self.profile.authority,
                .task_id = &task_name,
                .profile = self.profile.bytes,
                .environment = self.profile.environment,
                .checks = self.workChecks(),
            };
            const prompt = try json.canonical(
                a,
                try entry.declaration.present.?(ctx, request.binding.payload),
            );
            defer a.free(prompt);
            var question_id: state.Digest = undefined;
            try self.io.randomSecure(&question_id);
            return publishQuestion(
                self,
                a,
                initial,
                value,
                pending,
                entry,
                request,
                request_bytes,
                prompt,
                question_id,
                attempt,
            );
        }
        fn publishQuestion(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            value: *state.Task,
            pending: Occurrence,
            entry: registry.Entry,
            request: data.invocation.Request,
            request_bytes: []const u8,
            prompt: []const u8,
            question_id: state.Digest,
            attempt: state.Digest,
        ) !Step {
            try store(self).begin();
            defer store(self).rollback();
            const question: state.Question = .{
                .id = question_id,
                .task = value.id,
                .occurrence = pending.id,
                .revision = 1,
                .request_digest = pending.request,
                .pending_digest = request.binding.pending_state_digest,
                .answer_schema_id = try name(entry.declaration.answer_schema_id.?),
                .answer_schema_digest = digest(entry.resume_schema),
                .request = try store(self).putObject(request_bytes),
                .prompt = try store(self).putObject(prompt),
                .answer = null,
                .receipt = null,
                .retired = false,
            };
            try store(self).createRecord(
                state.Question,
                "question",
                question_id,
                value.id,
                question,
            );
            _ = try store(self).settle(Publish, pending.binding(value.id), .awaiting, .{
                .attempt = attempt,
                .question = question_id,
                .pending_digest = question.pending_digest,
            });
            const event_data = try state.questionData(a, question, prompt);
            const event_bytes = try json.canonical(a, event_data);
            defer a.free(event_bytes);
            try event(self, value, .input_required, event_bytes);
            try effectSchedule(self, a, value, pending, .parked, null);
            try persist(self, a, value.*, initial.revision, "question.awaiting", .preserve);
            Scheduling.withdraw(self, .{ .task = value.id, .residual = pending.residual });
            try retire(self, a);
            return .waiting;
        }
        fn dispatchInbox(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            value: *state.Task,
            pending: Occurrence,
            attempt: state.Digest,
        ) !Step {
            var message_decoded: ?Decoded(state.Message) = null;
            defer if (message_decoded) |*item| item.deinit();
            var message_value: ?Decoded(Types.Message) = null;
            defer if (message_value) |*item| item.deinit();
            var input: InboxReply(Types.Message) = .empty;
            var message_name: [64]u8 = undefined;
            if (pending.residual == null and value.messages.items.len != 0) {
                message_decoded = try record(
                    self,
                    state.Message,
                    a,
                    "message",
                    value.messages.items[0],
                    value.id,
                );
                const saved = &message_decoded.?.value;
                if (saved.disposition != .queued or saved.occurrence != null)
                    return error.CorruptState;
                const message_bytes = try store(self).object(a, saved.value, null);
                defer a.free(message_bytes);
                message_value = try decodeOwned(Types.Message, a, message_bytes);
                message_name = std.fmt.bytesToHex(saved.id, .lower);
                input = .{ .message = .{
                    .id = .{ .bytes = &message_name },
                    .value = message_value.?.value,
                } };
                saved.disposition = .acquired;
                saved.occurrence = pending.id;
            }
            return publishInbox(
                self,
                a,
                initial,
                value,
                pending,
                attempt,
                input,
                message_decoded,
            );
        }
        fn publishInbox(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            value: *state.Task,
            pending: Occurrence,
            attempt: state.Digest,
            input: InboxReply(Types.Message),
            message_decoded: ?Decoded(state.Message),
        ) !Step {
            const payload =
                try encodeOwned(InboxReply(Types.Message), a, input);
            defer a.free(payload);
            const bound = try data.invocation.encodeOwned(data.invocation.Result, a, .{
                .request_identity = pending.request,
                .value = payload,
            });
            defer a.free(bound);
            try store(self).begin();
            defer store(self).rollback();
            const reply = try store(self).putObject(bound);
            if (message_decoded) |saved| try store(self).putRecord(
                state.Message,
                "message",
                saved.value.id,
                value.id,
                saved.value,
            );
            _ = try store(self).settle(Publish, pending.binding(value.id), .immediate, .{
                .attempt = attempt,
                .reply = reply.digest,
            });
            try effectSchedule(self, a, value, pending, .queued, null);
            try persist(self, a, value.*, initial.revision, "inbox.acquire", .preserve);
            return .progressed;
        }
        fn dispatchLeaf(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            value: state.Task,
            pending: Occurrence,
            dispatched: Occurrence,
            entry: registry.Entry,
            request: data.invocation.Request,
            request_bytes: []const u8,
        ) !Step {
            if (entry.declaration.inference and try refreshControllerOverlay(
                self,
                a,
                initial,
                pending,
            )) return .progressed;
            var preparation = std.heap.ArenaAllocator.init(a);
            defer preparation.deinit();
            const prepared = if (entry.declaration.capture) |adapter| prepare: {
                const arena = preparation.allocator();
                const payload = try entry.payload(arena, request.binding.payload);
                const binding = occurrenceProjectionBinding(self, arena, value, pending) catch |err|
                    return blockPreparation(self, a, initial, pending, err);
                const result = prepareAt(self, arena, binding, adapter, payload) catch |err|
                    return blockPreparation(self, a, initial, pending, err);
                const failure = switch (result) {
                    .prepared => |body| break :prepare body,
                    .adapter_failure => |err| err,
                };
                if (!entry.declaration.inference)
                    return blockPreparation(self, a, initial, pending, failure);
                const reply = try projectionRejection(
                    self,
                    arena,
                    binding,
                    adapter,
                    payload,
                    failure,
                ) orelse return blockPreparation(self, a, initial, pending, failure);
                var schema = try data.schema.decode(arena, entry.resume_schema);
                defer schema.deinit();
                try data.schema.validateValue(arena, schema.descriptor, reply);
                return publishPreparationRejection(
                    self,
                    a,
                    initial,
                    pending.binding(initial.id),
                    dispatched.state.dispatching.id,
                    reply,
                );
            } else null;
            return dispatchAcquisition(
                self,
                a,
                initial,
                dispatched,
                entry,
                request_bytes,
                prepared,
                if (entry.declaration.capture) |adapter| adapter.operation() else .environment,
                null,
            );
        }
        fn blockPreparation(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
            failure: anyerror,
        ) !Step {
            return blockedOccurrence(self, a, initial, pending, switch (failure) {
                error.Capacity, error.OutOfMemory => .capacity,
                error.MissingArtifact, error.CorruptObject => .missing_artifact,
                else => .incompatible_profile,
            });
        }
        pub fn projectionRejection(
            self: *Self,
            a: std.mem.Allocator,
            binding: registry.ProjectionBinding,
            adapter: registry.CaptureAdapter,
            payload: []const u8,
            failure: anyerror,
        ) !?[]u8 {
            const reject = adapter.reject_preparation orelse return null;
            return store(self).project(?[]u8, a, self.handlers, binding, struct {
                reject: *const fn (registry.ProjectionContext, []const u8, anyerror) anyerror!?[]u8,
                payload: []const u8,
                failure: anyerror,
                pub fn run(this: @This(), context: registry.ProjectionContext) !?[]u8 {
                    return this.reject(context, this.payload, this.failure);
                }
            }{ .reject = reject, .payload = payload, .failure = failure });
        }
        fn publishPreparationRejection(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            binding: occurrence.Binding,
            attempt: state.Digest,
            payload: []const u8,
        ) !Step {
            const bound = try data.invocation.encodeOwned(data.invocation.Result, a, .{
                .request_identity = binding.request,
                .value = payload,
            });
            defer a.free(bound);
            var value = initial;
            value.revision = try std.math.add(u64, value.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            const reply = try store(self).putObject(bound);
            const acquired = try store(self).settle(Publish, binding, .immediate, .{
                .attempt = attempt,
                .reply = reply.digest,
            });
            const frozen: state.PreparationRejection = .{
                .occurrence = acquired,
                .controller_context = try currentControllerContext(self, a, initial, acquired),
            };
            if (acquired.work == null and acquired.residual == null) value.schedule = .active;
            try preparationRejectionEvent(self, a, &value, frozen);
            try effectSchedule(self, a, &value, acquired, .queued, null);
            try persistOccurrence(
                self,
                a,
                value,
                initial.revision,
                .{ .durable = "effect.preparation-rejected" },
                acquired,
                true,
            );
            return .progressed;
        }
        fn preparationRejectionEvent(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            frozen: state.PreparationRejection,
        ) !void {
            const payload = try std.fmt.allocPrint(a, "{{\"occurrence_id\":\"{s}\"}}", .{
                std.fmt.bytesToHex(frozen.occurrence.id, .lower),
            });
            defer a.free(payload);
            value.event_high = try std.math.add(u64, value.event_high, 1);
            try store(self).putEvent(.{
                .task = value.id,
                .seq = value.event_high,
                .revision = value.revision,
                .kind = .preparation_rejected,
                .data = .{ .bytes = payload },
                .preparation_rejection = frozen,
            });
        }
        fn dispatchAdmitted(
            self: *Self,
            a: std.mem.Allocator,
            root: state.Task,
            pending: Occurrence,
            request: data.invocation.Request,
            request_bytes: []const u8,
            subject: OccurrenceSubject,
            entry: registry.Entry,
        ) !Step {
            var attempt: state.Digest = undefined;
            try self.io.randomSecure(&attempt);
            const next = try occurrence.dispatch(
                pending,
                pending.binding(root.id),
                attempt,
                subject.cancellation,
            );
            var value = root;
            value.revision = try std.math.add(u64, value.revision, 1);
            if (pending.work == null and pending.residual == null) value.schedule = .active;
            switch (entry.declaration.kind) {
                .workspace => return dispatchWorkspace(
                    self,
                    a,
                    root,
                    next,
                    entry,
                    request.binding.payload,
                ),
                .question => return dispatchQuestion(
                    self,
                    a,
                    root,
                    &value,
                    pending,
                    attempt,
                    entry,
                    request,
                    request_bytes,
                ),
                .inbox => return dispatchInbox(self, a, root, &value, pending, attempt),
                .leaf => return dispatchLeaf(
                    self,
                    a,
                    root,
                    value,
                    pending,
                    next,
                    entry,
                    request,
                    request_bytes,
                ),
            }
        }
        pub fn dispatchAcquisition(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
            entry: registry.Entry,
            request_bytes: []const u8,
            prepared: ?[]const u8,
            operation_kind: state.AttemptOperation,
            controller_read: ?state.ControllerReadCut,
        ) !Step {
            try requireCustody(self, a, initial.id, pending.work);
            if (!self.attempts.admits(occurrenceAttemptSubject(pending))) return .idle;
            if (operation_kind != .workspace_build and
                !try acquisitionPermitted(self, a, pending, entry)) return .idle;
            const subject = try occurrenceSubject(self, a, initial, pending);
            const attempt = switch (pending.state) {
                .dispatching => |dispatching| dispatching.id,
                else => return error.UnsettledOccurrence,
            };
            var value = initial;
            value.revision = try std.math.add(u64, value.revision, 1);
            if (pending.work == null and pending.residual == null) value.schedule = .active;
            try chargeAcquisition(&value, entry, prepared, request_bytes);
            var controller_context: ?state.ControllerContext = null;
            const work = try acquisitionWork(
                self,
                a,
                initial,
                pending,
                entry,
                request_bytes,
                prepared,
                operation_kind,
                &controller_context,
                subject,
                attempt,
            );
            errdefer self.allocator.free(work.request);
            errdefer if (work.prepared) |body| self.allocator.free(body);
            errdefer self.allocator.free(work.profile);
            return publishAcquisition(
                self,
                a,
                initial,
                &value,
                pending.request,
                pending.workspace_cut,
                controller_read,
                controller_context,
                work,
            );
        }
        fn acquisitionPermitted(
            self: *Self,
            a: std.mem.Allocator,
            pending: Occurrence,
            entry: registry.Entry,
        ) !bool {
            return self.dispatch_gate.permits(a, .{
                .task = pending.task,
                .work = pending.work,
                .residual = pending.residual,
                .identity = pending.id,
                .kind = .acquisition,
                .capability = entry.declaration.identity,
                .resource_role = entry.declaration.resource_role,
                .inference = entry.declaration.inference,
            });
        }
        fn chargeAcquisition(
            value: *state.Task,
            entry: registry.Entry,
            prepared: ?[]const u8,
            request_bytes: []const u8,
        ) !void {
            const charged_bytes = if (prepared) |body| body.len else request_bytes.len;
            if (entry.declaration.inference) {
                value.inference_attempts = try std.math.add(u64, value.inference_attempts, 1);
                value.inference_request_bytes = try std.math.add(
                    u64,
                    value.inference_request_bytes,
                    charged_bytes,
                );
            }
        }
        fn acquisitionWork(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
            entry: registry.Entry,
            request_bytes: []const u8,
            prepared: ?[]const u8,
            operation_kind: state.AttemptOperation,
            controller_context: *?state.ControllerContext,
            subject: OccurrenceSubject,
            attempt: state.Digest,
        ) !Work {
            const retained = try self.allocator.dupe(u8, request_bytes);
            errdefer self.allocator.free(retained);
            const retained_prepared =
                if (prepared) |body| try self.allocator.dupe(u8, body) else null;
            errdefer if (retained_prepared) |body| self.allocator.free(body);
            const retained_profile = try self.allocator.dupe(u8, self.profile.bytes);
            errdefer self.allocator.free(retained_profile);
            controller_context.* = try currentControllerContext(self, a, initial, pending);
            return .{
                .owner_epoch = self.owner_epoch,
                .content_stamp = store(self).contentStamp(),
                .task = initial.id,
                .subject_work = pending.work,
                .subject_residual = pending.residual,
                .occurrence = pending.id,
                .attempt = attempt,
                .request = retained,
                .prepared = retained_prepared,
                .profile = retained_profile,
                .entry = entry,
                .operation = operation_kind,
                .controller_projection = (try projectionBindingAt(
                    self,
                    a,
                    initial,
                    pending,
                    controller_context.*,
                )).controller,
                .cleanup = subject.cancellation == .preserve,
            };
        }
        fn acquisitionReadEvent(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            value: *state.Task,
            pending: Occurrence,
            controller_read: ?state.ControllerReadCut,
            attempt: state.Digest,
            input: Decoded(build_job.Input),
        ) !void {
            try validateSemanticReadPosition(
                input.value.derive.basis,
                try std.math.add(u64, initial.event_high, 1),
            );
            try Replay.validateControllerReadCut(input.value.derive.basis, controller_read);
            const event_data = try std.fmt.allocPrint(
                a,
                "{{\"attempt_id\":\"{s}\",\"occurrence_id\":\"{s}\"}}",
                .{
                    std.fmt.bytesToHex(attempt, .lower),
                    std.fmt.bytesToHex(pending.id, .lower),
                },
            );
            defer a.free(event_data);
            try subjectPublicationEvent(
                self,
                value,
                .workspace_read,
                event_data,
                &.{},
                &.{},
                null,
                controller_read,
                null,
            );
        }
        fn publishAcquisition(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            value: *state.Task,
            request: state.Digest,
            cut: ?u64,
            controller_read: ?state.ControllerReadCut,
            controller_context: ?state.ControllerContext,
            work: Work,
        ) !Step {
            var compiler_input: ?Decoded(build_job.Input) = null;
            defer if (compiler_input) |*input| input.deinit();
            if (work.operation == .workspace_build)
                compiler_input = try decodeOwned(
                    build_job.Input,
                    a,
                    work.prepared orelse return error.CorruptState,
                );
            const reads_mutable = if (compiler_input) |input|
                input.value == .derive and input.value.derive.basis != .immutable
            else
                false;
            try store(self).begin();
            defer store(self).rollback();
            const local_attempt: state.Attempt = .{
                .id = work.attempt,
                .task = value.id,
                .occurrence = work.occurrence,
                .request = try store(self).putObject(work.request),
                .profile = value.profile,
                .capability = try name(work.entry.declaration.identity),
                .operation = work.operation,
                .inference = work.entry.declaration.inference,
                .prepared = if (work.prepared) |body| try store(self).putObject(body) else null,
                .controller_context = controller_context,
                .controller_read = controller_read,
                .dispatch_checkpoint = if (reads_mutable) initial.checkpoint else null,
                .preparation_cut = if (work.operation != .workspace_build and work.prepared != null)
                    initial.event_high
                else
                    null,
            };
            try publishPreparation(self, a, value, local_attempt);
            const pending = try store(self).change(workBinding(work, request), .{
                .dispatch = .{ .attempt = work.attempt, .cut = cut },
            });
            if (reads_mutable) try acquisitionReadEvent(
                self,
                a,
                initial,
                value,
                pending,
                controller_read,
                work.attempt,
                compiler_input.?,
            );
            try effectSchedule(self, a, value, pending, .active, null);
            const issued = try self.attempts.insert(work);
            errdefer self.attempts.discard(work);
            const journal = store(self);
            std.debug.assert(journal.dispatching == null);
            journal.dispatching = .{ .id = work.attempt, .sealed_at = &issued.sealed_at };
            defer journal.dispatching = null;
            try persist(self, a, value.*, initial.revision, "effect.dispatch", .preserve);
            subjectRemove(self, work.subject());
            return .{ .work = issued.* };
        }
        fn publishPreparation(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            attempt: state.Attempt,
        ) !void {
            try store(self).createRecord(state.Attempt, "attempt", attempt.id, value.id, attempt);
            const cut = attempt.preparation_cut orelse return;
            if (cut != value.event_high) return error.CorruptState;
            const body = try encodeOwned(state.Attempt, a, attempt);
            defer a.free(body);
            const payload = try std.fmt.allocPrint(
                a,
                "{{\"attempt_id\":\"{s}\",\"occurrence_id\":\"{s}\"}}",
                .{
                    std.fmt.bytesToHex(attempt.id, .lower),
                    std.fmt.bytesToHex(attempt.occurrence, .lower),
                },
            );
            defer a.free(payload);
            value.event_high = try std.math.add(u64, cut, 1);
            try store(self).putEvent(.{
                .task = value.id,
                .seq = value.event_high,
                .revision = value.revision,
                .kind = .preparation,
                .data = .{ .bytes = payload },
                .preparation_attempt = try store(self).putObject(body),
            });
        }
        pub fn projectionBinding(self: *Self, value: state.Task) registry.ProjectionBinding {
            return .{
                .task = value.id,
                .tenant = value.tenant.bytes,
                .profile = self.profile.bytes,
                .application = self.application.image_identity,
                .resources = value.resources.items,
            };
        }
        pub fn occurrenceProjectionBinding(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            pending: Occurrence,
        ) !registry.ProjectionBinding {
            const attempt_id: ?state.Digest = switch (pending.state) {
                .dispatching, .unknown, .not_sent => |item| item.id,
                else => if (occurrence.settled(pending.state)) |reply|
                    reply.attempt
                else
                    occurrence.uninterpretedCapture(pending.state),
            };
            if (attempt_id) |id| {
                var attempt = try Records.read(self, a, .attempt, id, value.id);
                defer attempt.deinit();
                if (!std.meta.eql(attempt.value.occurrence, pending.id)) return error.CorruptState;
                const binding = try projectionBindingAt(
                    self,
                    a,
                    value,
                    pending,
                    attempt.value.controller_context,
                );
                return withPreparationCut(self, a, value, binding, attempt.value.preparation_cut);
            }
            const binding = try projectionBindingAt(
                self,
                a,
                value,
                pending,
                try currentControllerContext(self, a, value, pending),
            );
            return withPreparationCut(self, a, value, binding, value.event_high);
        }
        pub fn withPreparationCut(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            original: registry.ProjectionBinding,
            cut: ?u64,
        ) !registry.ProjectionBinding {
            const watermark = cut orelse return original;
            if (watermark == 0 or watermark > value.event_high) return error.InvalidPreparedRequest;
            var binding = original;
            if (watermark == value.event_high) {
                binding.consumer_cut = .{
                    .event_watermark = watermark,
                    .controller = value.controller,
                    .controller_epoch = value.controller_epoch,
                    .next_message = value.next_message,
                };
                return binding;
            }
            binding.consumer_cut = .{
                .event_watermark = watermark,
                .controller = try controllerAt(self, a, value, watermark),
                .controller_epoch = try controllerEpochAt(self, a, value, watermark),
                .next_message = try controller_context_ops.controllerNextMessageAt(
                    self,
                    a,
                    value,
                    watermark,
                ),
            };
            return binding;
        }
        fn currentControllerContext(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            pending: Occurrence,
        ) !?state.ControllerContext {
            if (pending.work != null) return null;
            if (pending.residual != null) {
                const proof = try Obligation.lookup(self, a, value, pending) orelse return null;
                if (proof != .model) return error.InvalidControllerBinding;
                return proof.context();
            }
            var route = try Records.read(self, a, .execution_route, pending.id, value.id);
            defer route.deinit();
            const id = route.value.interaction orelse return null;
            var interaction = try record(
                self,
                state.ControllerInteraction,
                a,
                "controller_interaction",
                id,
                value.id,
            );
            defer interaction.deinit();
            return .{
                .epoch = interaction.value.epoch,
                .event_cut = interaction.value.event_cut,
                .next_message = interaction.value.next_message,
                .overlay = interaction.value.overlay,
            };
        }
        pub fn projectionBindingAt(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            pending: Occurrence,
            context: ?state.ControllerContext,
        ) !registry.ProjectionBinding {
            var binding = projectionBinding(self, value);
            binding.execution = try occurrenceImage(self, a, value, pending);
            if (pending.work) |id| {
                if (context != null) return error.InvalidControllerBinding;
                var child = try workspaceWork(self, a, value.id, id);
                defer child.deinit();
                if (child.value.trial) |trial_id| {
                    var trial = try record(
                        self,
                        workspace.Trial,
                        a,
                        "workspace_trial",
                        trial_id,
                        value.id,
                    );
                    defer trial.deinit();
                    binding.trial = .{ .work = id, .view = trial.value.view };
                }
                return binding;
            }
            if (pending.residual != null) {
                const proof = try Obligation.lookup(self, a, value, pending) orelse {
                    if (context != null) return error.InvalidControllerBinding;
                    return binding;
                };
                if (proof != .model or !contracts.eql(context, proof.context()))
                    return error.InvalidControllerBinding;
                const origin = proof.model orelse return binding;
                binding.controller = try controllerProjectionAt(
                    self,
                    a,
                    value,
                    origin.original_model,
                    context,
                    origin.interaction,
                    origin.controller,
                );
                return binding;
            }
            var route = try Records.read(self, a, .execution_route, pending.id, value.id);
            defer route.deinit();
            if (route.value.interaction) |id| {
                binding.controller = try controllerProjectionAt(
                    self,
                    a,
                    value,
                    pending.id,
                    context,
                    id,
                    route.value.controller,
                );
            } else if (context != null) return error.InvalidControllerBinding;
            return binding;
        }
        fn controllerProjectionAt(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            model_id: state.Digest,
            context: ?state.ControllerContext,
            id: state.Digest,
            controller_id: ?state.Digest,
        ) !@FieldType(registry.ProjectionBinding, "controller") {
            var interaction = try record(
                self,
                state.ControllerInteraction,
                a,
                "controller_interaction",
                id,
                value.id,
            );
            defer interaction.deinit();
            if (!contracts.eql(controller_id, interaction.value.controller) or !contracts.eql(
                interaction.value.model,
                model_id,
            )) return error.InvalidControllerBinding;
            const controller =
                try controllerBinding(self, a, value, interaction.value.controller);
            const captured = context orelse return error.InvalidControllerBinding;
            if (captured.next_message > value.next_message or !std.meta.eql(
                @as(?state.Digest, controller.id),
                try controllerAt(self, a, value, captured.event_cut),
            ) or captured.epoch != try controllerEpochAt(
                self,
                a,
                value,
                captured.event_cut,
            )) return error.InvalidControllerBinding;
            const expected = try controllerOverlay(
                self,
                a,
                value,
                controller.id,
                id,
                captured.event_cut,
                captured.next_message,
                captured.epoch,
            );
            defer a.free(expected);
            if (!std.meta.eql(captured.overlay, state.Reference{
                .digest = digest(expected),
                .bytes = expected.len,
            })) return error.InvalidControllerBinding;
            return .{
                .binding = controller.id,
                .epoch = captured.epoch,
                .program = controller.program_identity,
                .overlay = captured.overlay,
            };
        }
        pub fn prepareProjection(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            pending: Occurrence,
            adapter: registry.CaptureAdapter,
            payload: []const u8,
        ) ![]u8 {
            const binding = try occurrenceProjectionBinding(self, a, value, pending);
            return switch (try prepareAt(self, a, binding, adapter, payload)) {
                .prepared => |bytes| bytes,
                .adapter_failure => |err| err,
            };
        }
        const Preparation = union(enum) { prepared: []u8, adapter_failure: anyerror };
        pub fn prepareAt(
            self: *Self,
            a: std.mem.Allocator,
            binding: registry.ProjectionBinding,
            adapter: registry.CaptureAdapter,
            payload: []const u8,
        ) !Preparation {
            return store(self).project(
                Preparation,
                a,
                self.handlers,
                binding,
                struct {
                    adapter: registry.CaptureAdapter,
                    payload: []const u8,
                    pub fn run(this: @This(), context: registry.ProjectionContext) !Preparation {
                        const bytes = this.adapter.prepare(context, this.payload) catch |err| {
                            if (context.objects.storeReported(err)) return err;
                            return .{ .adapter_failure = err };
                        };
                        return .{ .prepared = bytes };
                    }
                }{ .adapter = adapter, .payload = payload },
            );
        }
        pub fn interpretProjection(
            comptime mode: enum { live, archive },
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            pending: Occurrence,
            adapter: registry.CaptureAdapter,
            payload: []const u8,
            prepared: []const u8,
            response: []const u8,
        ) !registry.CaptureVerdict {
            return store(self).project(
                registry.CaptureVerdict,
                a,
                self.handlers,
                try occurrenceProjectionBinding(self, a, value, pending),
                struct {
                    adapter: registry.CaptureAdapter,
                    payload: []const u8,
                    prepared: []const u8,
                    response: []const u8,
                    pub fn run(
                        this: @This(),
                        context: registry.ProjectionContext,
                    ) !registry.CaptureVerdict {
                        return this.adapter.interpret(
                            context,
                            this.payload,
                            this.prepared,
                            this.response,
                        ) catch |err| {
                            if (mode == .archive) return err;
                            return storage.Store.projectionError(context.objects.native_scope, err);
                        };
                    }
                }{
                    .adapter = adapter,
                    .payload = payload,
                    .prepared = prepared,
                    .response = response,
                },
            );
        }
        fn workBinding(work: Work, request: state.Digest) occurrence.Binding {
            return .{
                .id = work.occurrence,
                .task = work.task,
                .work = work.subject_work,
                .residual = work.subject_residual,
                .request = request,
            };
        }
        fn capture(
            self: *Self,
            a: std.mem.Allocator,
            work: Work,
            raw: []const u8,
        ) !void {
            defer releaseWork(self, work);
            errdefer self.namespace.fence();
            // Publication failure fences this owner. The durable dispatched
            // occurrence then recovers as unknown, never as permission to retry.
            if (work.prepared == null) return error.InvalidPreparedRequest;
            var decoded = try task(self, a, work.task);
            defer decoded.deinit();
            var value = decoded.value;
            var saved = try Records.read(self, a, .occurrence, work.occurrence, work.task);
            defer saved.deinit();
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            const previous = value.revision;
            value.revision = try std.math.add(u64, previous, 1);
            try store(self).begin();
            defer store(self).rollback();
            try store(self).createRecord(state.Capture, "capture", work.attempt, work.task, .{
                .task = work.task,
                .occurrence = work.occurrence,
                .attempt = work.attempt,
                .request = try store(self).putObject(work.prepared.?),
                .response = try store(self).putObject(raw),
                .disposition = .complete,
            });
            _ = try store(self).change(workBinding(work, saved.value.request), .{
                .captured = work.attempt,
            });
            try effectSchedule(self, a, &value, saved.value, .queued, null);
            try persistOccurrence(self, a, value, previous, .capture, saved.value, true);
            if (work.operation == .workspace_build and work.recovery == null and
                work.content_stamp == store(self).contentStamp())
                Programs.rememberWorkerValidation(self, a, work.prepared.?, raw);
        }
        const Interpretation = union(enum) {
            workspace_build: struct {
                attempt: state.Attempt,
                raw: state.Capture,
                response: []const u8,
                output: build_job.DecodedOutput,
            },
            accepted: struct {
                raw: state.Capture,
                entry: registry.Entry,
                adapter: registry.CaptureAdapter,
                projection: registry.Projection,
            },
            refused: OccurrenceSubject,
            parked,
        };
        pub fn interpretCapture(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
        ) !Step {
            try requireCustody(self, a, initial.id, pending.work);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const decision = try interpretCapturedBytes(self, arena.allocator(), initial, pending);
            return switch (decision) {
                .workspace_build => |build| interpretWorkspaceBuild(
                    self,
                    a,
                    initial,
                    pending,
                    build.attempt,
                    build.raw,
                    build.response,
                    build.output,
                ),
                .accepted => |accepted| publishInterpretedCapture(
                    self,
                    a,
                    initial,
                    pending,
                    pending.state.captured.id,
                    accepted.raw,
                    accepted.entry,
                    accepted.adapter,
                    accepted.projection,
                ),
                .refused => |subject| refusedCapture(self, a, initial, pending, subject),
                .parked => parkedCapture(self, a, initial, pending),
            };
        }
        fn interpretCapturedBytes(
            self: *Self,
            arena: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
        ) !Interpretation {
            const id = pending.state.captured.id;
            const attempt = (try Records.read(self, arena, .attempt, id, initial.id)).value;
            const raw = (try Records.read(self, arena, .capture, id, initial.id)).value;
            try validateCapturedAttempt(initial, pending, attempt, raw);
            const encoded = try store(self).object(arena, attempt.request, null);
            const request = (try data.invocation.decode(
                data.invocation.Request,
                arena,
                encoded,
            )).value;
            if (!same(&request.request_identity, &pending.request)) return error.CorruptState;
            const subject = try occurrenceSubject(self, arena, initial, pending);
            const entry = try self.handlers.resolve(request, subject.image);
            if (attempt.operation == .workspace_build) {
                const response = try store(self).object(arena, raw.response.?, null);
                const output = build_job.decodeOutput(arena, response) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    return .{ .refused = subject };
                };
                return .{ .workspace_build = .{
                    .attempt = attempt,
                    .raw = raw,
                    .response = response,
                    .output = output,
                } };
            }
            const adapter = entry.declaration.capture orelse return error.IncompatibleProfile;
            const verdict = interpretProjection(
                .live,
                self,
                arena,
                initial,
                pending,
                adapter,
                try entry.payload(
                    arena,
                    request.binding.payload,
                ),
                try store(self).object(arena, raw.request, null),
                try store(self).object(arena, raw.response.?, null),
            ) catch |err| return parkedInterpretation(err);
            const result = switch (verdict) {
                .accepted => |projection| projection,
                .refused => return .{ .refused = subject },
            };
            const schema = try data.schema.decode(arena, entry.resume_schema);
            data.schema.validateValue(arena, schema.descriptor, result.reply) catch |err|
                return if (err == error.OutOfMemory) err else .parked;
            return .{ .accepted = .{
                .raw = raw,
                .entry = entry,
                .adapter = adapter,
                .projection = result,
            } };
        }
        fn parkedInterpretation(err: anyerror) anyerror!Interpretation {
            try captureFault(err);
            return .parked;
        }
        fn refusedCapture(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
            subject: OccurrenceSubject,
        ) !Step {
            var value = initial;
            value.revision = try std.math.add(u64, value.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            const owner = storage.Cleanup;
            const b = pending.binding(value.id);
            try owner.refused(store(self), Publish, b, pending.state.captured.id);
            const cancel = subject.cancellation == .preempt;
            const root = pending.work == null and pending.residual == null;
            if (!cancel and root) {
                value.blocker = .unavailable_environment;
                value.schedule = .parked;
                try event(self, &value, .blocked, "{}");
            }
            try effectSchedule(
                self,
                a,
                &value,
                pending,
                if (cancel) .queued else .parked,
                if (cancel) null else .unavailable_environment,
            );
            try persistOccurrence(
                self,
                a,
                value,
                initial.revision,
                .{ .durable = "effect.refused" },
                pending,
                cancel,
            );
            if (cancel) return .progressed;
            if (root) {
                try retire(self, a);
            } else Scheduling.withdraw(self, occurrenceAttemptSubject(pending));
            return .waiting;
        }
        fn parkedRetention(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
            err: anyerror,
        ) anyerror!Step {
            try captureFault(err);
            store(self).rollback();
            if (store(self).fenced) return err;
            return parkedCapture(self, a, initial, pending);
        }
        fn parkedCapture(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
        ) !Step {
            return blockedOccurrence(self, a, initial, pending, .unavailable_environment);
        }
        fn validateCapturedAttempt(
            initial: state.Task,
            pending: Occurrence,
            attempt: state.Attempt,
            raw: state.Capture,
        ) !void {
            if (raw.disposition != .complete or
                raw.response == null or
                raw.projection != null or
                attempt.prepared == null or
                !same(&attempt.occurrence, &pending.id) or
                !same(&raw.occurrence, &pending.id) or
                !same(&attempt.profile.digest, &initial.profile.digest) or
                !std.meta.eql(attempt.prepared.?, raw.request)) return error.CorruptState;
        }
        fn settleCaptureReconciliation(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
            attempt_id: state.Digest,
            raw: state.Capture,
            reply: state.Reference,
            id: state.Digest,
        ) !void {
            var prior = try Records.read(self, a, .reconciliation, id, initial.id);
            defer prior.deinit();
            var recovery = prior.value;
            if (recovery.outcome != .capture_admitted or !same(
                &recovery.attempt,
                &attempt_id,
            ) or !same(&recovery.occurrence, &pending.id) or !std.meta.eql(
                recovery.outcome.capture_admitted,
                raw.response.?,
            )) return error.CorruptState;
            recovery.previous = try snapshotRecord(
                self,
                state.Reconciliation,
                a,
                "reconciliation",
                id,
                initial.id,
            );
            recovery.outcome = .{ .reply_settled = reply };
            try store(self).putRecord(
                state.Reconciliation,
                "reconciliation",
                id,
                initial.id,
                recovery,
            );
        }
        fn retainCaptureProjection(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
            attempt_id: state.Digest,
            raw: state.Capture,
            adapter: registry.CaptureAdapter,
            result: registry.Projection,
            bound: []const u8,
        ) !state.Reference {
            const reply = try store(self).putObject(bound);
            const objects = try a.alloc(state.Reference, result.objects.len);
            defer a.free(objects);
            for (result.objects, objects) |object, *reference|
                reference.* =
                    try store(self).putObject(object);
            try store(self).retainProjectionFor(.live, adapter.dependencies, result.objects);
            var projected = raw;
            projected.projection = .{
                .reply = reply,
                .objects = .{ .items = objects },
                .output_tokens = result.output_tokens,
            };
            const b = pending.binding(initial.id);
            _ = try storage.Cleanup.admitCapture(store(self), Publish, b, attempt_id, projected);
            return reply;
        }
        fn publishInterpretedCapture(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: Occurrence,
            attempt_id: state.Digest,
            raw: state.Capture,
            entry: registry.Entry,
            adapter: registry.CaptureAdapter,
            result: registry.Projection,
        ) !Step {
            const bound = try data.invocation.encodeOwned(data.invocation.Result, a, .{
                .request_identity = pending.request,
                .value = result.reply,
            });
            defer a.free(bound);
            var value = initial;
            value.revision = try std.math.add(u64, value.revision, 1);
            if (entry.declaration.inference) if (result.output_tokens) |tokens| {
                value.inference_output_tokens = std.math.add(
                    u64,
                    value.inference_output_tokens,
                    tokens,
                ) catch return blockedOccurrence(self, a, initial, pending, .capacity);
            };
            try store(self).begin();
            defer store(self).rollback();
            const reply = retainCaptureProjection(
                self,
                a,
                initial,
                pending,
                attempt_id,
                raw,
                adapter,
                result,
                bound,
            ) catch |err| return parkedRetention(self, a, initial, pending, err);
            if (raw.reconciliation) |id| try settleCaptureReconciliation(
                self,
                a,
                initial,
                pending,
                attempt_id,
                raw,
                reply,
                id,
            );
            try effectSchedule(self, a, &value, pending, .queued, null);
            try persistOccurrence(
                self,
                a,
                value,
                initial.revision,
                .interpretation,
                pending,
                true,
            );
            return .progressed;
        }
        fn currentWork(self: *Self, work: Work) !*Work {
            if (!same(&self.owner_epoch, &work.owner_epoch)) return error.StaleOccurrence;
            return self.attempts.retained(work);
        }
        fn releaseWork(self: *Self, work: Work) void {
            const released = self.attempts.take(work) orelse return;
            self.allocator.free(released.request);
            if (released.prepared) |body| self.allocator.free(body);
            self.allocator.free(released.profile);
            if (released.recovery) |item| self.allocator.free(item.body);
        }
        pub fn shouldCancelWork(self: *Self, work: Work) !bool {
            const current = try currentWork(self, work);
            return (work.recovery != null or !work.cleanup) and current.cancel_requested;
        }
        pub fn completeWork(
            self: *Self,
            a: std.mem.Allocator,
            work: Work,
            result: WorkResult,
        ) !void {
            // All front ends publish a joined worker through this same owner.
            const retained = try currentWork(self, work);
            try requireCustody(self, a, work.task, work.subject_work);
            switch (result) {
                .acquired => |bytes| return acquire(self, a, work, bytes),
                .not_sent => return notSent(self, a, work),
                .not_sent_with_reason => |reason| return notSentBlocked(
                    self,
                    a,
                    work,
                    std.meta.stringToEnum(state.Blocker, @tagName(reason)).?,
                ),
                .unknown => return unknown(self, a, work),
                .rederived => |finding| {
                    if (work.recovery == null) return error.InvalidRecovery;
                    const result_value = if (retained.cancel_requested and finding == .result)
                        .unavailable
                    else
                        finding;
                    return completeRecoveryWork(self, a, work, .{ .rederived = result_value });
                },
                .failure => |err| {
                    _ = try currentWork(self, work);
                    releaseWork(self, work);
                    self.namespace.fence();
                    return err;
                },
            }
        }
        fn completeRecoveryWork(
            self: *Self,
            a: std.mem.Allocator,
            work: Work,
            completion: ?RecoveryCompletion,
        ) !void {
            _ = try currentWork(self, work);
            defer releaseWork(self, work);
            errdefer self.namespace.fence();
            var value = try task(self, a, work.task);
            defer value.deinit();
            var pending = try Records.read(self, a, .occurrence, work.occurrence, work.task);
            defer pending.deinit();
            var item = try Records.read(self, a, .reconciliation, work.recovery.?.id, work.task);
            defer item.deinit();
            if (item.value.owner_epoch == null or !same(
                &item.value.owner_epoch.?,
                &work.owner_epoch,
            ) or !same(&item.value.attempt, &work.attempt) or !same(
                &item.value.occurrence,
                &work.occurrence,
            )) return error.StaleOccurrence;
            try reconciliation_ops.completeRecovery(
                self,
                a,
                Publish,
                value.value,
                pending.value,
                item.value,
                completion,
            );
        }
        pub fn acquire(self: *Self, a: std.mem.Allocator, work: Work, reply: []const u8) !void {
            // A worker has returned and will no longer access this work item.
            // Acquisition is published before any subsequent Kosmos consumption.
            _ = try currentWork(self, work);
            try requireCustody(self, a, work.task, work.subject_work);
            if (work.recovery != null) return completeRecoveryWork(self, a, work, .{
                .evidence = reply,
            });
            if (work.operation == .workspace_build or work.entry.declaration.capture != null)
                return capture(self, a, work, reply);
            defer releaseWork(self, work);
            errdefer self.namespace.fence();
            var schema = try data.schema.decode(a, work.entry.resume_schema);
            defer schema.deinit();
            try data.schema.validateValue(a, schema.descriptor, reply);
            var decoded = try task(self, a, work.task);
            defer decoded.deinit();
            var value = decoded.value;
            var saved = try Records.read(self, a, .occurrence, work.occurrence, work.task);
            defer saved.deinit();
            const bound = try data.invocation.encodeOwned(data.invocation.Result, a, .{
                .request_identity = saved.value.request,
                .value = reply,
            });
            defer a.free(bound);
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            const previous = value.revision;
            value.revision = try std.math.add(u64, previous, 1);
            try store(self).begin();
            defer store(self).rollback();
            const result = try store(self).putObject(bound);
            _ = try store(self).settle(
                Publish,
                workBinding(work, saved.value.request),
                .acquired,
                .{ .attempt = work.attempt, .reply = result.digest },
            );
            try effectSchedule(self, a, &value, saved.value, .queued, null);
            try persistOccurrence(
                self,
                a,
                value,
                previous,
                .{ .durable = "effect.acquire" },
                saved.value,
                true,
            );
        }
        pub fn unknown(self: *Self, a: std.mem.Allocator, work: Work) !void {
            _ = try currentWork(self, work);
            try requireCustody(self, a, work.task, work.subject_work);
            if (work.recovery != null) return completeRecoveryWork(self, a, work, null);
            defer releaseWork(self, work);
            errdefer self.namespace.fence();
            var decoded = try task(self, a, work.task);
            defer decoded.deinit();
            var value = decoded.value;
            var saved = try Records.read(self, a, .occurrence, work.occurrence, work.task);
            defer saved.deinit();
            const previous = value.revision;
            value.revision = try std.math.add(u64, previous, 1);
            if (work.subject_work == null and work.subject_residual == null) {
                value.schedule = .parked;
                value.blocker = .unavailable_environment;
            }
            try store(self).begin();
            defer store(self).rollback();
            _ = try store(self).change(workBinding(work, saved.value.request), .{
                .unknown = work.attempt,
            });
            if (work.subject_work == null and work.subject_residual == null) try event(
                self,
                &value,
                .delivery_unknown,
                "{}",
            );
            try effectSchedule(self, a, &value, saved.value, .parked, .unavailable_environment);
            try persist(self, a, value, previous, "effect.unknown", .preserve);
            if (work.subject_work != null or work.subject_residual != null)
                Scheduling.withdraw(self, work.subject());
            try retire(self, a);
        }
        pub fn notSent(self: *Self, a: std.mem.Allocator, work: Work) !void {
            return notSentBlocked(self, a, work, .unavailable_environment);
        }

        fn notSentEvent(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            work: Work,
            blocker: state.Blocker,
        ) !void {
            if (work.subject_work != null or work.subject_residual != null) return;
            try event(self, value, .blocked, try std.fmt.allocPrint(
                a,
                "{{\"delivery\":\"definitely_not_sent\",\"reason\":\"{s}\"}}",
                .{@tagName(blocker)},
            ));
        }

        fn notSentBlocked(
            self: *Self,
            a: std.mem.Allocator,
            work: Work,
            blocker: state.Blocker,
        ) !void {
            _ = try currentWork(self, work);
            try requireCustody(self, a, work.task, work.subject_work);
            if (work.recovery != null) return completeRecoveryWork(self, a, work, null);
            defer releaseWork(self, work);
            errdefer self.namespace.fence();
            var decoded = try task(self, a, work.task);
            defer decoded.deinit();
            var value = decoded.value;
            var saved = try Records.read(self, a, .occurrence, work.occurrence, work.task);
            defer saved.deinit();
            const previous = value.revision;
            value.revision = try std.math.add(u64, previous, 1);
            const subject = try occurrenceSubject(self, a, value, saved.value);
            const cancelling = subject.cancellation == .preempt;
            if (cancelling) try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            if (work.subject_work == null and work.subject_residual == null) {
                value.blocker = if (cancelling) null else blocker;
                value.schedule = if (cancelling) .queued else .parked;
            }
            try store(self).begin();
            defer store(self).rollback();
            try retainNonTransmission(self, work);
            const b = workBinding(work, saved.value.request);
            _ = try store(self).markNotSent(Publish, b, work.attempt);
            try notSentEvent(self, a, &value, work, blocker);
            try effectSchedule(
                self,
                a,
                &value,
                saved.value,
                if (cancelling) .queued else .parked,
                if (cancelling) null else blocker,
            );
            try persistOccurrence(
                self,
                a,
                value,
                previous,
                .{ .durable = "effect.not-sent" },
                saved.value,
                cancelling,
            );
            if (!cancelling and (work.subject_work != null or work.subject_residual != null))
                Scheduling.withdraw(self, work.subject());
        }
        fn retainNonTransmission(self: *Self, work: Work) !void {
            if (work.entry.declaration.capture == null) return;
            const prepared = work.prepared orelse return error.InvalidPreparedRequest;
            try store(self).recordNotSent(
                work.task,
                work.occurrence,
                work.attempt,
                try store(self).putObject(prepared),
            );
        }
    };
}
