const Cleanup = @import("../store.zig").Cleanup;
const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const evaluator = @import("protean_evaluator");
const kosmos = @import("kosmos");
const json = @import("../json.zig");
const values = @import("../values.zig");
const cuts = @import("certified_publication.zig");
const certification = @import("../certification.zig");
const request_stage = @import("request_stage.zig");
const workspace = @import("../workspace_state.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const task_types = @import("types.zig");
const Active = task_types.Active;
const Admission = task_types.Admission;
const Step = task_types.Step;
const operation = task_types.operation;
const same = task_types.same;

const Publish = opaque {};

pub fn publishes(comptime T: type) bool {
    return T == Publish;
}

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const capsuleDependencies = Realization.capsuleDependencies;
        const compatible = ControllerState.compatible;
        const controllerBinding = ControllerState.controllerBinding;
        const controllerRuntime = ControllerState.controllerRuntime;
        const controllerRuntimeAt = Realization.controllerRuntimeAt;
        const Obligation = @import("controller_obligation.zig").Operations(Types, Self);
        const Grant = @import("cleanup_grant.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const blockedOccurrence = Root.blockedOccurrence;
        const dispatch = Worker.dispatch;
        const ensureOwnershipCapacity = Scheduling.ensureOwnershipCapacity;
        const interpretCapture = Worker.interpretCapture;
        const pendingRecovery = Reconciliation.pendingRecovery;
        const persist = Records.persist;
        const record = Records.record;
        const recoveryWork = Reconciliation.recoveryWork;
        const replay = Records.replay;
        const requireArchiveRecord = Occurrences.requireArchiveRecord;
        const requireCustody = Lifecycle.requireCustody;
        const release = Lifecycle.release;
        const snapshotRecord = Records.snapshotRecord;
        const store = Lifecycle.store;
        const subjectPublicationEvent = Records.subjectPublicationEvent;
        const subjectRemove = Scheduling.subjectRemove;
        const unclaim = Scheduling.unclaim;
        const validateCancellation = Checkpoint.validateCancellation;
        const validateControllerOperation = ControllerState.validateControllerOperation;
        const workspaceCommit = Publication.workspaceCommit;
        const Occurrences = @import("archive_occurrences.zig").Operations(Types, Self);
        const Checkpoint = @import("checkpoint.zig").Operations(Types, Self);
        const ControllerState = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Reconciliation = @import("reconciliation.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);
        const turn_verdict = @import("turn_verdict.zig");
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Worker = @import("worker_execution.zig").Operations(Types, Self);
        const Publication = @import("workspace_publication.zig").Operations(Types, Self);
        const Realization = @import("workspace_realization.zig").Operations(Types, Self);
        const Guest = @import("workspace_guest_validation.zig").Operations(Types, Self);
        pub fn validateControllerResidual(
            self: *Self,
            allocator: std.mem.Allocator,
            parent: state.Task,
            id: state.Digest,
            records: []const state.ArchiveRecord,
        ) !void {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var saved = try Records.read(self, a, .controller_residual, id, parent.id);
            defer saved.deinit();
            try requireArchiveRecord(records, .controller_succession, saved.value.succession);
            if (saved.value.current_occurrence) |current| try requireArchiveRecord(
                records,
                .occurrence,
                current,
            );
            return validateControllerResidualValue(self, allocator, parent, saved.value, .current);
        }
        const ResidualCheck = union(enum) {
            current,
            historical,
            advance: state.ResidualPublication,
        };

        fn validateControllerResidualValue(
            self: *Self,
            allocator: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
            check: ResidualCheck,
        ) !void {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const id = residual.id;
            try validateResidualWait(self, a, parent, residual);
            var operation_value = try record(
                self,
                state.ControllerSuccession,
                a,
                "controller_succession",
                residual.succession,
                parent.id,
            );
            defer operation_value.deinit();
            const runtime_cut = try controllerRuntimeAt(
                self,
                a,
                parent,
                (operation_value.value.activation_event orelse return error.InvalidArchive) -| 1,
            );
            if (!std.meta.eql(residual.runtime, runtime_cut.runtime)) return error.InvalidArchive;
            if (operation_value.value.phase != .activated or
                !std.meta.eql(operation_value.value.residual, id) or !std.meta.eql(
                operation_value.value.predecessor,
                residual.controller,
            ) or !std.meta.eql(operation_value.value.checkpoint, residual.initial_checkpoint))
                return error.InvalidArchive;
            try validateResidualCheckpoint(
                self,
                a,
                parent,
                residual,
                operation_value.value,
                check,
            );
        }
        fn validateResidualWait(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
        ) !void {
            if (residual.blocker == .waiting_workspace) {
                if (!residual.cancellation_applied or residual.schedule != .parked)
                    return error.InvalidArchive;
                const current = residual.current_occurrence orelse return error.InvalidArchive;
                var waiting =
                    try record(self, workspace.Wait, a, "workspace_wait", current, parent.id);
                defer waiting.deinit();
                if (!std.meta.eql(waiting.value.id, current) or
                    !std.meta.eql(waiting.value.task, parent.id)) return error.InvalidArchive;
            }
        }
        fn validateResidualCheckpoint(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
            operation_value: state.ControllerSuccession,
            check: ResidualCheck,
        ) !void {
            const binding =
                try controllerBinding(self, a, parent, residual.controller);
            const host = self.recordingHost();
            const executable = try ControllerState.prepareController(
                self,
                a,
                parent.id,
                binding.image,
                residual.runtime,
                .all,
            ) orelse unreachable;
            var owned: ?kosmos.Prepared = executable.prepared;
            defer if (owned) |held| task_types.releasePrepared(host, held);
            const checkpoint = try store(self).object(a, residual.checkpoint, null);
            const control: data.invocation.Control = if (check == .advance)
                try guestControl(self, a, check.advance.value, check.advance.occurrence)
            else
                .none;
            const sliced = check == .advance and executable.sliced();
            const encoded = if (sliced)
                try store(self).object(a, residual.outcome, null)
            else
                try observeResidualOutcome(self, a, executable, check, control, checkpoint);
            defer a.free(encoded);
            try validateResidualOutcome(
                self,
                a,
                parent,
                residual,
                operation_value,
                check != .current,
                checkpoint,
                encoded,
            );
            if (sliced) try Guest.validateResidualAdvance(
                self,
                a,
                executable,
                &owned,
                binding.image,
                check.advance.value.checkpoint,
                control,
                residual,
            );
        }
        fn observeResidualOutcome(
            self: *Self,
            a: std.mem.Allocator,
            executable: task_types.Executable,
            check: ResidualCheck,
            control: data.invocation.Control,
            checkpoint: []const u8,
        ) ![]const u8 {
            const host = self.recordingHost();
            const origin = if (check == .advance)
                try store(self).object(a, check.advance.value.checkpoint, null)
            else
                checkpoint;
            const candidate = try host.restore(
                executable.prepared,
                self.allocator,
                origin,
                executable.producer,
            );
            defer host.discardResident(candidate) catch @panic("invalid validation candidate");
            const published = try host.publish(
                candidate,
                .{ .encoded = a },
                control,
                .{
                    .quantum = if (check == .advance) Cleanup.residual_quantum else 0,
                    .checkpoint = .receipt,
                },
            );
            errdefer a.free(published.outcome.encoded);
            const receipt = published.checkpoint.?;
            defer self.allocator.free(receipt.state);
            if (!same(checkpoint, receipt.state)) return error.InvalidArchive;
            return published.outcome.encoded;
        }
        fn validateResidualOutcome(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
            operation_value: state.ControllerSuccession,
            historical: bool,
            checkpoint: []const u8,
            encoded: []const u8,
        ) !void {
            const id = residual.id;
            var actual = try data.invocation.decode(data.invocation.Outcome, a, encoded);
            defer actual.deinit();
            const outcome =
                try data.invocation.encodeOwned(data.invocation.Outcome, a, actual.value);
            if (!std.meta.eql(residual.outcome, state.Reference{
                .digest = storage.digest(outcome),
                .bytes = outcome.len,
            }) or !same(
                @tagName(residual.outcome_kind),
                @tagName(actual.value),
            )) return error.InvalidArchive;
            try validateCancellation(
                a,
                .{
                    .cancellation_applied = residual.cancellation_applied,
                    .cancellation = @as(?state.Reason, .{ .bytes = "Controller superseded" }),
                },
                actual.value,
                checkpoint,
            );
            if (!residual.cancellation_applied and
                (!std.meta.eql(residual.checkpoint, residual.initial_checkpoint) or !std.meta.eql(
                    residual.current_occurrence,
                    operation_value.handoff,
                ))) return error.InvalidArchive;
            if (actual.value == .requested) {
                const occurrence_id = residual.current_occurrence orelse
                    return error.InvalidArchive;
                var pending = try Records.read(self, a, .occurrence, occurrence_id, parent.id);
                defer pending.deinit();
                const bytes = actual.value.requested.request;
                if (!std.meta.eql(pending.value.request_object, state.Reference{
                    .digest = storage.digest(bytes),
                    .bytes = bytes.len,
                }) or
                    pending.value.work != null or
                    (residual.cancellation_applied and
                        !std.meta.eql(pending.value.residual, id))) return error.InvalidArchive;
            } else if (residual.current_occurrence != null) return error.InvalidArchive;
            if (residual.outer_operation) |pending| _ = try validateControllerOperation(
                self,
                a,
                parent,
                pending,
                residual,
                historical,
            );
        }
        pub fn validateResidualObservation(
            self: *Self,
            a: std.mem.Allocator,
            observed: state.ControllerResidualObservation,
        ) !void {
            return validateResidualHistory(self, a, observed, .historical);
        }
        pub fn validateResidualHistory(
            self: *Self,
            a: std.mem.Allocator,
            observed: state.ControllerResidualObservation,
            check: ResidualCheck,
        ) !void {
            var current =
                try Records.read(self, a, .controller_residual, observed.id, observed.task);
            defer current.deinit();
            inline for (.{
                "controller",
                "succession",
                "initial_checkpoint",
                "runtime",
            }) |field| if (!std.meta.eql(@field(observed, field), @field(current.value, field)))
                return error.InvalidArchive;
            if (observed.execution_revision > current.value.execution_revision or
                observed.control_revision > current.value.control_revision or
                observed.control_revision == 0)
                return error.InvalidArchive;
            if (observed.execution_revision == current.value.execution_revision) inline for (.{
                "checkpoint",
                "outcome",
                "outcome_kind",
                "current_occurrence",
                "cancellation_applied",
            }) |field| {
                if (!std.meta.eql(@field(observed, field), @field(current.value, field)))
                    return error.InvalidArchive;
            };
            var parent = try self.task(a, observed.task);
            defer parent.deinit();
            try validateControllerResidualValue(
                self,
                self.allocator,
                parent.value,
                observed.retained(),
                check,
            );
        }
        pub fn controllerResidualObservation(
            _: *Self,
            a: std.mem.Allocator,
            value: state.ControllerResidualObservation,
        ) !json.Value {
            var result = try values.toJson(state.ControllerResidualObservation, a, value);
            try json.put(
                a,
                &result,
                "work",
                try values.toJson(wc.Ref, a, try wp.reference(a, .residual, value.id)),
            );
            try json.put(a, &result, "role", json.string("retired_controller"));
            return result;
        }
        pub fn residualPublication(
            self: *Self,
            a: std.mem.Allocator,
            value: state.ControllerResidual,
        ) !state.ResidualPublication {
            var pending: ?occurrence.Occurrence = null;
            if (value.current_occurrence) |id| {
                var saved = try Records.read(self, a, .occurrence, id, value.task);
                defer saved.deinit();
                pending = saved.value;
            }
            return .{ .value = .from(value), .occurrence = pending, .cut = value.cut };
        }
        pub fn residualProgressEvent(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            value: state.ControllerResidual,
        ) !void {
            const bytes = try std.fmt.allocPrint(a, "{{\"workspace_id\":\"{s}\"}}", .{
                std.fmt.bytesToHex(value.id, .lower),
            });
            defer a.free(bytes);
            try subjectPublicationEvent(
                self,
                parent,
                .workspace_progress,
                bytes,
                &.{},
                &.{.{ .residual = try residualPublication(self, a, value) }},
                null,
                null,
                null,
            );
        }
        pub fn controllerResidualControl(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            id: state.Digest,
            execution: u64,
            control: u64,
            command: workspace.ResidualCommand,
        ) !Admission {
            const request = try operation(workspace.ResidualControlRequest, a, .{
                .task = task_id,
                .residual = id,
                .execution = execution,
                .control = control,
                .command = command,
            });
            if (try replay(self, a, operation_id, request)) |prior| return prior;
            if (command == .delegate) return error.InvalidControl;
            try requireCustody(self, a, task_id, null);
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try compatible(self, parent.value);
            var saved = try Records.findResidual(self, a, task_id, id) orelse
                return error.NotFound;
            defer saved.deinit();
            var value = saved.value;
            if (execution != value.execution_revision or control != value.control_revision)
                return error.StaleRevision;
            if (value.outcome_kind == .completed or value.outcome_kind == .failed or
                value.outcome_kind == .cancelled)
                return error.TerminalTask;
            const turn: turn_verdict.Turn = .{ .residual = &value };
            const input: turn_verdict.Input = .{ .cancel_command = command == .cancel };
            if (command != .park)
                try Refusals.checkAdmissible(self, a, parent.value, turn, input);
            const rearmed = try rearmControllerResidual(self, a, task_id, value, command);
            const verdict: turn_verdict.Verdict = if (command == .park)
                .runs
            else
                try Refusals.admit(self, a, &parent.value, turn, input);
            return commitResidualControl(
                self,
                a,
                parent.value,
                operation_id,
                request,
                value,
                command,
                verdict,
                rearmed,
            );
        }
        pub fn controlledBlocker(
            prior: ?state.Blocker,
            command: workspace.ResidualCommand,
            refused: bool,
        ) ?state.Blocker {
            if (refused) return .unavailable_environment;
            return if (command == .park and state.Blocker.certification(prior)) prior else null;
        }
        fn rearmControllerResidual(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            value: state.ControllerResidual,
            command: workspace.ResidualCommand,
        ) !?occurrence.Occurrence {
            var rearmed: ?occurrence.Occurrence = null;
            if (command == .infer_once and
                !contracts.eql(value.current_occurrence, command.infer_once.occurrence))
                return error.StaleOccurrence;
            if (command == .dispose and
                (!value.cancellation_applied or value.current_occurrence == null))
                return error.InvalidControl;
            if (value.current_occurrence) |current| {
                var pending = try Records.read(self, a, .occurrence, current, task_id);
                defer pending.deinit();
                if (command == .infer_once) try Grant.require(
                    self,
                    a,
                    value,
                    pending.value,
                    command.infer_once.occurrence,
                );
                if (command == .dispose) return try disposedCleanup(
                    self,
                    a,
                    value,
                    pending.value,
                    command.dispose,
                );
                if (pending.value.state == .refused) return pending.value;
                if (value.cancellation_applied and pending.value.state == .awaiting)
                    return pending.value;
                if (pending.value.state == .unknown or pending.value.state == .dispatching)
                    return error.UnsettledOccurrence;
                if (command != .park and pending.value.state == .not_sent)
                    rearmed = pending.value;
            }

            return rearmed;
        }
        pub fn disposedCleanup(
            self: *Self,
            a: std.mem.Allocator,
            residual: anytype,
            pending: occurrence.Occurrence,
            disposition: workspace.ResidualDisposition,
        ) !occurrence.Occurrence {
            if (!residual.cancellation_applied or !contracts.eql(
                residual.current_occurrence,
                disposition.occurrence,
            ) or !contracts.eql(pending.residual, residual.id) or
                !contracts.eql(pending.task, residual.task) or pending.work != null or
                !contracts.eql(pending.id, disposition.occurrence)) return error.StaleOccurrence;
            if (pending.state != .refused or
                !try Cleanup.protectedAt(store(self), residual, pending) or
                !contracts.eql(pending.state.refused.id, disposition.attempt))
                return error.UnsettledOccurrence;
            const encoded = try store(self).object(a, pending.request_object, null);
            defer a.free(encoded);
            var request = try data.invocation.decode(data.invocation.Request, a, encoded);
            defer request.deinit();
            if (!contracts.eql(request.value.request_identity, pending.request))
                return error.CorruptState;
            var parent = try self.task(a, pending.task);
            defer parent.deinit();
            const image = try Root.occurrenceImage(self, a, parent.value, pending);
            const entry = try self.handlers.resolve(request.value, image);
            if (entry.declaration.kind != .leaf or entry.declaration.capture == null)
                return error.InvalidControl;
            if (entry.declaration.inference) {
                const proof = try Obligation.lookup(self, a, parent.value, pending) orelse
                    return error.InvalidControl;
                if (proof != .model) return error.InvalidControl;
            }
            var schema = try data.schema.decode(a, entry.resume_schema);
            defer schema.deinit();
            data.schema.validateValue(a, schema.descriptor, disposition.value.bytes) catch |err|
                switch (err) {
                    error.Truncated,
                    error.InvalidLength,
                    error.InvalidValue,
                    error.InvalidUtf8,
                    error.InvalidTag,
                    error.NonCanonical,
                    => return error.InvalidParams,
                    else => return err,
                };
            const bound = try data.invocation.encodeOwned(data.invocation.Result, a, .{
                .request_identity = pending.request,
                .value = disposition.value.bytes,
            });
            defer a.free(bound);
            return Cleanup.disposition(pending, disposition.attempt, storage.digest(bound));
        }

        fn commitResidualControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            operation_id: []const u8,
            request: state.Digest,
            initial: state.ControllerResidual,
            command: workspace.ResidualCommand,
            verdict: turn_verdict.Verdict,
            rearmed: ?occurrence.Occurrence,
        ) !Admission {
            var value = initial;
            const task_id = parent.id;
            const id = value.id;
            const execution = value.execution_revision;
            try ensureOwnershipCapacity(self, task_id);
            try self.runnable.ensureUnusedCapacity(self.allocator, 1);
            value.control_revision = try std.math.add(u64, value.control_revision, 1);
            const refused = if (rearmed) |pending| pending.state == .refused else false;
            const waiting = if (rearmed) |pending| pending.state == .awaiting else false;
            value.schedule = if (command == .park or refused or waiting) .parked else .queued;
            value.blocker = controlledBlocker(initial.blocker, command, refused);
            const subject: workspace.Subject = .{ .task = task_id, .residual = id };
            const had_refusal = value.cut != null and value.cut.?.class != null;
            if (command == .cancel and verdict == .abandons) {
                var task = parent;
                const turn: turn_verdict.Turn = .{ .residual = &value };
                try turn_verdict.abandon(&task, turn, try Refusals.abandonFloor(self, a, turn));
                try Lifecycle.dropResidualTurn(self, task_id, id);
            }
            try store(self).begin();
            defer store(self).rollback();
            if (value.execution_revision != execution) try Refusals.abandonRequest(
                self,
                subject,
                had_refusal,
            );
            try persistResidualControl(self, value, execution, command, rearmed);
            const admitted = try workspaceCommit(
                self,
                a,
                parent,
                operation_id,
                request,
                id,
                .residual,
                try snapshotRecord(
                    self,
                    state.ControllerResidual,
                    a,
                    "controller_residual",
                    id,
                    task_id,
                ),
                .{ .residual = .{
                    .execution = execution,
                    .control = initial.control_revision,
                    .command = command,
                } },
            );
            if (value.execution_revision != execution) Scheduling.unpace(self, subject);
            if (value.schedule != .parked) Scheduling.claim(self, task_id);
            return admitted;
        }
        fn persistResidualControl(
            self: *Self,
            value: state.ControllerResidual,
            execution: u64,
            command: workspace.ResidualCommand,
            rearmed: ?occurrence.Occurrence,
        ) !void {
            if (command == .dispose) {
                const expected = rearmed.?.state.settled_reply.reply;
                try Cleanup.answer(store(self), Publish, value.task, command.dispose, expected);
            } else if (rearmed) |pending| if (pending.state == .not_sent) try Cleanup.rearmResidual(
                store(self),
                Publish,
                value.id,
                pending.binding(value.task),
            );
            try ControllerState.putResidual(self, value);
            if (value.execution_revision == execution) {
                const stages = @import("request_stage.zig");
                const publisher = stages.Publisher.of(
                    .{ .task = value.task, .work = value.id },
                    .residual,
                );
                if (value.schedule == .parked and state.Blocker.certification(value.blocker))
                    try stages.supersedeHeld(
                        self.namespace,
                        self.certifier,
                        publisher,
                        value.blocker,
                    )
                else
                    try stages.supersedeStale(
                        self.namespace,
                        self.certifier,
                        publisher,
                        value.control_revision,
                        null,
                    );
            }
        }
        pub fn residualProvenance(
            value: state.ControllerResidual,
        ) kosmos.Capsule.Provenance {
            return .{ .execution = value.id, .custody = value.controller, .publication = .{
                .digest = value.checkpoint.digest,
                .bytes = value.checkpoint.bytes,
            } };
        }
        pub fn retainResidualOperation(
            self: *Self,
            a: std.mem.Allocator,
            active: Active,
        ) !?evaluator.Driver.Refused {
            if (active.root_control == null or !active.driver.work.advancing()) return null;
            var saved = try Records.read(
                self,
                a,
                .controller_residual,
                active.subject.residual,
                active.task,
            );
            defer saved.deinit();
            if (saved.value.execution_revision != active.execution_revision)
                return error.CorruptState;
            const driver = active.driver.work;
            const provenance = residualProvenance(saved.value);
            const retained = switch (try driver.retainOperation(self.allocator, provenance)) {
                .ok => |image| image,
                .refused => |refused| return refused,
            };
            defer retained.deinit(self.allocator);
            const capsule = retained.capsule;
            const attempt = retained.attempt();
            const dependencies = try capsuleDependencies(a, capsule);
            defer a.free(dependencies);
            try store(self).begin();
            defer store(self).rollback();
            _ = try store(self).putObject(retained.code);
            saved.value.outer_operation = .{
                .capsule = try store(self).putObject(capsule),
                .origin = retained.origin,
                .dependencies = .{ .items = dependencies },
                .control = try store(self).putObject(active.root_control.?),
                .guest_quantum = active.root_quantum,
                .attempt = if (attempt) |held| try self.certifier.?.retain(held) else null,
                .omission = retained.omission(),
            };
            saved.value.floor = null;
            const turn: turn_verdict.Turn = .{ .residual = &saved.value };
            if (active.advanced) try Refusals.progressTurn(self, a, turn, capsule);
            if (attempt != null) if (self.certifier) |owner| try owner.clearPendingDrop(
                request_stage.Publisher.of(
                    .{ .task = active.task, .work = saved.value.id },
                    .residual,
                ),
            );
            try ControllerState.putResidual(self, saved.value);
            try self.namespace.commit("controller.residual-suspend");
            driver.slotCommitted(attempt != null);
            self.residents.active.?.outer_operation = saved.value.outer_operation.?.capsule;
            return null;
        }
        fn restartResidual(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: state.ControllerResidual,
            image: storage.Content,
            runtime: kosmos.RuntimeArtifact,
        ) !*evaluator.Driver {
            const checkpoint = try store(self).object(a, value.checkpoint, null);
            defer a.free(checkpoint);
            const revision = try std.math.add(u64, value.execution_revision, 1);
            const floor = try Refusals.floorOf(self, a, value.floor, value.outer_operation);
            return evaluator.Driver.openFloored(
                self.allocator,
                self.recordingHost().package(),
                image,
                .{ .state = checkpoint },
                runtime,
                self.executionFor(.residual, .{ .task = parent.id, .work = value.id }, revision),
                floor orelse 0,
            );
        }
        fn residualRestoreOmission(
            self: *Self,
            task_id: state.TaskId,
            id: state.Digest,
            pending: state.OuterOperation,
        ) !?evaluator.Omission {
            const publisher = request_stage.Publisher.of(
                .{ .task = task_id, .work = id },
                .residual,
            );
            const pending_drop = if (self.certifier) |cert|
                try cert.pendingDrop(publisher)
            else
                null;
            return certification.Owner.restoreOmission(
                pending.droppedOmission(),
                pending.resumeOmission(),
                pending_drop,
            );
        }
        fn commitResidualRestart(
            self: *Self,
            task_id: state.TaskId,
            residual: state.ControllerResidual,
            dropped: ?evaluator.Omission,
        ) !void {
            try store(self).begin();
            defer store(self).rollback();
            if (dropped) |report| if (self.certifier) |owner| {
                const publisher = request_stage.Publisher.of(
                    .{ .task = task_id, .work = residual.id },
                    .residual,
                );
                try owner.stagePendingDropScoped(
                    publisher,
                    report,
                    .forResidual(residual, false),
                );
            };
            try ControllerState.putResidual(self, residual);
            try self.namespace.commit("controller.residual-restart");
        }
        fn restoreResidualCapsule(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            value: state.ControllerResidual,
            pending: state.OuterOperation,
            image: storage.Content,
            runtime: kosmos.RuntimeArtifact,
            root_control: []const u8,
            revision: u64,
            ready: *bool,
        ) !*evaluator.Driver {
            if (try Refusals.fencedOperation(self, pending)) {
                const dropped = pending.droppedOmission();
                if (dropped == null) {
                    var cleared = value;
                    cleared.floor = try Refusals.floorOf(self, a, value.floor, pending);
                    cleared.outer_operation = null;
                    try commitResidualRestart(self, parent.id, cleared, null);
                    return restartResidual(self, a, parent, cleared, image, runtime);
                }
                if (self.certifier) |owner| try owner.persistPendingDropScoped(
                    request_stage.Publisher.of(.{ .task = parent.id, .work = value.id }, .residual),
                    dropped.?,
                    .forResidual(value, false),
                );
                return restartResidual(self, a, parent, value, image, runtime);
            }
            const capsule = try store(self).object(a, pending.capsule, null);
            defer a.free(capsule);
            ready.* = try validateControllerOperation(self, a, parent, pending, value, false);
            const Owner = struct {
                value: state.ControllerResidual,
                fn claim(
                    context: *anyopaque,
                    ref: kosmos.Capsule.Reference,
                    record_value: kosmos.Capsule.Record,
                    _: kosmos.Capsule.Reference,
                ) kosmos.Capsule.ClaimError!void {
                    const owner: *@This() = @ptrCast(@alignCast(context));
                    if (!contracts.eql(
                        ref.digest,
                        owner.value.outer_operation.?.capsule.digest,
                    ) or !contracts.eql(
                        record_value.provenance,
                        residualProvenance(owner.value),
                    )) return error.UnauthorizedCapsule;
                }
            };
            var owner: Owner = .{ .value = value };
            var control = try contracts.decodeOwned(data.invocation.Control, a, root_control);
            defer control.deinit();
            const attempt = try Lifecycle.openAttempt(self, a, pending.attempt);
            defer if (attempt) |held| a.free(held.record);
            const omission = if (attempt != null)
                null
            else
                try residualRestoreOmission(self, parent.id, value.id, pending);
            const restored = try evaluator.Driver.openCapsule(
                self.allocator,
                self.recordingHost().package(),
                image,
                runtime,
                capsule,
                .{ .context = &owner, .claim = Owner.claim },
                pending.origin,
                attempt,
                omission,
                self.executionFor(.residual, .{ .task = parent.id, .work = value.id }, revision),
            );
            restored.bindSegmentOrigin(
                .{ .digest = value.checkpoint.digest, .bytes = value.checkpoint.bytes },
                control.value,
                pending.guest_quantum,
            );
            return restored;
        }
        fn carryResidualDrop(
            self: *Self,
            task_id: state.TaskId,
            value: state.ControllerResidual,
            driver: *evaluator.Driver,
        ) !void {
            const outer_drop = if (value.outer_operation) |pending|
                pending.droppedOmission()
            else
                null;
            const publisher = request_stage.Publisher.of(
                .{ .task = task_id, .work = value.id },
                .residual,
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
        fn residualResident(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            value: state.ControllerResidual,
        ) !*evaluator.Driver {
            const subject: workspace.Subject = .{ .task = parent.id, .residual = value.id };
            try Lifecycle.focus(self, a, subject, parent);
            if (self.residents.active) |active| {
                if (std.meta.eql(active.task, parent.id) and active.subject == .residual and
                    std.meta.eql(active.subject.residual, value.id) and
                    active.execution_revision == value.execution_revision and
                    (active.root_control != null or value.outer_operation != null or
                        try Lifecycle.readyForTurn(
                            self,
                            active,
                            value.floor,
                            active.residual_traced,
                        )))
                    return active.driver.work;
                try Lifecycle.displaceFor(self, a, parent, .retire);
            }
            const revision = try std.math.add(u64, value.execution_revision, 1);
            const binding = try controllerBinding(self, a, parent.*, value.controller);
            const image = try store(self).objectContent(a, binding.image, null);
            defer a.free(image.bytes);
            const runtime = try controllerRuntime(self, a, parent.id, binding.image, value.runtime);
            defer task_types.releaseRuntime(self.recordingHost(), runtime);
            var root_control: ?[]u8 = null;
            errdefer if (root_control) |bytes| self.allocator.free(bytes);
            var ready = false;
            const driver = if (value.outer_operation) |pending| blk: {
                root_control = try store(self).object(self.allocator, pending.control, null);
                break :blk try restoreResidualCapsule(
                    self,
                    a,
                    parent.*,
                    value,
                    pending,
                    image,
                    runtime,
                    root_control.?,
                    revision,
                    &ready,
                );
            } else try restartResidual(self, a, parent.*, value, image, runtime);
            const restored = driver.advancing();
            if (!restored) if (root_control) |bytes| {
                self.allocator.free(bytes);
                root_control = null;
            };
            Lifecycle.install(self, .{
                .task = parent.id,
                .subject = .{ .residual = value.id },
                .execution_revision = value.execution_revision,
                .driver = .{ .work = driver },
                .root_control = root_control,
                .root_cut_ready = ready,
                .root_quantum = if (restored) value.outer_operation.?.guest_quantum else 0,
                .outer_operation = if (restored) value.outer_operation.?.capsule else null,
            });
            root_control = null;
            if (!restored) try carryResidualDrop(self, parent.id, value, driver);
            return driver;
        }
        pub fn pumpControllerResidual(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            id: state.Digest,
        ) !Step {
            requireCustody(self, a, task_id, null) catch |err| {
                if (err != error.CustodyNotLocal) return err;
                subjectRemove(self, .{ .task = task_id, .residual = id });
                return .idle;
            };
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try compatible(self, parent.value);
            const subject: workspace.Subject = .{ .task = task_id, .residual = id };
            if (try Lifecycle.yieldController(self, a, subject)) return .progressed;
            var saved = try Records.read(self, a, .controller_residual, id, task_id);
            defer saved.deinit();
            const residual = saved.value;
            if (residual.outcome_kind == .completed or residual.outcome_kind == .failed or
                residual.outcome_kind == .cancelled)
            {
                subjectRemove(self, .{ .task = task_id, .residual = id });
                if (try self.taskCleanupComplete(a, parent.value)) unclaim(self, task_id);
                return .idle;
            }
            if (residual.schedule == .parked) {
                subjectRemove(self, .{ .task = task_id, .residual = id });
                return .idle;
            }
            return pumpResidentResidual(self, a, parent.value, residual);
        }

        pub fn answerCleanupRequest(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            pending: occurrence.Occurrence,
        ) !Step {
            const id = pending.residual orelse return error.InvalidControl;
            const Succession = @import("controller_succession.zig").Operations(Types, Self);
            const answer = Obligation.pendingReply(self, a, parent, pending) catch |err|
                return Succession.blockControllerRequest(self, a, parent, pending, err);
            const result = answer orelse
                return blockedOccurrence(self, a, parent, pending, .denied);
            defer a.free(result.value);
            const bytes = try data.invocation.encodeOwned(data.invocation.Result, a, result);
            defer a.free(bytes);
            var attempt: state.Digest = undefined;
            try self.io.randomSecure(&attempt);
            var value = parent;
            value.revision = try std.math.add(u64, value.revision, 1);
            const db = store(self);
            try db.begin();
            defer db.rollback();
            try requireCustody(self, a, parent.id, null);
            var saved = try Records.read(self, a, .controller_residual, id, parent.id);
            defer saved.deinit();
            var residual = saved.value;
            if (!residual.cancellation_applied or residual.schedule == .parked or
                !contracts.eql(residual.current_occurrence, pending.id))
                return error.StaleOccurrence;
            residual.blocker = null;
            try ControllerState.putResidual(self, residual);
            const reply = try db.putObject(bytes);
            _ = try db.settle(Publish, pending.binding(parent.id), .immediate, .{
                .attempt = attempt,
                .reply = reply.digest,
            });
            try residualProgressEvent(self, a, &value, residual);
            try persist(self, a, value, parent.revision, "controller.handoff", .preserve);
            return .progressed;
        }

        fn guestControl(
            self: *Self,
            a: std.mem.Allocator,
            residual: state.ControllerResidualObservation,
            pending: ?occurrence.Occurrence,
        ) !data.invocation.Control {
            if (!residual.cancellation_applied) return Cleanup.superseded;
            if (pending) |p| {
                if (p.state != .settled_reply) return error.UnsettledOccurrence;
                const reply = try store(self).acquiredObject(a, p.state.settled_reply.reply, null);
                return .{ .reply = reply };
            }
            return switch (residual.outcome_kind) {
                .yielded => .resume_yield,
                .progressed => .none,
                else => error.InvalidControl,
            };
        }

        fn prepareResidualControl(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
            current: ?contracts.Decoded(occurrence.Occurrence),
        ) !?Step {
            const task_id = parent.id;

            const pending = if (current) |item| item.value else null;
            if (residual.cancellation_applied) if (current) |item| switch (item.value.state) {
                .ready => return try dispatch(self, a, parent, item.value),
                .captured => return try interpretCapture(self, a, parent, item.value),
                .refused => return try blockedOccurrence(
                    self,
                    a,
                    parent,
                    item.value,
                    .unavailable_environment,
                ),
                .settled_reply => {},
                .unknown => |attempt| {
                    if (try pendingRecovery(
                        self,
                        a,
                        task_id,
                        item.value.id,
                        attempt.id,
                    )) |recovery_id| return try recoveryWork(
                        self,
                        a,
                        parent,
                        item.value,
                        recovery_id,
                    );
                    return .idle;
                },
                .dispatching, .not_sent => return .idle,
                else => return error.CorruptState,
            };
            const control = try guestControl(self, a, .from(residual), pending);
            defer if (control == .reply) a.free(control.reply);
            const encoded =
                try contracts.encodeOwned(data.invocation.Control, self.allocator, control);
            self.residents.active.?.root_control = encoded;
            self.residents.active.?.root_quantum = Cleanup.residual_quantum;

            return null;
        }
        fn pumpResidentResidual(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
        ) !Step {
            const task_id = parent.id;
            var latest = parent;
            const driver = try residualResident(self, a, &latest, residual);
            var current: ?contracts.Decoded(occurrence.Occurrence) = null;
            defer if (current) |*item| item.deinit();
            if (residual.current_occurrence) |occurrence_id| current =
                try Records.read(self, a, .occurrence, occurrence_id, task_id);
            if (!residual.cancellation_applied and current != null and
                try Cleanup.protectedAt(store(self), residual, current.?.value) and
                !try Cleanup.mayRebind(store(self), residual, current.?.value))
                return rejectResidual(self, a, latest, residual, .{ .hold = .denied }, null);
            if (self.residents.active.?.root_control == null) {
                if (try prepareResidualControl(
                    self,
                    a,
                    latest,
                    residual,
                    current,
                )) |step| return step;
            }
            const encoded = self.residents.active.?.root_control.?;
            var decoded = try contracts.decodeOwned(data.invocation.Control, a, encoded);
            defer decoded.deinit();
            const control = decoded.value;
            return advanceResidualController(self, a, latest, residual, driver, control);
        }
        fn storeResidualRequest(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            residual: *state.ControllerResidual,
            request_bytes: []const u8,
        ) !void {
            const task_id = value.id;
            const id = residual.id;

            var request = try data.invocation.decode(data.invocation.Request, a, request_bytes);
            defer request.deinit();
            const binding =
                try controllerBinding(self, a, value, residual.controller);
            if (!std.meta.eql(request.value.binding.program_identity, binding.program_identity))
                return error.InvalidControllerBinding;
            var occurrence_id: state.Digest = undefined;
            try self.io.randomSecure(&occurrence_id);
            _ = try store(self).issue(Publish, .{
                .id = occurrence_id,
                .task = task_id,
                .residual = id,
                .request = request.value.request_identity,
            }, request_bytes);
            try store(self).createRecord(
                workspace.ExecutionRoute,
                "execution_route",
                occurrence_id,
                task_id,
                .{
                    .id = occurrence_id,
                    .task = task_id,
                    .work = null,
                    .residual = id,
                    .image = binding.image,
                    .program_identity = binding.program_identity,
                    .controller = binding.id,
                    .controller_epoch = binding.epoch,
                },
            );
            residual.current_occurrence = occurrence_id;
            residual.outcome_kind = .requested;
        }
        fn storeResidualOutcome(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            residual: *state.ControllerResidual,
            outcome: data.invocation.Outcome,
        ) !void {
            switch (outcome) {
                .progressed => residual.outcome_kind = .progressed,
                .yielded => residual.outcome_kind = .yielded,
                .completed => residual.outcome_kind = .completed,
                .failed => residual.outcome_kind = .failed,
                .cancelled => residual.outcome_kind = .cancelled,
                .requested => |requested| try storeResidualRequest(
                    self,
                    a,
                    value,
                    residual,
                    requested.request,
                ),
                .needs_capacity => unreachable,
            }
        }
        fn publishResidualAdvance(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: state.ControllerResidual,
            driver: *evaluator.Driver,
            control: data.invocation.Control,
            released: cuts.Released,
            outcome: data.invocation.Outcome,
        ) !Step {
            const publication = released.publication;
            var residual = initial;
            residual.blocker = null;
            const task_id = parent.id;
            const id = residual.id;
            residual.cancellation_applied = released.decided.cancellation_applied;
            residual.execution_revision = try std.math.add(u64, residual.execution_revision, 1);
            residual.current_occurrence = null;
            turn_verdict.endOuter(&residual, null);
            residual.schedule = .queued;
            var value = parent;
            value.revision = try std.math.add(u64, value.revision, 1);
            const saved = try store(self).advance(
                Publish,
                .{ .task = task_id, .residual = id },
                initial.checkpoint,
                control,
                occurrence.controlOf(control),
                publication,
            );
            if (saved.consumed) |prior| try Root.retireQuestion(self, a, task_id, prior);
            residual.checkpoint = saved.checkpoint;
            residual.outcome = saved.outcome;
            try storeResidualOutcome(self, a, value, &residual, outcome);
            if (self.certifier) |owner| try owner.settlePublication(
                .of(.{ .task = task_id, .work = id }, .residual),
                residual.execution_revision,
                publication.certified,
                try driver.source(),
                released.comparison,
            );

            const terminal = residual.outcome_kind == .completed or
                residual.outcome_kind == .failed or
                residual.outcome_kind == .cancelled;
            if (terminal) residual.schedule = .parked;
            try ControllerState.putResidual(self, residual);
            try residualProgressEvent(self, a, &value, residual);
            try persist(self, a, value, parent.revision, "controller.residual", .preserve);
            self.residents.active.?.execution_revision = residual.execution_revision;
            self.residents.active.?.residual_traced = publication.trace != null;
            self.residents.active.?.driver.revise(
                try std.math.add(u64, residual.execution_revision, 1),
            );
            if (terminal) {
                Scheduling.withdraw(self, .{ .task = task_id, .residual = id });
                std.debug.assert(self.residents.active.?.driver.work == driver);
                try release(self, a, .close);
            }
            return .progressed;
        }
        fn restartResidualDropped(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            initial: state.ControllerResidual,
            residual: state.ControllerResidual,
            live_dropped: ?evaluator.Omission,
        ) !Step {
            const persisted = if (initial.outer_operation) |pending|
                pending.droppedOmission()
            else
                null;
            const dropped = live_dropped orelse persisted;
            if (dropped == null and initial.outer_operation != null) {
                try commitResidualRestart(self, parent.id, residual, null);
            } else if (dropped != null and persisted == null and
                initial.outer_operation != null)
            {
                var updated = initial;
                updated.outer_operation.?.attempt = null;
                updated.outer_operation.?.omission = dropped;
                try commitResidualRestart(self, parent.id, updated, dropped);
            } else if (dropped != null) if (self.certifier) |owner| {
                const publisher = request_stage.Publisher.of(
                    .{ .task = parent.id, .work = initial.id },
                    .residual,
                );
                try owner.persistPendingDropScoped(
                    publisher,
                    dropped.?,
                    .forResidual(initial, false),
                );
            };
            _ = try residualResident(self, a, parent, residual);
            return .progressed;
        }
        fn rejectResidual(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: state.ControllerResidual,
            decision: cuts.Decision,
            certified: ?evaluator.Certified,
        ) !Step {
            const publisher = request_stage.Publisher.of(
                .{ .task = parent.id, .work = initial.id },
                .residual,
            );
            const live_dropped = if (certified) |held| held.droppedOmission() else null;
            const recaptured = if (certified) |held| held.evidence() != null else false;
            const persisted = if (initial.outer_operation) |pending|
                pending.droppedOmission()
            else
                null;
            if (decision == .retry or decision == .restart) if (self.certifier) |owner|
                try owner.syncPendingDrop(publisher, live_dropped orelse persisted, recaptured);
            var latest = parent;
            try Lifecycle.displaceFor(self, a, &latest, .retire);
            if (decision == .retry) {
                _ = try residualResident(self, a, &latest, initial);
                return Scheduling.retryComparison(self, .{
                    .task = latest.id,
                    .residual = initial.id,
                });
            }
            var residual = initial;
            residual.floor = try Refusals.floorOf(self, a, initial.floor, initial.outer_operation);
            residual.outer_operation = null;
            if (decision == .restart)
                return restartResidualDropped(self, a, &latest, initial, residual, live_dropped);
            residual.blocker = decision.hold;
            residual.schedule = .parked;
            var value = latest;
            value.revision = try std.math.add(u64, value.revision, 1);
            try store(self).begin();
            defer store(self).rollback();
            try requireCustody(self, a, latest.id, null);
            if (self.certifier) |owner| try owner.clearPendingDrop(publisher);
            try ControllerState.putResidual(self, residual);
            if (state.Blocker.certificationDecided(residual.blocker))
                try request_stage.supersedeHeld(
                    self.namespace,
                    self.certifier,
                    publisher,
                    residual.blocker,
                );
            try residualProgressEvent(self, a, &value, residual);
            try persist(self, a, value, latest.revision, "controller.residual-held", .preserve);
            Scheduling.withdraw(self, .{ .task = latest.id, .residual = residual.id });
            return .waiting;
        }
        fn refuseResidual(
            self: *Self,
            a: std.mem.Allocator,
            subject: workspace.Subject,
            refused: evaluator.Driver.Refused,
            control: data.invocation.Control,
        ) !Step {
            const cancel = control == .cancel;
            return (try Refusals.refuseCut(self, a, subject, refused, cancel, .{})).step;
        }
        fn retainResidualDrop(
            self: *Self,
            a: std.mem.Allocator,
            residual: state.ControllerResidual,
            driver: *evaluator.Driver,
        ) !?evaluator.Driver.Refused {
            if (driver.droppedOmission() == null) return null;
            if (residual.outer_operation) |pending| if (pending.droppedOmission() != null)
                return null;
            return retainResidualOperation(self, a, self.residents.active.?);
        }
        fn beginResidualCut(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
            publication: evaluator.Driver.Publication,
            control: data.invocation.Control,
        ) !cuts.Decision {
            return cuts.begin(Types, self, a, .{
                .task = parent.id,
                .child = .{ .role = .residual, .work = residual.id },
            }, null, publication, false, .{
                .revision = residual.execution_revision,
                .control = evaluator.recordDigest(data.invocation.Control, control),
                .control_revision = residual.control_revision,
                .blocker = residual.blocker,
                .cancel = control == .cancel or residual.cancellation_applied,
            }, cuts.cancellationAfter(residual, control));
        }
        fn advanceResidualController(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            residual: state.ControllerResidual,
            driver: *evaluator.Driver,
            control: data.invocation.Control,
        ) !Step {
            const subject: workspace.Subject = .{ .task = parent.id, .residual = residual.id };
            const quantum = self.residents.active.?.root_quantum;
            if (!driver.advancing()) switch (try driver.beginAdvance(control, quantum)) {
                .ok => {},
                .refused => |refused| return refuseResidual(self, a, subject, refused, control),
            };
            if (!self.residents.active.?.root_cut_ready) {
                const progress = switch (try driver.pump(self.roots.baseQuantum())) {
                    .ok => |value| value,
                    .refused => |refused| return refuseResidual(self, a, subject, refused, control),
                };
                if (progress == .suspended) {
                    self.residents.active.?.advanced = true;
                    if (try retainResidualDrop(self, a, residual, driver)) |refused|
                        return refuseResidual(self, a, subject, refused, control);
                    return .progressed;
                }
                if (progress != .cut) return error.InvalidRuntimeProgress;
                self.residents.active.?.root_cut_ready = true;
            }
            const publication = switch (try driver.publish(a, .none, 0)) {
                .published => |value| value,
                .refused => |refused| return refuseResidual(self, a, subject, refused, control),
            };
            defer a.free(publication.outcome);
            const fallback = Refusals.guardPublication(self);
            errdefer fallback.failed();
            self.allocator.free(self.residents.active.?.root_control.?);
            self.residents.active.?.root_control = null;
            self.residents.active.?.root_cut_ready = false;
            var decision = try beginResidualCut(self, a, parent, residual, publication, control);
            defer decision.deinit();
            defer store(self).rollback();
            if (decision == .refused) {
                var refused = decision.refused;
                if (refused.settles()) refused.settlement = driver.rejected(publication.certified);
                return refuseResidual(self, a, subject, refused, control);
            }
            if (decision != .release)
                return rejectResidual(self, a, parent, residual, decision, publication.certified);
            return publishResidualAdvance(
                self,
                a,
                parent,
                residual,
                driver,
                control,
                decision.release,
                decision.release.outcome(),
            );
        }
    };
}
