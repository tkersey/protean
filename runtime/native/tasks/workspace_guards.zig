const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const evaluator = @import("protean_evaluator");
const kosmos = @import("kosmos");
const workspace = @import("../workspace_state.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const task_types = @import("types.zig");
const Admission = task_types.Admission;
const Stepped = task_types.Stepped;
const GuardOperation = task_types.GuardOperation;
const GuardRetention = task_types.GuardRetention;
const Work = task_types.Work;
const name = task_types.name;
const operation = task_types.operation;
const same = task_types.same;

fn releaseExperiment(host: *kosmos.Host, experiment: kosmos.Experiment) void {
    host.releaseExperiment(experiment) catch |err| {
        std.debug.panic("guard experiment release failed: {s}", .{@errorName(err)});
    };
}

fn freeSegment(a: std.mem.Allocator, segment: kosmos.ExperimentSegment) void {
    a.free(segment.checkpoint);
    a.free(segment.observation);
}

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const capsuleDependencies = Realization.capsuleDependencies;
        const replay = Records.replay;
        const requireArchiveRecord = Occurrences.requireArchiveRecord;
        const requireCustody = Lifecycle.requireCustody;
        const requireSemanticPolicy = Observations.requireSemanticPolicy;
        const retire = Lifecycle.retire;
        const runtimeWork = Programs.runtimeWork;
        const snapshotRecord = Records.snapshotRecord;
        const store = Lifecycle.store;
        const validatePublishedCapsuleTrace = Realization.validatePublishedCapsuleTrace;
        const workspaceCommit = Publication.workspaceCommit;
        const workspaceConsumed = Execution.workspaceConsumed;
        const workspaceFinish = Execution.workspaceFinish;
        const workspaceParentStopped = Access.workspaceParentStopped;
        const workspaceResident = Execution.workspaceResident;
        const writeWorkspaceWork = Publication.writeWorkspaceWork;
        const Occurrences = @import("archive_occurrences.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Execution = @import("workspace_execution.zig").Operations(Types, Self);
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);
        const Inspection = @import("workspace_inspection.zig").Operations(Types, Self);
        const Observations = @import("workspace_observations.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Publication = @import("workspace_publication.zig").Operations(Types, Self);
        const Realization = @import("workspace_realization.zig").Operations(Types, Self);
        pub fn workspaceGuard(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            command: @FieldType(workspace.GuardRequest, "command"),
        ) !Admission {
            const request =
                try operation(workspace.GuardRequest, a, .{
                    .task = task_id,
                    .command = command,
                });
            if (try replay(self, a, operation_id, request)) |prior| return prior;
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            if (command == .guard and workspaceParentStopped(self, parent.value))
                return error.InvalidState;
            const expected = switch (command) {
                inline else => |selection| selection.expected,
            };
            var work = try guardWork(self, a, task_id, expected, command == .guard);
            defer work.deinit();
            if (command == .guard and (work.value.terminal() or work.value.outer_operation != null))
                return error.GuestCutUnavailable;
            switch (command) {
                .guard => |selection| {
                    if (work.value.cancellation != null) return error.InvalidState;
                    if (work.value.guard != null) return error.GuardAlreadyActive;
                    if (selection.realization_revision != work.value.realization_revision)
                        return error.StaleRevision;
                    work.value.guard =
                        try workspaceGuardBinding(self, a, work.value, selection.candidate);
                },
                .unguard => |selection| {
                    const guard = work.value.guard orelse return error.GuardUnavailable;
                    if (selection.guard_revision != guard.revision) return error.StaleRevision;
                    work.value.floor = try Refusals.floorOf(
                        self,
                        a,
                        work.value.floor,
                        guard.reference_operation,
                    );
                    work.value.guard = null;
                },
            }
            work.value.control_revision = try std.math.add(u64, work.value.control_revision, 1);
            work.value.event_watermark = try std.math.add(u64, parent.value.event_high, 1);
            try store(self).begin();
            defer store(self).rollback();
            const id = work.value.id;
            try writeWorkspaceWork(self, &work.value, .replace);
            const publication: workspace.PublicationCommand = switch (command) {
                .guard => |selection| .{ .guard = selection },
                .unguard => |selection| .{ .unguard = selection },
            };
            const snapshot =
                try snapshotRecord(self, workspace.Work, a, "workspace_work", id, task_id);
            return workspaceCommit(
                self,
                a,
                parent.value,
                operation_id,
                request,
                work.value.id,
                .work,
                snapshot,
                publication,
            );
        }
        fn guardWork(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            expected: wc.Expected,
            enabling: bool,
        ) !contracts.Decoded(workspace.Work) {
            if (enabling) return runtimeWork(self, a, task_id, expected);
            const id = try wp.identity(expected.work, .work);
            try requireCustody(self, a, task_id, id);
            var work = try self.workspaceWork(a, task_id, id);
            errdefer work.deinit();
            if (work.value.execution_revision != expected.execution_revision or
                work.value.control_revision != expected.control_revision)
                return error.StaleRevision;
            return work;
        }
        fn workspaceGuardBinding(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            candidate_ref: wc.Ref,
        ) !workspace.Guard {
            const policy = self.profile.semantic_construction orelse
                return error.SemanticPolicyDenied;
            if (!policy.guard) return error.GuardPolicyDenied;
            const resolved = try guardTarget(self, a, work, candidate_ref, .establish);
            return initialGuard(resolved.reference, resolved.code);
        }
        const GuardTarget = struct {
            reference: state.Reference,
            code: state.Reference,
            row: state.Digest,
            kind: state.RecordKind,
        };
        const GuardUse = enum { establish, execute, validate };
        fn guardTarget(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            selection: wc.Ref,
            comptime use: GuardUse,
        ) !GuardTarget {
            const governed = use != .validate;
            const origin = try Realization.selectionRoot(
                self,
                a,
                work.task,
                work.runtime,
                work.program,
            );
            if (governed and work.runtime != null)
                try requireSemanticPolicy(self, origin, kosmos.Compiler.checker_identity);
            if (selection.kind == .runtime) {
                const id = try wp.identity(selection, .runtime);
                var selected = try Programs.workspaceRuntimeMetadata(
                    self,
                    a,
                    work.task,
                    id,
                    work.program,
                );
                defer selected.deinit();
                const row = selected.record.value;
                const ref = try workspace.runtimeSelection(a, row);
                if (!contracts.eql(ref.digest, id)) return error.InvalidRuntime;
                const root = try selected.host.approvedRootIdentity(selected.admitted);
                if (governed)
                    try requireSemanticPolicy(self, root, kosmos.Compiler.checker_identity);
                try Realization.requireCompatibleRoots(self, a, origin, root);
                return .{
                    .reference = ref,
                    .code = row.artifact,
                    .row = row.id,
                    .kind = .workspace_runtime,
                };
            }
            const id = try wp.identity(selection, .candidate);
            var candidate = try self.workspaceCandidate(a, work.task, id);
            defer candidate.deinit();
            const description = candidate.value.description;
            if (governed)
                try requireSemanticPolicy(self, description.root, description.checker.bytes);
            try Realization.requireCompatibleRoots(self, a, origin, description.root);
            if (use == .establish)
                try Observations.validateCandidateProduction(self, a, candidate.value);
            var program = try self.workspaceProgram(a, work.task, work.program);
            defer program.deinit();
            if (!std.meta.eql(program.value.description.image, description.guest))
                return error.GuestIdentityMismatch;
            return .{
                .reference = candidate.value.artifact,
                .code = description.code,
                .row = candidate.value.id,
                .kind = .workspace_candidate,
            };
        }
        fn savedGuardTarget(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            comptime use: GuardUse,
        ) !GuardTarget {
            const guard = work.guard orelse return error.GuardUnavailable;
            const digest = guard.candidate.digest;
            const kind = try guardKind(self, a, work.task, digest);
            const ref = try wp.reference(a, kind, digest);
            defer a.free(ref.id.bytes);
            const target = try guardTarget(self, a, work, ref, use);
            if (!contracts.eql(target.reference, guard.candidate) or
                !contracts.eql(target.code, guard.code)) return error.InvalidArchive;
            return target;
        }
        fn guardKind(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            digest: state.Digest,
        ) !@FieldType(wc.Ref, "kind") {
            const key = try workspace.custodyId(a, task, digest);
            const bytes = try store(self).recordBytes(a, "workspace_candidate", key, task);
            defer if (bytes) |body| a.free(body);
            return if (bytes != null) .candidate else .runtime;
        }
        fn initialGuard(candidate: state.Reference, code: state.Reference) workspace.Guard {
            return .{ .candidate = candidate, .code = code, .revision = 0 };
        }
        pub fn runtimeProvenance(work: workspace.Work) kosmos.Capsule.Provenance {
            return .{ .execution = work.id, .custody = storage.digest(&work.task), .publication = .{
                .digest = work.checkpoint.digest,
                .bytes = work.checkpoint.bytes,
            } };
        }
        pub fn validateGuardSelection(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            item: state.WorkPublication,
            prior: state.WorkPublication,
            command: workspace.PublicationCommand,
        ) !void {
            const expected = switch (command) {
                .guard => |selection| selection.expected,
                .unguard => |selection| selection.expected,
                else => return error.InvalidArchive,
            };
            if (!std.meta.eql(try wp.identity(expected.work, .work), item.work) or
                expected.execution_revision != prior.execution_revision or
                expected.control_revision != prior.control_revision or
                item.execution_revision != prior.execution_revision or
                item.control_revision -| prior.control_revision != 1 or
                item.control.delivery != prior.control.delivery)
                return error.InvalidArchive;
            switch (command) {
                .guard => |selection| {
                    const guard = item.guard orelse return error.InvalidArchive;
                    if (item.control.delivery == .dispatching or item.control.delivery == .unknown)
                        return error.InvalidArchive;
                    if (prior.guard != null or
                        !equalGuards(guard, initialGuard(guard.candidate, guard.code)) or
                        selection.realization_revision != prior.realization_revision or
                        !std.meta.eql(
                            try wp.identity(selection.candidate, try guardKind(
                                self,
                                a,
                                task,
                                guard.candidate.digest,
                            )),
                            guard.candidate.digest,
                        )) return error.InvalidArchive;
                },
                .unguard => |selection| {
                    const guard = prior.guard orelse return error.InvalidArchive;
                    if (item.guard != null or selection.guard_revision != guard.revision)
                        return error.InvalidArchive;
                },
                else => unreachable,
            }
        }
        pub fn guardProgress(item: state.WorkPublication, prior: state.WorkPublication) bool {
            const next = item.guard orelse return false;
            const before = prior.guard orelse return false;
            return next.revision > before.revision and
                item.execution_revision == prior.execution_revision;
        }
        pub fn guardSchedule(guard: workspace.Guard, policy: workspace.RunPolicy) state.Schedule {
            return if (guard.disposition == .diverged or guard.failure != null or
                policy.continuation == .explicit_only) .parked else .queued;
        }
        pub fn agreedGuard(guard: workspace.Guard) !workspace.Guard {
            std.debug.assert(guard.candidate_segment != null);
            var next = guard;
            next.pending_control = null;
            next.reference_operation = null;
            next.candidate_segment = null;
            next.disposition = .agreed;
            next.revision = try std.math.add(u64, guard.revision, 1);
            next.agreed_segments = try std.math.add(u64, guard.agreed_segments, 1);
            return next;
        }
        pub fn validateGuardProgress(
            item: state.WorkPublication,
            prior: ?state.WorkPublication,
            command: ?workspace.PublicationCommand,
        ) !void {
            if (command) |selected| if (selected == .guard or selected == .unguard) return;
            const before = prior orelse {
                if (item.guard != null) return error.InvalidArchive;
                return;
            };
            if (equalGuards(item.guard, before.guard)) {
                if (item.guard != null and item.execution_revision != before.execution_revision)
                    return error.InvalidArchive;
                return;
            }
            if (item.control.cancellation != null and item.guard == null) return;
            const old = before.guard orelse return error.InvalidArchive;
            const next = item.guard orelse return error.InvalidArchive;
            if (next.revision -| old.revision != 1 or
                !std.meta.eql(next.candidate, old.candidate) or
                !std.meta.eql(next.code, old.code) or
                next.reference_nanoseconds < old.reference_nanoseconds or
                next.candidate_nanoseconds < old.candidate_nanoseconds)
                return error.InvalidArchive;
            if (item.execution_revision != before.execution_revision) {
                if (next.disposition != .agreed or next.pending_control != null or
                    next.reference_operation != null or next.candidate_segment != null or
                    next.agreed_segments -| old.agreed_segments != 1 or !next.initialized)
                    return error.InvalidArchive;
            } else {
                if ((next.disposition != .incomplete and next.disposition != .diverged) or
                    next.pending_control == null or next.agreed_segments != old.agreed_segments)
                    return error.InvalidArchive;
                if (old.pending_control) |ref|
                    if (!std.meta.eql(ref, next.pending_control.?)) return error.InvalidArchive;
            }
        }
        fn equalGuards(left: ?workspace.Guard, right: ?workspace.Guard) bool {
            var lhs = left orelse return right == null;
            var rhs = right orelse return false;
            lhs.reason = null;
            rhs.reason = null;
            for ([_]*workspace.Guard{ &lhs, &rhs }) |guard| {
                if (guard.reference_operation) |*pending| {
                    pending.attempt = null;
                    pending.omission = null;
                    pending.pair = null;
                }
            }
            return contracts.eql(lhs, rhs);
        }
        pub fn validateGuardSnapshot(
            self: *Self,
            a: std.mem.Allocator,
            snapshot: workspace.WorkObservation,
            records: []const state.ArchiveRecord,
        ) !void {
            var phase: []const u8 = "candidate";
            errdefer std.debug.print("guard snapshot: {s}\n", .{phase});
            const work = snapshot.work;
            const guard = work.guard orelse return error.InvalidArchive;
            try kosmos.Report.validate(
                if (guard.failure) |failure| failure.bytes else null,
                guard.reason != null,
            );
            if (work.outer_operation != null or work.cancellation != null)
                return error.InvalidArchive;
            const target = try savedGuardTarget(self, a, work, .validate);
            try requireArchiveRecord(records, target.kind, target.row);
            if (guard.initialized and guard.continuation == null) return error.InvalidArchive;
            if (guard.continuation != null and guard.disposition != .agreed) {
                phase = "candidate continuation";
                const host = self.recordingHost();
                const candidate_execution = try workspaceGuardExperiment(self, a, work);
                defer releaseExperiment(host, candidate_execution);
                const status = try host.experimentStatus(candidate_execution);
                if (guard.initialized != (status.stage == .advanced))
                    return error.InvalidArchive;
            }
            phase = "reference";
            try validateGuardReference(self, a, work);
            phase = "pending control";
            if (guard.pending_control) |ref| {
                const bytes = try store(self).object(a, ref, null);
                defer a.free(bytes);
                var control = try contracts.decodeOwned(data.invocation.Control, a, bytes);
                defer control.deinit();
                try validateGuardControl(snapshot, control.value);
                if (guard.guest_quantum != 1 and guard.guest_quantum != 256)
                    return error.InvalidArchive;
            } else if (guard.disposition == .incomplete or guard.disposition == .diverged)
                return error.InvalidArchive;
        }
        pub fn validateGuardAgreement(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            expected: []const u8,
        ) !void {
            const guard = work.guard orelse return;
            if (guard.disposition != .agreed) return;
            if (!guard.initialized or guard.continuation == null) return error.InvalidArchive;
            const host = self.recordingHost();
            const candidate = try workspaceGuardExperiment(self, a, work);
            defer releaseExperiment(host, candidate);
            const status = try host.experimentStatus(candidate);
            if (status.stage != .advanced or status.phase != .ready)
                return error.InvalidArchive;
            const completed = try host.experimentSegment(candidate, a);
            defer freeSegment(a, completed);
            if (!std.meta.eql(storage.digest(completed.checkpoint), work.checkpoint.digest) or
                completed.checkpoint.len != work.checkpoint.bytes or
                completed.guest_work != work.guest_work or !same(completed.observation, expected))
                return error.InvalidArchive;
        }
        fn validateGuardReference(self: *Self, a: std.mem.Allocator, work: workspace.Work) !void {
            const guard = work.guard.?;
            if (guard.candidate_segment) |segment| {
                if (!guard.initialized or
                    guard.pending_control == null or
                    guard.continuation == null or
                    (guard.disposition != .incomplete and guard.disposition != .diverged))
                    return error.InvalidArchive;
                const host = self.recordingHost();
                const candidate = try workspaceGuardExperiment(self, a, work);
                defer releaseExperiment(host, candidate);
                const status = try host.experimentStatus(candidate);
                if (status.phase != .ready or status.stage != .advanced or
                    status.guest_work != segment.guest_work) return error.InvalidArchive;
                const checkpoint = try store(self).object(a, segment.checkpoint, null);
                defer a.free(checkpoint);
                const observation = try store(self).object(a, segment.observation, null);
                defer a.free(observation);
                const completed = try host.experimentSegment(candidate, a);
                defer freeSegment(a, completed);
                if (!same(checkpoint, completed.checkpoint) or
                    !same(observation, completed.observation) or
                    segment.guest_work != completed.guest_work) return error.InvalidArchive;
            }
            if (guard.reference_operation) |pending| {
                if (guard.candidate_segment == null or guard.pending_control == null or
                    !std.meta.eql(pending.control, guard.pending_control.?) or
                    pending.guest_quantum != guard.guest_quantum) return error.InvalidArchive;
                const bytes = try store(self).object(a, pending.capsule, null);
                defer a.free(bytes);
                const dependencies = try capsuleDependencies(a, bytes);
                defer a.free(dependencies);
                if (dependencies.len != pending.dependencies.items.len) return error.InvalidArchive;
                for (dependencies, pending.dependencies.items) |wanted, actual|
                    if (!std.meta.eql(wanted, actual)) return error.InvalidArchive;
                try validatePublishedCapsuleTrace(
                    self,
                    a,
                    work,
                    pending.capsule,
                    work.runtime,
                    null,
                    pending,
                );
            }
        }
        fn validateGuardControl(
            snapshot: workspace.WorkObservation,
            control: data.invocation.Control,
        ) !void {
            switch (control) {
                .reply => |reply| {
                    const pending = snapshot.occurrence orelse return error.InvalidArchive;
                    if (pending.state != .settled_reply) return error.InvalidArchive;
                    const expected = pending.state.settled_reply.reply;
                    if (!std.meta.eql(expected, storage.digest(reply))) return error.InvalidArchive;
                },
                .resume_yield => if (snapshot.work.outcome_kind != .yielded)
                    return error.InvalidArchive,
                .none => if (snapshot.work.current_occurrence != null or
                    snapshot.work.outcome_kind == .yielded) return error.InvalidArchive,
                .cancel => return error.InvalidArchive,
            }
        }
        fn requireGuardPolicy(self: *Self, a: std.mem.Allocator, work: workspace.Work) !void {
            const policy = self.profile.semantic_construction orelse return error.GuardPolicyDenied;
            if (!policy.guard) return error.GuardPolicyDenied;
            _ = try savedGuardTarget(self, a, work, .execute);
        }
        fn workspaceGuardExperiment(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
        ) !kosmos.Experiment {
            var phase: []const u8 = "program";
            errdefer std.debug.print("guard experiment: {s}\n", .{phase});
            const guard = work.guard orelse return error.GuardUnavailable;
            var program = try self.workspaceProgram(a, work.task, work.program);
            defer program.deinit();
            const image =
                try store(self).object(a, program.value.description.image, null);
            defer a.free(image);
            const code = try store(self).object(a, guard.code, null);
            defer a.free(code);
            phase = "candidate artifact admission";
            const host = self.recordingHost();
            const candidate = try host.admitRuntime(self.allocator, code, guard.code.digest);
            defer task_types.releaseRuntime(host, candidate);
            phase = "continuation bytes";
            const ref = guard.continuation orelse work.checkpoint;
            const bytes = try store(self).object(a, ref, null);
            defer a.free(bytes);
            phase = "continuation restore";
            if (guard.continuation != null)
                return host.restoreExperiment(candidate, self.allocator, image, bytes);
            phase = "initial experiment";
            const work_runtime = try Inspection.executionRuntime(self, a, work);
            defer task_types.releasePrepared(host, work_runtime.prepared);
            return host.startExperiment(
                candidate,
                self.allocator,
                image,
                bytes,
                work_runtime.producer,
            );
        }
        fn pumpGuardCandidate(
            host: *kosmos.Host,
            candidate: kosmos.Experiment,
            base_quantum: u64,
        ) kosmos.Failure!kosmos.ExperimentPump {
            return host.pumpExperiment(candidate, base_quantum);
        }
        fn workspaceGuardCandidateAdvance(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            bytes: []const u8,
            base_quantum: u64,
            operation_value: GuardOperation,
        ) !Admission {
            var work = initial;
            const guard = &work.guard.?;
            const host = self.recordingHost();
            var scope: kosmos.Scope = .{ .capture_allocation = true };
            const candidate = scope.run(workspaceGuardExperiment, .{ self, a, work }) catch |err| {
                const report = scope.caught(err);
                return workspaceGuardFailure(self, a, parent, work, bytes, report, operation_value);
            };
            defer releaseExperiment(host, candidate);
            if (guard.initialized and (try host.experimentStatus(candidate)).phase == .ready)
                try beginGuardCandidate(a, host, candidate, control, guard.guest_quantum);
            const started = std.Io.Clock.awake.now(self.io);
            const progress = scope.run(pumpGuardCandidate, .{
                host, candidate, base_quantum,
            }) catch |err| {
                const report = scope.caught(err);
                return workspaceGuardFailure(self, a, parent, work, bytes, report, operation_value);
            };
            defer if (progress == .complete) freeSegment(self.allocator, progress.complete);
            guard.candidate_nanoseconds +|= task_types.elapsedSince(self.io, started);
            guard.failure = null;
            guard.reason = null;
            if (progress == .complete and progress.complete.stage == .initialized) {
                if (!try guardInitialMatches(self, a, work, progress.complete))
                    return workspaceGuardDiverged(
                        self,
                        a,
                        parent,
                        work,
                        bytes,
                        candidate,
                        operation_value,
                    );
                guard.initialized = true;
                try beginGuardCandidate(a, host, candidate, control, guard.guest_quantum);
            } else if (progress == .complete) {
                const capsule = try host.checkpointExperiment(candidate, a);
                defer a.free(capsule);
                guard.disposition = .incomplete;
                return workspaceGuardRetain(self, a, parent, work, bytes, .{
                    .candidate = capsule,
                    .segment = progress.complete,
                }, operation_value);
            }
            const capsule = try host.checkpointExperiment(candidate, a);
            defer a.free(capsule);
            guard.disposition = .incomplete;
            return workspaceGuardRetain(
                self,
                a,
                parent,
                work,
                bytes,
                .{ .candidate = capsule },
                operation_value,
            );
        }
        pub fn workspaceGuardAdvance(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            quantum: u64,
            base_quantum: u64,
            operation_value: GuardOperation,
        ) !Stepped {
            var work = initial;
            const guard = &work.guard.?;
            try requireGuardPolicy(self, a, work);
            if (guard.disposition == .diverged) return error.GuardDiverged;
            const bytes = try contracts.encodeOwned(data.invocation.Control, a, control);
            defer a.free(bytes);
            if (guard.pending_control) |owned| {
                if (!std.meta.eql(owned.digest, storage.digest(bytes)) or owned.bytes != bytes.len)
                    return error.GuardControlMismatch;
            } else guard.guest_quantum = quantum;
            _ = try workspaceConsumed(self, a, parent, initial, control, operation_value.command);
            if (guard.candidate_segment != null)
                return workspaceGuardReference(
                    self,
                    a,
                    parent,
                    work,
                    control,
                    bytes,
                    base_quantum,
                    operation_value,
                );
            return try workspaceGuardCandidateAdvance(
                self,
                a,
                parent,
                work,
                control,
                bytes,
                base_quantum,
                operation_value,
            );
        }
        fn guardInitialMatches(
            self: *Self,
            a: std.mem.Allocator,
            work: workspace.Work,
            segment: kosmos.ExperimentSegment,
        ) !bool {
            const checkpoint = try store(self).object(a, work.checkpoint, null);
            defer a.free(checkpoint);
            return same(checkpoint, segment.checkpoint) and segment.guest_work == 0;
        }
        fn beginGuardCandidate(
            a: std.mem.Allocator,
            host: *kosmos.Host,
            candidate: kosmos.Experiment,
            control: data.invocation.Control,
            quantum: u64,
        ) !void {
            if (control == .reply) {
                var reply = try data.invocation.decode(data.invocation.Result, a, control.reply);
                defer reply.deinit();
                return host.beginExperiment(
                    candidate,
                    .{ .answer = reply.value.value },
                    quantum,
                );
            }
            return host.beginExperiment(candidate, switch (control) {
                .none => .none,
                .resume_yield => .resume_yield,
                .cancel => |reason| .{ .cancel = reason },
                .reply => unreachable,
            }, quantum);
        }
        fn workspaceGuardFailure(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work: workspace.Work,
            control: []const u8,
            failure: kosmos.Report,
            operation_value: GuardOperation,
        ) !Admission {
            var next = work;
            next.guard.?.disposition = .incomplete;
            next.guard.?.failure = try name(failure.name());
            next.guard.?.reason = if (failure.reason) |text| .{ .bytes = text } else null;
            return workspaceGuardRetain(self, a, parent, next, control, .{}, operation_value);
        }
        fn workspaceGuardDiverged(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work: workspace.Work,
            control: []const u8,
            candidate: kosmos.Experiment,
            operation_value: GuardOperation,
        ) !Admission {
            var next = work;
            next.guard.?.disposition = .diverged;
            const capsule = try self.recordingHost().checkpointExperiment(candidate, a);
            defer a.free(capsule);
            return workspaceGuardRetain(
                self,
                a,
                parent,
                next,
                control,
                .{ .candidate = capsule },
                operation_value,
            );
        }
        fn workspaceGuardRetain(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: []const u8,
            retained: GuardRetention,
            operation_value: GuardOperation,
        ) !Admission {
            var work = initial;
            const guard = &work.guard.?;
            guard.revision = try std.math.add(u64, guard.revision, 1);
            work.event_watermark = try std.math.add(u64, parent.event_high, 1);
            if (work.blocker == .publication_refused) work.blocker = null;
            work.schedule = if (guard.disposition == .diverged or guard.failure != null or
                work.policy.continuation == .explicit_only) .parked else .queued;
            try store(self).begin();
            defer store(self).rollback();
            if (retained.candidate) |bytes| guard.continuation =
                try store(self).putObject(bytes);
            guard.pending_control = try store(self).putObject(control);
            if (retained.segment) |segment| guard.candidate_segment = .{
                .checkpoint = try store(self).putObject(segment.checkpoint),
                .observation = try store(self).putObject(segment.observation),
                .guest_work = segment.guest_work,
            };
            if (retained.reference) |image| {
                _ = try store(self).putObject(image.code);
                const capsule = try store(self).putObject(image.capsule);
                work.floor = null;
                try Refusals.progressTurn(self, a, .{ .work = &work }, capsule, image.capsule);
                const attempt = image.attempt();
                const dependencies = try capsuleDependencies(a, image.capsule);
                errdefer a.free(dependencies);
                guard.reference_operation = .{
                    .capsule = capsule,
                    .dependencies = .{ .items = dependencies },
                    .control = guard.pending_control.?,
                    .guest_quantum = guard.guest_quantum,
                    .omission = image.omission(),
                    .attempt = if (attempt) |held| try self.certifier.?.retain(held) else null,
                };
            }
            defer if (retained.reference != null) a.free(
                guard.reference_operation.?.dependencies.items,
            );
            try Publication.putWorkspaceWork(self, work);
            return workspaceCommit(
                self,
                a,
                parent,
                operation_value.operation_id,
                operation_value.request,
                work.id,
                .work,
                try snapshotRecord(self, workspace.Work, a, "workspace_work", work.id, work.task),
                operation_value.command,
            );
        }
        fn workspaceGuardReference(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            encoded: []const u8,
            base_quantum: u64,
            issued: GuardOperation,
        ) !Stepped {
            var work = initial;
            const guard = &work.guard.?;
            var provisional = work;
            provisional.outer_operation = guard.reference_operation;
            const epoch = self.scheduling.retained_epoch;
            const driver = try workspaceResident(self, a, provisional);
            var latest = parent;
            try Refusals.syncParent(self, a, &latest, epoch);
            errdefer kosmos.Scope.unrecorded(retire, .{ self, a }) catch self.namespace.fence();
            if (issued.dropped) |saved| if (!driver.advancing()) try driver.carryDropped(saved);
            const started = std.Io.Clock.awake.now(self.io);
            const refuse = Execution.refuseWork;
            if (guard.reference_operation == null or !driver.advancing())
                switch (try driver.beginAdvance(control, guard.guest_quantum)) {
                    .ok => {},
                    .refused => |why| return refuse(self, a, initial, why, control, issued),
                };
            const progress = switch (try driver.pump(base_quantum)) {
                .ok => |value| value,
                .refused => |why| return refuse(self, a, initial, why, control, issued),
            };
            const elapsed = task_types.elapsedSince(self.io, started);
            guard.reference_nanoseconds +|= elapsed;
            if (progress == .cut)
                return workspaceGuardCompare(
                    self,
                    a,
                    latest,
                    work,
                    control,
                    encoded,
                    driver,
                    elapsed,
                    issued,
                );
            if (progress != .suspended) return error.InvalidRuntimeProgress;
            const provenance = runtimeProvenance(work);
            const retained = switch (try driver.retainOperation(self.allocator, provenance)) {
                .ok => |image| image,
                .refused => |why| return refuse(self, a, initial, why, control, issued),
            };
            defer retained.deinit(self.allocator);
            const admitted = try workspaceGuardRetain(self, a, latest, work, encoded, .{
                .reference = retained,
            }, issued);
            driver.slotCommitted(retained.attempt() != null);
            self.active.?.outer_operation = .{
                .digest = storage.digest(retained.capsule),
                .bytes = retained.capsule.len,
            };
            return admitted;
        }
        fn workspaceGuardCompare(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            control: data.invocation.Control,
            encoded: []const u8,
            driver: *evaluator.Driver,
            elapsed: u64,
            operation_value: GuardOperation,
        ) !Stepped {
            var work = initial;
            const guard = &work.guard.?;
            const started = std.Io.Clock.awake.now(self.io);
            const observed = switch (try driver.runtimeObservation(a)) {
                .ok => |value| value,
                .refused => |why| return Execution.refuseWork(
                    self,
                    a,
                    initial,
                    why,
                    control,
                    operation_value,
                ),
            };
            defer a.free(observed.observation);
            const segment = guard.candidate_segment.?;
            var publication = switch (try driver.publish(a, .none, 0)) {
                .published => |value| value,
                .refused => |why| return Execution.refuseWork(
                    self,
                    a,
                    initial,
                    why,
                    control,
                    operation_value,
                ),
            };
            publication.guest_work = observed.guest_work;
            defer a.free(publication.outcome);
            const preparation_elapsed = task_types.elapsedSince(self.io, started);
            guard.reference_nanoseconds +|= preparation_elapsed;
            if (!segmentAgrees(segment, publication.checkpoint, observed))
                return divergeGuard(self, a, parent, work, encoded, operation_value);
            const fallback = Refusals.guardPublication(self);
            errdefer fallback.failed();
            return workspaceFinish(
                self,
                a,
                parent,
                work,
                control,
                publication,
                elapsed +| preparation_elapsed,
                operation_value.operation_id,
                operation_value.request,
                operation_value.command,
            );
        }
        fn divergeGuard(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            initial: workspace.Work,
            encoded: []const u8,
            operation_value: GuardOperation,
        ) !Stepped {
            var work = initial;
            const guard = &work.guard.?;
            const epoch = self.scheduling.retained_epoch;
            try retire(self, a);
            var latest = parent;
            try Refusals.syncParent(self, a, &latest, epoch);
            work.floor = try Refusals.floorOf(self, a, work.floor, guard.reference_operation);
            guard.reference_operation = null;
            guard.disposition = .diverged;
            return try workspaceGuardRetain(
                self,
                a,
                latest,
                work,
                encoded,
                .{},
                operation_value,
            );
        }
    };
}

fn segmentAgrees(segment: anytype, checkpoint: []const u8, observed: anytype) bool {
    return contracts.eql(storage.digest(checkpoint), segment.checkpoint.digest) and
        checkpoint.len == segment.checkpoint.bytes and
        contracts.eql(storage.digest(observed.observation), segment.observation.digest) and
        observed.observation.len == segment.observation.bytes and
        observed.guest_work == segment.guest_work;
}
