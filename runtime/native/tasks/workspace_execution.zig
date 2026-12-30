const Cleanup = @import("../store.zig").Cleanup;
const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const evaluator = @import("protean_evaluator");
const kosmos = @import("kosmos");
const cuts = @import("certified_publication.zig");
const certification = @import("../certification.zig");
const request_stage = @import("request_stage.zig");
const workspace = @import("../workspace_state.zig");
const instrument = @import("../workspace_instrument.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const task_types = @import("types.zig");
const Admission = task_types.Admission;
const Stepped = task_types.Stepped;
const GuardOperation = task_types.GuardOperation;
const SelectedRuntime = task_types.SelectedRuntime;
const Step = task_types.Step;
const Work = task_types.Work;
const operation = task_types.operation;
const same = task_types.same;
const turn_verdict = @import("turn_verdict.zig");

const Publish = opaque {};

pub fn publishes(comptime T: type) bool {
    return T == Publish;
}

const RestoredWorkAttempt = struct {
    attempt: ?evaluator.Attempt,
    omission: ?evaluator.Omission,
};

const AdvanceOp = struct {
    issued: GuardOperation = .{ .operation_id = null, .request = @splat(0), .command = null },
    clear_drop: bool = false,
    carried_drop: ?evaluator.Omission = null,
};

const HoldDrop = struct {
    clear_drop: bool = false,
    live_drop: ?evaluator.Omission = null,
    recaptured: bool = false,
};

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const agreedGuard = Guards.agreedGuard;
        const blockControllerRequest = Succession.blockControllerRequest;
        const blockedOccurrence = Root.blockedOccurrence;
        const capsuleDependencies = Realization.capsuleDependencies;
        const compatible = Controller.compatible;
        const controllerOffer = ControllerProtocol.controllerOffer;
        const dispatch = Worker.dispatch;
        const effectSchedule = Root.effectSchedule;
        const guestSegmentFact = GuestValidation.guestSegmentFact;
        const guestSegmentKey = GuestValidation.guestSegmentKey;
        const hasLocalCustody = Lifecycle.hasLocalCustody;
        const readyForTurn = Lifecycle.readyForTurn;
        const interpretCapture = Worker.interpretCapture;
        const observerAdvanceAllowed = Observers.observerAdvanceAllowed;
        const observerGuestQuantum = Observers.observerGuestQuantum;
        const parkWorkspaceOnClose = control_ops.parkWorkspaceOnClose;
        const persist = Records.persist;
        const projectionBinding = Worker.projectionBinding;
        const publicationSchedule = Access.publicationSchedule;
        const pumpObserver = Observers.pumpObserver;
        const record = Records.record;
        const replay = Records.replay;
        const requireCustody = Lifecycle.requireCustody;
        const requireRuntimePolicy = Observations.requireRuntimePolicy;
        const retainObservedOuter = Observers.retainObservedOuter;
        const runtimeProvenance = Guards.runtimeProvenance;
        const snapshotRecord = Records.snapshotRecord;
        const store = Lifecycle.store;
        const subjectRemove = Scheduling.subjectRemove;
        const validatePublishedCapsuleTrace = Realization.validatePublishedCapsuleTrace;
        const workspaceCommit = publication_ops.workspaceCommit;
        const workspaceGuardAdvance = Guards.workspaceGuardAdvance;
        const workspaceMaterializeSnapshot = Inspection.workspaceMaterializeSnapshot;
        const workspaceParentStopped = Access.workspaceParentStopped;
        const workspacePublishValue = Inspection.workspacePublishValue;
        const workspaceRuntime = Programs.workspaceRuntime;
        const workspaceValueReference = Contexts.workspaceValueReference;
        const writeWorkspaceWork = publication_ops.writeWorkspaceWork;
        const ControllerProtocol = @import("controller_protocol.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Succession = @import("controller_succession.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Worker = @import("worker_execution.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Contexts = @import("workspace_contexts.zig").Operations(Types, Self);
        const control_ops = @import("workspace_control.zig").Operations(Types, Self);
        const Guards = @import("workspace_guards.zig").Operations(Types, Self);
        const GuestValidation = @import("workspace_guest_validation.zig").Operations(Types, Self);
        const Inspection = @import("workspace_inspection.zig").Operations(Types, Self);
        const Interaction = @import("workspace_interaction.zig").Operations(Types, Self);
        const Observations = @import("workspace_observations.zig").Operations(Types, Self);
        const Observers = @import("workspace_observers.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const publication_ops = @import("workspace_publication.zig").Operations(Types, Self);
        const Realization = @import("workspace_realization.zig").Operations(Types, Self);
        fn workspaceTracePublication(
            self: *Self,
            a: std.mem.Allocator,
            value: workspace.Work,
            trace: kosmos.Instrumentation.Output,
            outer: ?@import("request_stage.zig").Outer,
        ) !evaluator.Outcome(workspace.RuntimeTrace) {
            const driver = self.residents.active.?.driver.work;
            const bytes = if (outer) |saved| saved.bytes else switch (try driver.publishCapsule(
                a,
                .outer_execution,
                runtimeProvenance(value),
            )) {
                .ok => |receipt| receipt.capsule,
                .refused => |why| return .{ .refused = why },
            };
            defer if (outer == null) a.free(bytes);
            const code = switch (try driver.runtimeBytes(a)) {
                .ok => |held| held,
                .refused => |why| return .{ .refused = why },
            };
            defer a.free(code);
            _ = try store(self).putObject(code);
            return .{ .ok = .{
                .output = trace,
                .capsule = try store(self).putObject(bytes),
                .dependencies = .{ .items = try capsuleDependencies(a, bytes) },
            } };
        }
        fn workspacePublishRequestedPort(
            self: *Self,
            a: std.mem.Allocator,
            value: *workspace.Work,
            program: workspace.Program,
            request: data.invocation.Request,
            next: occurrence.Occurrence,
        ) !void {
            for (program.description.ports.items) |port| {
                if (!same(port.identity.bytes, request.binding.semantic_identity)) continue;
                if (!std.meta.eql(
                    storage.digest(request.binding.resume_schema),
                    port.command.digest,
                ) or
                    !std.meta.eql(
                        storage.digest(request.binding.payload_schema),
                        port.payload.digest,
                    )) return error.CorruptState;
                var port_id: state.Digest = undefined;
                try self.io.randomSecure(&port_id);
                value.port_generation = try std.math.add(u64, value.port_generation, 1);
                const exposed: workspace.Port = .{
                    .id = port_id,
                    .task = value.task,
                    .work = value.id,
                    .program = program.artifact,
                    .occurrence = next.id,
                    .request = next.request_object,
                    .request_identity = next.request,
                    .generation = value.port_generation,
                    .interface = port,
                    .payload = try store(self).putObject(request.binding.payload),
                };
                try store(self).createRecord(
                    workspace.Port,
                    "workspace_port",
                    port_id,
                    value.task,
                    exposed,
                );
                value.current_port = try snapshotRecord(
                    self,
                    workspace.Port,
                    a,
                    "workspace_port",
                    port_id,
                    value.task,
                );
                break;
            }
        }
        fn workspaceRequestedPublication(
            self: *Self,
            a: std.mem.Allocator,
            value: *workspace.Work,
            pending: anytype,
            request: data.invocation.Request,
        ) !void {
            var id: state.Digest = undefined;
            try self.io.randomSecure(&id);
            const next = try store(self).issue(Publish, .{
                .id = id,
                .task = value.task,
                .work = value.id,
                .request = request.request_identity,
            }, pending.request);
            value.current_occurrence = id;
            if (value.delegation != null) {
                if (value.instrument_occurrence != null) return error.CorruptState;
                value.instrument_occurrence = id;
            }
            value.outcome_kind = .requested;
            var program = try self.workspaceProgram(a, value.task, value.program);
            defer program.deinit();
            try workspacePublishRequestedPort(self, a, value, program.value, request, next);
            try store(self).createRecord(
                workspace.ExecutionRoute,
                "execution_route",
                id,
                value.task,
                .{
                    .id = id,
                    .task = value.task,
                    .work = value.id,
                    .image = program.value.description.image,
                    .program_identity = request.binding.program_identity,
                    .port = value.current_port,
                    .delegation = value.delegation,
                },
            );
        }
        pub fn workspacePublication(
            self: *Self,
            a: std.mem.Allocator,
            value: *workspace.Work,
            released: cuts.Released,
        ) !?evaluator.Driver.Refused {
            const publication = released.publication;
            value.guest_work = publication.guest_work;
            if (value.blocker == .observation_blocked or state.Blocker.held(value.blocker))
                value.blocker = null;
            value.runtime_trace = null;
            turn_verdict.endOuter(value, null);
            turn_verdict.clearRuntimeCapsule(value);
            const outcome = released.outcome();
            if (publication.trace) |trace| {
                const published =
                    try workspaceTracePublication(self, a, value.*, trace, released.outer);
                switch (published) {
                    .ok => |saved| value.runtime_trace = saved,
                    .refused => |why| return why,
                }
            }
            errdefer if (value.runtime_trace) |trace| a.free(trace.dependencies.items);
            value.schedule = .parked;
            switch (outcome) {
                .progressed => value.outcome_kind = .progressed,
                .yielded => value.outcome_kind = .yielded,
                .completed => |bytes| {
                    value.outcome_kind = .completed;
                    if (value.observer) |*observer| observer.consumed_revision =
                        observer.source_revision;
                    value.result = try store(self).putObject(bytes);
                    var program = try self.workspaceProgram(a, value.task, value.program);
                    defer program.deinit();
                    if (value.delegation == null) value.result_value =
                        try workspaceResultValue(self, a, value.*, program.value);
                },
                .failed => {
                    value.outcome_kind = .failed;
                },
                .cancelled => {
                    value.outcome_kind = .cancelled;
                },
                .requested => |pending| {
                    const decoded = released.decided.request.?.value;
                    try workspaceRequestedPublication(self, a, value, pending, decoded);
                },
                .needs_capacity => unreachable,
            }
            // No unbound external request is dispatched. A run policy grants
            // continued computation, never the authority to invent an answer.
            value.schedule = publicationSchedule(workspace.ControlObservation.from(.{
                .work = value.*,
                .occurrence = null,
            }));
            if (publication.segment) |segment|
                GuestValidation.retainGuestSegmentProof(
                    guestSegmentKey(guestSegmentFact(segment, value.*)),
                );
            return null;
        }
        fn openRestoredControl(
            self: *Self,
            a: std.mem.Allocator,
            ref: state.Reference,
        ) !contracts.Decoded(data.invocation.Control) {
            const bytes = try store(self).object(a, ref, null);
            defer a.free(bytes);
            return contracts.decodeOwned(data.invocation.Control, a, bytes);
        }
        fn restoredWorkAttempt(
            self: *Self,
            a: std.mem.Allocator,
            value: workspace.Work,
            pending: anytype,
        ) !RestoredWorkAttempt {
            const attempt = try Lifecycle.openAttempt(self, a, pending.attempt);
            const publisher = request_stage.Publisher.of(
                .{ .task = value.task, .work = value.id },
                .work,
            );
            const pending_drop = if (attempt == null)
                if (self.certifier) |cert| try cert.pendingDrop(publisher) else null
            else
                null;
            const omission = if (attempt != null)
                null
            else
                certification.Owner.restoreOmission(
                    pending.droppedOmission(),
                    pending.resumeOmission(),
                    pending_drop,
                );
            return .{ .attempt = attempt, .omission = omission };
        }
        fn workspaceRestoreCapsule(
            self: *Self,
            a: std.mem.Allocator,
            value: workspace.Work,
            pending: anytype,
            image: storage.Content,
            runtime: kosmos.RuntimeArtifact,
        ) !*evaluator.Driver {
            try validatePublishedCapsuleTrace(
                self,
                a,
                value,
                pending.capsule,
                value.runtime,
                null,
                pending,
            );
            const revision = try std.math.add(u64, value.execution_revision, 1);
            if (try Refusals.fencedOperation(self, pending)) {
                const checkpoint = try store(self).object(a, value.checkpoint, null);
                defer a.free(checkpoint);
                const floor = try Refusals.floorOf(self, a, value.floor, pending);
                return evaluator.Driver.openFloored(
                    self.allocator,
                    self.roots.host(),
                    image,
                    .{ .state = checkpoint },
                    runtime,
                    self.execution(.{ .task = value.task, .work = value.id }, revision),
                    floor orelse 0,
                );
            }
            const bytes = try store(self).object(a, pending.capsule, null);
            defer a.free(bytes);
            const Owner = struct {
                work: workspace.Work,
                reference: state.Reference,
                fn claim(
                    context: *anyopaque,
                    ref: kosmos.Capsule.Reference,
                    record_value: kosmos.Capsule.Record,
                    _: kosmos.Capsule.Reference,
                ) kosmos.Capsule.ClaimError!void {
                    const owner: *@This() = @ptrCast(@alignCast(context));
                    if (!std.meta.eql(ref.digest, owner.reference.digest) or
                        ref.bytes != owner.reference.bytes or
                        !std.meta.eql(
                            record_value.provenance,
                            runtimeProvenance(owner.work),
                        )) return error.UnauthorizedCapsule;
                }
            };
            // The task's immutable publication and current exclusive native
            // namespace ownership authorize this one resident installation.
            var owner: Owner = .{ .work = value, .reference = pending.capsule };
            var control = try openRestoredControl(self, a, pending.control);
            defer control.deinit();
            const restored = try restoredWorkAttempt(self, a, value, pending);
            defer if (restored.attempt) |held| a.free(held.record);
            const driver = try evaluator.Driver.openCapsule(
                self.allocator,
                self.roots.host(),
                image,
                runtime,
                bytes,
                .{ .context = &owner, .claim = Owner.claim },
                pending.origin,
                restored.attempt,
                restored.omission,
                self.execution(.{ .task = value.task, .work = value.id }, revision),
            );
            driver.bindSegmentOrigin(
                .{ .digest = value.checkpoint.digest, .bytes = value.checkpoint.bytes },
                control.value,
                pending.guest_quantum,
            );
            return driver;
        }
        fn carryWorkDrop(
            self: *Self,
            value: workspace.Work,
            driver: *evaluator.Driver,
        ) !void {
            if (driver.advancing()) return;
            const outer_drop = if (value.outer_operation) |pending|
                pending.droppedOmission()
            else
                null;
            const publisher = request_stage.Publisher.of(
                .{ .task = value.task, .work = value.id },
                .work,
            );
            const saved = outer_drop orelse if (self.certifier) |owner|
                try owner.pendingDrop(publisher)
            else
                null;
            if (saved) |report| {
                errdefer Lifecycle.endActive(self, .discard) catch self.namespace.fence();
                try driver.carryDropped(report);
            }
        }
        pub fn workspaceResident(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            value: workspace.Work,
        ) !*evaluator.Driver {
            return workspaceResidentIn(self, a, parent, value, false, null);
        }
        fn reusableWorkResident(
            self: *Self,
            active: task_types.Active,
            value: workspace.Work,
            capsule: ?state.Reference,
            skip_drop: bool,
        ) !bool {
            if (!contracts.eql(active.task, value.task) or active.subject != .work or
                !contracts.eql(active.subject.work, value.id) or
                active.execution_revision != value.execution_revision or
                active.realization_revision != value.realization_revision or
                !contracts.eql(active.outer_operation, capsule)) return false;
            if (skip_drop and active.driver.work.droppedOmission() != null) return false;
            return capsule != null or
                try readyForTurn(self, active, value.floor, value.runtime_trace != null);
        }
        fn workspaceResidentIn(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            value: workspace.Work,
            skip_drop: bool,
            carried_drop: ?evaluator.Omission,
        ) !*evaluator.Driver {
            if (!contracts.eql(value.task, parent.id)) return error.InvalidState;
            const subject: workspace.Subject = .{ .task = value.task, .work = value.id };
            try Lifecycle.dropTurn(self, subject);
            try Lifecycle.focus(self, a, subject, parent);
            const capsule: ?state.Reference = if (value.outer_operation) |op| op.capsule else null;
            if (self.residents.active) |active| {
                if (try reusableWorkResident(self, active, value, capsule, skip_drop))
                    return active.driver.work;
                try Lifecycle.displaceFor(self, a, parent, .retire);
            }
            const revision = try std.math.add(u64, value.execution_revision, 1);
            var artifact = try self.workspaceProgram(a, value.task, value.program);
            defer artifact.deinit();
            const image =
                try store(self).objectContent(a, artifact.value.description.image, null);
            defer a.free(image.bytes);
            const checkpoint = try store(self).object(a, value.checkpoint, null);
            defer a.free(checkpoint);
            var selected: ?SelectedRuntime = if (value.runtime) |ref| try Programs.workspaceRuntime(
                self,
                a,
                value.task,
                ref.digest,
                value.program,
            ) else null;
            defer if (selected) |*item| item.deinit();
            if (selected) |item| if (!contracts.eql(
                value.runtime.?,
                try workspace.runtimeSelection(a, item.record.value),
            )) return error.InvalidRuntime;
            const host = self.recordingHost();
            const packaged = try self.roots.retainRuntime();
            defer task_types.releaseRuntime(host, packaged);
            const runtime = if (selected) |item| item.admitted else packaged;
            const driver = if (value.outer_operation) |pending|
                try workspaceRestoreCapsule(self, a, value, pending, image, runtime)
            else
                try evaluator.Driver.openFloored(
                    self.allocator,
                    host.package(),
                    image,
                    .{ .state = checkpoint },
                    runtime,
                    self.execution(.{ .task = value.task, .work = value.id }, revision),
                    value.floor orelse 0,
                );
            Lifecycle.install(self, .{
                .task = value.task,
                .subject = .{ .work = value.id },
                .execution_revision = value.execution_revision,
                .realization_revision = value.realization_revision,
                .outer_operation = capsule,
                .driver = .{ .work = driver },
            });
            if (carried_drop) |report| {
                errdefer Lifecycle.endActive(self, .discard) catch self.namespace.fence();
                try driver.carryDropped(report);
            } else if (!skip_drop) try carryWorkDrop(self, value, driver);
            return driver;
        }
        fn workspaceResultValue(
            self: *Self,
            a: std.mem.Allocator,
            value: workspace.Work,
            program: workspace.Program,
        ) !state.Reference {
            const derivation = try workspaceResultDerivation(self, a, value, program);
            defer a.free(derivation.sources.items);
            return workspacePublishValue(
                self,
                a,
                value.task,
                program.description.result_schema,
                value.result.?,
                derivation,
            );
        }
        pub fn workspaceResultDerivation(
            _: *Self,
            a: std.mem.Allocator,
            value: workspace.Work,
            program: workspace.Program,
        ) !workspace.Derivation {
            const source_value = value.input_value orelse return error.CorruptState;
            const antecedents = try a.alloc(state.Reference, value.inputs.items.len + 1);
            antecedents[0] = source_value;
            @memcpy(antecedents[1..], value.inputs.items);
            return .{
                .kind = if (value.trial != null) .trial else .computation,
                .sources = .{ .items = antecedents },
                .program = program.artifact,
                .work = value.id,
            };
        }
        fn workspaceInstrumentSnapshotAnswer(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            delegation: workspace.Delegation,
            port: workspace.Port,
            answer: []const u8,
        ) !state.Reference {
            const snapshot = delegation.snapshot orelse return error.CorruptState;
            const selected = delegation.selection.snapshot;
            const ref = try workspaceMaterializeSnapshot(
                self,
                a,
                parent,
                snapshot,
                .{
                    .path = selected.path,
                    .offset = selected.offset,
                    .maximum = selected.maximum,
                },
            );
            const acquired = try workspaceValueReference(
                self,
                a,
                parent.id,
                try wp.reference(a, .value, ref.digest),
            );
            if (!std.meta.eql(acquired.schema, port.interface.argument) or
                !std.meta.eql(acquired.value, state.Reference{
                    .digest = storage.digest(answer),
                    .bytes = answer.len,
                })) return error.CorruptState;
            return ref;
        }
        fn workspaceInstrumentModelAnswer(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            child: workspace.Work,
            delegation: workspace.Delegation,
            delegation_ref: state.Reference,
            port: workspace.Port,
            answer: []const u8,
        ) !state.Reference {
            var pending = try Records.read(
                self,
                a,
                .occurrence,
                child.instrument_occurrence orelse return error.CorruptState,
                parent.id,
            );
            defer pending.deinit();
            if (pending.value.state != .admitted or pending.value.state.admitted != .reply)
                return error.CorruptState;
            var capture_value = try Records.read(
                self,
                a,
                .capture,
                pending.value.state.admitted.reply.attempt,
                parent.id,
            );
            defer capture_value.deinit();
            const sources = try Contexts.delegatedAnswerSources(self, a, delegation);
            defer a.free(sources);
            return try workspacePublishValue(
                self,
                a,
                parent.id,
                port.interface.argument,
                try store(self).putObject(answer),
                .{
                    .kind = .judgment,
                    .sources = .{ .items = sources },
                    .work = child.id,
                    .delegation = delegation_ref,
                    .capture = capture_value.value.response orelse return error.CorruptState,
                },
            );
        }
        fn workspaceInstrumentAnswer(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            child: workspace.Work,
        ) !?state.Reference {
            var output = try contracts.decodeOwned(
                instrument.Output,
                a,
                try store(self).object(a, child.result orelse return error.CorruptState, null),
            );
            defer output.deinit();
            if (output.value != .answer) return null;
            const delegation_ref = child.delegation orelse return error.CorruptState;
            var admitted = try contracts.decodeOwned(
                workspace.Delegation,
                a,
                try store(self).object(a, delegation_ref, null),
            );
            defer admitted.deinit();
            const delegation = admitted.value;
            if (!std.meta.eql(delegation.instrument, child.id) or
                !std.meta.eql(delegation.task, parent.id))
                return error.CorruptState;
            var port = try contracts.decodeOwned(
                workspace.Port,
                a,
                try store(self).object(a, delegation.port, null),
            );
            defer port.deinit();
            const schema = try store(self).object(a, port.value.interface.argument, null);
            var descriptor = try data.schema.decode(a, schema);
            defer descriptor.deinit();
            try data.schema.validateValue(a, descriptor.descriptor, output.value.answer.bytes);
            if (delegation.selection == .snapshot)
                return try workspaceInstrumentSnapshotAnswer(
                    self,
                    a,
                    parent,
                    delegation,
                    port.value,
                    output.value.answer.bytes,
                );
            if (delegation.selection != .model) return error.CorruptState;
            return try workspaceInstrumentModelAnswer(
                self,
                a,
                parent,
                child,
                delegation,
                delegation_ref,
                port.value,
                output.value.answer.bytes,
            );
        }
        fn workspaceApplyAnswer(self: *Self, a: std.mem.Allocator, child: workspace.Work) !void {
            var parent = try self.task(a, child.task);
            defer parent.deinit();
            if (!try delegationCurrent(self, a, parent.value, child)) return;
            var admitted = try contracts.decodeOwned(
                workspace.Delegation,
                a,
                try store(self).object(a, child.delegation.?, null),
            );
            defer admitted.deinit();
            var target = try self.workspaceWork(a, child.task, admitted.value.work);
            defer target.deinit();
            var port = try contracts.decodeOwned(
                workspace.Port,
                a,
                try store(self).object(a, admitted.value.port, null),
            );
            defer port.deinit();
            const operation_id = try std.fmt.allocPrint(a, "delegation-{s}", .{
                std.fmt.bytesToHex(admitted.value.id, .lower),
            });
            defer a.free(operation_id);
            const prior_issuer = Records.issue(self, operation_id);
            defer self.owner_operation = prior_issuer;
            _ = try self.workspaceInteract(
                a,
                operation_id,
                child.task,
                .{ .expected = .{
                    .work = try wp.reference(a, .work, target.value.id),
                    .execution_revision = target.value.execution_revision,
                    .control_revision = target.value.control_revision,
                }, .port = try wp.reference(
                    a,
                    .port,
                    port.value.id,
                ), .generation = port.value.generation, .command = .{ .resume_value = .{
                    .reference = try wp.reference(a, .value, child.answer_value.?.digest),
                } } },
            );
        }
        pub fn delegationCurrent(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            child: workspace.Work,
        ) !bool {
            if (parent.terminal() or parent.cancellation != null) return false;
            const ref = child.delegation orelse return false;
            var delegation = try contracts.decodeOwned(
                workspace.Delegation,
                a,
                try store(self).object(a, ref, null),
            );
            defer delegation.deinit();
            const admitted = delegation.value;
            if (!std.meta.eql(admitted.task, parent.id) or
                !std.meta.eql(admitted.instrument, child.id))
                return error.CorruptState;
            if (!try hasLocalCustody(self, a, parent.id, admitted.work)) return false;
            var target = try self.workspaceWork(a, parent.id, admitted.work);
            defer target.deinit();
            return target.value.cancellation == null and
                !target.value.terminal() and
                target.value.control_revision == admitted.control_revision and
                std.meta.eql(target.value.current_port, admitted.port);
        }
        fn controllerTrialResponse(
            self: *Self,
            a: std.mem.Allocator,
            trial: workspace.Trial,
            request: data.invocation.Request,
        ) ![]u8 {
            for (trial.responses.items) |item| {
                if (!same(item.identity.bytes, request.binding.semantic_identity)) continue;
                var payload = try contracts.decodeOwned(
                    workspace.ValueArtifact,
                    a,
                    try store(self).object(a, item.payload, null),
                );
                defer payload.deinit();
                if (!std.meta.eql(
                    payload.value.schema.digest,
                    storage.digest(request.binding.payload_schema),
                ) or !std.meta.eql(
                    payload.value.value.digest,
                    storage.digest(request.binding.payload),
                )) continue;
                var response = try contracts.decodeOwned(
                    workspace.ValueArtifact,
                    a,
                    try store(self).object(a, item.response, null),
                );
                defer response.deinit();
                if (!std.meta.eql(
                    response.value.schema.digest,
                    storage.digest(request.binding.resume_schema),
                )) return error.SchemaMismatch;
                return store(self).object(a, response.value.value, null);
            }
            return error.ObservationUnavailable;
        }
        pub fn controllerTrialReply(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            request: data.invocation.Request,
        ) ![]u8 {
            var trial = try record(
                self,
                workspace.Trial,
                a,
                "workspace_trial",
                work.trial orelse return error.InvalidControllerTrial,
                work.task,
            );
            defer trial.deinit();
            var program = try self.workspaceProgram(a, work.task, work.program);
            defer program.deinit();
            const descriptor = program.value.description.controller orelse
                return error.InvalidControllerTrial;
            const c = contracts.controller;
            if (same(request.binding.semantic_identity, c.boot_identity)) {
                const input = try store(self).object(a, work.input, null);
                defer a.free(input);
                if (!same(input, request.binding.payload)) return error.InvalidControllerTrial;
                return a.dupe(u8, &.{});
            }
            if (same(request.binding.semantic_identity, c.offer_identity)) {
                var parent = try self.task(a, work.task);
                defer parent.deinit();
                var binding = projectionBinding(self, parent.value);
                binding.execution = request.binding.program_identity;
                binding.trial = .{ .work = work.id, .view = trial.value.view };
                return controllerOffer(self, a, binding, request.binding.payload);
            }
            if (same(request.binding.semantic_identity, c.handoff_identity)) {
                const model = for (descriptor.imports.items) |item| {
                    if (item.import == .deliberate) break item;
                } else return error.InvalidControllerTrial;
                var schema = try data.schema.decode(a, model.payload.bytes);
                defer schema.deinit();
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const facts =
                    try data.admission.schemas(arena.allocator(), schema.descriptor.types);
                var reader: data.wire.Reader = .{ .input = request.binding.payload };
                _ = try data.admission.readValue(
                    arena.allocator(),
                    schema.descriptor.types,
                    facts,
                    schema.descriptor.root,
                    &reader,
                );
                return std.mem.concat(a, u8, &.{ request.binding.payload[reader.position..], &.{
                    0,
                } });
            }
            return controllerTrialResponse(self, a, trial.value, request);
        }
        pub fn controllerTrialAllowsLive(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            request: data.invocation.Request,
        ) !bool {
            if (!same(
                request.binding.semantic_identity,
                contracts.controller.effect_prefix ++ "deliberate",
            )) return false;
            const entry = for (self.handlers.entries) |item| {
                if (item.declaration.controller_import == .deliberate) break item;
            } else return false;
            if (entry.declaration.kind != .leaf or !entry.declaration.inference) return false;
            var trial = try record(
                self,
                workspace.Trial,
                a,
                "workspace_trial",
                work.trial orelse return error.InvalidControllerTrial,
                work.task,
            );
            defer trial.deinit();
            return trial.value.selection == .synthetic and
                trial.value.selection.synthetic.live_inference;
        }
        fn settleControllerTrial(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work: workspace.Work,
            pending: occurrence.Occurrence,
        ) !Step {
            const request_bytes = try store(self).object(a, pending.request_object, null);
            defer a.free(request_bytes);
            var request = try data.invocation.decode(data.invocation.Request, a, request_bytes);
            defer request.deinit();
            const payload = controllerTrialReply(self, a, work, request.value) catch |err| {
                if (err == error.ObservationUnavailable) {
                    if (try controllerTrialAllowsLive(self, a, work, request.value))
                        return dispatch(self, a, parent, pending);
                    return blockedOccurrence(self, a, parent, pending, .unavailable_environment);
                }
                return blockControllerRequest(self, a, parent, pending, err);
            };
            defer a.free(payload);
            var schema = try data.schema.decode(a, request.value.binding.resume_schema);
            defer schema.deinit();
            data.schema.validateValue(a, schema.descriptor, payload) catch |err|
                return blockControllerRequest(self, a, parent, pending, err);
            const reply = try data.invocation.encodeOwned(data.invocation.Result, a, .{
                .request_identity = pending.request,
                .value = payload,
            });
            defer a.free(reply);
            const binding: occurrence.Binding = .{
                .id = pending.id,
                .task = parent.id,
                .work = work.id,
                .request = pending.request,
            };
            var value = parent;
            value.revision = try std.math.add(u64, value.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            const result = try store(self).putObject(reply);
            const acquired = try store(self).settle(Publish, binding, .immediate, .{
                .attempt = pending.id,
                .reply = result.digest,
            });
            try effectSchedule(self, a, &value, acquired, .queued, null);
            try persist(self, a, value, parent.revision, "controller.trial-reply", .preserve);
            return .progressed;
        }
        fn parkControllerTrialReply(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
        ) !Step {
            var value = initial;
            value.schedule = .parked;
            value.event_watermark = try std.math.add(u64, parent.event_high, 1);
            try store(self).begin();
            defer store(self).rollback();
            try writeWorkspaceWork(self, &value, .replace);
            _ = try workspaceCommit(
                self,
                a,
                parent,
                null,
                @splat(0),
                value.id,
                .work,
                try snapshotRecord(self, workspace.Work, a, "workspace_work", value.id, value.task),
                null,
            );
            return .progressed;
        }
        fn workspaceCancel(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: workspace.Work,
        ) !Step {
            _ = try workspaceAdvance(
                self,
                a,
                parent,
                value,
                .{ .cancel = .{ .text = value.cancellation.?.bytes } },
                null,
                @splat(0),
                null,
            );
            return .progressed;
        }
        pub fn deliveryBlocker(pending: occurrence.Occurrence) ?state.Blocker {
            return switch (pending.state) {
                .refused, .unknown, .not_sent => .unavailable_environment,
                else => null,
            };
        }
        fn pumpWorkspaceDelivery(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: workspace.Work,
            pending: occurrence.Occurrence,
        ) !?Step {
            if (pending.state == .captured) return try interpretCapture(self, a, parent, pending);
            if (deliveryBlocker(pending)) |reason|
                return try blockedOccurrence(self, a, parent, pending, reason);
            if (pending.state == .ready and value.trial != null)
                return try settleControllerTrial(self, a, parent, value, pending);
            if (pending.state == .ready and value.delegation != null) {
                if (!try delegationCurrent(self, a, parent, value))
                    return try blockedOccurrence(self, a, parent, pending, .denied);
                return try dispatch(self, a, parent, pending);
            }
            return null;
        }
        fn pumpWorkspaceOccurrence(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: workspace.Work,
            id: state.Digest,
        ) !Step {
            var pending = try Records.read(self, a, .occurrence, id, value.task);
            defer pending.deinit();
            if (try cancelDelivery(self, a, value, pending.value, null))
                return workspaceCancel(self, a, parent, value);
            if (try pumpWorkspaceDelivery(
                self,
                a,
                parent,
                value,
                pending.value,
            )) |step| return step;
            if (pending.value.state != .settled_reply) return .idle;
            if (value.trial != null and
                value.policy.continuation == .explicit_only and value.cancellation == null)
                return parkControllerTrialReply(self, a, parent, value);
            const reply =
                try store(self).acquiredObject(a, pending.value.state.settled_reply.reply, null);
            defer a.free(reply);
            _ = try workspaceAdvance(
                self,
                a,
                parent,
                value,
                .{ .reply = reply },
                null,
                @splat(0),
                null,
            );
            return .progressed;
        }
        fn pumpWorkCut(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            work: *workspace.Work,
            subject: workspace.Subject,
        ) !?Step {
            if (work.cut == null) return null;
            const turn: turn_verdict.Turn = .{ .work = work };
            const pending = turn.pending();
            const turn_cancel = if (pending) |held|
                try turn_verdict.pendingCancel(store(self), a, held)
            else
                null;
            const cut = try Refusals.scope(self, a, parent, turn, .{ .turn_cancel = turn_cancel });
            return switch (turn_verdict.Verdict.plan(cut, .reopen)) {
                .blocks => blk: {
                    subjectRemove(self, subject);
                    break :blk .progressed;
                },
                .abandons => if (try flushAdvanceAllowed(self, a, work.*)) blk: {
                    _ = try Refusals.abandonWork(
                        self,
                        a,
                        parent.*,
                        work.*,
                        work.cancellation.?,
                        .{},
                    );
                    break :blk .progressed;
                } else .idle,
                .runs, .retries => null,
            };
        }
        pub fn pumpWorkspace(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !Step {
            requireCustody(self, a, task_id, work_id) catch |err| {
                if (err != error.CustodyNotLocal) return err;
                subjectRemove(self, .{ .task = task_id, .work = work_id });
                return .idle;
            };
            var saved = try self.workspaceWork(a, task_id, work_id);
            defer saved.deinit();
            const subject: workspace.Subject = .{ .task = task_id, .work = work_id };
            if (saved.value.outcome_kind == .completed and saved.value.observer != null)
                return pumpObserver(self, a, saved.value);
            if (saved.value.terminal() and saved.value.answer_value != null) {
                // Completion and delivery are distinct durable transitions.
                // The retained answer plus its current delegation is the
                // pending transfer, including after explicit task resume.
                try workspaceApplyAnswer(self, a, saved.value);
                subjectRemove(self, subject);
                return .progressed;
            }
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            if (saved.value.terminal() or
                !try workspaceScheduled(self, a, parent.value, saved.value))
            {
                subjectRemove(self, subject);
                return .progressed;
            }
            if ((parent.value.cancellation != null or parent.value.terminal()) and
                saved.value.cancellation == null)
            {
                try parkWorkspaceOnClose(self, a, task_id, work_id);
                subjectRemove(self, subject);
                return .progressed;
            }
            if (try pumpWorkCut(self, a, &parent.value, &saved.value, subject)) |step| return step;
            if (try continueTurn(self, a, &parent.value, saved.value)) return .progressed;
            if (saved.value.outer_operation != null) {
                _ = try workspacePumpWork(
                    self,
                    a,
                    parent.value,
                    saved.value,
                    evaluator.turn_slice,
                    null,
                    @splat(0),
                    null,
                );
                return .progressed;
            }
            if (saved.value.current_occurrence) |id| {
                return pumpWorkspaceOccurrence(self, a, parent.value, saved.value, id);
            }
            _ = try workspaceAdvance(
                self,
                a,
                parent.value,
                saved.value,
                workspaceContinuation(saved.value),
                null,
                @splat(0),
                null,
            );
            return .progressed;
        }
        fn workspaceScheduled(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work: workspace.Work,
        ) !bool {
            if (work.schedule != .parked) return true;
            if (work.blocker != .certification_deferred) return false;
            if (work.cancellation != null)
                return try Recovery.cancellationIntent(self, a, work, parent.event_high) == .retry;
            if (!try hasLocalCustody(self, a, parent.id, null)) return false;
            return Succession.deferredConversion(self, a, parent, work);
        }
        pub fn workspaceContinuation(value: workspace.Work) data.invocation.Control {
            if (value.cancellation != null and !value.cancellation_applied) return .{ .cancel = .{
                .text = value.cancellation.?.bytes,
            } };
            return if (value.outcome_kind == .yielded) .resume_yield else .none;
        }
        pub fn workspaceRunnable(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            child: workspace.Work,
        ) !bool {
            if (!try hasLocalCustody(self, a, parent.id, child.id)) return false;
            if (!child.terminal()) return child.schedule != .parked;
            if (Observers.schedulesSuccessor(self, parent, child)) return true;
            return child.answer_value != null and try delegationCurrent(self, a, parent, child);
        }
        pub fn workspacePump(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            command: @FieldType(wc.Work, "pump"),
        ) !Admission {
            if (command.base_quantum == 0 or command.base_quantum > 1048576)
                return error.InvalidParams;
            const request =
                try operation(workspace.PumpRequest, a, .{
                    .task = task_id,
                    .command = command,
                });
            if (try replay(self, a, operation_id, request)) |prior| return prior;
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try compatible(self, parent.value);
            var work = try Programs.runtimeWorkFor(self, a, task_id, command.expected, .pump);
            defer work.deinit();
            if (work.value.terminal()) return error.InvalidState;
            try Refusals.checkAdmissible(self, a, parent.value, .{ .work = &work.value }, .{});
            if (workspaceParentStopped(self, parent.value) and
                work.value.cancellation == null) return error.InvalidState;
            const verdict =
                try Refusals.admit(self, a, &parent.value, .{ .work = &work.value }, .{});
            try Refusals.requireWorkReady(self, &work.value);
            if (verdict == .abandons) {
                try observerAdvanceAllowed(self, a, work.value);
                return Refusals.abandonWork(
                    self,
                    a,
                    parent.value,
                    work.value,
                    work.value.cancellation.?,
                    .{
                        .operation_id = operation_id,
                        .request = request,
                        .command = .{ .pump = command },
                    },
                );
            }
            if (try queueControllerTrial(
                self,
                a,
                parent.value,
                work.value,
                operation_id,
                request,
                .{
                    .pump = command,
                },
            )) |admitted| return admitted;
            work.value.control_revision = try std.math.add(u64, work.value.control_revision, 1);
            return try workspacePumpWork(
                self,
                a,
                parent.value,
                work.value,
                command.base_quantum,
                operation_id,
                request,
                .{ .pump = command },
            ) orelse error.InvalidState;
        }
        pub fn trialControlReady(
            self: *Self,
            work: workspace.Work,
            delivery: ?turn_verdict.Delivery,
        ) !bool {
            return work.trial != null and work.current_port == null and
                (delivery == .ready or delivery == .not_sent) and
                !try Cleanup.preempts(store(self), work);
        }
        pub fn queueControllerTrial(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            operation_id: []const u8,
            request: state.Digest,
            command: workspace.PublicationCommand,
        ) !?Admission {
            if (initial.trial == null or initial.outer_operation != null) return null;
            const id = initial.current_occurrence orelse return null;
            var pending = try Records.read(self, a, .occurrence, id, parent.id);
            defer pending.deinit();
            const delivery = std.meta.activeTag(pending.value.state);
            if (!try trialControlReady(self, initial, delivery)) return null;
            try requireCustody(self, a, parent.id, initial.id);
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            var value = initial;
            value.control_revision = try std.math.add(u64, value.control_revision, 1);
            value.event_watermark = try std.math.add(u64, parent.event_high, 1);
            value.schedule = .queued;
            value.blocker = null;
            try store(self).begin();
            defer store(self).rollback();
            if (pending.value.state == .not_sent)
                _ = try store(self).change(pending.value.binding(parent.id), .rearm);
            try writeWorkspaceWork(self, &value, .replace);
            const admitted = try workspaceCommit(
                self,
                a,
                parent,
                operation_id,
                request,
                value.id,
                .work,
                try snapshotRecord(self, workspace.Work, a, "workspace_work", value.id, parent.id),
                command,
            );
            return admitted;
        }
        pub fn pendingCleanup(self: *Self, a: std.mem.Allocator, work: workspace.Work) !bool {
            return turn_verdict.pendingCleanup(store(self), a, work);
        }
        pub const Continuation = struct { schedule: state.Schedule, rearm: bool = false };

        pub fn continueCleanup(
            self: *Self,
            work: workspace.Work,
            pending: occurrence.Occurrence,
        ) !?Continuation {
            switch (pending.state) {
                .ready, .not_sent, .awaiting, .refused => {},
                else => return null,
            }
            if (!try Cleanup.protectedAt(store(self), work, pending)) return null;
            const rearm = pending.state == .not_sent and work.cancellation != null;
            const runnable = (pending.state == .ready or rearm) and work.current_port == null;
            return .{ .schedule = if (runnable) .queued else .parked, .rearm = rearm };
        }

        pub fn cancelDelivery(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            pending: occurrence.Occurrence,
            before: ?u64,
        ) !bool {
            if (work.cancellation == null or !contracts.eql(work.current_occurrence, pending.id) or
                !contracts.eql(work.task, pending.task) or !contracts.eql(pending.work, work.id))
                return false;
            if (try Cleanup.protectedAt(store(self), work, pending)) return false;
            if (pending.state != .unknown) return !work.cancellation_applied and
                turn_verdict.deliveryCanCancel(std.meta.activeTag(pending.state));
            _ = unknownCancellationEvent(
                self,
                a,
                work,
                pending.id,
                pending.state.unknown.id,
                before,
            ) catch |err| switch (err) {
                error.StaleOccurrence => return false,
                else => return err,
            };
            return true;
        }
        pub fn nextWorkControl(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            reply: *?[]u8,
        ) !data.invocation.Control {
            const id = work.current_occurrence orelse return workspaceContinuation(work);
            var pending = try Records.read(self, a, .occurrence, id, work.task);
            defer pending.deinit();
            if (pending.value.state == .settled_reply) {
                const ref = pending.value.state.settled_reply.reply;
                reply.* = try store(self).acquiredObject(a, ref, null);
                return .{ .reply = reply.*.? };
            }
            if (!try cancelDelivery(self, a, work, pending.value, null)) return error.WaitingInput;
            return .{ .cancel = .{ .text = work.cancellation.?.bytes } };
        }
        fn workspacePumpQuantum(
            self: *Self,
            a: std.mem.Allocator,
            initial: workspace.Work,
            control: *data.invocation.Control,
            reply_bytes: *?[]u8,
        ) !u64 {
            if (initial.outer_operation) |pending| return pending.guest_quantum;
            control.* = try nextWorkControl(self, a, initial, reply_bytes);
            return advanceQuantum(self, a, initial, control.*);
        }
        fn workspaceSuspendPump(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            driver: *evaluator.Driver,
            control_bytes: ?[]const u8,
            guest_quantum: u64,
            elapsed: u64,
            op: AdvanceOp,
        ) !Suspended {
            const issued = op.issued;
            const provenance = runtimeProvenance(initial);
            const retained = switch (try driver.retainOperation(self.allocator, provenance)) {
                .ok => |image| image,
                .refused => |why| return .{ .refused = why },
            };
            defer retained.deinit(self.allocator);
            const capsule = retained.capsule;
            const attempt = retained.attempt();
            try store(self).begin();
            defer store(self).rollback();
            _ = try store(self).putObject(retained.code);
            const reference = try store(self).putObject(capsule);
            const dependencies = try capsuleDependencies(a, capsule);
            defer a.free(dependencies);
            var value = initial;
            value.outer_operation = .{
                .capsule = reference,
                .origin = retained.origin,
                .dependencies = .{ .items = dependencies },
                .control = if (control_bytes) |bytes|
                    try store(self).putObject(bytes)
                else
                    initial.outer_operation.?.control,
                .guest_quantum = guest_quantum,
                .attempt = if (attempt) |held| try self.certifier.?.retain(held) else null,
                .omission = retained.omission(),
            };
            turn_verdict.clearRuntimeCapsule(&value);
            value.native_publication_nanoseconds +|= elapsed;
            value.event_watermark = try std.math.add(u64, parent.event_high, 1);
            value.schedule = suspendedSchedule(value, driver.sliced(), issued.command);
            value.floor = null;
            try Refusals.progressTurn(self, a, .{ .work = &value }, capsule);
            if (attempt != null or op.clear_drop)
                try clearWorkPendingDrop(self, value.task, value.id);
            try writeWorkspaceWork(self, &value, .replace);
            const admitted = try workspaceCommit(
                self,
                a,
                parent,
                issued.operation_id,
                issued.request,
                value.id,
                .work,
                try snapshotRecord(self, workspace.Work, a, "workspace_work", value.id, value.task),
                issued.command,
            );
            driver.slotCommitted(attempt != null);
            self.residents.active.?.outer_operation = value.outer_operation.?.capsule;
            return .{ .admitted = admitted };
        }
        pub fn suspendedSchedule(
            value: workspace.Work,
            sliced: bool,
            command: ?workspace.PublicationCommand,
        ) state.Schedule {
            if (state.Blocker.certification(value.blocker)) return .parked;
            const pumped = if (command) |issued| issued == .pump else false;
            return if (value.cancellation != null or
                value.policy.continuation == .owner_scheduled or
                (sliced and !pumped)) .queued else .parked;
        }
        pub fn refuseWork(
            self: *Self,
            a: std.mem.Allocator,
            initial: workspace.Work,
            refused: evaluator.Driver.Refused,
            control: data.invocation.Control,
            operation_value: GuardOperation,
        ) !Stepped {
            return refuseWorkIn(self, a, initial, refused, control, .{ .issued = operation_value });
        }
        fn refuseWorkIn(
            self: *Self,
            a: std.mem.Allocator,
            initial: workspace.Work,
            refused: evaluator.Driver.Refused,
            control: data.invocation.Control,
            op: AdvanceOp,
        ) !Stepped {
            const subject: workspace.Subject = .{ .task = initial.task, .work = initial.id };
            const had_live_drop = if (self.residents.active) |active|
                active.subject == .work and contracts.eql(active.task, initial.task) and
                    contracts.eql(active.subject.work, initial.id) and
                    active.driver.work.droppedOmission() != null
            else
                false;
            if (op.clear_drop and refused.settlement != null and !had_live_drop)
                try dropWorkPendingDrop(self, initial.task, initial.id);
            const outcome = try Refusals.refuseCut(self, a, subject, refused, control == .cancel, .{
                .operation_id = op.issued.operation_id,
                .request = op.issued.request,
                .command = op.issued.command,
                .work = initial,
                .execution = .forWork(initial, control),
            });
            if (op.clear_drop and outcome.admitted != null and refused.settlement == null and
                !had_live_drop)
                try dropWorkPendingDrop(self, initial.task, initial.id);
            return outcome.admitted;
        }
        fn unsavedWorkDrop(driver: *evaluator.Driver, initial: workspace.Work) bool {
            if (driver.droppedOmission() == null) return false;
            const pending = initial.outer_operation orelse return true;
            return pending.droppedOmission() == null;
        }
        fn storeAutomaticTurn(
            self: *Self,
            initial: workspace.Work,
            control: data.invocation.Control,
            guest_quantum: u64,
            elapsed: u64,
        ) !void {
            const bytes = try contracts.encodeOwned(@TypeOf(control), self.allocator, control);
            self.residents.active.?.turn = .{
                .event_watermark = initial.event_watermark,
                .control = bytes,
                .quantum = guest_quantum,
                .elapsed = elapsed,
            };
        }
        fn workspacePumpDriver(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            driver: *evaluator.Driver,
            control: data.invocation.Control,
            control_bytes: ?[]const u8,
            guest_quantum: u64,
            base_quantum: u64,
            native_started: anytype,
            op: AdvanceOp,
        ) !Stepped {
            const fallback = Refusals.guardPublication(self);
            errdefer fallback.failed();
            const progress = switch (try driver.pump(base_quantum)) {
                .ok => |value| value,
                .refused => |why| return refuseWorkIn(self, a, initial, why, control, op),
            };
            const elapsed = task_types.elapsedSince(self.io, native_started);
            if (progress == .cut) {
                var publication = switch (try driver.publish(a, .none, 0)) {
                    .published => |value| value,
                    .refused => |why| return refuseWorkIn(self, a, initial, why, control, op),
                };
                defer a.free(publication.outcome);
                publication.guest_work = progress.cut.guest_work;
                return workspaceFinishIn(
                    self,
                    a,
                    parent,
                    initial,
                    control,
                    publication,
                    elapsed,
                    op,
                );
            }
            if (progress != .suspended) return error.InvalidRuntimeProgress;
            const automatic = op.issued.command == null and !op.issued.replaced_outer and
                !unsavedWorkDrop(driver, initial);
            if (automatic and driver.sliced() and self.residents.holds()) {
                try storeAutomaticTurn(self, initial, control, guest_quantum, elapsed);
                return null;
            }
            const suspended = try workspaceSuspendPump(
                self,
                a,
                parent,
                initial,
                driver,
                control_bytes,
                guest_quantum,
                elapsed,
                op,
            );
            return switch (suspended) {
                .admitted => |admitted| admitted,
                .refused => |why| refuseWorkIn(self, a, initial, why, control, op),
            };
        }
        const Suspended = union(enum) { admitted: Admission, refused: evaluator.Driver.Refused };
        fn currentTurn(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
        ) !?contracts.Decoded(data.invocation.Control) {
            const subject: workspace.Subject = .{ .task = work.task, .work = work.id };
            const resident = if (self.residents.owner(subject)) |at|
                self.residents.entries[at].active
            else
                self.residents.active orelse return null;
            if (!task_types.owns(resident, subject)) return null;
            const turn = resident.turn orelse return null;
            if (turn.event_watermark == work.event_watermark) {
                var control = try contracts.decodeOwned(data.invocation.Control, a, turn.control);
                errdefer control.deinit();
                const quantum = if (work.outer_operation) |pending|
                    pending.guest_quantum
                else
                    try advanceQuantum(self, a, work, control.value);
                if (turn.quantum == quantum) return control;
                control.deinit();
            }
            try Lifecycle.dropTurn(self, subject);
            return null;
        }
        fn continueTurn(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            initial: workspace.Work,
        ) !bool {
            const subject: workspace.Subject = .{ .task = initial.task, .work = initial.id };
            var control = try currentTurn(self, a, initial) orelse return false;
            defer control.deinit();
            if (initial.cancellation == null)
                try requireRuntimePolicy(self, a, initial.task, initial.runtime);
            observerAdvanceAllowed(self, a, initial) catch |err| switch (err) {
                error.ObservationBlocked => {
                    try Lifecycle.dropTurn(self, subject);
                    return err;
                },
                else => return err,
            };
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            try Lifecycle.focus(self, a, subject, parent);
            if (self.residents.active == null) return false;
            const turn = self.residents.active.?.turn.?;
            self.residents.active.?.turn = null;
            var consumed = false;
            defer if (consumed) self.allocator.free(turn.control);
            errdefer if (!consumed) {
                if (self.residents.active) |*current| if (task_types.owns(current.*, subject) and
                    current.turn == null)
                {
                    current.turn = turn;
                } else self.allocator.free(turn.control) else self.allocator.free(turn.control);
            };
            var started = std.Io.Clock.awake.now(self.io);
            started.nanoseconds -= turn.elapsed;
            _ = try workspacePumpDriver(
                self,
                a,
                parent.*,
                initial,
                self.residents.active.?.driver.work,
                control.value,
                turn.control,
                turn.quantum,
                evaluator.turn_slice,
                started,
                .{},
            );
            consumed = true;
            return true;
        }
        pub fn flushTurns(self: *Self, a: std.mem.Allocator, scope: ?*state.Task) !void {
            const id = if (scope) |target| target.id else null;
            for (0..task_types.resident_capacity + 2) |_| {
                const subject = heldTurn(self, id) orelse return;
                if (store(self).fenced or
                    !try hasLocalCustody(self, a, subject.task, subject.work))
                {
                    try Lifecycle.dropTurn(self, subject);
                    continue;
                }
                try Lifecycle.focus(self, a, subject, null);
                if (self.residents.active == null) continue;
                var parent = try self.task(a, subject.task);
                defer parent.deinit();
                if (scope) |target| {
                    if (parent.value.revision != target.revision) return error.StaleRevision;
                }
                var saved = try self.workspaceWork(a, subject.task, subject.work.?);
                defer saved.deinit();
                var control = try currentTurn(self, a, saved.value) orelse continue;
                defer control.deinit();
                if (!try flushAdvanceAllowed(self, a, saved.value)) {
                    try Lifecycle.dropTurn(self, subject);
                    continue;
                }
                const turn = self.residents.active.?.turn.?;
                self.residents.active.?.turn = null;
                var consumed = false;
                const owner = self.residents.allocator;
                defer if (consumed) owner.free(turn.control);
                errdefer if (!consumed) {
                    if (self.residents.active) |*active| if (task_types.owns(active.*, subject) and
                        active.turn == null)
                    {
                        active.turn = turn;
                    } else owner.free(turn.control) else owner.free(turn.control);
                };
                const suspended = try workspaceSuspendPump(
                    self,
                    a,
                    parent.value,
                    saved.value,
                    self.residents.active.?.driver.work,
                    turn.control,
                    turn.quantum,
                    turn.elapsed,
                    .{},
                );
                if (suspended == .refused) {
                    const cancel = control.value == .cancel;
                    const command: Refusals.Command = .{
                        .work = saved.value,
                        .execution = .forWork(saved.value, control.value),
                    };
                    const refused = suspended.refused;
                    _ = try Refusals.refuseCut(self, a, subject, refused, cancel, command);
                    consumed = true;
                    if (scope != null) return error.StaleRevision;
                } else consumed = true;
                if (scope) |target| try Refusals.refreshParent(self, a, target);
            }
            return error.CorruptState;
        }
        fn flushAdvanceAllowed(self: *Self, a: std.mem.Allocator, value: workspace.Work) !bool {
            observerAdvanceAllowed(self, a, value) catch |err| switch (err) {
                error.ObservationBlocked => return false,
                else => return err,
            };
            return true;
        }
        fn heldTurn(self: *Self, id: ?state.TaskId) ?workspace.Subject {
            if (self.residents.active) |active| if (active.turn != null and
                (id == null or same(&active.task, &id.?)))
                return .{ .task = active.task, .work = active.subject.work };
            for (self.residents.entries[0..self.residents.count]) |entry| {
                const held_active = entry.active;
                if (held_active.turn != null and (id == null or same(&held_active.task, &id.?)))
                    return .{ .task = held_active.task, .work = held_active.subject.work };
            }
            return null;
        }
        pub fn workspacePumpWork(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            base_quantum: u64,
            operation_id: ?[]const u8,
            request: state.Digest,
            command: ?workspace.PublicationCommand,
        ) !Stepped {
            return workspacePumpWorkIn(self, a, parent, initial, base_quantum, .{
                .operation_id = operation_id,
                .request = request,
                .command = command,
            });
        }
        fn workspacePumpWorkIn(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            base_quantum: u64,
            issued: GuardOperation,
        ) !Stepped {
            if (initial.cancellation == null)
                try requireRuntimePolicy(self, a, initial.task, initial.runtime);
            try requireCustody(self, a, initial.task, initial.id);
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            var control = workspaceContinuation(initial);
            var reply_bytes: ?[]u8 = null;
            defer if (reply_bytes) |bytes| a.free(bytes);
            const native_started = std.Io.Clock.awake.now(self.io);
            const guest_quantum =
                try workspacePumpQuantum(self, a, initial, &control, &reply_bytes);
            try observerAdvanceAllowed(self, a, initial);
            if (initial.guard != null and initial.cancellation == null)
                return workspaceGuardAdvance(
                    self,
                    a,
                    parent,
                    initial,
                    control,
                    guest_quantum,
                    base_quantum,
                    issued,
                );
            var latest = parent;
            const driver = try workspaceResident(self, a, &latest, initial);
            return workspaceTurn(
                self,
                a,
                latest,
                initial,
                driver,
                control,
                guest_quantum,
                base_quantum,
                native_started,
                .{ .issued = issued },
            );
        }
        fn abandonPendingOuter(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            driver: *evaluator.Driver,
            pending: workspace.OuterOperation,
            control: data.invocation.Control,
            base_quantum: u64,
            issued: GuardOperation,
        ) !?Stepped {
            var row = initial;
            const scoped = try Refusals.current(self, a, parent, .{ .work = &row }, .{
                .turn_cancel = control == .cancel,
                .in_flight = pending.guest_quantum != 0 and driver.sliced(),
            });
            if (turn_verdict.Verdict.plan(scoped, .reopen) != .abandons) return null;
            if (initial.cut == null) {
                try Lifecycle.discardSubject(self, .{ .task = parent.id, .work = initial.id });
                try dropWorkPendingDrop(self, parent.id, initial.id);
                var restarted = initial;
                const floor = try Refusals.floorOf(self, a, initial.floor, pending);
                turn_verdict.endOuter(&restarted, floor);
                var next = issued;
                next.replaced_outer = true;
                return try workspacePumpWorkIn(self, a, parent, restarted, base_quantum, next);
            }
            var current = try self.workspaceWork(a, initial.task, initial.id);
            defer current.deinit();
            return try Refusals.abandonWork(
                self,
                a,
                parent,
                current.value,
                initial.cancellation.?,
                .{
                    .operation_id = issued.operation_id,
                    .request = issued.request,
                    .command = issued.command,
                },
            );
        }
        fn workspaceTurn(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            driver: *evaluator.Driver,
            explicit: data.invocation.Control,
            guest_quantum: u64,
            base_quantum: u64,
            native_started: anytype,
            op: AdvanceOp,
        ) !Stepped {
            var control = explicit;
            var decoded: ?contracts.Decoded(data.invocation.Control) = null;
            defer if (decoded) |*value| value.deinit();
            var control_bytes: ?[]u8 = null;
            defer if (control_bytes) |bytes| a.free(bytes);
            if (initial.outer_operation) |pending| {
                const bytes = try store(self).object(a, pending.control, null);
                defer a.free(bytes);
                decoded = try contracts.decodeOwned(data.invocation.Control, a, bytes);
                control = decoded.?.value;
                if (try abandonPendingOuter(
                    self,
                    a,
                    parent,
                    initial,
                    driver,
                    pending,
                    control,
                    base_quantum,
                    op.issued,
                )) |abandoned| return abandoned;
            } else {
                control_bytes = try contracts.encodeOwned(data.invocation.Control, a, control);
                const command = op.issued.command;
                _ = try workspaceConsumed(self, a, parent, initial, control, command);
            }
            const quantum = if (initial.outer_operation) |pending|
                pending.guest_quantum
            else
                guest_quantum;
            var next = op;
            if (initial.outer_operation != null and !driver.advancing())
                next.issued.replaced_outer = true;
            if (!driver.advancing()) switch (try driver.beginAdvance(control, quantum)) {
                .ok => {},
                .refused => |why| return refuseWorkIn(self, a, initial, why, control, next),
            };
            return workspacePumpDriver(
                self,
                a,
                parent,
                initial,
                driver,
                control,
                control_bytes,
                guest_quantum,
                base_quantum,
                native_started,
                next,
            );
        }
        pub fn workspaceConsumed(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work: workspace.Work,
            control: data.invocation.Control,
            command: ?workspace.PublicationCommand,
        ) !?occurrence.Control {
            if (control == .cancel or control == .reply) if (work.current_occurrence) |id| {
                var pending = try Records.read(self, a, .occurrence, id, work.task);
                defer pending.deinit();
                const choice: occurrence.Control = if (control == .cancel) blk: {
                    if (pending.value.state == .unknown and !unknownIssued(command))
                        break :blk .{ .cancel_unknown = .{
                            .id = pending.value.state.unknown.id,
                            .publication = try unknownCancellationEvent(
                                self,
                                a,
                                work,
                                id,
                                pending.value.state.unknown.id,
                                null,
                            ),
                        } };
                    const issued = command orelse break :blk .cancel;
                    if (issued != .control or issued.control.command != .cancel_unknown)
                        break :blk .cancel;
                    const selected = issued.control.command.cancel_unknown;
                    if (!contracts.eql(id, selected.occurrence)) return error.StaleOccurrence;
                    break :blk .{ .cancel_unknown = .{
                        .id = selected.attempt,
                        .publication = try std.math.add(u64, parent.event_high, 1),
                    } };
                } else .{
                    .reply = storage.digest(control.reply),
                };
                _ = try Cleanup.consumeAt(
                    store(self),
                    work,
                    pending.value,
                    pending.value.binding(work.task),
                    choice,
                    work.cancellation != null,
                );
                return choice;
            };
            return null;
        }
        pub fn authorizesUnknown(
            self: *Self,
            a: std.mem.Allocator,
            prior: workspace.WorkObservation,
            command: ?workspace.PublicationCommand,
            before: ?u64,
        ) !bool {
            const pending = prior.occurrence orelse return false;
            if (pending.state != .unknown or !contracts.eql(pending.task, prior.work.task) or
                !contracts.eql(pending.work, prior.work.id) or pending.residual != null or
                !contracts.eql(prior.work.current_occurrence, pending.id)) return false;
            if (command) |issued| {
                if (unknownIssued(issued)) {
                    const selected = issued.control.command.cancel_unknown;
                    if (!contracts.eql(selected.occurrence, pending.id) or
                        !contracts.eql(selected.attempt, pending.state.unknown.id)) return false;
                    const turn = prior.work.outer_operation orelse return true;
                    if (!try turn_verdict.pendingCancel(store(self), a, turn)) return false;
                    return cancelDelivery(self, a, prior.work, pending, before);
                }
                if (issued != .pump and
                    (issued != .control or issued.control.command != .advance)) return false;
            }
            return cancelDelivery(self, a, prior.work, pending, before);
        }
        fn unknownIssued(command: ?workspace.PublicationCommand) bool {
            const issued = command orelse return false;
            return issued == .control and issued.control.command == .cancel_unknown;
        }
        pub fn unknownCancellationEvent(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            occurrence_id: state.Digest,
            attempt: ?state.Digest,
            before_seq: ?u64,
        ) !u64 {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var query = try store(self).database.prepare(
                "SELECT e.seq,o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? ORDER BY e.seq DESC",
                &.{.{ .blob = &work.task }},
            );
            defer query.deinit();
            while (try query.step() == .row) {
                const seq = std.math.cast(u64, try query.integer(0)) orelse
                    return error.CorruptState;
                if (before_seq) |limit| if (seq >= limit) continue;
                _ = arena.reset(.retain_capacity);
                const event_value =
                    try contracts.decodeOwned(state.Event, arena.allocator(), try query.bytes(1));
                const ref = event_value.value.workspace_command orelse continue;
                if (event_value.value.workspace_publications.items.len != 1 or
                    !contracts.eql(event_value.value.workspace_publications.items[0].work, work.id))
                    continue;
                const issued = try contracts.decodeOwned(
                    workspace.PublicationCommand,
                    arena.allocator(),
                    try store(self).object(arena.allocator(), ref, null),
                );
                if (!unknownIssued(issued.value)) continue;
                const selected = issued.value.control.command.cancel_unknown;
                if (!contracts.eql(selected.occurrence, occurrence_id))
                    return error.StaleOccurrence;
                if (attempt) |wanted|
                    if (!contracts.eql(selected.attempt, wanted)) return error.StaleOccurrence;
                return seq;
            }
            return error.StaleOccurrence;
        }
        pub fn workspaceAdvance(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            operation_id: ?[]const u8,
            request: state.Digest,
            command: ?workspace.PublicationCommand,
        ) !Stepped {
            return workspaceAdvanceIn(self, a, parent, initial, control, .{
                .issued = .{
                    .operation_id = operation_id,
                    .request = request,
                    .command = command,
                },
            });
        }
        pub fn workspaceAdvanceCancel(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            clear_drop: bool,
            operation_id: ?[]const u8,
            request: state.Digest,
            command: ?workspace.PublicationCommand,
        ) !Stepped {
            return workspaceAdvanceIn(self, a, parent, initial, control, .{
                .issued = .{
                    .operation_id = operation_id,
                    .request = request,
                    .command = command,
                },
                .clear_drop = clear_drop,
            });
        }
        fn workspaceAdvanceIn(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            op: AdvanceOp,
        ) !Stepped {
            if (initial.cancellation == null)
                try requireRuntimePolicy(self, a, initial.task, initial.runtime);
            try requireCustody(self, a, initial.task, initial.id);
            try observerAdvanceAllowed(self, a, initial);
            if (initial.guard != null and initial.cancellation == null)
                return workspaceGuardAdvance(
                    self,
                    a,
                    parent,
                    initial,
                    control,
                    try advanceQuantum(self, a, initial, control),
                    evaluator.turn_slice,
                    op.issued,
                );
            if (initial.outer_operation != null) return workspacePumpWorkIn(
                self,
                a,
                parent,
                initial,
                evaluator.turn_slice,
                op.issued,
            );
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            var latest = parent;
            const driver = try workspaceResidentIn(
                self,
                a,
                &latest,
                initial,
                op.clear_drop,
                op.carried_drop,
            );
            errdefer if (op.clear_drop)
                Lifecycle.discardSubject(self, .{ .task = initial.task, .work = initial.id }) catch
                    self.namespace.fence();
            if (driver.sliced()) return workspaceTurn(
                self,
                a,
                latest,
                initial,
                driver,
                control,
                try advanceQuantum(self, a, initial, control),
                evaluator.turn_slice,
                std.Io.Clock.awake.now(self.io),
                op,
            );
            return workspaceOneCall(self, a, latest, initial, driver, control, op);
        }
        fn workspaceOneCall(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            driver: *evaluator.Driver,
            control: data.invocation.Control,
            op: AdvanceOp,
        ) !Stepped {
            _ = try workspaceConsumed(self, a, parent, initial, control, op.issued.command);
            const native_started = std.Io.Clock.awake.now(self.io);
            const quantum = try advanceQuantum(self, a, initial, control);
            const publication = switch (try driver.publish(a, control, quantum)) {
                .published => |value| value,
                .refused => |refused| {
                    return refuseWorkIn(self, a, initial, refused, control, op);
                },
            };
            defer a.free(publication.outcome);
            const fallback = Refusals.guardPublication(self);
            errdefer fallback.failed();
            const elapsed = task_types.elapsedSince(self.io, native_started);
            return workspaceFinishIn(
                self,
                a,
                parent,
                initial,
                control,
                publication,
                elapsed,
                op,
            );
        }

        fn advanceQuantum(
            self: *Self,
            a: std.mem.Allocator,
            initial: workspace.Work,
            control: data.invocation.Control,
        ) !u64 {
            if (control == .reply and initial.cancellation != null and
                !initial.cancellation_applied) return 0;
            if (try stagedQuantum(self, a, initial, control)) |quantum| return quantum;
            return observerGuestQuantum(self, a, initial);
        }
        fn stagedQuantum(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            control: data.invocation.Control,
        ) !?u64 {
            if (!self.namespace.hasHold(work.task) or work.outer_operation != null)
                return null;
            const stage = @import("request_stage.zig");
            const subject: evaluator.Subject = .{ .task = work.task, .work = work.id };
            var pending = (stage.load(a, store(self), subject) catch |err| switch (err) {
                error.PrivateStageUnavailable => return null,
                else => return err,
            }) orelse return null;
            defer pending.deinit();
            const saved = &pending.value;
            const digest = evaluator.recordDigest(data.invocation.Control, control);
            if (saved.stale(work.control_revision) or saved.revision != work.execution_revision or
                !contracts.eql(saved.control, digest))
                return null;
            const segment = saved.segment orelse return null;
            if (segment.initial or !contracts.eql(segment.control, saved.control) or
                !contracts.eql(segment.input.digest, work.checkpoint.digest) or
                segment.input.bytes != work.checkpoint.bytes) return null;
            return switch (segment.quantum) {
                1, 256 => segment.quantum,
                else => null,
            };
        }
        fn workspaceRestarted(
            self: *Self,
            a: std.mem.Allocator,
            initial: workspace.Work,
        ) !workspace.Work {
            var restarted = initial;
            const pending = initial.outer_operation orelse
                if (initial.guard) |guard| guard.reference_operation else null;
            restarted.floor = try Refusals.floorOf(self, a, initial.floor, pending);
            turn_verdict.retireOuter(&restarted);
            if (restarted.guard) |*guard| guard.reference_operation = null;
            return restarted;
        }
        fn workspaceDelegatedResult(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: *workspace.Work,
        ) !void {
            value.answer_value = try workspaceInstrumentAnswer(self, a, parent, value.*);
            if (value.answer_value) |answer| {
                const sources = try a.alloc(state.Reference, value.inputs.items.len + 1);
                @memcpy(sources[0..value.inputs.items.len], value.inputs.items);
                sources[value.inputs.items.len] = answer;
                value.inputs = .{ .items = sources };
            }
            var program = try self.workspaceProgram(a, value.task, value.program);
            defer program.deinit();
            value.result_value = try workspaceResultValue(self, a, value.*, program.value);
        }
        pub fn workspaceCertify(
            self: *Self,
            value: workspace.Work,
            released: cuts.Released,
        ) !void {
            const owner = self.certifier orelse return;
            const active = self.residents.active orelse return;
            if (active.subject != .work) return;
            try owner.settle(
                .{ .task = value.task, .work = value.id },
                value.execution_revision,
                released.publication.certified,
                try active.driver.work.source(),
                released.comparison,
            );
        }
        pub fn syncWorkDrop(
            self: *Self,
            task_id: state.TaskId,
            work_id: state.Digest,
            dropped: ?evaluator.Omission,
            recaptured: bool,
        ) !void {
            const owner = self.certifier orelse return;
            const publisher = request_stage.Publisher.of(
                .{ .task = task_id, .work = work_id },
                .work,
            );
            try owner.syncPendingDrop(publisher, dropped, recaptured);
        }
        pub fn clearWorkPendingDrop(
            self: *Self,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !void {
            const owner = self.certifier orelse return;
            const publisher = request_stage.Publisher.of(
                .{ .task = task_id, .work = work_id },
                .work,
            );
            try owner.clearPendingDrop(publisher);
        }
        fn dropWorkPendingDrop(
            self: *Self,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !void {
            const owner = self.certifier orelse return;
            const publisher = request_stage.Publisher.of(
                .{ .task = task_id, .work = work_id },
                .work,
            );
            if (try owner.pendingDrop(publisher) == null) return;
            try store(self).begin();
            defer store(self).rollback();
            try owner.clearPendingDrop(publisher);
            try self.namespace.commit("certification.pending-drop-clear");
        }
        pub fn holdWorkspace(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            blocker: state.Blocker,
            operation_id: ?[]const u8,
            request: state.Digest,
            command: ?workspace.PublicationCommand,
        ) !Stepped {
            return holdWorkspaceIn(
                self,
                a,
                parent,
                initial,
                control,
                blocker,
                .{ .operation_id = operation_id, .request = request, .command = command },
                .{},
            );
        }
        fn stageHoldDrop(
            self: *Self,
            value: workspace.Work,
            blocker: state.Blocker,
            drop: HoldDrop,
        ) !void {
            if (blocker != .certification_deferred)
                return clearWorkPendingDrop(self, value.task, value.id);
            if (drop.live_drop) |dropped| {
                if (self.certifier) |owner| try owner.stagePendingDropScoped(
                    request_stage.Publisher.of(.{ .task = value.task, .work = value.id }, .work),
                    dropped,
                    .forWork(value, false),
                );
            } else if (drop.recaptured or drop.clear_drop)
                try clearWorkPendingDrop(self, value.task, value.id);
        }
        fn holdWorkspaceIn(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            blocker: state.Blocker,
            issued: GuardOperation,
            drop: HoldDrop,
        ) !Stepped {
            var latest = parent;
            try Lifecycle.displaceFor(self, a, &latest, .retire);
            var saved = try self.workspaceWork(a, initial.task, initial.id);
            defer saved.deinit();
            var value = saved.value;
            value.control_revision = initial.control_revision;
            value.cancellation = initial.cancellation;
            if (value.cancellation != null) {
                value.floor = try Refusals.floorGuard(self, a, value.floor, value.guard);
                value.guard = null;
            }
            if (blocker != .certification_deferred) {
                const pending = value.outer_operation orelse
                    if (value.guard) |guard| guard.reference_operation else null;
                value.floor = try Refusals.floorOf(self, a, value.floor, pending);
                if (value.outer_operation != null and value.cut != null and
                    try Refusals.cancellationTakesOver(self, a, value, control, pending))
                {
                    turn_verdict.endOuter(&value, value.floor);
                } else turn_verdict.retireOuter(&value);
                if (value.guard) |*guard| if (guard.reference_operation != null) {
                    guard.reference_operation = null;
                    guard.revision += 1;
                };
            }
            value.schedule = .parked;
            value.blocker = blocker;
            if (issued.operation_id == null and issued.command == null and
                blocker == .certification_deferred and contracts.eql(value, saved.value) and
                (value.cancellation != null or
                    try Succession.deferredConversion(self, a, latest, value)))
            {
                try requireCustody(self, a, value.task, value.id);
                try syncWorkDrop(self, value.task, value.id, drop.live_drop, drop.recaptured);
                Scheduling.deferComparison(self, .{ .task = value.task, .work = value.id });
                return null;
            }
            value.event_watermark = try std.math.add(u64, latest.event_high, 1);
            try store(self).begin();
            defer store(self).rollback();
            try requireCustody(self, a, value.task, value.id);
            try writeWorkspaceWork(self, &value, .hold);
            try stageHoldDrop(self, value, blocker, drop);
            return try workspaceCommit(
                self,
                a,
                latest,
                issued.operation_id,
                issued.request,
                value.id,
                .work,
                try snapshotRecord(self, workspace.Work, a, "workspace_work", value.id, value.task),
                issued.command,
            );
        }
        pub fn workspaceFinish(
            comptime T: type,
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            publication: evaluator.Driver.Publication,
            elapsed: u64,
            issued: GuardOperation,
        ) !Stepped {
            if (comptime !publishes(T) and !@import("workspace_guards.zig").publishes(T))
                @compileError("workspace cut required");
            return workspaceFinishIn(
                self,
                a,
                parent,
                initial,
                control,
                publication,
                elapsed,
                .{ .issued = issued },
            );
        }
        fn workspaceFinishIn(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            publication: evaluator.Driver.Publication,
            elapsed: u64,
            op: AdvanceOp,
        ) !Stepped {
            const reason = cuts.cancellationAfter(initial, control);
            var decision = try cuts.begin(Types, self, a, .{
                .task = initial.task,
                .child = .{ .role = .work, .work = initial.id },
            }, initial.id, publication, initial.guard != null, .forWork(initial, control), reason);
            defer decision.deinit();
            defer store(self).rollback();
            if (decision == .hold or decision == .retry) {
                const live_dropped = if (publication.certified) |held|
                    held.droppedOmission()
                else
                    null;
                const recaptured = if (publication.certified) |held|
                    held.evidence() != null
                else
                    false;
                return try holdWorkspaceIn(
                    self,
                    a,
                    parent,
                    initial,
                    control,
                    if (decision == .hold) decision.hold else .certification_deferred,
                    op.issued,
                    .{
                        .clear_drop = op.clear_drop,
                        .live_drop = if (decision == .retry) live_dropped else null,
                        .recaptured = decision == .retry and recaptured,
                    },
                );
            }
            if (decision == .refused) {
                var refused = decision.refused;
                if (refused.settles()) {
                    const driver = self.residents.active.?.driver.work;
                    refused.settlement = driver.rejected(publication.certified);
                }
                return refuseWorkIn(self, a, initial, refused, control, op);
            }
            if (decision == .restart) return restartWorkspaceFinishIn(
                self,
                a,
                parent,
                initial,
                control,
                op,
                publication.certified,
            );
            return try commitWorkspaceCut(
                self,
                a,
                parent,
                initial,
                control,
                decision.release,
                elapsed,
                op,
            );
        }
        pub fn restartWorkspaceFinish(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            operation_id: ?[]const u8,
            request: state.Digest,
            command: ?workspace.PublicationCommand,
            live_certified: ?evaluator.Certified,
        ) !Stepped {
            return restartWorkspaceFinishIn(self, a, parent, initial, control, .{
                .issued = .{
                    .operation_id = operation_id,
                    .request = request,
                    .command = command,
                },
            }, live_certified);
        }
        fn restartWorkspaceFinishIn(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            op: AdvanceOp,
            live_certified: ?evaluator.Certified,
        ) !Stepped {
            const pending = initial.outer_operation orelse
                if (initial.guard) |guard| guard.reference_operation else null;
            const live_dropped = if (live_certified) |held| held.droppedOmission() else null;
            const recaptured = if (live_certified) |held| held.evidence() != null else false;
            const persisted = if (pending) |held| held.droppedOmission() else null;
            if (!op.clear_drop) try syncWorkDrop(
                self,
                initial.task,
                initial.id,
                live_dropped orelse persisted,
                recaptured,
            );
            var latest = parent;
            try Lifecycle.displaceFor(self, a, &latest, .retire);
            const restarted = try workspaceRestarted(self, a, initial);
            return workspaceAdvanceIn(self, a, latest, restarted, control, .{
                .issued = .{
                    .operation_id = op.issued.operation_id,
                    .request = op.issued.request,
                    .command = op.issued.command,
                    .replaced_outer = pending != null,
                },
                .clear_drop = op.clear_drop,
                .carried_drop = if (op.clear_drop) live_dropped else null,
            });
        }
        fn refuseCutPublication(
            self: *Self,
            a: std.mem.Allocator,
            initial: workspace.Work,
            control: data.invocation.Control,
            released: cuts.Released,
            why: evaluator.Driver.Refused,
            op: AdvanceOp,
        ) !Stepped {
            store(self).rollback();
            if (released.fresh_stage) {
                const stages = @import("request_stage.zig");
                const publisher = stages.Publisher.of(
                    .{ .task = initial.task, .work = initial.id },
                    .work,
                );
                try stages.discardFor(self.namespace, self.certifier, publisher);
            }
            const refused = released.reject(self.residents.active.?.driver.work, why);
            return refuseWorkIn(self, a, initial, refused, control, op);
        }
        fn commitWorkspaceCut(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            released: cuts.Released,
            elapsed: u64,
            op: AdvanceOp,
        ) !Stepped {
            const issued = op.issued;
            const consumed =
                try workspaceConsumed(self, a, parent, initial, control, issued.command);
            var value = initial;
            if (value.cancellation != null) value.guard = null;
            if (value.guard) |guard| value.guard = try agreedGuard(guard);
            value.native_publication_nanoseconds +|= elapsed;
            value.cancellation_applied = released.decided.cancellation_applied;
            if (consumed != null) {
                value.current_occurrence = null;
                value.current_port = null;
            }
            value.execution_revision = try std.math.add(u64, value.execution_revision, 1);
            value.event_watermark = try std.math.add(u64, parent.event_high, 1);
            const advance = try store(self).advance(
                Publish,
                .{ .task = value.task, .work = value.id },
                initial.checkpoint,
                control,
                consumed,
                released.publication,
            );
            value.checkpoint = advance.checkpoint;
            value.outcome = advance.outcome;
            if (try workspacePublication(self, a, &value, released)) |why|
                return refuseCutPublication(self, a, initial, control, released, why, op);
            defer if (value.runtime_trace) |trace| a.free(trace.dependencies.items);
            if (parent.observers_present) if (try retainObservedOuter(self, a, &value)) |why|
                return refuseCutPublication(self, a, initial, control, released, why, op);
            defer if (value.runtime_capsule != null) a.free(value.runtime_dependencies.items);
            if (op.clear_drop) try clearWorkPendingDrop(self, value.task, value.id);
            try workspaceCertify(self, value, released);
            if (value.outcome_kind == .completed and value.delegation != null)
                try workspaceDelegatedResult(self, a, parent, &value);
            try writeWorkspaceWork(self, &value, .replace);
            const admitted = try workspaceCommit(
                self,
                a,
                parent,
                issued.operation_id,
                issued.request,
                value.id,
                .work,
                try snapshotRecord(self, workspace.Work, a, "workspace_work", value.id, value.task),
                issued.command,
            );
            self.residents.active.?.execution_revision = value.execution_revision;
            self.residents.active.?.outer_operation = null;
            self.residents.active.?.driver.revise(
                try std.math.add(u64, value.execution_revision, 1),
            );
            return admitted;
        }
    };
}
